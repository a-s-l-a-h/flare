package com.example.flare_android_client;

import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Bundle;
import android.text.TextUtils;
import android.util.Log;
import android.widget.Button;
import android.widget.EditText;
import android.widget.TextView;
import android.widget.Toast;
import android.content.Intent;
import org.json.JSONObject;
import androidx.appcompat.app.AppCompatActivity;
import dev.flareframework.client.FlareClientActivity;

public class MainActivity extends AppCompatActivity {

    private static final String TAG = "FlareMain";

    private static final String PREF_FILE    = "flare_prefs";
    private static final String PREF_URL_KEY = "last_http_url";

    private EditText etServerUrl;
    private Button   btnConnect;
    private TextView tvHint;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);

        etServerUrl = findViewById(R.id.et_server_url);
        btnConnect  = findViewById(R.id.btn_connect);
        tvHint      = findViewById(R.id.tv_hint);

        // Restore last used URL (Purely for developer convenience, not UI caching)
        SharedPreferences prefs = getSharedPreferences(PREF_FILE, MODE_PRIVATE);
        String savedUrl = prefs.getString(PREF_URL_KEY, "http://10.0.2.2:4000/");
        etServerUrl.setText(savedUrl);

        tvHint.setText(
                "🔧 TESTING MODE\n\n" +
                        "Enter your Flare HTTP Endpoint.\n\n" +
                        "The app will automatically extract the path to find the entry screen, and connect to the /socket endpoint.\n\n" +
                        "Examples:\n" +
                        "  http://...:4000/          → (Welcome)\n" +
                        "  http://...:4000/profile   → (Profile)\n" +
                        "  http://...:4000/cart      → (Cart)"
        );

        btnConnect.setOnClickListener(v -> onConnectClicked());
    }

    private void onConnectClicked() {
        String urlString = etServerUrl.getText().toString().trim();

        if (TextUtils.isEmpty(urlString)) {
            Toast.makeText(this, "Please enter a server URL", Toast.LENGTH_SHORT).show();
            return;
        }

        if (!urlString.startsWith("http://") && !urlString.startsWith("https://")) {
            Toast.makeText(this, "URL must start with http:// or https://", Toast.LENGTH_SHORT).show();
            return;
        }

        // Save URL for the next time the dev opens the app
        getSharedPreferences(PREF_FILE, MODE_PRIVATE)
                .edit()
                .putString(PREF_URL_KEY, urlString)
                .apply();

        try {
            Uri uri = Uri.parse(urlString);

            String httpScheme = "https".equals(uri.getScheme()) ? "https" : "http";
            String wsScheme   = "https".equals(uri.getScheme()) ? "wss"   : "ws";
            String host = uri.getHost();
            int port = uri.getPort();
            String portStr = port != -1 ? ":" + port : "";

            // ── Build base HTTP URL from scheme+host+port ONLY ──────────────
            // CRITICAL: do NOT include uri.getPath() here. If the developer
            // types e.g. "http://10.0.2.2:4000/profile" to jump straight to
            // the profile screen, the path "/profile" must NOT leak into the
            // base URL used for auth requests — otherwise LoginActivity builds
            // "http://10.0.2.2:4000/profile/auth/guest" instead of the real
            // route "http://10.0.2.2:4000/auth/guest", and the very first
            // guest/login attempt fails with a 404 until the user happens to
            // retry from the root URL instead.
            String baseHttpUrl = httpScheme + "://" + host + portStr;
            String wsUrl       = wsScheme + "://" + host + portStr + "/socket";

            // Dynamically extract screen name from URL — this is the ONLY
            // place uri.getPath() should be used.
            String path = uri.getPath();
            String entryScreen = "home"; // Default
            if (path != null && path.length() > 1) {
                entryScreen = path.substring(1); // Removes the "/"
            }

            // ── Parse query params (e.g. "?code=4ALTWP") into JSON so they
            // travel with the join, e.g. joining a specific existing room/session.
            // Previously this was silently dropped — uri.getQuery() was never read.
            String entryParamsJson = null;
            String query = uri.getQuery();
            if (query != null && !query.isEmpty()) {
                try {
                    JSONObject params = new JSONObject();
                    for (String pair : query.split("&")) {
                        String[] kv = pair.split("=", 2);
                        if (kv.length == 2) {
                            params.put(Uri.decode(kv[0]), Uri.decode(kv[1]));
                        }
                    }
                    entryParamsJson = params.toString();
                } catch (Exception e) {
                    Log.e(TAG, "Failed to parse query params", e);
                }
            }

            // Check for existing token
            String storedToken = getSharedPreferences(PREF_FILE, MODE_PRIVATE).getString("flare_auth_token", null);

            if (storedToken != null) {
                // Already logged in! Skip directly to Flare.
                FlareClientActivity.launch(this, wsUrl, entryScreen, null, entryParamsJson);
            } else {
                // Needs to log in. Launch LoginActivity with our URLs.
                Intent intent = new Intent(this, LoginActivity.class);
                intent.putExtra("base_http_url", baseHttpUrl);
                intent.putExtra("ws_url", wsUrl);
                intent.putExtra("entry_screen", entryScreen);
                intent.putExtra("entry_params", entryParamsJson); // may be null, that's fine
                startActivity(intent);
            }

        } catch (Exception e) {
            Log.e(TAG, "Failed to parse URL", e);
            Toast.makeText(this, "Invalid URL format", Toast.LENGTH_SHORT).show();
        }
    }

    /*
    ── OPTIONAL: Force-update gate (OFF). To enable: ─────────────────────────────
    1) Enable GET /app/version on the server (http_router.ex).
    2) Delete the opening and closing comment markers around the code below.
    3) In onConnectClicked(), replace the whole "Check for existing token ... else { ... }"
       part with:
           checkAppVersionAndProceed(baseHttpUrl, wsUrl, entryScreen, entryParamsJson);
    (Optional: Google Play in-app updates, implementation 'com.google.android.play:app-update:2.1.0',
     can be tried with AppUpdateType.IMMEDIATE before showForceUpdateDialog().)
    NOTE: only app versions that contain this check can be forced to update.

    private final okhttp3.OkHttpClient versionHttp = new okhttp3.OkHttpClient();

    private long installedVersionCode() {
        try {
            android.content.pm.PackageInfo p = getPackageManager().getPackageInfo(getPackageName(), 0);
            return android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P
                    ? p.getLongVersionCode() : p.versionCode;
        } catch (Exception e) {
            return 0;
        }
    }

    private void checkAppVersionAndProceed(final String baseHttpUrl, final String wsUrl,
                                           final String entryScreen, final String entryParamsJson) {
        okhttp3.Request req = new okhttp3.Request.Builder().url(baseHttpUrl + "/app/version").get().build();
        versionHttp.newCall(req).enqueue(new okhttp3.Callback() {
            @Override public void onFailure(okhttp3.Call call, java.io.IOException e) {
                runOnUiThread(() -> showVersionCheckRetry(baseHttpUrl, wsUrl, entryScreen, entryParamsJson));
            }
            @Override public void onResponse(okhttp3.Call call, okhttp3.Response response) throws java.io.IOException {
                final boolean ok = response.isSuccessful();
                final String body = response.body() != null ? response.body().string() : "";
                runOnUiThread(() -> {
                    if (!ok) { showVersionCheckRetry(baseHttpUrl, wsUrl, entryScreen, entryParamsJson); return; }
                    try {
                        JSONObject json = new JSONObject(body);
                        long min = json.optLong("android_min_version_code", 0);
                        if (installedVersionCode() < min) {
                            showForceUpdateDialog(
                                    json.optString("message", "Please update the app to continue."),
                                    json.optString("android_update_url", ""));
                        } else {
                            launchNextActivity(baseHttpUrl, wsUrl, entryScreen, entryParamsJson);
                        }
                    } catch (Exception e) {
                        showVersionCheckRetry(baseHttpUrl, wsUrl, entryScreen, entryParamsJson);
                    }
                });
            }
        });
    }

    private void launchNextActivity(String baseHttpUrl, String wsUrl, String entryScreen, String entryParamsJson) {
        String storedToken = getSharedPreferences(PREF_FILE, MODE_PRIVATE).getString("flare_auth_token", null);
        if (storedToken != null) {
            FlareClientActivity.launch(this, wsUrl, entryScreen, null, entryParamsJson);
        } else {
            Intent intent = new Intent(this, LoginActivity.class);
            intent.putExtra("base_http_url", baseHttpUrl);
            intent.putExtra("ws_url", wsUrl);
            intent.putExtra("entry_screen", entryScreen);
            intent.putExtra("entry_params", entryParamsJson);
            startActivity(intent);
        }
    }

    private void showForceUpdateDialog(String message, final String updateUrl) {
        final androidx.appcompat.app.AlertDialog d = new androidx.appcompat.app.AlertDialog.Builder(this)
                .setTitle("Update Required")
                .setMessage(message)
                .setCancelable(false)
                .setPositiveButton("Update Now", null)
                .create();
        d.show();
        // Override the click so the dialog never closes (the user cannot bypass the update).
        d.getButton(androidx.appcompat.app.AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            if (!TextUtils.isEmpty(updateUrl)) startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(updateUrl)));
        });
    }

    private void showVersionCheckRetry(final String baseHttpUrl, final String wsUrl,
                                       final String entryScreen, final String entryParamsJson) {
        new androidx.appcompat.app.AlertDialog.Builder(this)
                .setTitle("Connection problem")
                .setMessage("Could not check for updates. Check your connection and try again.")
                .setCancelable(false)
                .setPositiveButton("Retry", (dd, w) -> checkAppVersionAndProceed(baseHttpUrl, wsUrl, entryScreen, entryParamsJson))
                .show();
    }
    */
}