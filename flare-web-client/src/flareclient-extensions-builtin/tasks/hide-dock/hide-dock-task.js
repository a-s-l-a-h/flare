export const HideDockTask = {
  id: "hide_dock",
  execute(_params) {
    if (window.__flareClient__) window.__flareClient__._setDockVisible(false);
  }
};