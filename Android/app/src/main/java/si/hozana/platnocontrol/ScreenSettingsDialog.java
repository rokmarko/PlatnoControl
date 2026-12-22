package si.hozana.platnocontrol;

import android.app.Activity;
import android.app.AlertDialog;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputFilter;
import android.text.InputType;
import android.text.TextWatcher;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.AdapterView;
import android.widget.ArrayAdapter;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.Spinner;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.regex.Pattern;

/**
 * Edits the kiosk screen's display settings (screen.php's "platno_settings") over the LAN.
 *
 * Built from the screen's "settings" message (values, slider limits, font and background
 * choices; see Relay/README.md). Every change is sent to the screen at once, so the kiosk
 * shows it live; Cancel sends the original values of everything that was changed.
 */
final class ScreenSettingsDialog {

    /** Hands a partial settings object to the screen ("settings" LAN command). */
    interface Sender {
        void send(JSONObject patch);
    }

    /** At most one message per this interval while a slider is dragged. */
    private static final long SEND_MIN_MS = 120;
    private static final Pattern HEX = Pattern.compile("^#[0-9a-fA-F]{6}$");
    private static final String[] SWATCHES = {
            "#ffffff", "#000000", "#ffff00", "#ffd54f", "#80d8ff", "#1a237e", "#b71c1c", "#1b5e20"
    };

    private final Activity activity;
    private final Sender sender;
    private final JSONObject original;
    private final JSONObject msg;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final JSONObject pending = new JSONObject();
    /** Keys sent to the screen since the dialog opened (to revert on cancel). */
    private final List<String> touched = new ArrayList<>();
    private long lastSentAt;
    private final Runnable flush = this::flush;

    private ScreenSettingsDialog(Activity activity, JSONObject msg, Sender sender) {
        this.activity = activity;
        this.msg = msg;
        this.sender = sender;
        JSONObject v = msg.optJSONObject("values");
        this.original = v != null ? v : new JSONObject();
    }

    static void show(Activity activity, JSONObject msg, Sender sender, Runnable onDismiss) {
        new ScreenSettingsDialog(activity, msg, sender).build(onDismiss);
    }

    // ---------------------------------------------------------------- sending

    private void change(String key, Object value) {
        try {
            pending.put(key, value);
        } catch (JSONException e) {
            return;
        }
        if (!touched.contains(key)) {
            touched.add(key);
        }
        handler.removeCallbacks(flush);
        long wait = SEND_MIN_MS - (System.currentTimeMillis() - lastSentAt);
        if (wait <= 0) {
            flush();
        } else {
            handler.postDelayed(flush, wait);
        }
    }

    private void flush() {
        handler.removeCallbacks(flush);
        if (pending.length() == 0) {
            return;
        }
        JSONObject out;
        try {
            out = new JSONObject(pending.toString());
        } catch (JSONException e) {
            return;
        }
        for (Iterator<String> it = out.keys(); it.hasNext(); ) {
            pending.remove(it.next());
        }
        lastSentAt = System.currentTimeMillis();
        sender.send(out);
    }

    private void revert() {
        handler.removeCallbacks(flush);
        for (Iterator<String> it = copyKeys(pending); it.hasNext(); ) {
            pending.remove(it.next());
        }
        if (touched.isEmpty()) {
            return;
        }
        JSONObject back = new JSONObject();
        for (String k : touched) {
            Object v = original.opt(k);
            if (v != null) {
                try {
                    back.put(k, v);
                } catch (JSONException ignored) {
                    // keys and values come from a parsed JSONObject
                }
            }
        }
        if (back.length() > 0) {
            sender.send(back);
        }
    }

    private static Iterator<String> copyKeys(JSONObject o) {
        List<String> keys = new ArrayList<>();
        for (Iterator<String> it = o.keys(); it.hasNext(); ) {
            keys.add(it.next());
        }
        return keys.iterator();
    }

    // ---------------------------------------------------------------- layout

    private void build(Runnable onDismiss) {
        LinearLayout col = new LinearLayout(activity);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(dp(20), dp(8), dp(20), dp(8));

        addSlider(col, "fontSize", R.string.ss_font_size, "px", 20, 200);
        addCheck(col, "autoFontSize", R.string.ss_auto_font);
        addFont(col);
        addColor(col, "textColor", R.string.ss_text_color);
        addColor(col, "bgColor", R.string.ss_bg_color);
        addBgMode(col);
        addSlider(col, "paddingLeft", R.string.ss_pad_left, "%", 0, 50);
        addSlider(col, "paddingRight", R.string.ss_pad_right, "%", 0, 50);
        addSlider(col, "paddingBottom", R.string.ss_pad_bottom, "%", 0, 50);
        addCheck(col, "caps", R.string.ss_caps);
        addCheck(col, "showChords", R.string.ss_show_chords);
        addCheck(col, "blankBlack", R.string.ss_blank_black);
        addSlider(col, "scrollMs", R.string.ss_scroll_ms, "ms", 0, 2000, 50);

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(col);

        final boolean[] kept = {false};
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.ss_title)
                .setView(scroll)
                .setPositiveButton(R.string.ok, (d, w) -> {
                    kept[0] = true;
                    flush();
                })
                .setNegativeButton(R.string.cancel, null)
                .create();
        dialog.setOnDismissListener(d -> {
            if (!kept[0]) {
                revert();
            }
            if (onDismiss != null) {
                onDismiss.run();
            }
        });
        dialog.show();
    }

    private TextView label(LinearLayout col, String text) {
        TextView t = new TextView(activity);
        t.setText(text);
        t.setPadding(0, dp(14), 0, dp(2));
        col.addView(t);
        return t;
    }

    private void addSlider(LinearLayout col, final String key, final int labelRes, final String unit,
                           int defMin, int defMax) {
        addSlider(col, key, labelRes, unit, defMin, defMax, 1);
    }

    /** A slider that moves in steps of {@code step} (the screen's limits stay as they are). */
    private void addSlider(LinearLayout col, final String key, final int labelRes, final String unit,
                           int defMin, int defMax, final int step) {
        if (!original.has(key)) {
            return;
        }
        int min = defMin, max = defMax;
        JSONObject limits = msg.optJSONObject("limits");
        JSONArray lim = limits != null ? limits.optJSONArray(key) : null;
        if (lim != null && lim.length() == 2) {
            min = lim.optInt(0, defMin);
            max = Math.max(min + 1, lim.optInt(1, defMax));
        }
        final int lo = min;
        int value = Math.max(min, Math.min(max, original.optInt(key, min)));
        final TextView t = label(col, "");
        final String name = activity.getString(labelRes);
        t.setText(name + ": " + value + " " + unit);
        SeekBar bar = new SeekBar(activity);
        final int hi = max;
        bar.setMax((max - min + step - 1) / step);
        bar.setProgress(Math.round((value - min) / (float) step));
        bar.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override
            public void onProgressChanged(SeekBar s, int p, boolean fromUser) {
                int v = Math.min(hi, lo + p * step);
                t.setText(name + ": " + v + " " + unit);
                if (fromUser) {
                    change(key, v);
                }
            }

            @Override public void onStartTrackingTouch(SeekBar s) { }

            @Override public void onStopTrackingTouch(SeekBar s) {
                flush();
            }
        });
        col.addView(bar);
    }

    private void addCheck(LinearLayout col, final String key, int labelRes) {
        if (!original.has(key)) {
            return;
        }
        CheckBox cb = new CheckBox(activity);
        cb.setText(labelRes);
        cb.setChecked(original.optBoolean(key));
        cb.setOnCheckedChangeListener((b, checked) -> change(key, checked));
        col.addView(cb);
    }

    private void addFont(LinearLayout col) {
        JSONArray fonts = msg.optJSONArray("fonts");
        if (!original.has("fontFamily") || fonts == null || fonts.length() == 0) {
            return;
        }
        label(col, activity.getString(R.string.ss_font));
        final List<String> values = new ArrayList<>();
        List<String> labels = new ArrayList<>();
        for (int i = 0; i < fonts.length(); i++) {
            JSONArray f = fonts.optJSONArray(i);
            if (f != null && f.length() >= 2) {
                values.add(f.optString(0));
                labels.add(f.optString(1));
            }
        }
        Spinner sp = new Spinner(activity);
        ArrayAdapter<String> ad = new ArrayAdapter<>(activity, android.R.layout.simple_spinner_item, labels);
        ad.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        sp.setAdapter(ad);
        final int start = Math.max(0, values.indexOf(original.optString("fontFamily")));
        sp.setSelection(start, false);
        sp.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            private int last = start;

            @Override
            public void onItemSelected(AdapterView<?> parent, View view, int pos, long id) {
                if (pos != last) {
                    last = pos;
                    change("fontFamily", values.get(pos));
                }
            }

            @Override public void onNothingSelected(AdapterView<?> parent) { }
        });
        col.addView(sp);
    }

    private void addColor(LinearLayout col, final String key, int labelRes) {
        if (!original.has(key)) {
            return;
        }
        label(col, activity.getString(labelRes));

        LinearLayout row = new LinearLayout(activity);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        final View preview = new View(activity);
        final EditText hex = new EditText(activity);
        hex.setSingleLine(true);
        hex.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        hex.setFilters(new InputFilter[]{new InputFilter.LengthFilter(7)});
        hex.setEms(5);
        String start = original.optString(key, "#000000");
        hex.setText(start);
        paint(preview, start);
        hex.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            @Override public void onTextChanged(CharSequence s, int a, int b, int c) { }

            @Override
            public void afterTextChanged(Editable e) {
                String v = e.toString().trim();
                if (HEX.matcher(v).matches()) {
                    v = v.toLowerCase();
                    paint(preview, v);
                    hex.setError(null);
                    change(key, v);
                } else {
                    hex.setError(activity.getString(R.string.ss_color_hint));
                }
            }
        });
        LinearLayout.LayoutParams plp = new LinearLayout.LayoutParams(dp(36), dp(36));
        plp.setMarginEnd(dp(10));
        row.addView(preview, plp);
        row.addView(hex, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        col.addView(row);

        // Quick picks: tapping one types it into the field (which sends it).
        LinearLayout sw = new LinearLayout(activity);
        sw.setOrientation(LinearLayout.HORIZONTAL);
        sw.setPadding(0, dp(4), 0, 0);
        for (final String c : SWATCHES) {
            View v = new View(activity);
            paint(v, c);
            v.setContentDescription(c);
            v.setOnClickListener(x -> hex.setText(c));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(dp(30), dp(30));
            lp.setMarginEnd(dp(6));
            sw.addView(v, lp);
        }
        col.addView(sw);
    }

    private void addBgMode(LinearLayout col) {
        JSONArray modes = msg.optJSONArray("bgModes");
        if (!original.has("bgMode") || modes == null || modes.length() == 0) {
            return;
        }
        label(col, activity.getString(R.string.ss_bg_mode));
        RadioGroup g = new RadioGroup(activity);
        g.setOrientation(RadioGroup.VERTICAL);
        String cur = original.optString("bgMode");
        for (int i = 0; i < modes.length(); i++) {
            JSONArray m = modes.optJSONArray(i);
            if (m == null || m.length() < 2) {
                continue;
            }
            String value = m.optString(0);
            String text = m.optString(1);
            // The page lets every mode be picked; say when it would show nothing.
            if ("personal".equals(value) && !msg.optBoolean("userBg")) {
                text += " " + activity.getString(R.string.ss_no_user_bg);
            } else if ("system".equals(value) && !msg.optBoolean("sysBg")) {
                text += " " + activity.getString(R.string.ss_no_sys_bg);
            }
            RadioButton rb = new RadioButton(activity);
            rb.setId(View.generateViewId());
            rb.setTag(value);
            rb.setText(text);
            g.addView(rb);
            if (value.equals(cur)) {
                rb.setChecked(true);
            }
        }
        g.setOnCheckedChangeListener((group, id) -> {
            View rb = group.findViewById(id);
            if (rb != null && rb.getTag() != null) {
                change("bgMode", rb.getTag().toString());
            }
        });
        col.addView(g);
    }

    private void paint(View v, String hex) {
        GradientDrawable d = new GradientDrawable();
        try {
            d.setColor(Color.parseColor(hex));
        } catch (IllegalArgumentException e) {
            d.setColor(Color.TRANSPARENT);
        }
        d.setCornerRadius(dp(4));
        d.setStroke(dp(1), 0xFF888888);
        v.setBackground(d);
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, v, activity.getResources().getDisplayMetrics()));
    }
}
