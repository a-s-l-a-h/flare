package com.example.flare_android_client;

import android.os.Bundle;
import android.text.TextUtils;
import android.util.Log;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

import androidx.appcompat.app.AppCompatActivity;

import org.json.JSONObject;

import java.io.IOException;

import okhttp3.Call;
import okhttp3.Callback;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;
import dev.flareframework.client.FlareClientActivity;

public class LoginActivity extends AppCompatActivity {

    private static final String TAG = "FlareLogin";
    public static final MediaType JSON = MediaType.get("application/json; charset=utf-8");

    private String baseHttpUrl;
    private String wsUrl;
    private String entryScreen;
    private String entryParamsJson;

    private boolean isRegisterMode = false;

    private LinearLayout llRegisterFields;
    private EditText etFirstName, etLastName, etEmail, etPassword, etConfirmPassword;
    private Button btnLogin, btnGuest;
    private TextView tvSubtitle, tvError, tvTogglePrompt, btnToggleMode;
    private ProgressBar pbLoading;

    private final OkHttpClient client = new OkHttpClient();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_login);

        baseHttpUrl = getIntent().getStringExtra("base_http_url");
        wsUrl = getIntent().getStringExtra("ws_url");
        entryScreen = getIntent().getStringExtra("entry_screen");
        entryParamsJson = getIntent().getStringExtra("entry_params");

        llRegisterFields = findViewById(R.id.ll_register_fields);
        etFirstName = findViewById(R.id.et_first_name);
        etLastName = findViewById(R.id.et_last_name);
        etEmail = findViewById(R.id.et_email);
        etPassword = findViewById(R.id.et_password);
        etConfirmPassword = findViewById(R.id.et_confirm_password);
        btnLogin = findViewById(R.id.btn_login);
        btnGuest = findViewById(R.id.btn_guest);
        tvSubtitle = findViewById(R.id.tv_auth_subtitle);
        tvError = findViewById(R.id.tv_error);
        tvTogglePrompt = findViewById(R.id.tv_toggle_prompt);
        btnToggleMode = findViewById(R.id.btn_toggle_mode);
        pbLoading = findViewById(R.id.pb_loading);

        btnLogin.setOnClickListener(v -> handleSubmit());
        btnGuest.setOnClickListener(v -> handleGuest());
        btnToggleMode.setOnClickListener(v -> toggleMode());
    }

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
        makeAuthRequest("/auth/guest", new JSONObject());
    }

    private void makeAuthRequest(String path, JSONObject payload) {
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
            public void onFailure(Call call, IOException e) {
                runOnUiThread(() -> {
                    setLoading(false);
                    showError("Network error: " + e.getMessage());
                });
            }

            @Override
            public void onResponse(Call call, Response response) throws IOException {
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
                                FlareClientActivity.launch(LoginActivity.this, wsUrl, entryScreen, token, entryParamsJson);
                                finish();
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
        btnLogin.setText(isLoading ? "" : (isRegisterMode ? "Create Account" : "Sign In"));
        tvError.setVisibility(View.GONE);
    }

    private void showError(String message) {
        tvError.setText(message);
        tvError.setVisibility(View.VISIBLE);
    }
}