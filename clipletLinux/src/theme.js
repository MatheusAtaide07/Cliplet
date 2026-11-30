// Light / dark theme. The choice (system, light or dark) is a per-computer preference kept in
// localStorage; "system" follows the desktop's color scheme and updates live when it changes.
// The resolved theme is written to <html data-theme="light|dark">, which App.css keys on.

const KEY = "cliplet-theme";

export const THEMES = [
  { id: "system", label: "System" },
  { id: "light", label: "Light" },
  { id: "dark", label: "Dark" },
];

const darkQuery = window.matchMedia("(prefers-color-scheme: dark)");

export function getThemePref() {
  try {
    const v = localStorage.getItem(KEY);
    return THEMES.some((t) => t.id === v) ? v : "system";
  } catch {
    return "system";
  }
}

export function applyTheme(pref = getThemePref()) {
  const dark = pref === "dark" || (pref === "system" && darkQuery.matches);
  document.documentElement.dataset.theme = dark ? "dark" : "light";
}

export function setThemePref(pref) {
  try {
    localStorage.setItem(KEY, pref);
  } catch {
    // Storage unavailable: the choice still applies until the app closes.
  }
  applyTheme(pref);
}

/** Re-applies the theme when the desktop switches between light and dark. */
export function followSystemTheme() {
  const onChange = () => {
    if (getThemePref() === "system") applyTheme("system");
  };
  darkQuery.addEventListener("change", onChange);
  return () => darkQuery.removeEventListener("change", onChange);
}
