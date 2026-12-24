For now, linux version is only compatible with distros using wayland without
GNOME

## Build requirements

Besides the usual Tauri dependencies, the quick panel needs the gtk-layer-shell library:

```sh
sudo dnf install gtk-layer-shell-devel      # Fedora
sudo apt install libgtk-layer-shell-dev     # Debian / Ubuntu
```

## Quick panel shortcut (last 5 entries)

`cliplet --quick` opens a small panel on the right edge of the screen with the 5 most recently
used entries. Press `1`–`5` (or ↑/↓ and Enter, or click) to put one on the clipboard, then paste
it with Ctrl+V as usual. `Esc` or a click outside the panel closes it.

Wayland doesn't let apps register global shortcuts themselves, so bind it once in KDE:

1. Copy `packaging/cliplet-quick.desktop` to `~/.local/share/applications/`. If `cliplet` isn't
   on your `$PATH`, edit its `Exec=` line to the binary's full path, e.g.
   `Exec=/path/to/Cliplet/clipletLinux/src-tauri/target/release/cliplet --quick`.
2. System Settings → Keyboard → Shortcuts → Add New → Application → "Cliplet Quick Paste".
3. Set the shortcut to `Meta+Shift+V` (KDE's own clipboard, Klipper, already uses `Meta+V`).

After you pick an entry the panel disappears, but its process keeps running in the background
until you copy something else: on Wayland the app that set the clipboard is the one that serves
it when you paste.

## Cloud sync (Supabase)

Full setup guide, limits and troubleshooting: [docs/supabase.md](docs/supabase.md).

Entries you choose **Send to cloud** on sync with your other computers through your own
[Supabase](https://supabase.com) project, together with their boards. Nothing is uploaded
otherwise. Content is stored as is (not end-to-end encrypted), protected by the project's secret
key and HTTPS.

1. Create a Supabase project (the free plan works; its uploads are limited to 50 MB per file).
2. In Cliplet, open **Settings → Cloud sync → Show setup SQL**, copy it, and run it in the
   project's **SQL Editor**. It creates the `cliplet_*` tables and the private `cliplet-media`
   bucket. Running it again is safe. The same file is `crates/sync/setup.sql`.
3. In **Project Settings → API Keys**, copy the project URL and a **secret key** (`sb_secret_...`,
   or the legacy `service_role` key) into Settings. The key is kept in your system keyring. The
   publishable (anon) key can't reach Cliplet's tables: Row Level Security is on with no policies.

The status in Settings says whether the last pass worked. Sync runs while the main window is
open: right away when you send something, then every 30 seconds. What it does:

- Entries sent from any computer appear on the others, with their boards and last use. Files up
  to 25 MB download by themselves; larger ones show **Cloud only** with a download button.
- Deleting a synced entry or board deletes it on every computer.
- The same content copied on two computers is merged into one entry.
- An entry that fails to upload or download shows the reason on hover. **Sync now** retries it.

To test against a project (it adds rows and files there):
`CLIPLET_LIVE_URL=https://... CLIPLET_LIVE_KEY=sb_secret_... cargo test -p cliplet-sync live -- --ignored`
