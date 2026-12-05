export const ShowDockTask = {
  id: "show_dock",
  execute(_params) {
    if (window.__flareClient__) window.__flareClient__._setDockVisible(true);
  }
};