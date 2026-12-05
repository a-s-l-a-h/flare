package dev.flareframework.client.island;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ObjectAnimator;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.os.Handler;
import android.os.Looper;
import android.util.AttributeSet;
import android.view.Choreographer;
import android.view.View;
import android.view.animation.DecelerateInterpolator;

/**
 * Two-marble "rubber bumper" island. Same public API as the previous island:
 * setupInitialHeroState(), flyToTop(), setLoading(boolean).
 * All physics are in dp (canvas is scaled by density).
 */
public class AmbientIslandView extends View {

    private static final float IDLE_W = 90f, ACTIVE_W = 156f, CAP_H = 34f;
    private static final float PERIOD = 1.06f;
    private static final long MIN_DISPLAY_MS = 600L;

    private static final int FILL = 0xF2181820;
    private static final int STROKE = 0x30FFFFFF;
    private static final int INK = 0xFFF2F2F6;
    private static final int EMBER = 0xFFEB8250;

    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint marblePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint ripplePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint textPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path path = new Path();
    private final RectF oval = new RectF();

    private boolean isLoading = false;
    private boolean isHeroCentered = false;
    private long loadStartTime = 0L;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private Runnable pendingExitRunnable = null;
    private ObjectAnimator flyAnimator = null;

    // physics (dp)
    private float capW = IDLE_W, velW = 0;
    private float bL = 0, vBL = 0, bR = 0, vBR = 0, rec = 0, vRec = 0;
    private float leftRipple = 0, rightRipple = 0, centerImpact = 0;
    private float blend = 0, clock = 0, lastPhase = 0, phase = 0;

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

    public AmbientIslandView(Context context) { this(context, null); }
    public AmbientIslandView(Context context, AttributeSet attrs) { this(context, attrs, 0); }
    public AmbientIslandView(Context context, AttributeSet attrs, int defStyleAttr) {
        super(context, attrs, defStyleAttr);
        setClickable(false);
        setFocusable(false);

        fillPaint.setStyle(Paint.Style.FILL);
        fillPaint.setColor(FILL);
        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeWidth(1f);
        strokePaint.setColor(STROKE);
        marblePaint.setStyle(Paint.Style.FILL);
        ripplePaint.setStyle(Paint.Style.STROKE);
        ripplePaint.setStrokeWidth(1.2f);
        textPaint.setTextSize(12f);
        textPaint.setFakeBoldText(false);
    }

    // ───────────────────────── public API (unchanged) ─────────────────────────

    public void setupInitialHeroState() {
        isHeroCentered = true;
        post(() -> {
            int parentHeight = ((View) getParent()).getHeight();
            if (parentHeight == 0) parentHeight = getResources().getDisplayMetrics().heightPixels;
            float targetCenterY = (parentHeight / 2f) - (getHeight() / 2f) - dp(6);
            setTranslationY(targetCenterY);
            setScaleX(1.15f);
            setScaleY(1.15f);
            setLoading(true);
        });
    }

    public void flyToTop() {
        if (!isHeroCentered) return;
        isHeroCentered = false;

        if (flyAnimator != null && flyAnimator.isRunning()) flyAnimator.cancel();

        animate().scaleX(1.0f).scaleY(1.0f).setDuration(480).setInterpolator(new DecelerateInterpolator()).start();

        flyAnimator = ObjectAnimator.ofFloat(this, "translationY", getTranslationY(), 0f);
        flyAnimator.setDuration(520);
        flyAnimator.setInterpolator(new DecelerateInterpolator(1.8f));
        flyAnimator.addListener(new AnimatorListenerAdapter() {
            @Override public void onAnimationEnd(Animator animation) {
                setTranslationY(0f);
                stopLoadingGracefully();
            }
        });
        flyAnimator.start();
    }

    public void setLoading(boolean loading) {
        if (this.isLoading == loading) return;

        if (pendingExitRunnable != null) {
            handler.removeCallbacks(pendingExitRunnable);
            pendingExitRunnable = null;
        }

        if (loading) {
            this.isLoading = true;
            this.loadStartTime = System.currentTimeMillis();
            clock = 0;
            lastPhase = 0;
            scheduleFrame();
        } else {
            if (isHeroCentered) return; // stay centered until flyToTop()
            long elapsed = System.currentTimeMillis() - loadStartTime;
            if (elapsed < MIN_DISPLAY_MS) {
                pendingExitRunnable = this::stopLoadingGracefully;
                handler.postDelayed(pendingExitRunnable, MIN_DISPLAY_MS - elapsed);
            } else {
                stopLoadingGracefully();
            }
        }
    }

    private void stopLoadingGracefully() {
        isLoading = false;
        scheduleFrame();
    }

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    // ───────────────────────────── frame loop ─────────────────────────────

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
        float target = isLoading ? ACTIVE_W : IDLE_W;
        return isLoading || blend > 0.01f || Math.abs(capW - target) > 0.1f || Math.abs(velW) > 0.5f
                || Math.abs(bL) > 0.01f || Math.abs(bR) > 0.01f || Math.abs(rec) > 0.01f
                || Math.abs(vBL) > 0.5f || Math.abs(vBR) > 0.5f || Math.abs(vRec) > 0.5f
                || leftRipple > 0.01f || rightRipple > 0.01f || centerImpact > 0.01f;
    }

    private static float spr(float vel, float val, float k, float damp, float dt) {
        return (vel + (0f - val) * k * dt) * (float) Math.exp(-damp * dt);
    }

    private void step(float dt) {
        float targetW = isLoading ? ACTIVE_W : IDLE_W;
        velW = (velW + (targetW - capW) * 220f * dt) * (float) Math.exp(-22f * dt);
        capW += velW * dt;

        vBL = spr(vBL, bL, 390f, 14f, dt); bL += vBL * dt;
        vBR = spr(vBR, bR, 390f, 14f, dt); bR += vBR * dt;
        vRec = spr(vRec, rec, 320f, 18f, dt); rec += vRec * dt;

        leftRipple = Math.max(0f, leftRipple - dt * 4.5f);
        rightRipple = Math.max(0f, rightRipple - dt * 4.5f);
        centerImpact = Math.max(0f, centerImpact - dt * 5.2f);

        blend += ((isLoading ? 1f : 0f) - blend) * Math.min(1f, dt * 11f);
        if (isLoading || blend > 0.05f) clock += dt;

        if (isLoading || blend > 0.15f) {
            float p = (clock % PERIOD) / PERIOD;
            phase = p;
            if (lastPhase < 0.23f && p >= 0.23f) { vBR = 122f; vRec = 48f; rightRipple = 1f; }
            if (lastPhase < 0.50f && p >= 0.50f) { centerImpact = 1f; }
            if (lastPhase < 0.73f && p >= 0.73f) { vBL = 122f; vRec = -48f; leftRipple = 1f; }
            if (p < lastPhase) { centerImpact = 1f; }
            lastPhase = p;
        }
    }

    // ───────────────────────────── drawing ─────────────────────────────

    private static int alpha(int color, float a) {
        int base = (color >>> 24) & 0xFF;
        int na = Math.max(0, Math.min(255, Math.round(base * a)));
        return (na << 24) | (color & 0x00FFFFFF);
    }

    @Override protected void onDraw(Canvas canvas) {
        float d = getResources().getDisplayMetrics().density;
        canvas.save();
        canvas.scale(d, d);

        float vw = getWidth() / d, vh = getHeight() / d;
        float cy = vh / 2f;
        float tb = bL + bR;
        float w = capW - tb * 0.08f;
        float h = CAP_H - tb * 0.24f;
        float cx = vw / 2f + rec;
        float x = cx - w / 2f, y = cy - h / 2f;

        capsulePath(x, y, w, h, bL, bR);
        canvas.drawPath(path, fillPaint);
        canvas.drawPath(path, strokePaint);

        canvas.save();
        canvas.clipPath(path);
        drawBumper(canvas, x, w, cx, cy);
        canvas.restore();

        canvas.restore();
    }

    private void capsulePath(float x, float y, float w, float h, float bl, float br) {
        float cy = y + h / 2f, r = h / 2f, k = 0.55228f;
        float leftX = x - bl, rightX = x + w + br;
        path.reset();
        path.moveTo(x + r, y);
        path.lineTo(x + w - r, y);
        path.cubicTo(x + w - r + r * k, y, rightX, cy - r * k, rightX, cy);
        path.cubicTo(rightX, cy + r * k, x + w - r + r * k, y + h, x + w - r, y + h);
        path.lineTo(x + r, y + h);
        path.cubicTo(x + r - r * k, y + h, leftX, cy + r * k, leftX, cy);
        path.cubicTo(leftX, cy - r * k, x + r - r * k, y, x + r, y);
        path.close();
    }

    private void drawBumper(Canvas c, float x, float w, float cx, float cy) {
        float p = phase;
        float rActive = 5.1f, rIdle = 3.1f;
        float maxDist = (w / 2f) - rActive - 6.5f;

        // idle wordmark
        float ta = Math.max(0f, 1f - blend * 2.4f);
        if (ta > 0.01f) {
            textPaint.setColor(alpha(0xFFFFFFFF, ta * 0.92f));
            Paint.FontMetrics fm = textPaint.getFontMetrics();
            c.drawText("Flare", x + 29f + blend * 8f, cy - (fm.ascent + fm.descent) / 2f, textPaint);
        }

        float lx = cx - rActive - 0.5f, rx = cx + rActive + 0.5f;
        float sxL = 1, syL = 1, sxR = 1, syR = 1;

        if (p < 0.5f) {
            if (p < 0.23f) {
                float u = p / 0.23f, t = (float) Math.pow(u, 0.72);
                rx = (cx + rActive + 0.5f) + t * (maxDist - rActive);
                sxR = 1f + 0.18f * (1f - u); syR = 1f / (float) Math.sqrt(sxR);
            } else if (p < 0.29f) {
                float u = (p - 0.23f) / 0.06f, sq = (float) Math.sin(u * Math.PI);
                rx = cx + maxDist + sq * 1.4f; sxR = 1f - 0.38f * sq; syR = 1f + 0.34f * sq;
            } else {
                float u = (p - 0.29f) / 0.21f, t = 1f - (float) Math.pow(u, 1.55);
                rx = (cx + rActive + 0.5f) + t * (maxDist - rActive);
                sxR = 1f + 0.16f * u; syR = 1f / (float) Math.sqrt(sxR);
            }
            if (p < 0.10f) lx -= (float) Math.sin((p / 0.10f) * Math.PI) * 1.6f;
        } else {
            if (p < 0.73f) {
                float u = (p - 0.50f) / 0.23f, t = (float) Math.pow(u, 0.72);
                lx = (cx - rActive - 0.5f) - t * (maxDist - rActive);
                sxL = 1f + 0.18f * (1f - u); syL = 1f / (float) Math.sqrt(sxL);
            } else if (p < 0.79f) {
                float u = (p - 0.73f) / 0.06f, sq = (float) Math.sin(u * Math.PI);
                lx = cx - maxDist - sq * 1.4f; sxL = 1f - 0.38f * sq; syL = 1f + 0.34f * sq;
            } else {
                float u = (p - 0.79f) / 0.21f, t = 1f - (float) Math.pow(u, 1.55);
                lx = (cx - rActive - 0.5f) - t * (maxDist - rActive);
                sxL = 1f + 0.16f * u; syL = 1f / (float) Math.sqrt(sxL);
            }
            if (p < 0.60f) rx += (float) Math.sin(((p - 0.50f) / 0.10f) * Math.PI) * 1.6f;
        }

        float idleDotX = x + 18f;
        float emberX = idleDotX + (lx - idleDotX) * blend;
        float emberR = rIdle * (1f - blend) + rActive * blend;
        float emberSx = 1f + (sxL - 1f) * blend, emberSy = 1f + (syL - 1f) * blend;

        // ripples
        if (blend > 0.1f) {
            if (centerImpact > 0.02f) {
                float prog = 1f - centerImpact;
                ripplePaint.setColor(alpha(INK, centerImpact * blend * 0.28f));
                c.drawCircle(cx, cy, 3f + prog * 9f, ripplePaint);
            }
            if (leftRipple > 0.02f) {
                float prog = 1f - leftRipple, rr = 5f + prog * 10f;
                ripplePaint.setColor(alpha(EMBER, leftRipple * blend * 0.42f));
                oval.set(x + 4f - rr, cy - rr, x + 4f + rr, cy + rr);
                c.drawArc(oval, -51.6f, 103.2f, false, ripplePaint);
            }
            if (rightRipple > 0.02f) {
                float prog = 1f - rightRipple, rr = 5f + prog * 10f;
                ripplePaint.setColor(alpha(INK, rightRipple * blend * 0.34f));
                oval.set(x + w - 4f - rr, cy - rr, x + w - 4f + rr, cy + rr);
                c.drawArc(oval, 128.4f, 103.2f, false, ripplePaint);
            }
        }

        if (blend > 0.03f) {
            drawMarble(c, rx, cy, rActive * Math.min(1f, blend * 1.15f), sxR, syR, INK, blend);
        }
        drawMarble(c, emberX, cy, emberR, emberSx, emberSy, EMBER, 1f);
    }

    private void drawMarble(Canvas c, float mx, float my, float r, float sx, float sy, int color, float a) {
        if (r <= 0.2f || a <= 0.01f) return;

        marblePaint.setColor(alpha(0x59000000, a));
        oval.set(mx - r * sx * 0.72f, my + r + 2.2f - 1.3f, mx + r * sx * 0.72f, my + r + 2.2f + 1.3f);
        c.drawOval(oval, marblePaint);

        c.save();
        c.translate(mx, my);
        c.scale(sx, sy);
        marblePaint.setColor(alpha(color, a));
        c.drawCircle(0, 0, r, marblePaint);
        marblePaint.setColor(alpha(0x57FFFFFF, a));
        c.drawCircle(-r * 0.28f, -r * 0.3f, r * 0.28f, marblePaint);
        c.restore();
    }
}