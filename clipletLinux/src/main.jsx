import React from "react";
import ReactDOM from "react-dom/client";
import App from "./App";
import { applyTheme, followSystemTheme } from "./theme";

// Before the first render, so the window never shows the wrong theme.
applyTheme();
followSystemTheme();

ReactDOM.createRoot(document.getElementById("root")).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>,
);
