import React from "react";
import ReactDOM from "react-dom/client";
import { getCurrentWindow } from "@tauri-apps/api/window";
import App from "./App";
import QuickPanel from "./components/QuickPanel";
import { applyTheme, followSystemTheme } from "./theme";

// Before the first render, so the window never shows the wrong theme.
applyTheme();
followSystemTheme();

// `cliplet --quick` opens a window labelled "quick" that shows only the last-5 panel.
// `docked=1`: a full-screen transparent layer-shell overlay; otherwise a small floating window.
const quick = getCurrentWindow().label === "quick";
if (quick) {
  const docked = new URLSearchParams(location.search).get("docked") === "1";
  document.documentElement.classList.add("quick", docked ? "quick-docked" : "quick-floating");
}

ReactDOM.createRoot(document.getElementById("root")).render(
  <React.StrictMode>{quick ? <QuickPanel /> : <App />}</React.StrictMode>,
);
