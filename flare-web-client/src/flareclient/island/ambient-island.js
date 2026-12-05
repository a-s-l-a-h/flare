import "./ambient-island.css";

// Two-marble "rubber bumper" island. Public API unchanged: setLoading(bool).
const MIN_DISPLAY_MS = 600;
const IDLE_W = 90, ACTIVE_W = 156, CAP_H = 34, VIEW_W = 156, VIEW_H = 40;
const PERIOD = 1.06;

const INK = "#f2f2f6", EMBER = "#eb8250";
const FILL = "rgba(24,24,30,0.95)", STROKE = "rgba(255,255,255,0.18)";

let canvas = null, ctx = null;
let isLoading = false, loadStartTime = 0, pendingExitTimeout = null;
let running = false, lastTime = 0;

// physics state (all in CSS px)
const S = {
  capW: IDLE_W, velW: 0,
  bL: 0, vBL: 0, bR: 0, vBR: 0, rec: 0, vRec: 0,
  leftRipple: 0, rightRipple: 0, centerImpact: 0,
  blend: 0, clock: 0, lastPhase: 0, phase: 0
};

function init() {
  canvas = document.getElementById("flare-ambient-island");
  if (!canvas || !canvas.getContext) return;
  const dpr = Math.min(window.devicePixelRatio || 1, 3);
  canvas.width = Math.round(VIEW_W * dpr);
  canvas.height = Math.round(VIEW_H * dpr);
  ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  draw();
}
if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
else init();

const spr = (vel, val, k, damp, dt) => (vel + (0 - val) * k * dt) * Math.exp(-damp * dt);

function isBusy() {
  return isLoading || S.blend > 0.01 ||
    Math.abs(S.capW - (isLoading ? ACTIVE_W : IDLE_W)) > 0.1 || Math.abs(S.velW) > 0.5 ||
    Math.abs(S.bL) > 0.01 || Math.abs(S.bR) > 0.01 || Math.abs(S.rec) > 0.01 ||
    Math.abs(S.vBL) > 0.5 || Math.abs(S.vBR) > 0.5 || Math.abs(S.vRec) > 0.5 ||
    S.leftRipple > 0.01 || S.rightRipple > 0.01 || S.centerImpact > 0.01;
}

function start() {
  if (running || !ctx) return;
  running = true;
  lastTime = 0;
  requestAnimationFrame(frame);
}

function frame(now) {
  const dt = lastTime ? Math.min((now - lastTime) / 1000, 0.05) : 1 / 60;
  lastTime = now;
  step(dt);
  draw();
  if (isBusy()) requestAnimationFrame(frame);
  else { running = false; draw(); }
}

function step(dt) {
  const targetW = isLoading ? ACTIVE_W : IDLE_W;
  S.velW = (S.velW + (targetW - S.capW) * 220 * dt) * Math.exp(-22 * dt);
  S.capW += S.velW * dt;

  S.vBL = spr(S.vBL, S.bL, 390, 14, dt); S.bL += S.vBL * dt;
  S.vBR = spr(S.vBR, S.bR, 390, 14, dt); S.bR += S.vBR * dt;
  S.vRec = spr(S.vRec, S.rec, 320, 18, dt); S.rec += S.vRec * dt;

  S.leftRipple = Math.max(0, S.leftRipple - dt * 4.5);
  S.rightRipple = Math.max(0, S.rightRipple - dt * 4.5);
  S.centerImpact = Math.max(0, S.centerImpact - dt * 5.2);

  S.blend += ((isLoading ? 1 : 0) - S.blend) * Math.min(1, dt * 11);
  if (isLoading || S.blend > 0.05) S.clock += dt;

  if (isLoading || S.blend > 0.15) {
    const p = (S.clock % PERIOD) / PERIOD;
    S.phase = p;
    if (S.lastPhase < 0.23 && p >= 0.23) { S.vBR = 122; S.vRec = 48; S.rightRipple = 1; }
    if (S.lastPhase < 0.50 && p >= 0.50) { S.centerImpact = 1; }
    if (S.lastPhase < 0.73 && p >= 0.73) { S.vBL = 122; S.vRec = -48; S.leftRipple = 1; }
    if (p < S.lastPhase) { S.centerImpact = 1; }
    S.lastPhase = p;
  }
}

function capsulePath(x, y, w, h, bL, bR) {
  const cy = y + h / 2, r = h / 2, k = 0.55228;
  const leftX = x - bL, rightX = x + w + bR;
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.lineTo(x + w - r, y);
  ctx.bezierCurveTo(x + w - r + r * k, y, rightX, cy - r * k, rightX, cy);
  ctx.bezierCurveTo(rightX, cy + r * k, x + w - r + r * k, y + h, x + w - r, y + h);
  ctx.lineTo(x + r, y + h);
  ctx.bezierCurveTo(x + r - r * k, y + h, leftX, cy + r * k, leftX, cy);
  ctx.bezierCurveTo(leftX, cy - r * k, x + r - r * k, y, x + r, y);
  ctx.closePath();
}

function marble(mx, my, r, sx, sy, color, alpha) {
  if (r <= 0.2 || alpha <= 0.01) return;
  ctx.save();
  ctx.globalAlpha = alpha;
  ctx.fillStyle = "rgba(0,0,0,0.35)";
  ctx.beginPath();
  ctx.ellipse(mx, my + r + 2.2, r * sx * 0.72, 1.3, 0, 0, Math.PI * 2);
  ctx.fill();
  ctx.translate(mx, my);
  ctx.scale(sx, sy);
  ctx.fillStyle = color;
  ctx.beginPath(); ctx.arc(0, 0, r, 0, Math.PI * 2); ctx.fill();
  ctx.fillStyle = "rgba(255,255,255,0.34)";
  ctx.beginPath(); ctx.arc(-r * 0.28, -r * 0.3, r * 0.28, 0, Math.PI * 2); ctx.fill();
  ctx.restore();
}

function draw() {
  if (!ctx) return;
  ctx.clearRect(0, 0, VIEW_W, VIEW_H);
  const cx0 = VIEW_W / 2, cy = VIEW_H / 2;
  const tb = S.bL + S.bR;
  const w = S.capW - tb * 0.08, h = CAP_H - tb * 0.24;
  const cx = cx0 + S.rec;
  const x = cx - w / 2, y = cy - h / 2;

  ctx.save();
  capsulePath(x, y, w, h, S.bL, S.bR);
  ctx.fillStyle = FILL; ctx.fill();
  ctx.lineWidth = 1; ctx.strokeStyle = STROKE; ctx.stroke();
  ctx.clip();
  drawBumper(x, w, cx, cy);
  ctx.restore();
}

function drawBumper(x, w, cx, cy) {
  const blend = S.blend, p = S.phase;
  const rActive = 5.1, rIdle = 3.1;
  const maxDist = (w / 2) - rActive - 6.5;

  // idle wordmark
  const ta = Math.max(0, 1 - blend * 2.4);
  if (ta > 0.01) {
    ctx.save();
    ctx.globalAlpha = ta * 0.92;
    ctx.fillStyle = INK;
    ctx.font = "500 12px -apple-system, BlinkMacSystemFont, sans-serif";
    ctx.textBaseline = "middle";
    ctx.fillText("Flare", x + 29 + blend * 8, cy + 0.5);
    ctx.restore();
  }

  let lx = cx - rActive - 0.5, rx = cx + rActive + 0.5;
  let sxL = 1, syL = 1, sxR = 1, syR = 1;

  if (p < 0.5) {
    if (p < 0.23) {
      const u = p / 0.23, t = Math.pow(u, 0.72);
      rx = (cx + rActive + 0.5) + t * (maxDist - rActive);
      sxR = 1 + 0.18 * (1 - u); syR = 1 / Math.sqrt(sxR);
    } else if (p < 0.29) {
      const u = (p - 0.23) / 0.06, sq = Math.sin(u * Math.PI);
      rx = cx + maxDist + sq * 1.4; sxR = 1 - 0.38 * sq; syR = 1 + 0.34 * sq;
    } else {
      const u = (p - 0.29) / 0.21, t = 1 - Math.pow(u, 1.55);
      rx = (cx + rActive + 0.5) + t * (maxDist - rActive);
      sxR = 1 + 0.16 * u; syR = 1 / Math.sqrt(sxR);
    }
    if (p < 0.10) lx -= Math.sin((p / 0.10) * Math.PI) * 1.6;
  } else {
    if (p < 0.73) {
      const u = (p - 0.50) / 0.23, t = Math.pow(u, 0.72);
      lx = (cx - rActive - 0.5) - t * (maxDist - rActive);
      sxL = 1 + 0.18 * (1 - u); syL = 1 / Math.sqrt(sxL);
    } else if (p < 0.79) {
      const u = (p - 0.73) / 0.06, sq = Math.sin(u * Math.PI);
      lx = cx - maxDist - sq * 1.4; sxL = 1 - 0.38 * sq; syL = 1 + 0.34 * sq;
    } else {
      const u = (p - 0.79) / 0.21, t = 1 - Math.pow(u, 1.55);
      lx = (cx - rActive - 0.5) - t * (maxDist - rActive);
      sxL = 1 + 0.16 * u; syL = 1 / Math.sqrt(sxL);
    }
    if (p < 0.60) rx += Math.sin(((p - 0.50) / 0.10) * Math.PI) * 1.6;
  }

  const idleDotX = x + 18;
  const emberX = idleDotX + (lx - idleDotX) * blend;
  const emberR = rIdle * (1 - blend) + rActive * blend;
  const emberSx = 1 + (sxL - 1) * blend, emberSy = 1 + (syL - 1) * blend;

  // ripples
  if (blend > 0.1) {
    if (S.centerImpact > 0.02) {
      const prog = 1 - S.centerImpact;
      ctx.save(); ctx.strokeStyle = INK; ctx.globalAlpha = S.centerImpact * blend * 0.28; ctx.lineWidth = 1.1;
      ctx.beginPath(); ctx.arc(cx, cy, 3 + prog * 9, 0, Math.PI * 2); ctx.stroke(); ctx.restore();
    }
    if (S.leftRipple > 0.02) {
      const prog = 1 - S.leftRipple;
      ctx.save(); ctx.strokeStyle = EMBER; ctx.globalAlpha = S.leftRipple * blend * 0.42; ctx.lineWidth = 1.2;
      ctx.beginPath(); ctx.arc(x + 4, cy, 5 + prog * 10, -0.9, 0.9); ctx.stroke(); ctx.restore();
    }
    if (S.rightRipple > 0.02) {
      const prog = 1 - S.rightRipple;
      ctx.save(); ctx.strokeStyle = INK; ctx.globalAlpha = S.rightRipple * blend * 0.34; ctx.lineWidth = 1.2;
      ctx.beginPath(); ctx.arc(x + w - 4, cy, 5 + prog * 10, Math.PI - 0.9, Math.PI + 0.9); ctx.stroke(); ctx.restore();
    }
  }

  if (blend > 0.03) marble(rx, cy, rActive * Math.min(1, blend * 1.15), sxR, syR, INK, blend);
  marble(emberX, cy, emberR, emberSx, emberSy, EMBER, 1);
}

export const AmbientIsland = {
  setLoading(loading) {
    if (isLoading === loading) return;
    if (pendingExitTimeout) { clearTimeout(pendingExitTimeout); pendingExitTimeout = null; }

    if (loading) {
      isLoading = true;
      loadStartTime = Date.now();
      S.clock = 0; S.lastPhase = 0;
      start();
    } else {
      const elapsed = Date.now() - loadStartTime;
      if (elapsed < MIN_DISPLAY_MS) {
        pendingExitTimeout = setTimeout(() => this._stopLoading(), MIN_DISPLAY_MS - elapsed);
      } else {
        this._stopLoading();
      }
    }
  },

  _stopLoading() {
    isLoading = false;
    start();
  }
};