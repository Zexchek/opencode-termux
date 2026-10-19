package dev.opencode.pocket;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;
import android.os.StatFs;
import android.system.Os;
import android.util.Base64;
import android.util.Log;

import java.io.BufferedReader;
import java.io.BufferedInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.FileWriter;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.io.PrintWriter;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.zip.GZIPInputStream;

/**
 * Держит Micro-VM (QEMU + Alpine + opencode) живой, пока приложение свёрнуто.
 *
 * Никакого Termux: QEMU лежит в nativeLibraryDir (libvmm.so), ядро,
 * initramfs и диск — в filesDir. Наружу открыт только 127.0.0.1:4096.
 */
public class VmForegroundService extends Service {

    public static final String TAG = "opencode-vm";
    public static final int PORT = 4096;
    public static final String EXTRA_PASSWORD = "vm_password";
    public static final String ACTION_STOP = "dev.opencode.pocket.STOP_VM";
    public static final String PREFS = "opencode_vm";
    public static final String PREF_PASSWORD = "password";

    private static final String CHANNEL_ID = "opencode_vm";
    private static final int NOTIFICATION_ID = 4096;
    private static final String ASSET_VERSION = "version.txt";
    // AGP/AAPT распаковывает assets с суффиксом .gz и убирает его из APK,
    // поэтому в APK лежат .gzip (gzip как есть), а в dev-сборках возможен .gz
    // или уже распакованный .cpio.
    private static final String[] INITRAMFS_ASSETS = {
            "initramfs.cpio.gzip", "initramfs.cpio.gz", "initramfs.cpio"};
    private static final String[] DATA_IMAGE_ASSETS = {
            "data.img.gzip", "data.img.gz", "data.img"};
    private static final int OAUTH_GUEST_PORT = 62000;

    /** Экземпляр нужен WebView, чтобы добавить проброс OAuth-callback на лету. */
    private static volatile VmForegroundService instance;

    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile Process process;
    private volatile Thread worker;
    private volatile boolean destroyed;
    private volatile boolean ready;
    private volatile boolean failed;
    private volatile boolean userStopped;
    private PowerManager.WakeLock wakeLock;
    private PrintWriter fileLog;
    private NotificationManager notificationManager;
    private File filesDir;
    private File workspace;
    private File dataImage;
    private File kernel;
    private File initramfs;
    private File qemuDir;
    private File monitorSocket;
    private String password;

    @Override
    public void onCreate() {
        super.onCreate();
        instance = this;
        notificationManager = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationChannel channel = new NotificationChannel(
                    CHANNEL_ID, "OpenCode Linux VM", NotificationManager.IMPORTANCE_LOW);
            channel.setDescription("Работа виртуальной машины с opencode serve");
            channel.setShowBadge(false);
            notificationManager.createNotificationChannel(channel);
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            userStopped = true;
            log("остановка по запросу пользователя");
            VmBridge.setState(false, true, "VM остановлена пользователем");
            updateNotification("OpenCode VM остановлена", "Запустите приложение заново");
            stopVm();
            stopSelf();
            return START_NOT_STICKY;
        }

        if (running.get()) {
            startForeground(NOTIFICATION_ID, notification("OpenCode VM работает", "Сервер: 127.0.0.1:" + PORT));
            return START_STICKY;
        }

        SharedPreferences prefs = getSharedPreferences(PREFS, MODE_PRIVATE);
        String supplied = intent == null ? null : intent.getStringExtra(EXTRA_PASSWORD);
        password = supplied != null && !supplied.isEmpty() ? supplied : prefs.getString(PREF_PASSWORD, null);
        if (password == null || password.isEmpty()) {
            password = randomPassword();
            prefs.edit().putString(PREF_PASSWORD, password).apply();
        }

        filesDir = getFilesDir();
        workspace = new File(filesDir, "workspace");
        dataImage = new File(filesDir, "data.img");
        kernel = new File(filesDir, "vmlinuz-virt");
        initramfs = new File(filesDir, "initramfs.cpio.gz");
        qemuDir = new File(filesDir, "qemu");
        monitorSocket = new File(filesDir, "qemu-monitor.sock");

        destroyed = false;
        ready = false;
        failed = false;
        userStopped = false;
        running.set(true);
        VmBridge.reset();
        VmBridge.setState(false, false, "подготовка Linux VM…");
        startForeground(NOTIFICATION_ID, notification("Подготовка Linux VM", "Распаковка ядра и окружения"));

        worker = new Thread(this::runVm, "opencode-vm-main");
        worker.start();
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        destroyed = true;
        Thread w = worker;
        if (w != null) w.interrupt();
        if (instance == this) instance = null;
        stopVm();
        closeLog();
        releaseWake();
        if (!failed && !userStopped) {
            VmBridge.setState(false, true, "VM остановлена");
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void runVm() {
        try {
            acquireWake();
            log("=== OpenCode Pocket: Micro-VM ===");
            log("устройство: " + Build.MANUFACTURER + " " + Build.MODEL + ", Android " + Build.VERSION.RELEASE);
            ensureRuntime();
            if (destroyed || !running.get()) return;
            startQemu();
            if (destroyed || !running.get()) {
                stopVm();
                return;
            }
            waitUntilReadyOrExit();
        } catch (Throwable t) {
            Log.e(TAG, "VM failed", t);
            fail("ошибка VM: " + t.getMessage());
        } finally {
            // Если сервис остановили во время распаковки/запуска, worker
            // мог успеть взять wake lock уже после onDestroy().
            if (destroyed) releaseWake();
        }
    }

    /** Распаковывает assets в filesDir. data.img не перезаписывается. */
    private void ensureRuntime() throws IOException {
        String version = readAssetText(ASSET_VERSION).trim();
        File marker = new File(filesDir, "runtime.version");
        String oldVersion = marker.isFile() ? readFile(marker).trim() : "";
        boolean updateImages = !version.equals(oldVersion) || !kernel.isFile() || !initramfs.isFile();

        // Если предыдущая распаковка оборвалась, файл мог остаться нулевым.
        if (dataImage.isFile() && dataImage.length() < 128L * 1024 * 1024) {
            log("постоянный диск повреждён, создаю заново");
            dataImage.delete();
        }

        long needed = dataImage.isFile() ? 400L * 1024 * 1024 : 600L * 1024 * 1024;
        long available = new StatFs(filesDir.getAbsolutePath()).getAvailableBytes();
        if (available < needed) {
            throw new IOException("мало места: нужно ~" + (needed / 1024 / 1024) + " МБ, свободно "
                    + (available / 1024 / 1024) + " МБ");
        }

        workspace.mkdirs();
        new File(filesDir, "tmp").mkdirs();
        qemuDir.mkdirs();

        if (updateImages) {
            log("распаковка ядра vmlinuz-virt…");
            copyAssetAtomic("vmlinuz-virt", kernel, "ядро");
            log("распаковка initramfs (Alpine + opencode)…");
            copyFirstAsset(INITRAMFS_ASSETS, initramfs, "initramfs");
            copyAssetAtomic("qemu/efi-virtio.rom", new File(qemuDir, "efi-virtio.rom"), "QEMU ROM");
            writeFile(marker, version + "\n");
            log("образы обновлены: " + version);
        } else {
            log("образы уже распакованы: " + version);
        }

        if (!dataImage.isFile()) {
            log("создаю постоянный диск /root (256 МБ)…");
            extractFirstDataImage(DATA_IMAGE_ASSETS, dataImage, "диск");
        } else {
            log("постоянный диск найден (" + (dataImage.length() / 1024 / 1024) + " МБ)");
        }

        if (!new File(qemuDir, "efi-virtio.rom").isFile()) {
            copyAssetAtomic("qemu/efi-virtio.rom", new File(qemuDir, "efi-virtio.rom"), "QEMU ROM");
        }

        if (!workspace.isDirectory()) {
            throw new IOException("не удалось создать workspace");
        }
        VmBridge.setState(false, false, "образы готовы, запускаю QEMU…");
        updateNotification("Запуск QEMU", "Alpine Linux загружается");
    }

    private void startQemu() throws IOException {
        if (destroyed || !running.get()) {
            throw new IOException("VM остановлена");
        }
        if (!Build.SUPPORTED_ABIS.toString().contains("arm64-v8a")) {
            throw new IOException("нужно arm64-устройство");
        }

        File nativeDir = new File(getApplicationInfo().nativeLibraryDir);
        File nativeVm = new File(nativeDir, "libvmm.so");
        if (!nativeVm.isFile()) {
            throw new IOException("в APK нет libvmm.so (nativeLibraryDir=" + nativeDir + ")");
        }

        // Не полагаемся на exec-бит nativeLibraryDir: некоторые прошивки
        // монтируют каталог без noexec, другие с ним. Копия в filesDir/bin
        // гарантированно исполняема для targetSdk 28 (Termux это использует).
        File fallbackDir = new File(filesDir, "bin");
        File fallback = new File(fallbackDir, "libvmm.so");
        if (!fallback.isFile() || fallback.length() != nativeVm.length()
                || fallback.lastModified() < nativeVm.lastModified()) {
            fallbackDir.mkdirs();
            copyFile(nativeVm, fallback);
        }
        try {
            Os.chmod(fallback.getAbsolutePath(), 0755);
        } catch (Exception e) {
            Log.w(TAG, "chmod vm", e);
        }
        String libraryPath = nativeDir.getAbsolutePath() + ":" + fallbackDir.getAbsolutePath();
        File vmBinary = fallback;

        List<String> cmd = new ArrayList<>();
        cmd.add(vmBinary.getAbsolutePath());
        cmd.add("-L");
        cmd.add(qemuDir.getAbsolutePath());
        cmd.add("-name");
        cmd.add("opencode-pocket");
        cmd.add("-M");
        cmd.add("virt");
        cmd.add("-cpu");
        cmd.add("max");
        cmd.add("-m");
        cmd.add("1024");
        cmd.add("-smp");
        cmd.add("2");
        // Только TCG: Android-устройства не дают приложению стабильный
        // /dev/kvm, а Termux QEMU в режиме -enable-kvm может не запуститься.
        cmd.add("-accel");
        cmd.add("tcg,thread=multi");
        log("ускорение: TCG (multi-thread)");
        cmd.add("-kernel");
        cmd.add(kernel.getAbsolutePath());
        cmd.add("-initrd");
        cmd.add(initramfs.getAbsolutePath());
        cmd.add("-append");
        cmd.add("console=ttyAMA0 quiet vmpass=" + password);
        cmd.add("-nographic");
        if (monitorSocket.exists()) monitorSocket.delete();
        cmd.add("-monitor");
        cmd.add("unix:" + monitorSocket.getAbsolutePath() + ",server=on,wait=off");
        cmd.add("-no-reboot");
        cmd.add("-rtc");
        cmd.add("base=utc");
        cmd.add("-netdev");
        cmd.add("user,id=net0,hostfwd=tcp:127.0.0.1:" + PORT + "-:" + PORT);
        cmd.add("-device");
        cmd.add("virtio-net-pci,netdev=net0");
        cmd.add("-drive");
        cmd.add("file=" + dataImage.getAbsolutePath() + ",if=virtio,format=raw,cache=writethrough");
        cmd.add("-fsdev");
        cmd.add("local,id=fsdev0,path=" + workspace.getAbsolutePath() + ",security_model=none");
        cmd.add("-device");
        cmd.add("virtio-9p-pci,fsdev=fsdev0,mount_tag=hostshare");

        String printable = commandForLog(cmd);
        log("$ " + printable.replace(password, "***"));
        VmBridge.setState(false, false, "QEMU запущен, жду opencode…");
        updateNotification("Alpine Linux загружается", "Первый запуск обычно занимает 30–90 секунд");

        ProcessBuilder pb = new ProcessBuilder(cmd);
        pb.directory(filesDir);
        pb.redirectErrorStream(true);
        Map<String, String> env = pb.environment();
        env.put("LD_LIBRARY_PATH", libraryPath);
        env.put("HOME", filesDir.getAbsolutePath());
        env.put("TMPDIR", new File(filesDir, "tmp").getAbsolutePath());
        env.put("PATH", "/system/bin:/system/xbin:/vendor/bin");
        env.remove("LD_PRELOAD");

        Process p = pb.start();
        process = p;
        try {
            p.getOutputStream().close();
        } catch (IOException ignored) {
        }
        log("QEMU запущен, жду загрузку Alpine…");

        Thread pump = new Thread(() -> pumpOutput(p), "opencode-vm-log");
        pump.setDaemon(true);
        pump.start();
    }

    private void waitUntilReadyOrExit() throws InterruptedException {
        Process p = process;
        if (p == null) return;
        long started = System.currentTimeMillis();
        long timeoutAt = started + 5 * 60 * 1000L;
        boolean timeoutLogged = false;

        while (p.isAlive() && !destroyed) {
            if (!ready) {
                if (httpReady()) {
                    ready = true;
                    long seconds = (System.currentTimeMillis() - started) / 1000;
                    log("=== opencode server готов за " + seconds + " с: http://127.0.0.1:" + PORT + " ===");
                    VmBridge.setState(true, false, "сервер готов");
                    updateNotification("OpenCode работает", "Нажмите, чтобы открыть интерфейс");
                } else if (!timeoutLogged && System.currentTimeMillis() > timeoutAt) {
                    timeoutLogged = true;
                    log("сервер ещё не ответил за 5 минут — смотрите лог выше");
                    VmBridge.setState(false, false, "сервер долго не отвечает");
                }
            }
            Thread.sleep(ready ? 1500 : 500);
        }

        int code = -1;
        try {
            code = p.waitFor();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return;
        }
        if (destroyed || userStopped) return;
        if (ready) {
            fail("VM завершилась (код " + code + ")");
        } else {
            fail("QEMU завершился до старта сервера (код " + code + ")");
        }
    }

    private boolean httpReady() {
        HttpURLConnection c = null;
        try {
            URL url = new URL("http://127.0.0.1:" + PORT + "/api/session");
            c = (HttpURLConnection) url.openConnection();
            c.setConnectTimeout(700);
            c.setReadTimeout(900);
            String auth = "opencode:" + password;
            c.setRequestProperty("Authorization", "Basic " +
                    Base64.encodeToString(auth.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP));
            c.setRequestMethod("GET");
            int code = c.getResponseCode();
            c.disconnect();
            return code == 200;
        } catch (Exception e) {
            return false;
        } finally {
            if (c != null) c.disconnect();
        }
    }

    private void pumpOutput(Process p) {
        try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = r.readLine()) != null) {
                log(line);
            }
        } catch (Exception e) {
            if (!destroyed) log("чтение лога VM: " + e.getMessage());
        }
    }

    private void fail(String message) {
        if (failed || destroyed) return;
        failed = true;
        ready = false;
        running.set(false);
        log("!!! " + message);
        VmBridge.setState(false, true, message);
        updateNotification("OpenCode VM остановлена", message);
        releaseWake();
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    private void stopVm() {
        Process p = process;
        process = null;
        ready = false;
        running.set(false);
        if (p != null && p.isAlive()) {
            p.destroy();
            try {
                if (!p.waitFor(2, java.util.concurrent.TimeUnit.SECONDS)) p.destroyForcibly();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                p.destroyForcibly();
            }
        }
        releaseWake();
    }

    private synchronized void acquireWake() {
        try {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "opencode-pocket:vm");
            wakeLock.setReferenceCounted(false);
            wakeLock.acquire();
        } catch (Exception e) {
            Log.w(TAG, "wake lock", e);
        }
    }

    private synchronized void releaseWake() {
        try {
            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        } catch (Exception ignored) {
        }
        wakeLock = null;
    }

    /**
     * Вызывается из WebView, когда страница OAuth содержит redirect_uri на
     * localhost. OpenCode внутри VM слушает callback на 127.0.0.1:<port>,
     * поэтому пробрасываем host:<port> не прямо в loopback гостя (QEMU так не
     * умеет), а на фиксированный guest-порт socat, который уже смотрит в
     * 127.0.0.1:<port>. Это позволяет проходить браузерный OAuth-вход.
     */
    public static void prepareOAuthPort(int callbackPort) {
        VmForegroundService s = instance;
        if (s != null) s.prepareOAuthPortInternal(callbackPort);
    }

    private void prepareOAuthPortInternal(int callbackPort) {
        if (!ready || callbackPort < 1024 || callbackPort > 65535 || callbackPort == PORT
                || workspace == null || monitorSocket == null) {
            return;
        }
        try {
            File dir = new File(workspace, ".opencode-pocket");
            if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("не создать " + dir);
            File tmp = new File(dir, "oauth-target.tmp");
            try (FileOutputStream out = new FileOutputStream(tmp)) {
                out.write(String.format(Locale.US, "%d\n", callbackPort)
                        .getBytes(StandardCharsets.US_ASCII));
                out.getFD().sync();
            }
            File target = new File(dir, "oauth-target");
            if (!tmp.renameTo(target)) {
                target.delete();
                if (!tmp.renameTo(target)) throw new IOException("не переименовать oauth-target");
            }
            log("OAuth callback: host:" + callbackPort + " -> guest:" + OAUTH_GUEST_PORT);
        } catch (Exception e) {
            log("OAuth port file: " + e.getMessage());
        }

        try (LocalSocket socket = new LocalSocket()) {
            socket.connect(new LocalSocketAddress(monitorSocket.getAbsolutePath(),
                    LocalSocketAddress.Namespace.FILESYSTEM));
            OutputStream out = socket.getOutputStream();
            out.write(("hostfwd_add net0 tcp:127.0.0.1:" + callbackPort + "-:" + OAUTH_GUEST_PORT + "\n")
                    .getBytes(StandardCharsets.US_ASCII));
            out.flush();
            try {
                Thread.sleep(120);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        } catch (Exception e) {
            log("OAuth hostfwd: " + e.getMessage());
        }
    }

    private Notification notification(String title, String text) {
        Intent open = new Intent(this, MainActivity.class);
        open.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent content = PendingIntent.getActivity(this, 1, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Intent stop = new Intent(this, VmForegroundService.class).setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(this, 2, stop,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder b;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            b = new Notification.Builder(this, CHANNEL_ID);
        } else {
            b = new Notification.Builder(this);
        }
        b.setSmallIcon(R.drawable.ic_stat_vm)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(content)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(
                        android.R.drawable.ic_menu_close_clear_cancel, "Остановить", stopPi).build());
        return b.build();
    }

    private void updateNotification(String title, String text) {
        if (notificationManager == null) return;
        try {
            notificationManager.notify(NOTIFICATION_ID, notification(title, text));
        } catch (Exception ignored) {
        }
    }

    private void copyAssetAtomic(String asset, File dest, String label) throws IOException {
        File tmp = new File(dest.getAbsolutePath() + ".part");
        if (tmp.exists() && !tmp.delete()) throw new IOException("не удалить " + tmp);
        long total = -1;
        try (android.content.res.AssetFileDescriptor afd = getAssets().openFd(asset)) {
            total = afd.getLength();
        } catch (Exception ignored) {
        }
        long copied = 0;
        long lastReport = 0;
        try (InputStream in = getAssets().open(asset);
             OutputStream out = new FileOutputStream(tmp)) {
            byte[] buf = new byte[128 * 1024];
            int n;
            while ((n = in.read(buf)) != -1) {
                out.write(buf, 0, n);
                copied += n;
                if (total > 0 && copied - lastReport > total / 5) {
                    lastReport = copied;
                    log(label + ": " + (copied * 100 / total) + "%");
                }
            }
            out.flush();
            if (out instanceof FileOutputStream) ((FileOutputStream) out).getFD().sync();
        } catch (Exception e) {
            tmp.delete();
            throw new IOException("не удалось распаковать " + asset + ": " + e.getMessage(), e);
        }
        if (!tmp.renameTo(dest)) {
            copyFile(tmp, dest);
            tmp.delete();
        }
        log(label + " готов (" + (dest.length() / 1024 / 1024) + " МБ)");
    }

    /** Копирует первый найденный asset: в APK это .gzip, в dev-сборке .gz или готовый файл. */
    private void copyFirstAsset(String[] candidates, File dest, String label) throws IOException {
        copyAssetAtomic(firstAsset(candidates), dest, label);
    }

    /** data.img обязан быть ext4: .gz/.gzip распаковываем, готовый образ просто копируем. */
    private void extractFirstDataImage(String[] candidates, File dest, String label) throws IOException {
        String asset = firstAsset(candidates);
        if (asset.endsWith(".gz") || asset.endsWith(".gzip")) {
            extractGzipAtomic(asset, dest, label);
        } else {
            copyAssetAtomic(asset, dest, label);
        }
    }

    private String firstAsset(String[] candidates) throws IOException {
        for (String asset : candidates) {
            try (InputStream in = getAssets().open(asset)) {
                return asset;
            } catch (IOException ignored) {
                // имя не подошло, пробуем следующее
            }
        }
        StringBuilder names = new StringBuilder();
        for (String asset : candidates) {
            if (names.length() > 0) names.append(" / ");
            names.append(asset);
        }
        throw new IOException("в APK нет " + names);
    }

    private void extractGzipAtomic(String asset, File dest, String label) throws IOException {
        File tmp = new File(dest.getAbsolutePath() + ".part");
        if (tmp.exists() && !tmp.delete()) throw new IOException("не удалить " + tmp);
        long copied = 0;
        long lastReport = 0;
        try (InputStream raw = getAssets().open(asset);
             GZIPInputStream in = new GZIPInputStream(new BufferedInputStream(raw, 128 * 1024));
             FileOutputStream out = new FileOutputStream(tmp)) {
            byte[] buf = new byte[256 * 1024];
            int n;
            while ((n = in.read(buf)) != -1) {
                out.write(buf, 0, n);
                copied += n;
                if (copied - lastReport > 32L * 1024 * 1024) {
                    lastReport = copied;
                    log(label + ": " + (copied / 1024 / 1024) + " МБ");
                }
            }
            out.flush();
            out.getFD().sync();
        } catch (Exception e) {
            tmp.delete();
            throw new IOException("не удалось распаковать " + asset + ": " + e.getMessage(), e);
        }
        if (!tmp.renameTo(dest)) {
            copyFile(tmp, dest);
            tmp.delete();
        }
        log(label + " готов (" + (dest.length() / 1024 / 1024) + " МБ)");
    }

    private String readAssetText(String asset) throws IOException {
        try (InputStream in = getAssets().open(asset)) {
            byte[] data = new byte[4096];
            int n = in.read(data);
            return n <= 0 ? "" : new String(data, 0, n, StandardCharsets.UTF_8);
        }
    }

    private String readFile(File f) throws IOException {
        try (FileInputStream in = new FileInputStream(f)) {
            byte[] data = new byte[(int) Math.min(f.length(), 64 * 1024)];
            int n = in.read(data);
            return n <= 0 ? "" : new String(data, 0, n, StandardCharsets.UTF_8);
        }
    }

    private void writeFile(File f, String text) throws IOException {
        try (FileWriter w = new FileWriter(f)) {
            w.write(text);
        }
    }

    private void copyFile(File src, File dst) throws IOException {
        dst.getParentFile().mkdirs();
        try (InputStream in = new FileInputStream(src);
             FileOutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[128 * 1024];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            out.getFD().sync();
        }
    }

    private String randomPassword() {
        String chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
        SecureRandom rnd = new SecureRandom();
        StringBuilder sb = new StringBuilder(24);
        for (int i = 0; i < 24; i++) sb.append(chars.charAt(rnd.nextInt(chars.length())));
        return sb.toString();
    }

    private static String commandForLog(List<String> cmd) {
        StringBuilder sb = new StringBuilder();
        for (String s : cmd) {
            if (sb.length() > 0) sb.append(' ');
            if (s.indexOf(' ') >= 0 || s.indexOf('=') < 0 && s.startsWith("-")) sb.append(s);
            else sb.append(s);
        }
        return sb.toString();
    }

    private synchronized void log(String line) {
        if (line == null) return;
        String stamped = new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date()) + "  " + line;
        VmBridge.log(line);
        if (filesDir == null) return;
        try {
            if (fileLog == null) {
                File f = new File(filesDir, "vm.log");
                if (f.length() > 2 * 1024 * 1024) {
                    File old = new File(filesDir, "vm.log.1");
                    if (old.exists()) old.delete();
                    f.renameTo(old);
                }
                fileLog = new PrintWriter(new FileWriter(f, true), true);
            }
            fileLog.println(stamped);
        } catch (Exception ignored) {
        }
    }

    private synchronized void closeLog() {
        if (fileLog != null) {
            fileLog.close();
            fileLog = null;
        }
    }
}
