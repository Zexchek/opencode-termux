package dev.opencode.pocket;

import android.Manifest;
import android.app.Activity;
import android.app.DownloadManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.HttpAuthHandler;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Экран загрузки Micro-VM и официальный Web UI OpenCode.
 *
 * Пока QEMU грузит Alpine и opencode serve, виден живой лог. Как только
 * 127.0.0.1:4096 отвечает, лог плавно уступает WebView.
 */
public class MainActivity extends Activity {

    private static final String TAG = "opencode-pocket";
    private static final String HOST = "127.0.0.1";
    private static final int PORT = VmForegroundService.PORT;
    private static final int REQ_FILE = 1001;
    private static final String AUTH_REALM = "Secure Area";
    private static final int BG = 0xFF0A0A0C;
    private static final int PANEL = 0xFF111116;
    private static final int FG = 0xFFE6E6EA;
    private static final int DIM = 0xFF9A9AA4;
    private static final int ACCENT = 0xFF7AA2F7;
    private static final int RED = 0xFFFF6B6B;

    private FrameLayout root;
    private WebView web;
    private LinearLayout splash;
    private LinearLayout webError;
    private TextView status;
    private TextView logView;
    private ScrollView logScroll;
    private ProgressBar progress;
    private Button retry;

    private String password;
    private boolean webShown;
    private volatile int oauthPort;
    private boolean destroyed;
    private ValueCallback<Uri[]> fileCallback;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private ScheduledExecutorService poller;
    private final AtomicBoolean polling = new AtomicBoolean(false);

    private final VmBridge.Listener bridge = new VmBridge.Listener() {
        @Override
        public void onLog(String line) {
            ui.post(() -> appendLog(line));
        }

        @Override
        public void onState(boolean ready, boolean failed, String message) {
            ui.post(() -> {
                if (destroyed) return;
                if (ready) {
                    showWeb();
                } else if (failed) {
                    showFailure(message);
                } else if (message != null && !message.isEmpty() && splash.getVisibility() == View.VISIBLE) {
                    status.setText(message);
                }
            });
        }
    };

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        password = ensurePassword();

        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);

        root = new FrameLayout(this);
        root.setBackgroundColor(BG);
        setContentView(root);

        web = buildWebView();
        web.setHttpAuthUsernamePassword(HOST, AUTH_REALM, "opencode", password);
        root.addView(web, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        splash = buildSplash();
        root.addView(splash, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        webError = buildWebError();
        webError.setVisibility(View.GONE);
        root.addView(webError, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        VmBridge.addListener(bridge);
        requestNotificationPermission();
        startVmService();
        startPoller();
    }

    private String ensurePassword() {
        SharedPreferences prefs = getSharedPreferences(VmForegroundService.PREFS, MODE_PRIVATE);
        String p = prefs.getString(VmForegroundService.PREF_PASSWORD, null);
        if (p == null || p.isEmpty()) {
            String chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
            SecureRandom rnd = new SecureRandom();
            StringBuilder sb = new StringBuilder(24);
            for (int i = 0; i < 24; i++) sb.append(chars.charAt(rnd.nextInt(chars.length())));
            p = sb.toString();
            prefs.edit().putString(VmForegroundService.PREF_PASSWORD, p).apply();
        }
        return p;
    }

    private WebView buildWebView() {
        WebView v = new WebView(this);
        v.setBackgroundColor(BG);
        v.setVisibility(View.GONE);
        WebSettings s = v.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setCacheMode(WebSettings.LOAD_DEFAULT);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setJavaScriptCanOpenWindowsAutomatically(true);
        s.setSupportMultipleWindows(false);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(true);
        s.setLoadWithOverviewMode(false);
        s.setUseWideViewPort(false);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE);
        // Убираем маркер WebView из UA: некоторые OAuth-провайдеры иначе
        // отказываются открывать страницу входа.
        if (s.getUserAgentString() != null) {
            s.setUserAgentString(s.getUserAgentString().replace("; wv", ""));
        }
        CookieManager.getInstance().setAcceptCookie(true);
        CookieManager.getInstance().setAcceptThirdPartyCookies(v, true);

        v.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri u = request.getUrl();
                maybePrepareOAuth(u.toString());
                String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase();
                if (scheme.equals("http") || scheme.equals("https")) {
                    // OAuth-редиректы и официальный UI должны остаться в WebView,
                    // иначе callback не вернётся на localhost. localhost/::1
                    // приводим к 127.0.0.1: QEMU hostfwd слушает только IPv4.
                    String host = u.getHost();
                    int port = u.getPort();
                    // 127.0.0.1 уже правильный адрес. Без этой проверки
                    // loadUrl() снова попадёт в shouldOverrideUrlLoading и
                    // получится бесконечная перезагрузка.
                    if (port > 0 && isLoopbackHost(host) && !"127.0.0.1".equalsIgnoreCase(host)) {
                        view.loadUrl(u.buildUpon().authority("127.0.0.1:" + port).build().toString());
                        return true;
                    }
                    return false;
                }
                try {
                    startActivity(new Intent(Intent.ACTION_VIEW, u));
                } catch (Exception e) {
                    Log.w(TAG, "не смог открыть " + u, e);
                }
                return true;
            }

            @Override
            public void onPageStarted(WebView view, String url, Bitmap favicon) {
                maybePrepareOAuth(url);
                super.onPageStarted(view, url, favicon);
            }

            @Override
            public void onLoadResource(WebView view, String url) {
                maybePrepareOAuth(url);
                super.onLoadResource(view, url);
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (webError != null) webError.setVisibility(View.GONE);
                maybeReturnFromOAuth(url);
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (request.isForMainFrame() && webShown) {
                    webError.setVisibility(View.VISIBLE);
                }
            }

            @Override
            public void onReceivedHttpAuthRequest(WebView view, HttpAuthHandler handler, String host, String realm) {
                if (HOST.equals(host) || "localhost".equals(host)) {
                    handler.proceed("opencode", password);
                } else {
                    handler.cancel();
                }
            }
        });

        v.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback,
                                             FileChooserParams params) {
                if (fileCallback != null) fileCallback.onReceiveValue(null);
                fileCallback = callback;
                try {
                    Intent intent = params.createIntent();
                    startActivityForResult(Intent.createChooser(intent, "Выбрать файл"), REQ_FILE);
                    return true;
                } catch (Exception e) {
                    fileCallback = null;
                    return false;
                }
            }
        });

        v.setDownloadListener(new DownloadListener() {
            @Override
            public void onDownloadStart(String url, String userAgent, String contentDisposition,
                                        String mimeType, long contentLength) {
                try {
                    // DownloadManager не должен уходить на IPv6 ::1: QEMU
                    // слушает только IPv4 127.0.0.1.
                    Uri downloadUri = Uri.parse(url);
                    if (downloadUri.getPort() > 0 && isLoopbackHost(downloadUri.getHost())
                            && !"127.0.0.1".equalsIgnoreCase(downloadUri.getHost())) {
                        downloadUri = downloadUri.buildUpon()
                                .authority("127.0.0.1:" + downloadUri.getPort()).build();
                    }
                    String name = android.webkit.URLUtil.guessFileName(
                            downloadUri.toString(), contentDisposition, mimeType);
                    DownloadManager.Request req = new DownloadManager.Request(downloadUri);
                    String auth = "opencode:" + password;
                    req.addRequestHeader("Authorization", "Basic " +
                            Base64.encodeToString(auth.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP));
                    req.setTitle(name);
                    req.setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED);
                    req.setDestinationInExternalFilesDir(MainActivity.this, Environment.DIRECTORY_DOWNLOADS, name);
                    DownloadManager dm = (DownloadManager) getSystemService(Context.DOWNLOAD_SERVICE);
                    dm.enqueue(req);
                    Toast.makeText(MainActivity.this, "скачивание: " + name, Toast.LENGTH_SHORT).show();
                } catch (Exception e) {
                    Toast.makeText(MainActivity.this, "не удалось скачать файл", Toast.LENGTH_SHORT).show();
                }
            }
        });
        return v;
    }

    private boolean isLoopbackHost(String host) {
        return host != null && ("127.0.0.1".equalsIgnoreCase(host)
                || "localhost".equalsIgnoreCase(host) || "::1".equals(host)
                || "[::1]".equals(host));
    }

    /**
     * Пока WebView не поддерживает отдельные окна, OAuth-редирект открывается
     * в том же WebView. После ответа callback-сервера возвращаем официальный
     * UI, иначе пользователь останется на странице "можно закрыть окно".
     */
    private void maybeReturnFromOAuth(String url) {
        int port = oauthPort;
        if (port <= 0 || url == null) return;
        try {
            Uri u = Uri.parse(url);
            if (u.getPort() == PORT && isLoopbackHost(u.getHost())) {
                oauthPort = 0;
                return;
            }
            if (u.getPort() == port && isLoopbackHost(u.getHost())) {
                oauthPort = 0;
                ui.postDelayed(() -> {
                    if (!destroyed) web.loadUrl("http://127.0.0.1:" + PORT + "/");
                }, 1200);
            }
        } catch (Exception e) {
            Log.w(TAG, "oauth return", e);
        }
    }

    /** OpenCode может использовать локальный callback-порт для OAuth. */
    private void maybePrepareOAuth(String url) {
        if (url == null) return;
        try {
            Uri u = Uri.parse(url);
            String redirect = u.getQueryParameter("redirect_uri");
            if (redirect == null || redirect.isEmpty()) return;
            Uri callback = Uri.parse(redirect);
            String scheme = callback.getScheme();
            String host = callback.getHost();
            if (scheme == null || !isLoopbackHost(host)) return;
            if (!scheme.equalsIgnoreCase("http") && !scheme.equalsIgnoreCase("https")) return;
            int port = callback.getPort();
            if (port > 1024 && port <= 65535 && port != PORT) {
                oauthPort = port;
                VmForegroundService.prepareOAuthPort(port);
            }
        } catch (Exception e) {
            Log.w(TAG, "oauth redirect", e);
        }
    }

    private LinearLayout buildSplash() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setBackgroundColor(BG);
        int pad = dp(22);
        box.setPadding(pad, pad, pad, pad);

        TextView brand = new TextView(this);
        brand.setText("opencode");
        brand.setTextColor(ACCENT);
        brand.setTextSize(34);
        brand.setTypeface(Typeface.create("monospace", Typeface.BOLD));
        box.addView(brand);

        TextView sub = new TextView(this);
        sub.setText("Micro-VM · Alpine Linux · opencode serve");
        sub.setTextColor(DIM);
        sub.setTextSize(12);
        sub.setPadding(0, dp(2), 0, dp(18));
        box.addView(sub);

        status = new TextView(this);
        status.setText("подготовка Linux VM…");
        status.setTextColor(FG);
        status.setTextSize(14);
        box.addView(status);

        progress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progress.setIndeterminate(true);
        progress.setIndeterminateTintList(android.content.res.ColorStateList.valueOf(ACCENT));
        LinearLayout.LayoutParams pp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(4));
        pp.topMargin = dp(12);
        box.addView(progress, pp);

        logScroll = new ScrollView(this);
        logScroll.setBackgroundColor(PANEL);
        logScroll.setPadding(dp(10), dp(8), dp(10), dp(8));
        LinearLayout.LayoutParams sp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f);
        sp.topMargin = dp(14);
        box.addView(logScroll, sp);

        logView = new TextView(this);
        logView.setTextColor(0xFFB8B8C2);
        logView.setTextSize(9);
        logView.setTypeface(Typeface.MONOSPACE);
        logView.setLineSpacing(0, 1.12f);
        logView.setTextIsSelectable(true);
        logScroll.addView(logView);

        retry = new Button(this);
        retry.setText("перезапустить VM");
        retry.setAllCaps(false);
        retry.setTextColor(Color.WHITE);
        retry.setBackgroundColor(ACCENT);
        retry.setVisibility(View.GONE);
        retry.setOnClickListener(v -> restartVm());
        LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        rp.gravity = Gravity.CENTER_HORIZONTAL;
        rp.topMargin = dp(14);
        box.addView(retry, rp);

        TextView foot = new TextView(this);
        foot.setText("127.0.0.1:4096 · workspace: /root/workspace");
        foot.setTextColor(0xFF60606A);
        foot.setTextSize(9);
        foot.setGravity(Gravity.CENTER);
        foot.setPadding(0, dp(10), 0, 0);
        box.addView(foot);

        return box;
    }

    private LinearLayout buildWebError() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        box.setBackgroundColor(BG);
        int pad = dp(28);
        box.setPadding(pad, pad, pad, pad);

        TextView title = new TextView(this);
        title.setText("VM не отвечает");
        title.setTextColor(FG);
        title.setTextSize(18);
        title.setGravity(Gravity.CENTER);
        box.addView(title);

        TextView hint = new TextView(this);
        hint.setText("Сервер внутри VM не ответил. Откройте лог загрузки или перезапустите VM.");
        hint.setTextColor(DIM);
        hint.setTextSize(13);
        hint.setGravity(Gravity.CENTER);
        hint.setPadding(0, dp(12), 0, dp(20));
        box.addView(hint);

        Button again = new Button(this);
        again.setText("показать лог");
        again.setAllCaps(false);
        again.setTextColor(Color.WHITE);
        again.setBackgroundColor(ACCENT);
        again.setPadding(dp(22), dp(10), dp(22), dp(10));
        again.setOnClickListener(v -> {
            webError.setVisibility(View.GONE);
            splash.setVisibility(View.VISIBLE);
            splash.setAlpha(1f);
            retry.setVisibility(View.VISIBLE);
        });
        box.addView(again);
        return box;
    }

    private void startVmService() {
        try {
            Intent svc = new Intent(this, VmForegroundService.class);
            svc.putExtra(VmForegroundService.EXTRA_PASSWORD, password);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(svc);
            } else {
                startService(svc);
            }
        } catch (Exception e) {
            Log.e(TAG, "не удалось запустить сервис", e);
            showFailure("не удалось запустить foreground-сервис: " + e.getMessage());
        }
    }

    private void startPoller() {
        if (poller != null || VmBridge.isReady()) {
            if (VmBridge.isReady()) showWeb();
            return;
        }
        polling.set(true);
        poller = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "opencode-vm-probe");
            t.setDaemon(true);
            return t;
        });
        poller.scheduleWithFixedDelay(() -> {
            if (!polling.get() || destroyed) return;
            if (VmBridge.isFailed()) {
                polling.set(false);
                return;
            }
            if (probe()) {
                polling.set(false);
                VmBridge.setState(true, false, "сервер готов");
                ui.post(this::showWeb);
            }
        }, 700, 700, TimeUnit.MILLISECONDS);
    }

    private boolean probe() {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL("http://" + HOST + ":" + PORT + "/api/session").openConnection();
            c.setConnectTimeout(800);
            c.setReadTimeout(1000);
            String auth = "opencode:" + password;
            c.setRequestProperty("Authorization", "Basic " +
                    Base64.encodeToString(auth.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP));
            return c.getResponseCode() == 200;
        } catch (Exception e) {
            return false;
        } finally {
            if (c != null) c.disconnect();
        }
    }

    private void showWeb() {
        if (destroyed) return;
        if (webShown) {
            // VM/сервис перезапустились: показываем свежий UI.
            web.setHttpAuthUsernamePassword(HOST, AUTH_REALM, "opencode", password);
            web.loadUrl("http://" + HOST + ":" + PORT + "/");
            return;
        }
        webShown = true;
        polling.set(false);
        web.setHttpAuthUsernamePassword(HOST, AUTH_REALM, "opencode", password);
        web.loadUrl("http://" + HOST + ":" + PORT + "/");
        web.setVisibility(View.VISIBLE);
        web.requestFocus();
        splash.animate().alpha(0f).setDuration(260).withEndAction(() -> splash.setVisibility(View.GONE)).start();
        if (poller != null) {
            poller.shutdownNow();
            poller = null;
        }
    }

    private void showFailure(String message) {
        if (destroyed) return;
        polling.set(false);
        if (poller != null) {
            poller.shutdownNow();
            poller = null;
        }
        if (webShown) {
            webError.setVisibility(View.VISIBLE);
            return;
        }
        status.setText(message == null || message.isEmpty() ? "ошибка VM" : message);
        status.setTextColor(RED);
        progress.setVisibility(View.GONE);
        retry.setVisibility(View.VISIBLE);
        splash.setVisibility(View.VISIBLE);
        splash.setAlpha(1f);
    }

    private void restartVm() {
        retry.setVisibility(View.GONE);
        progress.setVisibility(View.VISIBLE);
        status.setTextColor(FG);
        logView.setText("");
        webShown = false;
        oauthPort = 0;
        web.setVisibility(View.GONE);
        webError.setVisibility(View.GONE);
        splash.setVisibility(View.VISIBLE);
        splash.setAlpha(1f);
        VmBridge.reset();
        status.setText("перезапуск Linux VM…");
        Intent stop = new Intent(this, VmForegroundService.class)
                .setAction(VmForegroundService.ACTION_STOP);
        try {
            startService(stop);
        } catch (Exception ignored) {
        }
        ui.postDelayed(() -> {
            startVmService();
            startPoller();
        }, 900);
    }

    private void appendLog(String line) {
        if (logView == null) return;
        logView.append(line + "\n");
        logScroll.post(() -> logScroll.fullScroll(View.FOCUS_DOWN));
    }

    private void requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            try {
                requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 9001);
            } catch (Exception ignored) {
            }
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode == REQ_FILE) {
            if (fileCallback != null) {
                fileCallback.onReceiveValue(WebChromeClient.FileChooserParams.parseResult(resultCode, data));
                fileCallback = null;
            }
            return;
        }
        super.onActivityResult(requestCode, resultCode, data);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (web != null && webShown) web.onResume();
    }

    @Override
    protected void onPause() {
        if (web != null && webShown) web.onPause();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        polling.set(false);
        if (poller != null) poller.shutdownNow();
        VmBridge.removeListener(bridge);
        if (fileCallback != null) {
            fileCallback.onReceiveValue(null);
            fileCallback = null;
        }
        if (web != null) {
            try {
                web.stopLoading();
                web.setWebChromeClient(null);
                web.setWebViewClient(null);
                if (root != null) root.removeView(web);
                web.destroy();
            } catch (Exception e) {
                Log.w(TAG, "destroy webview", e);
            }
            web = null;
        }
        super.onDestroy();
    }

    @Override
    public void onBackPressed() {
        if (web != null && webShown && web.canGoBack()) {
            web.goBack();
            return;
        }
        super.onBackPressed();
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
