package com.example.flare_android_client;

// NOTE: Uri, TextUtils, SharedPreferences and JSONObject are only used by the
// commented-out force-update block below. They are kept so enabling that block
// needs no import changes.
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.text.TextUtils;

import androidx.appcompat.app.AppCompatActivity;

import org.json.JSONObject;

/**
 * Headless entry-point router for the app (the LAUNCHER activity).
 *
 * Shows NO UI. It immediately forwards to LoginActivity and calls finish() so
 * MainActivity is never left on the back stack. That is what makes Sign Out inside
 * Flare return straight to LoginActivity.
 *
 * Kept intentionally so developers building a bigger app can add startup logic
 * here (force-update gate, deep-link routing, onboarding) or turn it into a native
 * hub that launches Flare alongside other native Activities.
 */
public class MainActivity extends AppCompatActivity {

    // Used only by the optional force-update block at the bottom of this file.
    private static final String PREF_FILE    = "flare_prefs";
    private static final String PREF_URL_KEY = "last_http_url";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        // No setContentView(...) on purpose: zero UI, zero flash.
        launchLogin();
    }

    @SuppressWarnings("deprecation")
    private void launchLogin() {
        Intent intent = new Intent(this, LoginActivity.class);
        // Pass through anything we were launched with (deep links, future extras).
        if (getIntent() != null) {
            if (getIntent().getData() != null) {
                intent.setData(getIntent().getData());
            }
            if (getIntent().getExtras() != null) {
                intent.putExtras(getIntent().getExtras());
            }
        }
        startActivity(intent);
        finish(); // never leave MainActivity on the back stack

        // Remove the slide animation so the hand-off is invisible.
        if (Build.VERSION.SDK_INT >= 34) {
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0);
        } else {
            overridePendingTransition(0, 0);
        }
    }

    /*
    ── OPTIONAL: Force-update gate (OFF). To enable: ─────────────────────────────
    1) Enable GET /app/version on the server (http_router.ex).
    2) Delete the opening and closing comment markers around the code below.
    3) In onCreate(), replace `launchLogin();` with:
           String savedUrl = getSharedPreferences(PREF_FILE, MODE_PRIVATE)
                   .getString(PREF_URL_KEY, "http://10.0.2.2:4000/");
           Uri uri = Uri.parse(savedUrl);
           String scheme = "https".equals(uri.getScheme()) ? "https" : "http";
           int port = uri.getPort();
           String baseHttpUrl = scheme + "://" + uri.getHost() + (port != -1 ? ":" + port : "");
           checkAppVersionAndProceed(baseHttpUrl);
       (Or pass your fixed production baseHttpUrl directly.)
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

    private void checkAppVersionAndProceed(final String baseHttpUrl) {
        okhttp3.Request req = new okhttp3.Request.Builder().url(baseHttpUrl + "/app/version").get().build();
        versionHttp.newCall(req).enqueue(new okhttp3.Callback() {
            @Override public void onFailure(okhttp3.Call call, java.io.IOException e) {
                runOnUiThread(() -> showVersionCheckRetry(baseHttpUrl));
            }
            @Override public void onResponse(okhttp3.Call call, okhttp3.Response response) throws java.io.IOException {
                final boolean ok = response.isSuccessful();
                final String body = response.body() != null ? response.body().string() : "";
                runOnUiThread(() -> {
                    if (!ok) { showVersionCheckRetry(baseHttpUrl); return; }
                    try {
                        JSONObject json = new JSONObject(body);
                        long min = json.optLong("android_min_version_code", 0);
                        if (installedVersionCode() < min) {
                            showForceUpdateDialog(
                                    json.optString("message", "Please update the app to continue."),
                                    json.optString("android_update_url", ""));
                        } else {
                            launchLogin();
                        }
                    } catch (Exception e) {
                        showVersionCheckRetry(baseHttpUrl);
                    }
                });
            }
        });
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

    private void showVersionCheckRetry(final String baseHttpUrl) {
        new androidx.appcompat.app.AlertDialog.Builder(this)
                .setTitle("Connection problem")
                .setMessage("Could not check for updates. Check your connection and try again.")
                .setCancelable(false)
                .setPositiveButton("Retry", (dd, w) -> checkAppVersionAndProceed(baseHttpUrl))
                .show();
    }
    */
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
