package si.hozana.platnocontrol;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.inputmethod.EditorInfo;
import android.webkit.CookieManager;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageButton;

/**
 * Shows two WebViews side by side:
 *  - the remote control page (interactive, receives all input)
 *  - a noVNC preview of the kiosk (display only)
 *
 * The WebViews are created once and re-parented on rotation so neither page reloads.
 */
public class MainActivity extends Activity {

    private static final String REMOTE_URL = "https://platno.hozana.si/remote.php";
    private static final String PREFS = "platno";
    private static final String KEY_KIOSK_IP = "kiosk_ip";
    private static final long VNC_RETRY_MS = 5000;

    private WebView remoteView;
    private WebView vncView;
    /** Holds the VNC WebView, a touch-blocking overlay and the settings button. */
    private FrameLayout vncPane;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable vncRetry = this::loadVnc;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        CookieManager.getInstance().setAcceptCookie(true);
        keepOutOfSystemBars();

        remoteView = createRemoteView();
        vncPane = createVncPane();

        attachToLayout();

        remoteView.loadUrl(REMOTE_URL);
        if (getKioskIp().isEmpty()) {
            showSettingsDialog();
        } else {
            loadVnc();
        }
    }

    // ---------------------------------------------------------------- layout

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        attachToLayout();
    }

    /** Inflates the layout for the current orientation and moves the existing views into it. */
    private void attachToLayout() {
        detach(remoteView);
        detach(vncPane);

        setContentView(R.layout.activity_main);
        FrameLayout remoteContainer = findViewById(R.id.remote_container);
        final FrameLayout vncContainer = findViewById(R.id.vnc_container);

        remoteContainer.addView(remoteView, matchParent());
        vncContainer.addView(vncPane, matchParent());

        if (getResources().getConfiguration().orientation == Configuration.ORIENTATION_PORTRAIT) {
            // VNC preview gets a 16:9 box matching the screen width.
            final View root = findViewById(android.R.id.content);
            root.post(() -> {
                ViewGroup.LayoutParams lp = vncContainer.getLayoutParams();
                int w = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight();
                int h = w * 9 / 16;
                if (h > 0 && lp.height != h) {
                    lp.height = h;
                    vncContainer.setLayoutParams(lp);
                }
            });
        }

        remoteView.requestFocus();
    }

    /**
     * Android 15+ forces edge-to-edge for targetSdk 35; pad the content area so nothing
     * is drawn under the status bar, navigation bar, display cutout or keyboard.
     * On older versions the system already lays content out between the bars.
     */
    private void keepOutOfSystemBars() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return;
        }
        View content = findViewById(android.R.id.content);
        content.setOnApplyWindowInsetsListener((v, insets) -> {
            Insets bars = insets.getInsets(WindowInsets.Type.systemBars()
                    | WindowInsets.Type.displayCutout()
                    | WindowInsets.Type.ime());
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            return WindowInsets.CONSUMED;
        });
        content.requestApplyInsets();
    }

    private static void detach(View v) {
        if (v.getParent() instanceof ViewGroup) {
            ((ViewGroup) v.getParent()).removeView(v);
        }
    }

    private static FrameLayout.LayoutParams matchParent() {
        return new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
    }

    // ---------------------------------------------------------------- webviews

    @SuppressLint("SetJavaScriptEnabled")
    private static void configure(WebView wv) {
        WebSettings s = wv.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
        s.setLoadWithOverviewMode(true);
        s.setUseWideViewPort(true);
        wv.setBackgroundColor(Color.BLACK);
    }

    private WebView createRemoteView() {
        WebView wv = new WebView(this);
        configure(wv);
        CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true);
        wv.setWebChromeClient(new WebChromeClient());
        wv.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return false; // keep all navigation inside the app
            }
        });
        wv.setFocusable(true);
        wv.setFocusableInTouchMode(true);
        return wv;
    }

    @SuppressLint("ClickableViewAccessibility")
    private FrameLayout createVncPane() {
        vncView = new WebView(this);
        configure(vncView);
        vncView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return false;
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (request.isForMainFrame()) {
                    // Kiosk not reachable yet: retry periodically.
                    handler.removeCallbacks(vncRetry);
                    handler.postDelayed(vncRetry, VNC_RETRY_MS);
                }
            }
        });
        // The preview never takes focus or input.
        vncView.setFocusable(false);
        vncView.setFocusableInTouchMode(false);
        vncView.setOnTouchListener((v, e) -> true);

        FrameLayout pane = new FrameLayout(this);
        pane.setBackgroundColor(Color.BLACK);
        pane.setClipChildren(true);
        // The WebView is (pane width × scale) wide, centred; the pane clips the sides.
        pane.addView(vncView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT,
                Gravity.CENTER));
        pane.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (r - l != or - ol || b - t != ob - ot) {
                v.post(this::applyVncScale);
            }
        });

        // Transparent overlay that swallows every touch aimed at the preview.
        View blocker = new View(this);
        blocker.setClickable(true);
        blocker.setFocusable(false);
        blocker.setOnTouchListener((v, e) -> true);
        pane.addView(blocker, matchParent());

        ImageButton settings = new ImageButton(this);
        settings.setImageResource(R.drawable.ic_settings);
        settings.setBackgroundColor(0x66000000);
        settings.setContentDescription(getString(R.string.settings));
        settings.setFocusable(false);
        int size = dp(40);
        int pad = dp(8);
        settings.setPadding(pad, pad, pad, pad);
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(size, size, Gravity.TOP | Gravity.END);
        lp.setMargins(pad, pad, pad, pad);
        settings.setOnClickListener(v -> showSettingsDialog());
        pane.addView(settings, lp);

        return pane;
    }

    /**
     * Widens the VNC WebView by {@link #vncScale}. noVNC (resize=scale) fits the remote
     * screen into the WebView, so a wider WebView lets the image grow until it fills the
     * pane height; the overflow on the left and right is clipped by the pane.
     */
    private void applyVncScale() {
        int w = vncPane.getWidth();
        int h = vncPane.getHeight();
        if (w == 0 || h == 0) {
            return;
        }
        FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) vncView.getLayoutParams();
        int newW = Math.round(w * vncScale);
        if (lp.width != newW || lp.height != h) {
            lp.width = newW;
            lp.height = h;
            lp.gravity = Gravity.CENTER;
            vncView.setLayoutParams(lp);
        }
    }

    private void loadVnc() {
        handler.removeCallbacks(vncRetry);
        String ip = getKioskIp();
        if (ip.isEmpty()) {
            vncView.loadUrl("about:blank");
            return;
        }
        String url = new Uri.Builder()
                .scheme("http")
                .encodedAuthority(ip + ":6080")
                .path("vnc.html")
                .appendQueryParameter("host", ip)
                .appendQueryParameter("port", "6080")
                .appendQueryParameter("autoconnect", "true")
                .appendQueryParameter("reconnect", "true")
                .appendQueryParameter("view_only", "true")
                .appendQueryParameter("resize", "scale")
                .build()
                .toString();
        vncView.loadUrl(url);
    }

    // ---------------------------------------------------------------- settings

    private SharedPreferences prefs() {
        return getSharedPreferences(PREFS, MODE_PRIVATE);
    }

    private String getKioskIp() {
        return prefs().getString(KEY_KIOSK_IP, "").trim();
    }

    private void showSettingsDialog() {
        final EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        input.setImeOptions(EditorInfo.IME_ACTION_DONE);
        input.setSingleLine(true);
        input.setHint(R.string.kiosk_ip_hint);
        input.setText(getKioskIp());
        input.setSelection(input.getText().length());

        FrameLayout wrap = new FrameLayout(this);
        int pad = dp(20);
        wrap.setPadding(pad, dp(8), pad, 0);
        wrap.addView(input);

        final AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.kiosk_ip_title)
                .setView(wrap)
                .setPositiveButton(R.string.ok, (d, w) -> saveIp(input.getText().toString()))
                .setNegativeButton(R.string.cancel, null)
                .create();
        input.setOnEditorActionListener((v, actionId, event) -> {
            if (actionId == EditorInfo.IME_ACTION_DONE) {
                saveIp(input.getText().toString());
                dialog.dismiss();
                return true;
            }
            return false;
        });
        dialog.setOnDismissListener(d -> remoteView.requestFocus());
        dialog.show();
    }

    private void saveIp(String raw) {
        String ip = raw.trim();
        prefs().edit().putString(KEY_KIOSK_IP, ip).apply();
        loadVnc();
    }

    // ---------------------------------------------------------------- lifecycle

    @Override
    public void onBackPressed() {
        if (remoteView.canGoBack()) {
            remoteView.goBack();
        } else {
            super.onBackPressed();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        remoteView.onResume();
        vncView.onResume();
        remoteView.requestFocus();
    }

    @Override
    protected void onPause() {
        remoteView.onPause();
        vncView.onPause();
        CookieManager.getInstance().flush();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        detach(remoteView);
        detach(vncPane);
        remoteView.destroy();
        vncView.destroy();
        super.onDestroy();
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }
}
