package com.example.flare_android_client;

import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Bundle;
import android.text.TextUtils;
import android.util.Log;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

import androidx.annotation.NonNull;
import androidx.appcompat.app.AppCompatActivity;

import org.json.JSONObject;

import java.io.IOException;

import dev.flareframework.client.FlareClientActivity;
import okhttp3.Call;
import okhttp3.Callback;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * Login / Register / Guest screen AND the place where the server URL is chosen.
 *
 * NAVIGATION MODEL (mirrors the web client's app.js):
 *   - Token saved   -> go straight into Flare (FlareClientActivity)
 *   - No token      -> show this Login UI
 *   - This Activity is NEVER finished when Flare is launched, so it stays
 *     underneath Flare on the back stack. When Flare calls clearStorage()
 *     (Sign Out / rejected token) it removes the token and finish()es itself,
 *     and Android naturally brings THIS screen back.
 */
public class LoginActivity extends AppCompatActivity {

    private static final String TAG = "FlareLogin";
    public static final MediaType JSON = MediaType.get("application/json; charset=utf-8");

    // ── PRODUCTION SWITCH ───────────────────────────────────────────────────
    // null            -> dev mode: show the inline "Server URL" bar.
    // "https://x.com/" -> production: URL is locked, the bar is hidden.
    private static final String FIXED_SERVER_URL = null;

    // Same SharedPreferences file/keys that FlareClientActivity uses.
    private static final String PREF_FILE       = "flare_prefs";
    private static final String PREF_URL_KEY    = "last_http_url";
    private static final String PREF_TOKEN_KEY  = "flare_auth_token";
    private static final String DEFAULT_DEV_URL = "http://10.0.2.2:4000/";

    // Keys for surviving configuration changes (rotation, process restore).
    private static final String STATE_LAUNCHED_FLARE  = "launched_flare_client";
    private static final String STATE_AWAITING_RETURN = "awaiting_flare_return";

    // Parsed from the chosen server URL by parseServerUrl().
    private String currentServerUrl;
    private String baseHttpUrl;      // scheme://host[:port] ONLY (auth requests)
    private String wsUrl;            // ws(s)://host[:port]/socket
    private String entryScreen;      // path of the URL, or "home"
    private String entryParamsJson;  // query string as JSON, or null

    private boolean isRegisterMode = false;
    private boolean isUrlEditorOpen = false;

    // true once WE started FlareClientActivity (so onResume knows what to check).
    private boolean launchedFlareClient = false;
    // Set in onPause. Prevents the FIRST onResume (which runs right after we call
    // startActivity inside onCreate, before Flare takes focus) from being mistaken
    // for "the user came back from Flare".
    private boolean awaitingFlareReturn = false;

    private LinearLayout llRegisterFields, llDevServerSection, llUrlEditor;
    private EditText etFirstName, etLastName, etEmail, etPassword, etConfirmPassword, etServerUrl;
    private Button btnLogin, btnGuest, btnApplyUrl, btnResetUrl;
    private TextView tvSubtitle, tvError, tvTogglePrompt, btnToggleMode, tvServerUrl, btnToggleUrl;
    private ProgressBar pbLoading;

    private final OkHttpClient client = new OkHttpClient();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_login);

        if (savedInstanceState != null) {
            launchedFlareClient = savedInstanceState.getBoolean(STATE_LAUNCHED_FLARE, false);
            awaitingFlareReturn = savedInstanceState.getBoolean(STATE_AWAITING_RETURN, false);
        }

        llRegisterFields   = findViewById(R.id.ll_register_fields);
        llDevServerSection = findViewById(R.id.ll_dev_server_section);
        llUrlEditor        = findViewById(R.id.ll_url_editor);
        etFirstName        = findViewById(R.id.et_first_name);
        etLastName         = findViewById(R.id.et_last_name);
        etEmail            = findViewById(R.id.et_email);
        etPassword         = findViewById(R.id.et_password);
        etConfirmPassword  = findViewById(R.id.et_confirm_password);
        etServerUrl        = findViewById(R.id.et_server_url);
        btnLogin           = findViewById(R.id.btn_login);
        btnGuest           = findViewById(R.id.btn_guest);
        btnApplyUrl        = findViewById(R.id.btn_apply_url);
        btnResetUrl        = findViewById(R.id.btn_reset_url);
        tvSubtitle         = findViewById(R.id.tv_auth_subtitle);
        tvError            = findViewById(R.id.tv_error);
        tvTogglePrompt     = findViewById(R.id.tv_toggle_prompt);
        btnToggleMode      = findViewById(R.id.btn_toggle_mode);
        tvServerUrl        = findViewById(R.id.tv_server_url);
        btnToggleUrl       = findViewById(R.id.btn_toggle_url);
        pbLoading          = findViewById(R.id.pb_loading);

        btnLogin.setOnClickListener(v -> handleSubmit());
        btnGuest.setOnClickListener(v -> handleGuest());
        btnToggleMode.setOnClickListener(v -> toggleMode());

        // Production: hide the whole dev URL section.
        boolean isDevMode = (FIXED_SERVER_URL == null);
        llDevServerSection.setVisibility(isDevMode ? View.VISIBLE : View.GONE);

        btnToggleUrl.setOnClickListener(v -> setUrlEditorOpen(!isUrlEditorOpen));
        btnApplyUrl.setOnClickListener(v -> {
            if (applyUrlFromInput()) {
                setUrlEditorOpen(false);
                tvError.setVisibility(View.GONE);
            }
        });
        btnResetUrl.setOnClickListener(v -> {
            etServerUrl.setText(DEFAULT_DEV_URL);
            if (applyUrlFromInput()) {
                setUrlEditorOpen(false);
                tvError.setVisibility(View.GONE);
            }
        });

        loadInitialServerConfig();

        // Same as web app.js: token saved -> go straight into Flare.
        // (savedInstanceState == null: only on a fresh start, not on rotation.)
        if (savedInstanceState == null) {
            String storedToken = getSharedPreferences(PREF_FILE, MODE_PRIVATE)
                    .getString(PREF_TOKEN_KEY, null);
            if (!TextUtils.isEmpty(storedToken)) {
                launchFlare(storedToken);
            }
        }
    }

    @Override
    protected void onPause() {
        super.onPause();
        // Login is leaving the foreground because Flare opened on top of it.
        if (launchedFlareClient) {
            awaitingFlareReturn = true;
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        setLoading(false);
        tvError.setVisibility(View.GONE);

        // Only react when we are coming BACK from Flare.
        if (launchedFlareClient && awaitingFlareReturn) {
            awaitingFlareReturn = false;
            String storedToken = getSharedPreferences(PREF_FILE, MODE_PRIVATE)
                    .getString(PREF_TOKEN_KEY, null);
            if (TextUtils.isEmpty(storedToken)) {
                // Sign Out, or the server rejected the token:
                // Flare removed it. Stay here and show the Login UI.
                launchedFlareClient = false;
            } else {
                // Token still saved => user pressed hardware Back on Flare's root
                // screen. Exit the app instead of showing Login while logged in.
                finish();
            }
        }
    }

    @Override
    protected void onSaveInstanceState(@NonNull Bundle outState) {
        super.onSaveInstanceState(outState);
        outState.putBoolean(STATE_LAUNCHED_FLARE, launchedFlareClient);
        outState.putBoolean(STATE_AWAITING_RETURN, awaitingFlareReturn);
    }

    // ═══════════════════════════════════════════
    //  SERVER URL (dev bar)
    // ═══════════════════════════════════════════

    private void setUrlEditorOpen(boolean open) {
        isUrlEditorOpen = open;
        llUrlEditor.setVisibility(open ? View.VISIBLE : View.GONE);
        btnToggleUrl.setText(open ? "Hide" : "Change");
        if (open) {
            etServerUrl.setText(currentServerUrl);
            etServerUrl.requestFocus();
        }
    }

    /** Loads the fixed URL (prod) or the last saved dev URL, and parses it. */
    private void loadInitialServerConfig() {
        SharedPreferences prefs = getSharedPreferences(PREF_FILE, MODE_PRIVATE);
        String url = (FIXED_SERVER_URL != null)
                ? FIXED_SERVER_URL
                : prefs.getString(PREF_URL_KEY, DEFAULT_DEV_URL);
        if (TextUtils.isEmpty(url)) {
            url = DEFAULT_DEV_URL;
        }
        parseServerUrl(url);
        etServerUrl.setText(currentServerUrl);
        tvServerUrl.setText("Server: " + currentServerUrl);
    }

    /** Validates + saves the URL typed in the editor. Returns false (and shows an error) if invalid. */
    private boolean applyUrlFromInput() {
        if (FIXED_SERVER_URL != null) return true; // locked in production

        String raw = etServerUrl.getText().toString().trim();
        if (!isValidHttpUrl(raw)) {
            showError("Enter a valid http:// or https:// server URL");
            return false;
        }

        getSharedPreferences(PREF_FILE, MODE_PRIVATE)
                .edit()
                .putString(PREF_URL_KEY, raw)
                .apply();

        parseServerUrl(raw);
        tvServerUrl.setText("Server: " + currentServerUrl);
        return true;
    }

    private boolean isValidHttpUrl(String raw) {
        if (TextUtils.isEmpty(raw)) return false;
        if (!raw.startsWith("http://") && !raw.startsWith("https://")) return false;
        Uri uri = Uri.parse(raw);
        return !TextUtils.isEmpty(uri.getHost());
    }

    /**
     * Splits a URL into the pieces Flare needs.
     * baseHttpUrl is scheme+host+port ONLY. The path must never leak into auth
     * URLs (it would build /counter/auth/guest and 404). The path becomes the
     * entry screen; the query string becomes the join params.
     */
    private void parseServerUrl(String urlString) {
        currentServerUrl = urlString;
        try {
            Uri uri = Uri.parse(urlString);
            String httpScheme = "https".equals(uri.getScheme()) ? "https" : "http";
            String wsScheme   = "https".equals(uri.getScheme()) ? "wss"   : "ws";
            String host       = uri.getHost();
            if (TextUtils.isEmpty(host)) {
                uri  = Uri.parse(DEFAULT_DEV_URL);
                host = uri.getHost();
            }
            int port       = uri.getPort();
            String portStr = port != -1 ? ":" + port : "";

            baseHttpUrl = httpScheme + "://" + host + portStr;
            wsUrl       = wsScheme + "://" + host + portStr + "/socket";

            String path = uri.getPath();
            entryScreen = (path != null && path.length() > 1) ? path.substring(1) : "home";

            entryParamsJson = null;
            String query = uri.getQuery();
            if (query != null && !query.isEmpty()) {
                JSONObject params = new JSONObject();
                for (String pair : query.split("&")) {
                    String[] kv = pair.split("=", 2);
                    if (kv.length == 2) {
                        params.put(Uri.decode(kv[0]), Uri.decode(kv[1]));
                    }
                }
                entryParamsJson = params.toString();
            }
        } catch (Exception e) {
            Log.e(TAG, "Failed to parse server URL: " + urlString, e);
            baseHttpUrl = "http://10.0.2.2:4000";
            wsUrl = "ws://10.0.2.2:4000/socket";
            entryScreen = "home";
            entryParamsJson = null;
        }
    }

    // ═══════════════════════════════════════════
    //  FLARE LAUNCH
    // ═══════════════════════════════════════════

    private void launchFlare(String token) {
        launchedFlareClient = true;
        // IMPORTANT: do NOT call finish() here. LoginActivity must stay underneath
        // Flare so that Sign Out (FlareClientActivity.finish()) lands back on Login.
        FlareClientActivity.launch(this, wsUrl, entryScreen, token, entryParamsJson);
    }

    // ═══════════════════════════════════════════
    //  LOGIN / REGISTER / GUEST
    // ═══════════════════════════════════════════

    private void toggleMode() {
        isRegisterMode = !isRegisterMode;
        tvError.setVisibility(View.GONE);
        llRegisterFields.setVisibility(isRegisterMode ? View.VISIBLE : View.GONE);
        etConfirmPassword.setVisibility(isRegisterMode ? View.VISIBLE : View.GONE);

        tvSubtitle.setText(isRegisterMode ? "Create a new account" : "Sign in to continue");
        btnLogin.setText(isRegisterMode ? "Create Account" : "Sign In");
        tvTogglePrompt.setText(isRegisterMode ? "Already have an account? " : "Need an account? ");
        btnToggleMode.setText(isRegisterMode ? "Sign In" : "Sign Up");
    }

    private void handleSubmit() {
        // If the user typed a URL but didn't press Apply, apply it now.
        if (isUrlEditorOpen && !applyUrlFromInput()) return;

        String email = etEmail.getText().toString().trim();
        String password = etPassword.getText().toString();

        if (TextUtils.isEmpty(email) || TextUtils.isEmpty(password)) {
            showError("Email and password are required");
            return;
        }

        try {
            JSONObject payload = new JSONObject();
            payload.put("email", email);
            payload.put("password", password);

            if (isRegisterMode) {
                String firstName = etFirstName.getText().toString().trim();
                String lastName = etLastName.getText().toString().trim();
                String confirm = etConfirmPassword.getText().toString();

                if (TextUtils.isEmpty(firstName)) {
                    showError("First name is required");
                    return;
                }
                if (!password.equals(confirm)) {
                    showError("Passwords do not match");
                    return;
                }

                payload.put("first_name", firstName);
                payload.put("last_name", lastName);
                makeAuthRequest("/auth/register", payload);
            } else {
                makeAuthRequest("/auth/login", payload);
            }
        } catch (Exception e) {
            showError("Failed to build request");
        }
    }

    private void handleGuest() {
        if (isUrlEditorOpen && !applyUrlFromInput()) return;
        makeAuthRequest("/auth/guest", new JSONObject());
    }

    private void makeAuthRequest(String path, JSONObject payload) {
        tvError.setVisibility(View.GONE);
        setLoading(true);
        String url = baseHttpUrl + path;
        Log.d(TAG, "POST " + url);

        RequestBody body = RequestBody.create(payload.toString(), JSON);
        Request request = new Request.Builder()
                .url(url)
                .post(body)
                .build();

        client.newCall(request).enqueue(new Callback() {
            @Override
            public void onFailure(@NonNull Call call, @NonNull IOException e) {
                runOnUiThread(() -> {
                    setLoading(false);
                    showError("Network error: " + e.getMessage());
                });
            }

            @Override
            public void onResponse(@NonNull Call call, @NonNull Response response) throws IOException {
                final boolean success = response.isSuccessful();
                final String responseData = response.body() != null ? response.body().string() : "";

                runOnUiThread(() -> {
                    setLoading(false);
                    try {
                        JSONObject json = new JSONObject(responseData);
                        if (!success) {
                            showError(json.optString("error", "Authentication failed"));
                        } else {
                            String token = json.optString("token");
                            if (!TextUtils.isEmpty(token)) {
                                if (isUrlEditorOpen) setUrlEditorOpen(false);
                                launchFlare(token);
                            } else {
                                showError("Server returned empty token");
                            }
                        }
                    } catch (Exception e) {
                        showError("Invalid server response");
                    }
                });
            }
        });
    }

    private void setLoading(boolean isLoading) {
        pbLoading.setVisibility(isLoading ? View.VISIBLE : View.GONE);
        btnLogin.setEnabled(!isLoading);
        btnGuest.setEnabled(!isLoading);
        btnToggleMode.setEnabled(!isLoading);
        btnToggleUrl.setEnabled(!isLoading);
        btnApplyUrl.setEnabled(!isLoading);
        btnResetUrl.setEnabled(!isLoading);
        btnLogin.setText(isLoading ? "" : (isRegisterMode ? "Create Account" : "Sign In"));
    }

    private void showError(String message) {
        tvError.setText(message);
        tvError.setVisibility(View.VISIBLE);
    }
}