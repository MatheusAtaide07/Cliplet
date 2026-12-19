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
