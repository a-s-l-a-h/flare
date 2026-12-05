package dev.flareframework.client.island;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RadialGradient;
import android.graphics.RectF;
import android.graphics.Shader;
import android.os.Handler;
import android.os.Looper;
import android.util.AttributeSet;
import android.view.Choreographer;
import android.view.View;

import androidx.core.view.ViewCompat;
import androidx.core.view.WindowInsetsCompat;

/**
 * Top-right flush neon spinner island. Full-screen, non-interactive layer.
 *
 * Idle: hidden. Loading: slides out flush from the right edge below the status bar and spins.
 * Boot: centered pill -> right edge -> up to the dock position -> tucks away.
 *
 * Public API (unchanged): setupInitialHeroState(), flyToTop(), setLoading(boolean).
 * All geometry is in dp (canvas is scaled by density).
 */
public class AmbientIslandView extends View {

    private static final float ACTIVE_W = 46f, ACTIVE_H = 34f, CENTER_W = 44f;
    private static final float IDLE_W = 24f, IDLE_H = 26f;
    private static final float DOCK_GAP_DP = 8f;      // gap below the status bar
    private static final long MIN_DISPLAY_MS = 600L;

    private static final int FILL = 0xF516161D;
    private static final int STROKE = 0x24FFFFFF;
    private static final int NEON_R = 0, NEON_G = 225, NEON_B = 255; // cyan

    private static final int BOOT_NONE = 0, BOOT_CENTER = 1, BOOT_TO_RIGHT = 2,
            BOOT_SNAP = 3, BOOT_TO_TOP = 4, BOOT_HOLD = 5;

    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glowPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint ringPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint orbPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path path = new Path();
    private final Path openPath = new Path();
    private final RectF oval = new RectF();

    private final Handler handler = new Handler(Looper.getMainLooper());
    private Runnable pendingExit = null;

    // logical state
    private boolean isLoading = false;     // loading outside of boot
    private boolean wantLoading = false;   // loading requested while booting
    private boolean heroCentered = false;
    private boolean flyRequested = false;
    private long loadStartTime = 0L;
    private int boot = BOOT_NONE;
    private float bootTimer = 0f;

    // animated state (dp)
    private boolean placed = false;
    private float emerge = 0f, velEmerge = 0f;
    private float capLeftX = 0f, capCy = 0f, capW = IDLE_W, capH = IDLE_H;
    private float flush = 1f, spinClock = 0f, activeBlend = 0f, visAlpha = 0f;

    private float density = 1f;
    private boolean frameScheduled = false;
    private long lastNanos = 0;

    private final Choreographer.FrameCallback frameCb = new Choreographer.FrameCallback() {
        @Override public void doFrame(long nanos) {
            frameScheduled = false;
            float dt = lastNanos == 0 ? 1f / 60f : Math.min((nanos - lastNanos) / 1e9f, 0.05f);
            lastNanos = nanos;
            step(dt);
            invalidate();
            if (isBusy()) scheduleFrame(); else lastNanos = 0;
        }
    };

    public AmbientIslandView(Context c) { this(c, null); }
    public AmbientIslandView(Context c, AttributeSet a) { this(c, a, 0); }
    public AmbientIslandView(Context c, AttributeSet a, int s) {
        super(c, a, s);
        setClickable(false);
        setFocusable(false);
        density = getResources().getDisplayMetrics().density;
        fillPaint.setStyle(Paint.Style.FILL);
        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeWidth(1f);
        ringPaint.setStyle(Paint.Style.STROKE);
        ringPaint.setStrokeCap(Paint.Cap.ROUND);
        glowPaint.setStyle(Paint.Style.FILL);
        orbPaint.setStyle(Paint.Style.FILL);
    }

    // ───────────────────────── public API ─────────────────────────

    /** Boot: neon pill centered on screen until flyToTop() is called. */
    public void setupInitialHeroState() {
        handler.removeCallbacksAndMessages(null);
        pendingExit = null;
        heroCentered = true;
        flyRequested = false;
        boot = BOOT_CENTER;
        bootTimer = 0f;
        wantLoading = false;
        isLoading = false;
        emerge = 1f; velEmerge = 0f;
        spinClock = 0f;
        flush = 0f;
        placed = true;
        capW = CENTER_W; capH = ACTIVE_H;
        capLeftX = vw() / 2f - CENTER_W / 2f;
        capCy = vh() / 2f;
        scheduleFrame();
    }

    /** Content is ready: right edge -> flush -> up to the dock -> tuck away. */
    public void flyToTop() {
        if (!heroCentered) return;
        heroCentered = false;
        flyRequested = true;
        scheduleFrame();
    }

    public void setLoading(boolean loading) {
        if (boot != BOOT_NONE) { wantLoading = loading; return; }
        if (this.isLoading == loading) return;

        if (pendingExit != null) { handler.removeCallbacks(pendingExit); pendingExit = null; }

        if (loading) {
            isLoading = true;
            loadStartTime = System.currentTimeMillis();
            spinClock = 0f;
            scheduleFrame();
        } else {
            long elapsed = System.currentTimeMillis() - loadStartTime;
            if (elapsed < MIN_DISPLAY_MS) {
                pendingExit = () -> { isLoading = false; pendingExit = null; scheduleFrame(); };
                handler.postDelayed(pendingExit, MIN_DISPLAY_MS - elapsed);
            } else {
                isLoading = false;
                scheduleFrame();
            }
        }
    }

    // ───────────────────────── frame loop ─────────────────────────

    private void scheduleFrame() {
        if (frameScheduled || !isAttachedToWindow()) return;
        frameScheduled = true;
        Choreographer.getInstance().postFrameCallback(frameCb);
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (isBusy()) scheduleFrame();
    }

    @Override protected void onDetachedFromWindow() {
        super.onDetachedFromWindow();
        Choreographer.getInstance().removeFrameCallback(frameCb);
        frameScheduled = false;
        lastNanos = 0;
        handler.removeCallbacksAndMessages(null);
    }

    private boolean isBusy() {
        return boot != BOOT_NONE || isLoading || emerge > 0.02f || Math.abs(velEmerge) > 0.05f
                || activeBlend > 0.01f;
    }

    private float vw() { return getWidth() / density; }
    private float vh() { return getHeight() / density; }

    private float statusTopDp() {
        WindowInsetsCompat in = ViewCompat.getRootWindowInsets(this);
        float px = in != null
                ? in.getInsets(WindowInsetsCompat.Type.systemBars()).top
                : 24f * density;
        return px / density;
    }

    private static float clamp(float v, float lo, float hi) { return Math.max(lo, Math.min(hi, v)); }
    private static float easeOutCubic(float t) { return 1f - (float) Math.pow(1f - t, 3); }
    private static float easeInOutCubic(float t) {
        return t < 0.5f ? 4f * t * t * t : 1f - (float) Math.pow(-2f * t + 2f, 3) / 2f;
    }

    private void step(float dt) {
        float vw = vw(), vh = vh();
        float dockY = statusTopDp() + DOCK_GAP_DP + ACTIVE_H / 2f;
        float centerLeftX = vw / 2f - CENTER_W / 2f;
        float flushLeftX = vw - ACTIVE_W;
        float midY = vh / 2f;

        if (!placed) { capLeftX = vw + 20f; capCy = dockY; placed = true; }

        if (boot != BOOT_NONE) {
            bootTimer += dt;
            spinClock += dt;
            emerge = 1f; velEmerge = 0f;
            visAlpha = 1f;

            switch (boot) {
                case BOOT_CENTER:
                    capLeftX = centerLeftX; capCy = midY; capW = CENTER_W; capH = ACTIVE_H; flush = 0f;
                    if (flyRequested && bootTimer >= 0.95f) { boot = BOOT_TO_RIGHT; bootTimer = 0f; }
                    break;
                case BOOT_TO_RIGHT: {
                    float u = Math.min(1f, bootTimer / 0.42f);
                    float e = easeOutCubic(u);
                    capLeftX = centerLeftX + (flushLeftX - centerLeftX) * e;
                    capCy = midY;
                    capW = CENTER_W + (ACTIVE_W - CENTER_W) * e;
                    capH = ACTIVE_H;
                    flush = Math.max(0f, (e - 0.45f) / 0.55f);
                    if (u >= 1f) { boot = BOOT_SNAP; bootTimer = 0f; }
                    break;
                }
                case BOOT_SNAP:
                    capLeftX = flushLeftX; capCy = midY; capW = ACTIVE_W; capH = ACTIVE_H; flush = 1f;
                    if (bootTimer >= 0.11f) { boot = BOOT_TO_TOP; bootTimer = 0f; }
                    break;
                case BOOT_TO_TOP: {
                    float u = Math.min(1f, bootTimer / 0.46f);
                    float e = easeInOutCubic(u);
                    capLeftX = flushLeftX;
                    capCy = midY + (dockY - midY) * e;
                    capW = ACTIVE_W; capH = ACTIVE_H; flush = 1f;
                    if (u >= 1f) { boot = BOOT_HOLD; bootTimer = 0f; }
                    break;
                }
                case BOOT_HOLD:
                    capLeftX = flushLeftX; capCy = dockY; capW = ACTIVE_W; capH = ACTIVE_H; flush = 1f;
                    if (bootTimer >= 0.35f) {
                        boot = BOOT_NONE;
                        flyRequested = false;
                        isLoading = wantLoading;       // retract unless something is still loading
                        if (isLoading) loadStartTime = System.currentTimeMillis();
                    }
                    break;
                default: break;
            }
            activeBlend += (1f - activeBlend) * Math.min(1f, dt * 18f);
            return;
        }

        // Normal: emerge / retract at the top-right dock
        float target = isLoading ? 1f : 0f;
        float stiff = target == 1f ? 195f : 175f;
        float damp = target == 1f ? 19f : 22f;
        velEmerge = (velEmerge + (target - emerge) * stiff * dt) * (float) Math.exp(-damp * dt);
        emerge += velEmerge * dt;

        if (isLoading || emerge > 0.08f) spinClock += dt;

        float ce = clamp(emerge, 0f, 1.12f);
        float tW = IDLE_W + (ACTIVE_W - IDLE_W) * ce;
        float tH = IDLE_H + (ACTIVE_H - IDLE_H) * ce;
        float hiddenLeftX = vw + 20f;                    // far enough that nothing shows when hidden
        float tLeft = hiddenLeftX + (flushLeftX - hiddenLeftX) * emerge;

        capW += (tW - capW) * Math.min(1f, dt * 22f);
        capH += (tH - capH) * Math.min(1f, dt * 22f);
        capLeftX += (tLeft - capLeftX) * Math.min(1f, dt * 26f);
        capCy += (dockY - capCy) * Math.min(1f, dt * 22f);
        flush = 1f;

        visAlpha = clamp((emerge - 0.08f) / 0.28f, 0f, 1f);
        float tb = emerge < 0.22f ? 0f : Math.min(1f, (emerge - 0.22f) / 0.45f);
        activeBlend += (tb - activeBlend) * Math.min(1f, dt * 16f);
    }

    // ───────────────────────────── drawing ─────────────────────────────

    private static int alpha(int color, float a) {
        int base = (color >>> 24) & 0xFF;
        int na = Math.max(0, Math.min(255, Math.round(base * a)));
        return (na << 24) | (color & 0x00FFFFFF);
    }

    private static int neon(float a) {
        return Color.argb(Math.max(0, Math.min(255, Math.round(255f * a))), NEON_R, NEON_G, NEON_B);
    }

    /** Capsule whose right side morphs from round (flush=0) to square/flush (flush=1). */
    private void traceMorphCapsule(Path p, float x, float y, float w, float h, float fl) {
        float rL = Math.min(w, h) / 2f;
        float rR = rL * (1f - fl);
        float rightX = fl > 0.05f ? Math.max(x + w, x + w + fl * 4f) : x + w;

        p.reset();
        p.moveTo(x + rL, y);
        if (rR < 0.5f) {
            p.lineTo(rightX, y);
            p.lineTo(rightX, y + h);
        } else {
            p.lineTo(rightX - rR, y);
            oval.set(rightX - 2 * rR, y, rightX, y + 2 * rR);
            p.arcTo(oval, -90f, 90f);
            p.lineTo(rightX, y + h - rR);
            oval.set(rightX - 2 * rR, y + h - 2 * rR, rightX, y + h);
            p.arcTo(oval, 0f, 90f);
        }
        p.lineTo(x + rL, y + h);
        oval.set(x, y + h - 2 * rL, x + 2 * rL, y + h);
        p.arcTo(oval, 90f, 90f);
        oval.set(x, y, x + 2 * rL, y + 2 * rL);
        p.arcTo(oval, 180f, 90f);
        p.close();
    }

    @Override protected void onDraw(Canvas canvas) {
        if (visAlpha <= 0.004f) return;
        float vw = vw();

        canvas.save();
        canvas.scale(density, density);

        float x = capLeftX, y = capCy - capH / 2f;

        traceMorphCapsule(path, x, y, capW, capH, flush);
        fillPaint.setColor(alpha(FILL, visAlpha));
        canvas.drawPath(path, fillPaint);

        strokePaint.setColor(alpha(STROKE, visAlpha));
        if (flush > 0.95f) {
            // open stroke on the right edge: no visible seam against the screen edge
            float r = capH / 2f;
            float rightEdge = Math.max(vw + 4f, x + capW);
            Path open = openPath;
            open.reset();
            open.moveTo(rightEdge, y);
            open.lineTo(x + r, y);
            oval.set(x, y, x + capH, y + capH);
            open.arcTo(oval, 270f, -180f);
            open.lineTo(rightEdge, y + capH);
            canvas.drawPath(open, strokePaint);
        } else {
            canvas.drawPath(path, strokePaint);
        }

        if (activeBlend > 0.01f) {
            canvas.save();
            canvas.clipPath(path);
            float centerOrbX = x + capW / 2f;
            float flushOrbX = x + Math.min(capW * 0.44f, capH * 0.56f);
            float orbX = centerOrbX + (flushOrbX - centerOrbX) * flush;
            drawNeonSpinner(canvas, orbX, capCy);
            canvas.restore();
        }

        canvas.restore();
    }

    private void drawNeonSpinner(Canvas c, float cx, float cy) {
        float pulse = 0.5f + 0.5f * (float) Math.sin(System.nanoTime() / 1e9 * 4.2);
        float a = activeBlend;

        glowPaint.setShader(new RadialGradient(cx, cy, 13.5f,
                new int[]{neon((0.34f + 0.10f * pulse) * a), neon(0.11f * a), neon(0f)},
                new float[]{0f, 0.55f, 1f}, Shader.TileMode.CLAMP));
        c.drawCircle(cx, cy, 13.5f, glowPaint);
        glowPaint.setShader(null);

        float spinR = 8.6f;
        ringPaint.setStrokeWidth(1.8f);
        ringPaint.setColor(neon(0.16f * a));
        c.drawCircle(cx, cy, spinR, ringPaint);

        oval.set(cx - spinR, cy - spinR, cx + spinR, cy + spinR);
        ringPaint.setStrokeWidth(1.9f);
        ringPaint.setColor(neon(0.95f * a));
        c.drawArc(oval, (float) Math.toDegrees(spinClock * 5.2f), (float) Math.toDegrees(Math.PI * 0.92), false, ringPaint);

        float orbR = 3.6f + pulse * 0.35f;
        orbPaint.setColor(neon(a));
        c.drawCircle(cx, cy, orbR, orbPaint);
        orbPaint.setColor(Color.argb(Math.round(255f * 0.72f * a), 255, 255, 255));
        c.drawCircle(cx, cy, orbR * 0.42f, orbPaint);
    }
}