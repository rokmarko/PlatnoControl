package si.hozana.platnocontrol;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.InputType;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.inputmethod.EditorInfo;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageButton;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.SeekBar;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.ConnectException;
import java.net.InetSocketAddress;
import java.net.NoRouteToHostException;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Shows two WebViews side by side:
 *  - the remote control page (interactive, receives all input)
 *  - a preview of the kiosk (display only): either the LAN mirror served by the kiosk's
 *    platno_relay.py (live copy of screen.php's DOM) or a noVNC view
 *
 * In mirror mode every command remote.php sends to the server is also sent over the LAN
 * (remote.php -> lan_bridge.js -> PlatnoLanOut -> mirror page's WebSocket -> relay -> screen),
 * so the screen reacts at once; the screen script ignores the server's later echo.
 *
 * The WebViews are created once and re-parented on rotation so neither page reloads.
 */
public class MainActivity extends Activity {

    private static final String TAG = "PlatnoControl";
    private static final String REMOTE_HOST = "platno.hozana.si";
    private static final String REMOTE_PATH = "/remote.php";
    private static final String REMOTE_URL = "https://" + REMOTE_HOST + REMOTE_PATH;
    /** Login page the site redirects to when the session has expired. */
    private static final String AUTH_PATH = "/auth.php";
    /** Where the site sends you after a successful login. */
    private static final String SCREEN_PATH = "/screen.php";
    private static final String LOGIN_BRIDGE = "PlatnoLogin";
    private static final String SHORTCUTS_ASSET = "remote_shortcuts.js";
    private static final String LAN_BRIDGE_ASSET = "lan_bridge.js";
    private static final String LAN_OUT_BRIDGE = "PlatnoLanOut";
    /** Called by mirror.html in the preview: connection state and the screen's settings. */
    private static final String MIRROR_BRIDGE = "PlatnoLan";
    private static final int RELAY_PORT = 8765;
    private static final String PREFS = "platno";
    private static final String KEY_KIOSK_IP = "kiosk_ip";
    private static final String KEY_VNC_SCALE = "vnc_scale";
    private static final String KEY_PREVIEW_MODE = "preview_mode";
    private static final String KEY_LAN_TOKEN = "lan_token";
    private static final String MODE_MIRROR = "mirror";
    private static final String MODE_VNC = "vnc";
    private static final int VNC_PORT = 6080;
    /** Pause between attempts to reach the kiosk while it is not reachable. */
    private static final long VNC_RETRY_MS = 2000;
    /** How long a TCP connect to the kiosk may take before it counts as "no answer". */
    private static final int PROBE_TIMEOUT_MS = 4000;
    /** How long the preview page may take to load once the port answers. */
    private static final long PAGE_TIMEOUT_MS = 15000;
    /** Mirror mode: reload the preview when the relay has been unreachable this long. */
    private static final long MIRROR_STALE_MS = 15000;
    private static final long MIRROR_WATCH_MS = 3000;
    private static final float MIN_SCALE = 1.0f;
    private static final float MAX_SCALE = 3.0f;
    private static final int SCALE_STEPS = 200; // 0.01 per step

    /** Horizontal stretch of the VNC WebView relative to its pane (1.0 = fit whole screen). */
    private float vncScale = MIN_SCALE;
    private boolean imeVisible = false;
    /** Scripts injected into remote.php, loaded lazily from assets (name -> source). */
    private final java.util.Map<String, String> assetJs = new java.util.HashMap<>();

    private LoginStore loginStore;
    /** Login typed on auth.php; saved only once the site accepts it. */
    private String pendingEmail;
    private String pendingPassword;
    /** Auto-login was already submitted since the last successful login (prevents retry loops). */
    private boolean autoLoginTried;
    /** True while the remote WebView's main frame is the login page (read from the JS bridge thread). */
    private volatile boolean onAuthPage;

    private WebView remoteView;
    private WebView vncView;
    /** Holds the VNC WebView, a touch-blocking overlay and the settings button. */
    private FrameLayout vncPane;

    /** Covers the preview while it is not (yet) showing: spinner + what is going on. */
    private LinearLayout statusOverlay;
    private ProgressBar statusSpinner;
    private TextView statusText;

    /** Opens the screen settings editor (mirror mode only). */
    private ImageButton screenSettingsBtn;
    /** Last "settings" message from the screen (via mirror.html), null until one arrives. */
    private JSONObject screenSettings;
    /** mirror.html reports phone, relay and screen.php all connected. */
    private boolean lanConnected;
    /** mirror.html's WebSocket to the relay is open; null while the page doesn't report it (older relay). */
    private Boolean relayUp;
    /** Last time the mirror watchdog saw the link fine (or the preview (re)started). */
    private long mirrorOkAt;

    private final Handler handler = new Handler(Looper.getMainLooper());
    /** Background thread for the TCP reachability check (no network on the UI thread). */
    private final ExecutorService probeExec = Executors.newSingleThreadExecutor();
    /** Bumped on every (re)start of the preview; late probe results of older starts are dropped. */
    private int previewGen;
    /** Failed attempts since the last (re)start of the preview. */
    private int previewAttempts;
    /** The preview page was requested from the WebView and has not finished or failed yet. */
    private boolean pageLoading;
    /** The preview page loaded; from here on the page itself reports its connection state. */
    private boolean previewShown;
    private final Runnable vncRetry = () -> probePreview(previewGen);
    /**
     * mirror.html reconnects on its own, but it can get stuck (a page frozen in the background,
     * a socket that never opens, a page that died). Once the relay has been unreachable for
     * {@link #MIRROR_STALE_MS} this restarts the whole preview, whose TCP probe then keeps
     * retrying until the kiosk answers. A missing screen.php (relay up) is not a reason.
     */
    private final Runnable mirrorWatchdog = new Runnable() {
        @Override
        public void run() {
            if (!previewShown || !isMirrorMode()) {
                return;
            }
            boolean ok = relayUp != null ? relayUp : lanConnected;
            long now = SystemClock.elapsedRealtime();
            if (ok) {
                mirrorOkAt = now;
            } else if (now - mirrorOkAt >= MIRROR_STALE_MS) {
                Log.i(TAG, "mirror: relay unreachable for " + (now - mirrorOkAt) + " ms, reloading preview");
                loadPreview();
                return;
            }
            handler.postDelayed(this, MIRROR_WATCH_MS);
        }
    };
    private final Runnable pageTimeout = () -> {
        if (pageLoading) {
            vncView.stopLoading();
            previewFailed(getString(R.string.preview_page_timeout, PAGE_TIMEOUT_MS / 1000));
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        CookieManager.getInstance().setAcceptCookie(true);
        keepOutOfSystemBars();
        loginStore = new LoginStore(prefs());
        vncScale = Math.max(MIN_SCALE, Math.min(MAX_SCALE, prefs().getFloat(KEY_VNC_SCALE, MIN_SCALE)));

        remoteView = createRemoteView();
        vncPane = createVncPane();

        attachToLayout();

        remoteView.loadUrl(REMOTE_URL);
        if (getKioskIp().isEmpty()) {
            showPreviewStatus(getString(R.string.preview_no_ip), false, false);
            showSettingsDialog();
        }
        // Otherwise onResume() starts the preview.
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
        vncContainer.setVisibility(shouldHideVnc() ? View.GONE : View.VISIBLE);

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
        final View content = findViewById(android.R.id.content);
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            // Pre-Android 11: adjustResize shrinks the content; a large shrink means keyboard.
            content.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
                int screenH = v.getRootView().getHeight();
                setImeVisible(screenH - (b - t) > screenH / 4);
            });
            return;
        }
        content.setOnApplyWindowInsetsListener((v, insets) -> {
            Insets bars = insets.getInsets(WindowInsets.Type.systemBars()
                    | WindowInsets.Type.displayCutout()
                    | WindowInsets.Type.ime());
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            setImeVisible(insets.isVisible(WindowInsets.Type.ime()));
            return WindowInsets.CONSUMED;
        });
        content.requestApplyInsets();
    }

    /** In portrait the VNC preview sits below the remote, so the keyboard would push it up. */
    private boolean shouldHideVnc() {
        return imeVisible
                && getResources().getConfiguration().orientation == Configuration.ORIENTATION_PORTRAIT;
    }

    /** Hides the VNC preview (portrait only) while the soft keyboard is up. */
    private void setImeVisible(boolean visible) {
        imeVisible = visible;
        View vncContainer = findViewById(R.id.vnc_container);
        if (vncContainer != null) {
            int vis = shouldHideVnc() ? View.GONE : View.VISIBLE;
            if (vncContainer.getVisibility() != vis) {
                vncContainer.setVisibility(vis);
            }
        }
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
        // remote.php is laid out for its own sizes; the system font scale would enlarge it.
        wv.getSettings().setTextZoom(100);
        CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true);
        wv.setWebChromeClient(new WebChromeClient());
        wv.addJavascriptInterface(new LoginBridge(), LOGIN_BRIDGE);
        wv.addJavascriptInterface(new LanOutBridge(), LAN_OUT_BRIDGE);
        wv.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri u = request.getUrl();
                if (request.isForMainFrame() && pendingEmail != null
                        && REMOTE_HOST.equals(u.getHost()) && SCREEN_PATH.equals(u.getPath())) {
                    // Login accepted: the site wants the projector page, but this app is the remote.
                    commitPendingLogin();
                    view.loadUrl(REMOTE_URL);
                    return true;
                }
                return false; // keep all navigation inside the app
            }

            @Override
            public void onPageStarted(WebView view, String url, Bitmap favicon) {
                Uri u = Uri.parse(url);
                boolean ours = REMOTE_HOST.equals(u.getHost());
                onAuthPage = ours && AUTH_PATH.equals(u.getPath());
                if (ours && (REMOTE_PATH.equals(u.getPath()) || SCREEN_PATH.equals(u.getPath()))) {
                    commitPendingLogin(); // logged in (or still logged in)
                    autoLoginTried = false;
                } else if (!onAuthPage) {
                    pendingEmail = pendingPassword = null;
                }
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (isRemotePage(url)) {
                    injectAsset(view, SHORTCUTS_ASSET, "__platnoShortcuts");
                    injectAsset(view, LAN_BRIDGE_ASSET, "__platnoLanBridge");
                }
                injectLogin(view, url);
            }
        });
        wv.setFocusable(true);
        wv.setFocusableInTouchMode(true);
        return wv;
    }

    private static boolean isRemotePage(String url) {
        Uri u = Uri.parse(url);
        return REMOTE_HOST.equals(u.getHost()) && REMOTE_PATH.equals(u.getPath());
    }

    /** Injects a script from assets into the page, once per page load (guarded by a window flag). */
    private void injectAsset(WebView view, String asset, String guard) {
        String js = assetJs.get(asset);
        if (js == null) {
            try (InputStream in = getAssets().open(asset)) {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                byte[] buf = new byte[8192];
                int n;
                while ((n = in.read(buf)) > 0) {
                    out.write(buf, 0, n);
                }
                js = out.toString(StandardCharsets.UTF_8.name());
                assetJs.put(asset, js);
            } catch (IOException e) {
                Log.e(TAG, "Cannot read " + asset, e);
                return;
            }
        }
        view.evaluateJavascript(
                "if (!window." + guard + ") { window." + guard + " = true;\n" + js + "\n}", null);
    }

    // ---------------------------------------------------------------- LAN commands

    /** Called by lan_bridge.js in remote.php with a copy of each command sent to the server. */
    private final class LanOutBridge {
        @JavascriptInterface
        public void send(String json) {
            if (json == null || json.length() > 4096) {
                return;
            }
            handler.post(() -> {
                if (isMirrorMode() && vncView != null) {
                    // The mirror page owns the WebSocket to the kiosk relay.
                    vncView.evaluateJavascript(
                            "window.platnoLan && window.platnoLan.send(" + JSONObject.quote(json) + ")", null);
                }
            });
        }
    }

    /** Called by mirror.html (the preview page served by the kiosk relay). */
    private final class MirrorBridge {
        @JavascriptInterface
        public void setConnected(boolean connected) {
            handler.post(() -> {
                lanConnected = connected;
                updateScreenSettingsButton();
            });
        }

        @JavascriptInterface
        public void setRelayUp(boolean up) {
            handler.post(() -> relayUp = up);
        }

        @JavascriptInterface
        public void settings(String json) {
            if (json == null || json.length() > 65536) {
                return;
            }
            final JSONObject m;
            try {
                m = new JSONObject(json);
            } catch (JSONException e) {
                return;
            }
            handler.post(() -> {
                screenSettings = m;
                updateScreenSettingsButton();
            });
        }
    }

    /** Sends one command to screen.php over the LAN mirror's WebSocket (no server copy). */
    private void sendLan(String command, String payload) {
        if (!isMirrorMode() || vncView == null) {
            return;
        }
        JSONObject cmd = new JSONObject();
        try {
            cmd.put("command", command);
            cmd.put("payload", payload);
        } catch (JSONException e) {
            return;
        }
        vncView.evaluateJavascript(
                "window.platnoLan && window.platnoLan.send(" + JSONObject.quote(cmd.toString()) + ")", null);
    }

    private boolean screenSettingsAvailable() {
        return isMirrorMode() && lanConnected && screenSettings != null;
    }

    private void updateScreenSettingsButton() {
        if (screenSettingsBtn == null) {
            return;
        }
        screenSettingsBtn.setVisibility(isMirrorMode() ? View.VISIBLE : View.GONE);
        screenSettingsBtn.setAlpha(screenSettingsAvailable() ? 1f : 0.4f);
    }

    private void openScreenSettings() {
        if (!screenSettingsAvailable()) {
            Toast.makeText(this, R.string.ss_unavailable, Toast.LENGTH_SHORT).show();
            return;
        }
        ScreenSettingsDialog.show(this, screenSettings,
                patch -> sendLan("settings", patch.toString()),
                () -> remoteView.requestFocus());
    }

    // ---------------------------------------------------------------- saved login

    /** Called from auth.php's login form (injected script) when the user submits it. */
    private final class LoginBridge {
        @JavascriptInterface
        public void submitted(String email, String password) {
            if (!onAuthPage || email == null || password == null
                    || email.trim().isEmpty() || password.isEmpty()) {
                return;
            }
            handler.post(() -> {
                pendingEmail = email.trim();
                pendingPassword = password;
            });
        }
    }

    private void commitPendingLogin() {
        if (pendingEmail != null) {
            loginStore.save(pendingEmail, pendingPassword);
            pendingEmail = pendingPassword = null;
        }
    }

    /**
     * On auth.php: reports submitted logins to {@link LoginBridge} and fills in the saved
     * login. The form is submitted automatically once; if that fails the user sees the
     * site's error with the fields pre-filled.
     */
    private void injectLogin(WebView view, String url) {
        Uri u = Uri.parse(url);
        if (!REMOTE_HOST.equals(u.getHost()) || !AUTH_PATH.equals(u.getPath())) {
            return;
        }
        LoginStore.Login saved = loginStore.load();
        boolean autoSubmit = saved != null && !autoLoginTried;
        if (autoSubmit) {
            autoLoginTried = true;
        }
        String js = "(function () {\n"
                + "  var f = document.getElementById('login-form');\n"
                + "  var em = document.getElementById('login-email');\n"
                + "  var pw = document.getElementById('login-password');\n"
                + "  if (!f || !em || !pw || f.__platnoLogin) return;\n"
                + "  f.__platnoLogin = true;\n"
                + "  em.setAttribute('autocomplete', 'username');\n"
                + "  pw.setAttribute('autocomplete', 'current-password');\n"
                + "  f.addEventListener('submit', function () {\n"
                + "    " + LOGIN_BRIDGE + ".submitted(em.value, pw.value);\n"
                + "  }, true);\n"
                + (saved == null ? "" :
                  "  em.value = " + JSONObject.quote(saved.email) + ";\n"
                + "  pw.value = " + JSONObject.quote(saved.password) + ";\n"
                + (!autoSubmit ? "" :
                  "  if (!f.classList.contains('hidden')) {\n"
                + "    if (f.requestSubmit) f.requestSubmit();\n"
                + "    else f.querySelector('[type=submit]').click();\n"
                + "  }\n"))
                + "})();";
        view.evaluateJavascript(js, null);
    }

    @SuppressLint("ClickableViewAccessibility")
    private FrameLayout createVncPane() {
        vncView = new WebView(this);
        configure(vncView);
        // The preview must lay out exactly like the kiosk. WebView's default text zoom follows the
        // system font scale (e.g. 110%), which enlarges the mirrored lyrics while screen.php's
        // position:fixed stanza line keeps its pixel top, so the yellow line lands on the wrong row.
        vncView.getSettings().setTextZoom(100);
        vncView.addJavascriptInterface(new MirrorBridge(), MIRROR_BRIDGE);
        CookieManager.getInstance().setAcceptThirdPartyCookies(vncView, true);
        vncView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return false;
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (pageLoading && url != null && !url.startsWith("about:")) {
                    pageLoading = false;
                    previewShown = true;
                    handler.removeCallbacks(pageTimeout);
                    startMirrorWatchdog();
                    statusOverlay.setVisibility(View.GONE);
                }
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (request.isForMainFrame() && pageLoading) {
                    previewFailed(getString(R.string.preview_page_error, error.getDescription()));
                }
            }

            @Override
            public void onReceivedHttpError(WebView view, WebResourceRequest request,
                                            android.webkit.WebResourceResponse response) {
                if (request.isForMainFrame() && pageLoading) {
                    previewFailed(getString(R.string.preview_page_error,
                            "HTTP " + response.getStatusCode() + " " + response.getReasonPhrase()));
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

        // Status shown instead of the preview until it has loaded (below the settings button).
        statusOverlay = new LinearLayout(this);
        statusOverlay.setOrientation(LinearLayout.VERTICAL);
        statusOverlay.setGravity(Gravity.CENTER);
        statusOverlay.setBackgroundColor(Color.BLACK);
        statusOverlay.setPadding(dp(56), dp(12), dp(56), dp(12));
        statusSpinner = new ProgressBar(this);
        statusOverlay.addView(statusSpinner, new LinearLayout.LayoutParams(dp(32), dp(32)));
        statusText = new TextView(this);
        statusText.setGravity(Gravity.CENTER);
        statusText.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        statusText.setPadding(0, dp(10), 0, 0);
        statusOverlay.addView(statusText, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        pane.addView(statusOverlay, matchParent());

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

        // Screen settings (font, colours, margins), left of the gear; needs the LAN mirror.
        screenSettingsBtn = new ImageButton(this);
        screenSettingsBtn.setImageResource(R.drawable.ic_text_format);
        screenSettingsBtn.setBackgroundColor(0x66000000);
        screenSettingsBtn.setContentDescription(getString(R.string.ss_open));
        screenSettingsBtn.setFocusable(false);
        screenSettingsBtn.setPadding(pad, pad, pad, pad);
        FrameLayout.LayoutParams slp = new FrameLayout.LayoutParams(size, size, Gravity.TOP | Gravity.END);
        slp.setMargins(pad, pad, size + 2 * pad, pad);
        screenSettingsBtn.setOnClickListener(v -> openScreenSettings());
        pane.addView(screenSettingsBtn, slp);
        updateScreenSettingsButton();

        return pane;
    }

    /**
     * Widens the VNC WebView by {@link #vncScale}. noVNC (resize=scale) fits the remote
     * screen into the WebView, so a wider WebView lets the image grow until it fills the
     * pane height; the overflow on the left and right is clipped by the pane.
     */
    private void applyVncScale() {
        float scale = isMirrorMode() ? MIN_SCALE : vncScale;   // the mirror page fits itself
        int w = vncPane.getWidth();
        int h = vncPane.getHeight();
        if (w == 0 || h == 0) {
            return;
        }
        FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) vncView.getLayoutParams();
        int newW = Math.round(w * scale);
        if (lp.width != newW || lp.height != h) {
            lp.width = newW;
            lp.height = h;
            lp.gravity = Gravity.CENTER;
            vncView.setLayoutParams(lp);
        }
    }

    /** (Re)starts the preview: shows a status, checks the kiosk is reachable, then loads the page. */
    private void loadPreview() {
        stopPreviewChecks();
        previewAttempts = 0;
        previewShown = false;
        lanConnected = false;
        relayUp = null;
        screenSettings = null;
        updateScreenSettingsButton();
        applyVncScale();
        vncView.loadUrl("about:blank");
        if (getKioskIp().isEmpty()) {
            showPreviewStatus(getString(R.string.preview_no_ip), false, false);
            return;
        }
        showPreviewStatus(getString(R.string.preview_connecting, previewAddress()), true, false);
        probePreview(previewGen);
    }

    /** Watches the loaded mirror page's link (mirror mode only), counting from now. */
    private void startMirrorWatchdog() {
        handler.removeCallbacks(mirrorWatchdog);
        if (previewShown && isMirrorMode()) {
            mirrorOkAt = SystemClock.elapsedRealtime();
            handler.postDelayed(mirrorWatchdog, MIRROR_WATCH_MS);
        }
    }

    /** Cancels pending retries/timeouts and makes in-flight probe results stale. */
    private void stopPreviewChecks() {
        handler.removeCallbacks(mirrorWatchdog);
        handler.removeCallbacks(vncRetry);
        handler.removeCallbacks(pageTimeout);
        previewGen++;
        if (pageLoading) {
            pageLoading = false;
            vncView.stopLoading();
        }
    }

    private int previewPort() {
        return isMirrorMode() ? RELAY_PORT : VNC_PORT;
    }

    private String previewAddress() {
        return getKioskIp() + ":" + previewPort();
    }

    /**
     * Opens a TCP connection to the kiosk's preview port in the background. Cheaper than
     * reloading the WebView every few seconds, and the exception says why it failed.
     */
    private void probePreview(final int gen) {
        final String ip = getKioskIp();
        final int port = previewPort();
        if (ip.isEmpty()) {
            return;
        }
        probeExec.execute(() -> {
            String problem = null;
            try (Socket s = new Socket()) {
                s.connect(new InetSocketAddress(ip, port), PROBE_TIMEOUT_MS);
            } catch (SocketTimeoutException e) {
                problem = getString(R.string.preview_err_timeout, PROBE_TIMEOUT_MS / 1000);
            } catch (UnknownHostException e) {
                problem = getString(R.string.preview_err_unknown_host);
            } catch (NoRouteToHostException e) {
                problem = getString(R.string.preview_err_no_route);
            } catch (ConnectException e) {
                String m = String.valueOf(e.getMessage());
                if (m.contains("ECONNREFUSED")) {
                    problem = getString(isMirrorMode()
                            ? R.string.preview_err_refused_relay : R.string.preview_err_refused_vnc, port);
                } else if (m.contains("ENETUNREACH") || m.contains("EHOSTUNREACH")) {
                    problem = getString(R.string.preview_err_no_route);
                } else if (m.contains("ETIMEDOUT")) {
                    problem = getString(R.string.preview_err_timeout, PROBE_TIMEOUT_MS / 1000);
                } else {
                    problem = m;
                }
            } catch (Exception e) {
                problem = String.valueOf(e.getMessage());
            }
            final String result = problem;
            handler.post(() -> {
                if (gen != previewGen || isFinishing()) {
                    return; // settings changed or paused meanwhile
                }
                if (result == null) {
                    showPreviewPage();
                } else {
                    previewFailed(result);
                }
            });
        });
    }

    /** The port answers: load the preview page, guarded by a timeout. */
    private void showPreviewPage() {
        String ip = getKioskIp();
        showPreviewStatus(getString(R.string.preview_loading, previewAddress()), true, false);
        String url;
        if (isMirrorMode()) {
            Uri.Builder b = new Uri.Builder()
                    .scheme("http")
                    .encodedAuthority(ip + ":" + RELAY_PORT)
                    .path("mirror.html");
            String token = getLanToken();
            if (!token.isEmpty()) {
                b.appendQueryParameter("token", token);
            }
            url = b.build().toString();
        } else {
            url = new Uri.Builder()
                    .scheme("http")
                    .encodedAuthority(ip + ":" + VNC_PORT)
                    .path("vnc.html")
                    .appendQueryParameter("host", ip)
                    .appendQueryParameter("port", String.valueOf(VNC_PORT))
                    .appendQueryParameter("autoconnect", "true")
                    .appendQueryParameter("reconnect", "true")
                    .appendQueryParameter("view_only", "true")
                    .appendQueryParameter("resize", "scale")
                    .build()
                    .toString();
        }
        pageLoading = true;
        handler.removeCallbacks(pageTimeout);
        handler.postDelayed(pageTimeout, PAGE_TIMEOUT_MS);
        vncView.loadUrl(url);
    }

    /** Shows why the preview is not there and checks again after {@link #VNC_RETRY_MS}. */
    private void previewFailed(String reason) {
        pageLoading = false;
        handler.removeCallbacks(pageTimeout);
        handler.removeCallbacks(vncRetry);
        vncView.loadUrl("about:blank");
        previewAttempts++;
        showPreviewStatus(getString(R.string.preview_unreachable, previewAddress(), reason,
                VNC_RETRY_MS / 1000, previewAttempts), true, true);
        handler.postDelayed(vncRetry, VNC_RETRY_MS);
    }

    private void showPreviewStatus(String text, boolean spinner, boolean problem) {
        statusText.setText(text);
        statusText.setTextColor(problem ? 0xFFF59E0B : 0xFF9CA3AF);
        statusSpinner.setVisibility(spinner ? View.VISIBLE : View.GONE);
        statusOverlay.setVisibility(View.VISIBLE);
    }

    // ---------------------------------------------------------------- settings

    private SharedPreferences prefs() {
        return getSharedPreferences(PREFS, MODE_PRIVATE);
    }

    private String getKioskIp() {
        return prefs().getString(KEY_KIOSK_IP, "").trim();
    }

    private String getLanToken() {
        return prefs().getString(KEY_LAN_TOKEN, "").trim();
    }

    private boolean isMirrorMode() {
        return !MODE_VNC.equals(prefs().getString(KEY_PREVIEW_MODE, MODE_MIRROR));
    }

    private void showSettingsDialog() {
        final EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        input.setImeOptions(EditorInfo.IME_ACTION_DONE);
        input.setSingleLine(true);
        input.setHint(R.string.kiosk_ip_hint);
        input.setText(getKioskIp());
        input.setSelection(input.getText().length());
        TextView ipLabel = new TextView(this);
        ipLabel.setText(R.string.kiosk_ip_title);

        // Preview mode: LAN mirror (default) or noVNC.
        TextView modeLabel = new TextView(this);
        modeLabel.setText(R.string.preview_mode);
        modeLabel.setPadding(0, dp(16), 0, 0);
        final RadioGroup modeGroup = new RadioGroup(this);
        modeGroup.setOrientation(RadioGroup.HORIZONTAL);
        final RadioButton mirrorBtn = new RadioButton(this);
        mirrorBtn.setId(View.generateViewId());
        mirrorBtn.setText(R.string.preview_mode_mirror);
        final RadioButton vncBtn = new RadioButton(this);
        vncBtn.setId(View.generateViewId());
        vncBtn.setText(R.string.preview_mode_vnc);
        modeGroup.addView(mirrorBtn);
        modeGroup.addView(vncBtn);
        modeGroup.check(isMirrorMode() ? mirrorBtn.getId() : vncBtn.getId());

        TextView tokenLabel = new TextView(this);
        tokenLabel.setText(R.string.lan_token_title);
        tokenLabel.setPadding(0, dp(16), 0, 0);
        final EditText tokenInput = new EditText(this);
        tokenInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD);
        tokenInput.setSingleLine(true);
        tokenInput.setHint(R.string.lan_token_hint);
        tokenInput.setText(getLanToken());

        // Preview scale slider: progress 0..SCALE_STEPS maps to MIN_SCALE..MAX_SCALE.
        final float originalScale = vncScale;
        final TextView scaleLabel = new TextView(this);
        final SeekBar scaleBar = new SeekBar(this);
        scaleBar.setMax(SCALE_STEPS);
        scaleBar.setProgress(Math.round((vncScale - MIN_SCALE) / (MAX_SCALE - MIN_SCALE) * SCALE_STEPS));
        scaleLabel.setText(getString(R.string.preview_scale, vncScale));
        scaleBar.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                vncScale = MIN_SCALE + (MAX_SCALE - MIN_SCALE) * progress / SCALE_STEPS;
                scaleLabel.setText(getString(R.string.preview_scale, vncScale));
                applyVncScale(); // live preview
            }

            @Override public void onStartTrackingTouch(SeekBar seekBar) { }
            @Override public void onStopTrackingTouch(SeekBar seekBar) { }
        });

        LinearLayout wrap = new LinearLayout(this);
        wrap.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(20);
        wrap.setPadding(pad, dp(8), pad, 0);
        wrap.addView(ipLabel);
        wrap.addView(input);
        wrap.addView(modeLabel);
        wrap.addView(modeGroup);
        wrap.addView(tokenLabel);
        wrap.addView(tokenInput);
        scaleLabel.setPadding(0, dp(16), 0, 0);
        wrap.addView(scaleLabel);
        wrap.addView(scaleBar);
        // Zoom only applies to the VNC view; the token only to the mirror.
        final Runnable showModeFields = () -> {
            boolean mirror = modeGroup.getCheckedRadioButtonId() == mirrorBtn.getId();
            scaleLabel.setVisibility(mirror ? View.GONE : View.VISIBLE);
            scaleBar.setVisibility(mirror ? View.GONE : View.VISIBLE);
            tokenLabel.setVisibility(mirror ? View.VISIBLE : View.GONE);
            tokenInput.setVisibility(mirror ? View.VISIBLE : View.GONE);
        };
        modeGroup.setOnCheckedChangeListener((g, id) -> showModeFields.run());
        showModeFields.run();

        final boolean[] saved = {false};
        final Runnable save = () -> {
            saved[0] = true;
            prefs().edit()
                    .putString(KEY_KIOSK_IP, input.getText().toString().trim())
                    .putFloat(KEY_VNC_SCALE, vncScale)
                    .putString(KEY_PREVIEW_MODE,
                            modeGroup.getCheckedRadioButtonId() == vncBtn.getId() ? MODE_VNC : MODE_MIRROR)
                    .putString(KEY_LAN_TOKEN, tokenInput.getText().toString().trim())
                    .apply();
            loadPreview();
        };

        AlertDialog.Builder builder = new AlertDialog.Builder(this)
                .setTitle(R.string.settings)
                .setView(wrap)
                .setPositiveButton(R.string.ok, (d, w) -> save.run())
                .setNegativeButton(R.string.cancel, null);
        if (loginStore.has()) {
            builder.setNeutralButton(R.string.forget_login, (d, w) -> {
                loginStore.clear();
                pendingEmail = pendingPassword = null;
            });
        }
        final AlertDialog dialog = builder.create();
        input.setOnEditorActionListener((v, actionId, event) -> {
            if (actionId == EditorInfo.IME_ACTION_DONE) {
                save.run();
                dialog.dismiss();
                return true;
            }
            return false;
        });
        dialog.setOnDismissListener(d -> {
            if (!saved[0]) {
                vncScale = originalScale;
                applyVncScale();
            }
            remoteView.requestFocus();
        });
        dialog.show();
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
        if (!previewShown && !getKioskIp().isEmpty()) {
            loadPreview(); // resume checking for the kiosk
        } else {
            startMirrorWatchdog(); // the page gets a fresh grace period to reconnect after a pause
        }
    }

    @Override
    protected void onPause() {
        remoteView.onPause();
        vncView.onPause();
        handler.removeCallbacks(mirrorWatchdog);
        if (!previewShown) {
            stopPreviewChecks(); // don't poll the kiosk in the background
        }
        CookieManager.getInstance().flush();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        probeExec.shutdownNow();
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
