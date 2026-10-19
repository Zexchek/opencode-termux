package dev.opencode.pocket;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * Маленькая шина между foreground-сервисом VM и Activity.
 *
 * Сервис и Activity живут в одном процессе, поэтому статических методов
 * достаточно: не нужны AndroidX, LiveData и лишние зависимости.
 */
public final class VmBridge {

    public interface Listener {
        void onLog(String line);
        void onState(boolean ready, boolean failed, String message);
    }

    private static final int MAX_LINES = 700;
    private static final List<String> LOG = new ArrayList<>();
    private static final CopyOnWriteArrayList<Listener> LISTENERS = new CopyOnWriteArrayList<>();

    private static boolean ready;
    private static boolean failed;
    private static String state = "ожидание";

    private VmBridge() {}

    public static synchronized void reset() {
        LOG.clear();
        ready = false;
        failed = false;
        state = "запуск";
        List<Listener> copy = new ArrayList<>(LISTENERS);
        for (Listener l : copy) l.onState(false, false, state);
    }

    public static void log(String line) {
        if (line == null) return;
        line = line.replace("\u001b", "").replaceAll("\\[[0-9;?]*[A-Za-z]", "").trim();
        if (line.isEmpty()) return;
        List<Listener> copy;
        synchronized (VmBridge.class) {
            LOG.add(line);
            while (LOG.size() > MAX_LINES) LOG.remove(0);
            copy = new ArrayList<>(LISTENERS);
        }
        for (Listener l : copy) {
            try {
                l.onLog(line);
            } catch (Exception ignored) {
            }
        }
    }

    public static void setState(boolean isReady, boolean isFailed, String message) {
        List<Listener> copy;
        synchronized (VmBridge.class) {
            ready = isReady;
            failed = isFailed;
            state = message == null ? "" : message;
            copy = new ArrayList<>(LISTENERS);
        }
        for (Listener l : copy) {
            try {
                l.onState(isReady, isFailed, state);
            } catch (Exception ignored) {
            }
        }
    }

    public static synchronized List<String> logs() {
        return Collections.unmodifiableList(new ArrayList<>(LOG));
    }

    public static synchronized boolean isReady() {
        return ready;
    }

    public static synchronized boolean isFailed() {
        return failed;
    }

    public static synchronized String state() {
        return state;
    }

    public static void addListener(Listener listener) {
        if (listener == null) return;
        List<String> existing;
        boolean r;
        boolean f;
        String s;
        synchronized (VmBridge.class) {
            LISTENERS.addIfAbsent(listener);
            existing = new ArrayList<>(LOG);
            r = ready;
            f = failed;
            s = state;
        }
        listener.onState(r, f, s);
        for (String line : existing) listener.onLog(line);
    }

    public static void removeListener(Listener listener) {
        LISTENERS.remove(listener);
    }
}
