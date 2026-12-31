// One function per Rust command in src-tauri/src/lib.rs.
//
// `invoke` sends the call over Tauri's IPC bridge and returns a Promise that resolves with the
// command's return value, or rejects with the error string when the Rust side returns Err.
// Top-level argument names are camelCase here and arrive snake_case in Rust (entryId ->
// entry_id); the fields inside `query` are passed through as-is, so they stay snake_case.

import { convertFileSrc, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { openUrl } from "@tauri-apps/plugin-opener";

export const api = {
  dbPath: () => invoke("db_path"),
  dataDir: () => invoke("data_dir"),

  /** query: { text, kind, board_id, device_id, used_from, used_to }, all optional. */
  search: (query) => invoke("search_entries", { query }),
  listDevices: () => invoke("list_devices"),

  listBoards: () => invoke("list_boards"),
  createBoard: (name, color) => invoke("create_board", { name, color }),
  updateBoard: (id, name, color) => invoke("update_board", { id, name, color }),
  deleteBoard: (id) => invoke("delete_board", { id }),
  addToBoard: (entryId, boardId) => invoke("add_to_board", { entryId, boardId }),
  removeFromBoard: (entryId, boardId) => invoke("remove_from_board", { entryId, boardId }),

  // Several texts are joined one per line, in this order; images and files become a file list.
  // Texts with images also get a rich text version with both.
  copyEntries: (ids) => invoke("copy_entries", { ids }),
  deleteEntries: (ids) => invoke("delete_entries", { ids }),
  queueUpload: (id) => invoke("queue_upload", { id }),
  // Downloads the file of an entry that is only in the cloud.
  queueDownload: (id) => invoke("queue_download", { id }),

  // The side panel (src-tauri/src/panel.rs). Hiding it keeps Cliplet running; quit stops it.
  panelVisible: () => invoke("panel_visible"),
  hidePanel: () => invoke("hide_panel"),
  quit: () => invoke("quit"),

  /** { available, enabled }: opening at login. Not available in a dev build. */
  getAutostart: () => invoke("get_autostart"),
  setAutostart: (enabled) => invoke("set_autostart", { enabled }),
  /** { supported, key }: the global shortcut, as a Qt key code (hotkey.js) or null. */
  getHotkey: () => invoke("get_hotkey"),
  // Rejects with the reason if another app uses it. null removes it.
  setHotkey: (key) => invoke("set_hotkey", { key }),

  /** Calls `onChange(true | false)` when the panel is shown or hidden. Returns a function that stops it. */
  onPanelToggle: (onChange) => {
    const stops = [
      listen("panel-shown", () => onChange(true)),
      listen("panel-hidden", () => onChange(false)),
    ];
    return () => stops.forEach((stop) => stop.then((f) => f()));
  },

  getRetentionDays: () => invoke("get_retention_days"),
  setRetentionDays: (days) => invoke("set_retention_days", { days }),

  /** Never returns the key itself: { saved, ends_with, stored_in, file_path, keyring_available, problem }. */
  cloudKeyStatus: () => invoke("cloud_key_status"),
  // allowFile: the user agreed to a private file because there is no system keyring.
  setCloudKey: (key, allowFile = false) => invoke("set_cloud_key", { key, allowFile }),
  removeCloudKey: () => invoke("remove_cloud_key"),

  /** Supabase project URL, or null. setCloudUrl resolves with the URL as saved ("" clears it). */
  getCloudUrl: () => invoke("get_cloud_url"),
  setCloudUrl: (url) => invoke("set_cloud_url", { url }),
  /**
   * { state: not_configured | syncing | idle | offline | error, message, last_report,
   *   last_sync_at, pending_uploads, pending_downloads, failed }
   */
  syncStatus: () => invoke("sync_status"),
  // Runs a pass now and retries entries whose upload or download failed.
  syncNow: () => invoke("sync_now"),
  /**
   * Asks for the user's password (the panel hides meanwhile), then resolves with the QR code that
   * connects a phone, { size, path } as SVG, or null if the user cancelled. It holds the secret key.
   */
  connectPhone: () => invoke("connect_phone"),
  cloudSetupSql: () => invoke("cloud_setup_sql"),

  openLink: (url) => openUrl(url),
};

/** URL the webview can load for a file in media/ (served by Tauri's asset protocol). */
export function mediaUrl(dataDir, relPath) {
  if (!dataDir || !relPath) return null;
  return convertFileSrc(`${dataDir}/${relPath}`);
}
