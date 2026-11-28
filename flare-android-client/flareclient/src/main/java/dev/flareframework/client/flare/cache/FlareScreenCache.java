package dev.flareframework.client.flare.cache;

import android.content.Context;
import android.util.Base64;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Cache of STATIC screen templates keyed by screen name: { hash, layout, variables }.
 * NEVER holds "state" (live user values) — those always come fresh from the server.
 *
 * Two layers:
 *  - L1: in-RAM map (fast, survives Activity re-creation within the process).
 *  - L2: one small file per screen in context.getCacheDir()/flare_screen_cache,
 *        so the cache also survives process death / app restart (cold start).
 *
 * SAFETY RULES:
 *  - The cached layout is only ever RENDERED after the server confirms the hash
 *    on a live, authenticated join (see handleInit). Disk content alone is never
 *    trusted or shown.
 *  - Hash + layout + variables live in ONE file, written atomically (tmp+rename),
 *    so they can never get out of sync.
 *  - Any disk problem (corrupt file, OS cleared cacheDir, full storage) is treated
 *    as a plain cache MISS — it can never crash or break a join.
 *  - Values are stored as JSON strings and re-parsed on every get(), so DivKit
 *    can never mutate a cached copy.
 *  - If init() was never called, the cache silently works memory-only.
 */
public final class FlareScreenCache {
    private static final String TAG = "FlareScreenCache";

    private static final class Stored {
        final String hash, layoutJson, variablesJson;
        Stored(String hash, String layoutJson, String variablesJson) {
            this.hash = hash;
            this.layoutJson = layoutJson;
            this.variablesJson = variablesJson;
        }
    }

    public static final class Entry {
        public final String hash;
        public final JSONObject layout;
        public final JSONArray variables;
        Entry(String hash, JSONObject layout, JSONArray variables) {
            this.hash = hash;
            this.layout = layout;
            this.variables = variables;
        }
    }

    private static final Map<String, Stored> STORE = new ConcurrentHashMap<>();
    private static volatile File diskDir = null;

    private FlareScreenCache() {}

    /** Call once (idempotent) from FlareClientActivity.onCreate() before any join. */
    public static synchronized void init(Context context) {
        if (diskDir != null || context == null) return;
        try {
            File dir = new File(context.getApplicationContext().getCacheDir(), "flare_screen_cache");
            if (!dir.exists() && !dir.mkdirs()) return;
            diskDir = dir;
        } catch (Exception e) {
            Log.w(TAG, "Disk cache unavailable — using memory only", e);
        }
    }

    /** Hash the client currently holds for this screen, or null. */
    public static String getHash(String screen) {
        Stored s = load(screen);
        return s != null ? s.hash : null;
    }

    /** Fresh, independent copy of the cached layout/variables, or null. */
    public static Entry get(String screen) {
        Stored s = load(screen);
        if (s == null) return null;
        try {
            return new Entry(s.hash, new JSONObject(s.layoutJson), new JSONArray(s.variablesJson));
        } catch (Exception e) {
            Log.w(TAG, "Corrupt cache entry for " + screen + " — dropping", e);
            invalidate(screen);
            return null;
        }
    }

    public static void put(String screen, String hash, JSONObject layout, JSONArray variables) {
        if (screen == null || hash == null || layout == null) return;
        Stored s = new Stored(hash, layout.toString(),
                (variables != null ? variables : new JSONArray()).toString());
        STORE.put(screen, s);
        writeDisk(screen, s);
    }

    public static void invalidate(String screen) {
        if (screen == null) return;
        STORE.remove(screen);
        File f = fileFor(screen);
        if (f != null && f.exists()) {
            //noinspection ResultOfMethodCallIgnored
            f.delete();
        }
    }

    /** Optional: wipe everything (e.g. call from clearStorage() on logout). */
    public static void clearAll() {
        STORE.clear();
        File dir = diskDir;
        if (dir == null) return;
        File[] files = dir.listFiles();
        if (files != null) for (File f : files) {
            //noinspection ResultOfMethodCallIgnored
            f.delete();
        }
    }

    // ── internals ────────────────────────────────────────────────────────

    private static Stored load(String screen) {
        if (screen == null) return null;
        Stored mem = STORE.get(screen);
        if (mem != null) return mem;

        File f = fileFor(screen);
        if (f == null || !f.exists()) return null;
        try (FileInputStream in = new FileInputStream(f);
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            JSONObject obj = new JSONObject(new String(out.toByteArray(), StandardCharsets.UTF_8));
            String hash = obj.isNull("hash") ? null : obj.optString("hash", null);
            JSONObject layout = obj.optJSONObject("layout");
            JSONArray vars = obj.optJSONArray("variables");
            if (hash == null || layout == null) {
                invalidate(screen);
                return null;
            }
            Stored s = new Stored(hash, layout.toString(),
                    (vars != null ? vars : new JSONArray()).toString());
            STORE.put(screen, s);
            return s;
        } catch (Exception e) {
            Log.w(TAG, "Unreadable disk cache for " + screen + " — treating as miss", e);
            invalidate(screen);
            return null;
        }
    }

    private static void writeDisk(String screen, Stored s) {
        File target = fileFor(screen);
        if (target == null) return;
        try {
            JSONObject obj = new JSONObject();
            obj.put("hash", s.hash);
            obj.put("layout", new JSONObject(s.layoutJson));
            obj.put("variables", new JSONArray(s.variablesJson));

            File tmp = new File(target.getParentFile(), target.getName() + ".tmp");
            try (FileOutputStream fos = new FileOutputStream(tmp)) {
                fos.write(obj.toString().getBytes(StandardCharsets.UTF_8));
            }
            if (!tmp.renameTo(target)) {
                //noinspection ResultOfMethodCallIgnored
                target.delete();
                //noinspection ResultOfMethodCallIgnored
                tmp.renameTo(target);
            }
        } catch (Exception e) {
            // Disk full / permission / etc: memory copy still works this session.
            Log.w(TAG, "Could not write disk cache for " + screen, e);
        }
    }

    private static File fileFor(String screen) {
        File dir = diskDir;
        if (dir == null || screen == null) return null;
        String safe = Base64.encodeToString(screen.getBytes(StandardCharsets.UTF_8),
                Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
        return new File(dir, safe + ".json");
    }
}