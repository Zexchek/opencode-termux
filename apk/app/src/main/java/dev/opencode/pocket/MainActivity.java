package dev.opencode.pocket;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * Тонкая обёртка: WebView на локальный сервер Termux.
 *
 * Никаких зависимостей — только платформенные классы, чтобы сборка была
 * предельно простой и APK маленьким.
 *
 * Если сервер не запущен — показываем понятный экран с кнопкой «Повторить»,
 * а не белый экран смерти.
 */
public class MainActivity extends Activity {

    private static final String TAG = "opencode-pocket";
    private static final String DEFAULT_HOST = "127.0.0.1";
    private static final int DEFAULT_PORT = 4173;
    private static final int BG = 0xFF0A0A0C;
    private static final int FG = 0xFFE6E6EA;
    private static final int DIM = 0xFF9A9AA4;
    private static final int ACCENT = 0xFF7AA2F7;

    private WebView web;
    private LinearLayout errorBox;
    private String host = DEFAULT_HOST;
    private int port = DEFAULT_PORT;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);

        if (state != null) {
            host = state.getString("host", DEFAULT_HOST);
            port = state.getInt("port", DEFAULT_PORT);
        }
        applyIntent(getIntent());

        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(BG);

        web = new WebView(this);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setCacheMode(WebSettings.LOAD_DEFAULT);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setUseWideViewPort(false);
        s.setLoadWithOverviewMode(false);
        web.setBackgroundColor(BG);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest r) {
                Uri u = r.getUrl();
                String h = u.getHost();
                if (h != null && (h.equals(host) || h.equals("127.0.0.1") || h.equals("localhost"))) {
                    return false; // свои ссылки — внутри
                }
                try {
                    startActivity(new Intent(Intent.ACTION_VIEW, u));
                } catch (Exception e) {
                    Log.w(TAG, "не смог открыть ссылку: " + u, e);
                }
                return true;
            }

            @Override
            public void onPageFinished(WebView v, String url) {
                hideError();
            }

            @Override
            public void onReceivedError(WebView v, WebResourceRequest r, WebResourceError e) {
                if (r.isForMainFrame()) showError();
            }
        });
        web.setWebChromeClient(new WebChromeClient());
        root.addView(web, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        errorBox = buildErrorBox();
        errorBox.setVisibility(View.GONE);
        root.addView(errorBox, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        setContentView(root);
        web.loadUrl(baseUrl());
    }

    private String baseUrl() {
        return "http://" + host + ":" + port + "/";
    }

    /** opencode-pocket://connect?host=...&port=... — подключение без набора адреса. */
    private void applyIntent(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        Uri data = intent.getData();
        if (!"opencode-pocket".equals(data.getScheme())) return;
        String h = data.getQueryParameter("host");
        String p = data.getQueryParameter("port");
        if (h != null && !h.isEmpty()) host = h;
        if (p != null) {
            try {
                port = Integer.parseInt(p);
            } catch (NumberFormatException ignored) {
            }
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        applyIntent(intent);
        if (web != null) web.loadUrl(baseUrl());
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putString("host", host);
        out.putInt("port", port);
    }

    @Override
    public void onBackPressed() {
        if (web != null && web.canGoBack()) {
            web.goBack();
            return;
        }
        super.onBackPressed();
    }

    private LinearLayout buildErrorBox() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        box.setBackgroundColor(BG);
        int pad = dp(28);
        box.setPadding(pad, pad, pad, pad);

        TextView title = new TextView(this);
        title.setText("сервер не отвечает");
        title.setTextColor(FG);
        title.setTextSize(18);
        title.setGravity(Gravity.CENTER);
        box.addView(title);

        TextView hint = new TextView(this);
        hint.setText("Открой Termux и запусти:\n\nbash pocket.sh start\n\nили проверь, что сервер OpenCode\nжив на порту 4096.");
        hint.setTextColor(DIM);
        hint.setTextSize(13);
        hint.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(14);
        box.addView(hint, lp);

        Button retry = new Button(this);
        retry.setText("повторить");
        retry.setAllCaps(false);
        retry.setTextColor(Color.WHITE);
        retry.setBackgroundColor(ACCENT);
        LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        rp.topMargin = dp(22);
        retry.setPadding(dp(26), dp(12), dp(26), dp(12));
        retry.setOnClickListener(v -> {
            hideError();
            web.loadUrl(baseUrl());
        });
        box.addView(retry, rp);

        return box;
    }

    private void showError() {
        if (errorBox != null) errorBox.setVisibility(View.VISIBLE);
    }

    private void hideError() {
        if (errorBox != null) errorBox.setVisibility(View.GONE);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
