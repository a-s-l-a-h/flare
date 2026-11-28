// ═══════════════════════════════════════════════════════════════
//  flare-screen-cache.js
//
//  Cache of STATIC screen templates keyed by screen name:
//  { hash, layout, variables }. NEVER holds "state" (live user values).
//
//  L1: in-RAM Map.  L2: localStorage (write-through), so it survives
//  tab close / browser restart.
//
//  SAFETY:
//  - Cached layout is only RENDERED after the server confirms the hash on a
//    live, authenticated join (see _handleInit). Stored data alone is never shown.
//  - Hash + layout + variables are one localStorage value => always consistent.
//  - Any storage problem (quota, private mode, corrupt JSON) = plain cache MISS.
//  - Stored as a JSON string and re-parsed on every get(), so DivKit can
//    never mutate a cached copy.
//  - The hash is an opaque string from the server; the client never hashes.
// ═══════════════════════════════════════════════════════════════

const PREFIX = "flare_screen_cache:v1:";
const mem = new Map(); // screen -> { hash, json }

function readDisk(screen) {
  try {
    const raw = localStorage.getItem(PREFIX + screen);
    if (!raw) return null;
    const o = JSON.parse(raw);
    if (!o || !o.hash || !o.json) { removeDisk(screen); return null; }
    return { hash: o.hash, json: o.json };
  } catch (e) {
    removeDisk(screen);
    return null;
  }
}

function writeDisk(screen, entry) {
  try {
    localStorage.setItem(PREFIX + screen, JSON.stringify(entry));
  } catch (e) {
    // Quota / private mode: RAM copy still works for this session.
    console.warn("[FlareScreenCache] localStorage write skipped:", e);
  }
}

function removeDisk(screen) {
  try { localStorage.removeItem(PREFIX + screen); } catch (e) {}
}

function load(screen) {
  if (!screen) return null;
  if (mem.has(screen)) return mem.get(screen);
  const d = readDisk(screen);
  if (d) mem.set(screen, d);
  return d;
}

export const FlareScreenCache = {
  /** Hash we currently hold for this screen, or null. */
  getHash(screen) {
    const e = load(screen);
    return e ? e.hash : null;
  },

  /** Fresh independent copy { hash, layout, variables }, or null. */
  get(screen) {
    const e = load(screen);
    if (!e) return null;
    try {
      const p = JSON.parse(e.json);
      return { hash: e.hash, layout: p.layout, variables: p.variables || [] };
    } catch (err) {
      this.invalidate(screen);
      return null;
    }
  },

  put(screen, hash, layout, variables) {
    if (!screen || !hash || !layout) return;
    try {
      const entry = { hash, json: JSON.stringify({ layout, variables: variables || [] }) };
      mem.set(screen, entry);
      writeDisk(screen, entry);
    } catch (err) {
      console.warn("[FlareScreenCache] could not cache", screen, err);
    }
  },

  invalidate(screen) {
    if (!screen) return;
    mem.delete(screen);
    removeDisk(screen);
  },

  /** Optional: wipe everything (e.g. call on logout). */
  clearAll() {
    mem.clear();
    try {
      Object.keys(localStorage)
        .filter(k => k.startsWith(PREFIX))
        .forEach(k => localStorage.removeItem(k));
    } catch (e) {}
  }
};