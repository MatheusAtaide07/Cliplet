For now, linux version is only compatible with distros using wayland without
GNOME

## Build requirements

Besides the usual Tauri dependencies, the side panel needs the gtk-layer-shell library:

```sh
sudo dnf install gtk-layer-shell-devel      # Fedora
sudo apt install libgtk-layer-shell-dev     # Debian / Ubuntu
```

## The side panel and its shortcut

Cliplet is a panel along the right edge of the screen, as tall as the screen. Running `cliplet`
opens it and stays in the background; running it again opens or closes the same panel.

On KDE Plasma, set the shortcut in **Settings → General → Global shortcut** (KDE's own clipboard,
Klipper, already uses `Meta+V`). It works while Cliplet is running, so also turn on **Open at
startup** there, which writes `~/.config/autostart/cliplet.desktop`. That switch needs the built
app (`npm run tauri build`): a dev build doesn't work without its dev server.

On other desktops, bind a key to the `cliplet` command in the compositor's settings.
`packaging/cliplet.desktop` adds Cliplet to the app menu; if `cliplet` isn't on your `$PATH`, edit
its `Exec=` line to the binary's full path.

Type to search, use the arrows and Enter (or click) to copy an entry; the panel closes and you
paste with Ctrl+V as usual. `Delete` pressed twice deletes the selected entry.

To copy or delete several entries at once, use the select button next to the search box, or
Ctrl+click entries. Copied texts are joined one per line, in the order you picked them; images
and files are copied as files. If you pick both, rich text apps (documents, emails) can paste
the texts and images together; others take only the texts or only the files.

`Esc`, the shortcut
or a click outside closes the panel. **Settings → Quit Cliplet** stops it; what you last copied
from the panel then leaves the clipboard, as on Wayland the app that set it serves it.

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

To connect an iPhone, use **Settings → Data & cloud → Connect a phone** and scan the code from
Cloud sync in Cliplet for iPhone. The code holds the secret key, so it asks for your password first
and goes away after a minute. The deb and rpm packages install `packaging/app.cliplet.policy`, which
makes the password dialog say what it is for. Without it (running from source), the dialog says
"run a program as another user" and needs an administrator; nothing is run as root. To install it:
`sudo install -m644 packaging/app.cliplet.policy /usr/share/polkit-1/actions/`.

The status in Settings says whether the last pass worked. Sync runs while Cliplet is
running, also with the panel closed: right away when you send something, then every 30 seconds. What it does:

- Entries sent from any computer appear on the others, with their boards and last use. Files up
  to 25 MB download by themselves; larger ones show **Cloud only** with a download button.
- Deleting a synced entry or board deletes it on every computer.
- The same content copied on two computers is merged into one entry.
- An entry that fails to upload or download shows the reason on hover. **Sync now** retries it.

To test against a project (it adds rows and files there):
`CLIPLET_LIVE_URL=https://... CLIPLET_LIVE_KEY=sb_secret_... cargo test -p cliplet-sync live -- --ignored`
