// One function per Rust command in src-tauri/src/lib.rs.
//
// `invoke` sends the call over Tauri's IPC bridge and returns a Promise that resolves with the
// command's return value, or rejects with the error string when the Rust side returns Err.
// Top-level argument names are camelCase here and arrive snake_case in Rust (entryId ->
// entry_id); the fields inside `query` are passed through as-is, so they stay snake_case.

import { convertFileSrc, invoke } from "@tauri-apps/api/core";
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

  copyEntry: (id) => invoke("copy_entry", { id }),
  deleteEntry: (id) => invoke("delete_entry", { id }),
  queueUpload: (id) => invoke("queue_upload", { id }),
  // Downloads the file of an entry that is only in the cloud.
  queueDownload: (id) => invoke("queue_download", { id }),

  // Quick panel (`cliplet --quick`) only. quickPick hides the panel; the process exits once
  // something else is copied. quickClose exits right away.
  quickPick: (id) => invoke("quick_pick", { id }),
  quickClose: () => invoke("quick_close"),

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
  cloudSetupSql: () => invoke("cloud_setup_sql"),

  openLink: (url) => openUrl(url),
};

/** URL the webview can load for a file in media/ (served by Tauri's asset protocol). */
export function mediaUrl(dataDir, relPath) {
  if (!dataDir || !relPath) return null;
  return convertFileSrc(`${dataDir}/${relPath}`);
}
