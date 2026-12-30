import React from "react";
import ReactDOM from "react-dom/client";
import App from "./App";
import { applyTheme, followSystemTheme } from "./theme";

// Before the first render, so the window never shows the wrong theme.
applyTheme();
followSystemTheme();

// `docked=1`: a full-screen transparent overlay with the panel on its right edge; otherwise a
// floating window that the panel fills.
const docked = new URLSearchParams(location.search).get("docked") === "1";
document.documentElement.classList.toggle("floating", !docked);

ReactDOM.createRoot(document.getElementById("root")).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>,
);
