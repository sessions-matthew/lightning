package com.lightning.editor;

import android.app.Activity;
import android.app.NativeActivity;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.util.Log;
import android.view.View;
import android.view.inputmethod.InputMethodManager;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;

/**
 * Custom NativeActivity subclass for Lightning that handles:
 * 1. OAuth deep-link redirects (`onCreate` and `onNewIntent`).
 * 2. Launching external browser URLs (`openBrowserUrl`).
 * 3. Native HTTPS transport (`httpRequest`) via Android's `HttpURLConnection`.
 */
public class LightningNativeActivity extends NativeActivity {
    private static final String TAG = "Lightning";

    private static volatile String sPendingOAuthLink = null;
    private static volatile String sPendingOAuthError = null;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        handleIncomingIntent(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIncomingIntent(intent);
    }

    private void handleIncomingIntent(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        String scheme = (data != null) ? data.getScheme() : null;

        String linkExtra = intent.getStringExtra("link");
        String errExtra = intent.getStringExtra("firebaseError");

        if (linkExtra != null && !linkExtra.isEmpty()) {
            Log.i(TAG, "Received OAuth redirect link extra: " + linkExtra);
            sPendingOAuthLink = linkExtra;
            return;
        }
        if (errExtra != null && !errExtra.isEmpty()) {
            Log.w(TAG, "Received OAuth error extra: " + errExtra);
            sPendingOAuthError = errExtra;
            return;
        }
        if (data != null && "genericidp".equalsIgnoreCase(scheme)) {
            String qLink = data.getQueryParameter("link");
            if (qLink == null || qLink.isEmpty()) {
                qLink = data.getQueryParameter("deep_link_id");
            }
            if (qLink != null && !qLink.isEmpty()) {
                sPendingOAuthLink = qLink;
            } else {
                sPendingOAuthLink = data.toString();
            }
        }
    }

    public static String pollPendingOAuthLink() {
        String link = sPendingOAuthLink;
        if (link != null) {
            sPendingOAuthLink = null;
        }
        return link;
    }

    public static String pollPendingOAuthError() {
        String err = sPendingOAuthError;
        if (err != null) {
            sPendingOAuthError = null;
        }
        return err;
    }

    public static void setSoftKeyboardVisible(final Activity activity, final boolean visible) {
        if (activity == null) return;
        activity.runOnUiThread(new Runnable() {
            @Override
            public void run() {
                try {
                    InputMethodManager imm = (InputMethodManager) activity.getSystemService(Context.INPUT_METHOD_SERVICE);
                    if (imm == null || activity.getWindow() == null) return;
                    View decorView = activity.getWindow().getDecorView();
                    if (decorView == null) return;
                    if (visible) {
                        decorView.setFocusable(true);
                        decorView.setFocusableInTouchMode(true);
                        decorView.requestFocus();
                        imm.showSoftInput(decorView, InputMethodManager.SHOW_FORCED);
                    } else {
                        imm.hideSoftInputFromWindow(decorView.getWindowToken(), 0);
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "setSoftKeyboardVisible failed: " + t.getMessage());
                }
            }
        });
    }

    public static boolean openBrowserUrl(Activity activity, String url) {
        if (activity == null || url == null || url.isEmpty()) return false;
        try {
            Intent intent = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            activity.startActivity(intent);
            return true;
        } catch (Throwable t) {
            Log.e(TAG, "Failed to open browser URL: " + url, t);
            return false;
        }
    }

    public static byte[] httpRequest(
            String method,
            String urlStr,
            String headerNamesJoined,
            String headerValuesJoined,
            byte[] body,
            int timeoutMs
    ) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(urlStr);
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod(method);
            conn.setConnectTimeout(timeoutMs > 0 ? timeoutMs : 10000);
            conn.setReadTimeout(timeoutMs > 0 ? timeoutMs : 10000);
            conn.setInstanceFollowRedirects(true);

            if (headerNamesJoined != null && !headerNamesJoined.isEmpty() && headerValuesJoined != null) {
                String[] names = headerNamesJoined.split("\n", -1);
                String[] values = headerValuesJoined.split("\n", -1);
                int count = Math.min(names.length, values.length);
                for (int i = 0; i < count; i++) {
                    if (!names[i].isEmpty()) {
                        conn.setRequestProperty(names[i], values[i]);
                    }
                }
            }

            if (body != null && body.length > 0 && !"GET".equalsIgnoreCase(method) && !"DELETE".equalsIgnoreCase(method)) {
                conn.setDoOutput(true);
                try (OutputStream os = conn.getOutputStream()) {
                    os.write(body);
                    os.flush();
                }
            }

            int status = conn.getResponseCode();
            InputStream is = null;
            try {
                is = conn.getInputStream();
            } catch (Throwable ignored) {
                is = conn.getErrorStream();
            }

            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            baos.write((status >> 24) & 0xFF);
            baos.write((status >> 16) & 0xFF);
            baos.write((status >> 8) & 0xFF);
            baos.write(status & 0xFF);

            if (is != null) {
                byte[] buf = new byte[4096];
                int n;
                while ((n = is.read(buf)) != -1) {
                    baos.write(buf, 0, n);
                }
                is.close();
            }
            return baos.toByteArray();
        } catch (Throwable t) {
            Log.e(TAG, "httpRequest failed for " + method + " " + urlStr + ": " + t.getMessage());
            byte[] errBytes = (t.getMessage() != null ? t.getMessage() : "network_error").getBytes(StandardCharsets.UTF_8);
            byte[] out = new byte[4 + errBytes.length];
            System.arraycopy(errBytes, 0, out, 4, errBytes.length);
            return out;
        } finally {
            if (conn != null) {
                conn.disconnect();
            }
        }
    }
}
