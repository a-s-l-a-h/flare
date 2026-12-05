import "./ambient-island.css";

// Top-right flush neon spinner island. Full-viewport, non-interactive canvas.
// Idle: hidden. Loading: slides out flush from the right edge and spins.
// Boot: centered pill -> right edge -> up to the dock -> tucks away.
// API: setLoading(bool), setupInitialHeroState(), flyToTop().
const ACTIVE_W = 46, ACTIVE_H = 34, CENTER_W = 44, IDLE_W = 24, IDLE_H = 26;
const DOCK_GAP = 8;
const MIN_DISPLAY_MS = 600;
const NEON = "0, 225, 255";

let canvas = null, ctx = null;
let viewW = 0, viewH = 0, safeTop = 0;

let isLoading = false, wantLoading = false;
let heroCentered = false, flyRequested = false;
let loadStartTime = 0, pendingExitTimeout = null;
let boot = "none", bootTimer = 0;           // none | center | to-right | snap | to-top | hold

let placed = false;
let emerge = 0, velEmerge = 0;
let capLeftX = 0, capCy = 0, capW = IDLE_W, capH = IDLE_H;
let flush = 1, spinClock = 0, activeBlend = 0, visAlpha = 0;

let running = false, lastTime = 0;

function readSafeTop() {
  try {
    const probe = document.createElement("div");
    probe.style.cssText = "position:fixed;top:0;left:0;padding-top:env(safe-area-inset-top,0px);visibility:hidden;pointer-events:none;";
    document.body.appendChild(probe);
    const v = parseFloat(getComputedStyle(probe).paddingTop) || 0;
    probe.remove();
    return v;
  } catch (e) { return 0; }
}

function resize() {
  if (!canvas) return;
  const dpr = Math.min(window.devicePixelRatio || 1, 3);
  viewW = window.innerWidth;
  viewH = window.innerHeight;
  canvas.width = Math.round(viewW * dpr);
  canvas.height = Math.round(viewH * dpr);
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
}

function init() {
  if (canvas) return true;
  canvas = document.getElementById("flare-ambient-island");
  if (!canvas || !canvas.getContext) { canvas = null; return false; }
  ctx = canvas.getContext("2d");
  safeTop = readSafeTop();
  resize();
  window.addEventListener("resize", resize);
  return true;
}
if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
else init();

const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
const easeOutCubic = t => 1 - Math.pow(1 - t, 3);
const easeInOutCubic = t => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);

function isBusy() {
  return boot !== "none" || isLoading || emerge > 0.02 || Math.abs(velEmerge) > 0.05 || activeBlend > 0.01;
}

function start() {
  if (running || !init()) return;
  running = true;
  lastTime = 0;
  requestAnimationFrame(frame);
}

function frame(now) {
  const dt = lastTime ? Math.min((now - lastTime) / 1000, 0.05) : 1 / 60;
  lastTime = now;
  step(dt);
  draw(now / 1000);
  if (isBusy()) requestAnimationFrame(frame);
  else { running = false; draw(now / 1000); }
}

function step(dt) {
  const dockY = safeTop + DOCK_GAP + ACTIVE_H / 2;
  const centerLeftX = viewW / 2 - CENTER_W / 2;
  const flushLeftX = viewW - ACTIVE_W;
  const midY = viewH / 2;

  if (!placed) { capLeftX = viewW + 20; capCy = dockY; placed = true; }

  if (boot !== "none") {
    bootTimer += dt; spinClock += dt;
    emerge = 1; velEmerge = 0; visAlpha = 1;

    if (boot === "center") {
      capLeftX = centerLeftX; capCy = midY; capW = CENTER_W; capH = ACTIVE_H; flush = 0;
      if (flyRequested && bootTimer >= 0.95) { boot = "to-right"; bootTimer = 0; }
    } else if (boot === "to-right") {
      const u = Math.min(1, bootTimer / 0.42), e = easeOutCubic(u);
      capLeftX = centerLeftX + (flushLeftX - centerLeftX) * e;
      capCy = midY;
      capW = CENTER_W + (ACTIVE_W - CENTER_W) * e;
      capH = ACTIVE_H;
      flush = Math.max(0, (e - 0.45) / 0.55);
      if (u >= 1) { boot = "snap"; bootTimer = 0; }
    } else if (boot === "snap") {
      capLeftX = flushLeftX; capCy = midY; capW = ACTIVE_W; capH = ACTIVE_H; flush = 1;
      if (bootTimer >= 0.11) { boot = "to-top"; bootTimer = 0; }
    } else if (boot === "to-top") {
      const u = Math.min(1, bootTimer / 0.46), e = easeInOutCubic(u);
      capLeftX = flushLeftX;
      capCy = midY + (dockY - midY) * e;
      capW = ACTIVE_W; capH = ACTIVE_H; flush = 1;
      if (u >= 1) { boot = "hold"; bootTimer = 0; }
    } else if (boot === "hold") {
      capLeftX = flushLeftX; capCy = dockY; capW = ACTIVE_W; capH = ACTIVE_H; flush = 1;
      if (bootTimer >= 0.35) {
        boot = "none"; flyRequested = false;
        isLoading = wantLoading;
        if (isLoading) loadStartTime = Date.now();
      }
    }
    activeBlend += (1 - activeBlend) * Math.min(1, dt * 18);
    return;
  }

  const target = isLoading ? 1 : 0;
  const stiff = target === 1 ? 195 : 175;
  const damp = target === 1 ? 19 : 22;
  velEmerge = (velEmerge + (target - emerge) * stiff * dt) * Math.exp(-damp * dt);
  emerge += velEmerge * dt;

  if (isLoading || emerge > 0.08) spinClock += dt;

  const ce = clamp(emerge, 0, 1.12);
  const tW = IDLE_W + (ACTIVE_W - IDLE_W) * ce;
  const tH = IDLE_H + (ACTIVE_H - IDLE_H) * ce;
  const hiddenLeftX = viewW + 20;
  const tLeft = hiddenLeftX + (flushLeftX - hiddenLeftX) * emerge;

  capW += (tW - capW) * Math.min(1, dt * 22);
  capH += (tH - capH) * Math.min(1, dt * 22);
  capLeftX += (tLeft - capLeftX) * Math.min(1, dt * 26);
  capCy += (dockY - capCy) * Math.min(1, dt * 22);
  flush = 1;

  visAlpha = clamp((emerge - 0.08) / 0.28, 0, 1);
  const tb = emerge < 0.22 ? 0 : Math.min(1, (emerge - 0.22) / 0.45);
  activeBlend += (tb - activeBlend) * Math.min(1, dt * 16);
}

function traceMorphCapsule(x, y, w, h, fl) {
  const rL = Math.min(w, h) / 2;
  const rR = rL * (1 - fl);
  const rightX = fl > 0.05 ? Math.max(x + w, x + w + fl * 4) : x + w;
  ctx.beginPath();
  ctx.moveTo(x + rL, y);
  if (rR < 0.5) {
    ctx.lineTo(rightX, y);
    ctx.lineTo(rightX, y + h);
  } else {
    ctx.lineTo(rightX - rR, y);
    ctx.arcTo(rightX, y, rightX, y + rR, rR);
    ctx.lineTo(rightX, y + h - rR);
    ctx.arcTo(rightX, y + h, rightX - rR, y + h, rR);
  }
  ctx.lineTo(x + rL, y + h);
  ctx.arcTo(x, y + h, x, y + h - rL, rL);
  ctx.arcTo(x, y, x + rL, y, rL);
  ctx.closePath();
}

function draw(t) {
  if (!ctx) return;
  ctx.save();
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  ctx.restore();
  if (visAlpha <= 0.004) return;

  const x = capLeftX, y = capCy - capH / 2;

  ctx.save();
  ctx.globalAlpha = visAlpha;
  ctx.shadowColor = "rgba(0,0,0,0.42)";
  ctx.shadowBlur = 16;
  ctx.shadowOffsetY = 5;

  traceMorphCapsule(x, y, capW, capH, flush);
  ctx.fillStyle = "rgba(22,22,29,0.96)";
  ctx.fill();

  ctx.shadowColor = "transparent";
  ctx.lineWidth = 1;
  ctx.strokeStyle = "rgba(255,255,255,0.14)";
  if (flush > 0.95) {
    const r = capH / 2;
    const rightEdge = Math.max(viewW + 4, x + capW);
    ctx.beginPath();
    ctx.moveTo(rightEdge, y);
    ctx.lineTo(x + r, y);
    ctx.arcTo(x, y, x, y + r, r);
    ctx.arcTo(x, y + capH, x + r, y + capH, r);
    ctx.lineTo(rightEdge, y + capH);
    ctx.stroke();
  } else {
    ctx.stroke();
  }

  if (activeBlend > 0.01) {
    traceMorphCapsule(x, y, capW, capH, flush);
    ctx.clip();
    const centerOrbX = x + capW / 2;
    const flushOrbX = x + Math.min(capW * 0.44, capH * 0.56);
    drawNeonSpinner(centerOrbX + (flushOrbX - centerOrbX) * flush, capCy, t);
  }
  ctx.restore();
}

function drawNeonSpinner(cx, cy, t) {
  const pulse = 0.5 + 0.5 * Math.sin(t * 4.2);
  const a = activeBlend;

  const glow = ctx.createRadialGradient(cx, cy, 1, cx, cy, 13.5);
  glow.addColorStop(0, `rgba(${NEON}, ${(0.34 + 0.10 * pulse) * a})`);
  glow.addColorStop(0.55, `rgba(${NEON}, ${0.11 * a})`);
  glow.addColorStop(1, `rgba(${NEON}, 0)`);
  ctx.fillStyle = glow;
  ctx.beginPath(); ctx.arc(cx, cy, 13.5, 0, Math.PI * 2); ctx.fill();

  const spinR = 8.6;
  ctx.strokeStyle = `rgba(${NEON}, ${0.16 * a})`;
  ctx.lineWidth = 1.8;
  ctx.beginPath(); ctx.arc(cx, cy, spinR, 0, Math.PI * 2); ctx.stroke();

  const startAngle = spinClock * 5.2;
  ctx.strokeStyle = `rgba(${NEON}, ${(0.95 * a).toFixed(3)})`;
  ctx.lineWidth = 1.9;
  ctx.lineCap = "round";
  ctx.beginPath(); ctx.arc(cx, cy, spinR, startAngle, startAngle + Math.PI * 0.92); ctx.stroke();

  const orbR = 3.6 + pulse * 0.35;
  ctx.fillStyle = `rgba(${NEON}, ${a})`;
  ctx.beginPath(); ctx.arc(cx, cy, orbR, 0, Math.PI * 2); ctx.fill();
  ctx.fillStyle = `rgba(255,255,255,${0.72 * a})`;
  ctx.beginPath(); ctx.arc(cx, cy, orbR * 0.42, 0, Math.PI * 2); ctx.fill();
}

export const AmbientIsland = {
  /** Boot: centered pill until flyToTop(). */
  setupInitialHeroState() {
    if (!init()) { setTimeout(() => this.setupInitialHeroState(), 50); return; }
    if (pendingExitTimeout) { clearTimeout(pendingExitTimeout); pendingExitTimeout = null; }
    heroCentered = true; flyRequested = false;
    boot = "center"; bootTimer = 0;
    wantLoading = false; isLoading = false;
    emerge = 1; velEmerge = 0; spinClock = 0; flush = 0;
    placed = true;
    capW = CENTER_W; capH = ACTIVE_H;
    capLeftX = viewW / 2 - CENTER_W / 2;
    capCy = viewH / 2;
    start();
  },

  /** Content ready: right edge -> flush -> up to the dock -> tuck away. */
  flyToTop() {
    if (!heroCentered) return;
    heroCentered = false;
    flyRequested = true;
    start();
  },

  setLoading(loading) {
    if (boot !== "none") { wantLoading = loading; return; }
    if (isLoading === loading) return;
    if (pendingExitTimeout) { clearTimeout(pendingExitTimeout); pendingExitTimeout = null; }

    if (loading) {
      isLoading = true;
      loadStartTime = Date.now();
      spinClock = 0;
      start();
    } else {
      const elapsed = Date.now() - loadStartTime;
      if (elapsed < MIN_DISPLAY_MS) {
        pendingExitTimeout = setTimeout(() => { isLoading = false; pendingExitTimeout = null; start(); }, MIN_DISPLAY_MS - elapsed);
      } else {
        isLoading = false;
        start();
      }
    }
  }
};