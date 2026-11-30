---
name: verify
description: Launch the clipletLinux Tauri app against an isolated data dir and drive its real window (clicks, typing) on the KDE Wayland session, capturing screenshots as evidence.
---

# Verify clipletLinux in its real window

No WebDriver/xdotool here. Input goes through a virtual mouse+keyboard on `/dev/uinput`
(writable by the user via ACL); screenshots via `spectacle`; window placement via a KWin script.
Screen: one 1920x1080 output, scale 1 (`kscreen-doctor -o`).

## Isolate
- Data dir is fixed to `$XDG_DATA_HOME/cliplet`, so point `XDG_DATA_HOME` at a temp dir.
  (`CLIPLET_DATA_DIR` no longer exists.) WebKit's own storage also lands in that folder.
- The cloud API key lives in the real keyring (`secret-tool search --all service cliplet`);
  there is no isolated keyring. Check it's empty first and remove any test key afterwards.
- Copy writes the real clipboard: save it (`wl-paste -n --type text/plain > before.txt`) and
  restore with `wl-copy < before.txt`.

## Launch
1. `cargo build -p cliplet` (debug build loads the UI from `http://localhost:1420`).
2. Vite must be serving on 1420: reuse a running `npm run tauri dev`, else run `npm run dev`.
   A second `tauri dev` fails on the port.
3. `XDG_DATA_HOME=$TMP/xdg ./target/debug/cliplet &` (run from `clipletLinux/`).
   To seed data, create `$TMP/xdg/cliplet/cliplet.db` from `crates/core/schema.sql`
   (+ `PRAGMA user_version=1`) before launching.

## Drive
- `mkfifo $TMP/fifo; python3 -I .claude/skills/verify/uinput_driver.py $TMP/fifo &`
  then `echo "click X Y" > $TMP/fifo`. Commands: `click X Y`, `move X Y`, `key NAME`
  (esc, enter, down, delete...), `combo ctrl a`, `type text` (letters/digits/space), `quit`.
  For slow typing, send one `type X` per write with a sleep between.
- Place the test window (several "Cliplet" windows may exist; match by pid):
  KWin script `for (const w of workspace.windowList()) if (w.pid === PID) { w.frameGeometry =
  {x:100,y:40,width:1100,height:780}; workspace.activeWindow = w; }`, loaded with
  `qdbus-qt6 org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript file name` then
  `.../Script<id> org.kde.kwin.Script.run`, then `unloadScript name`.
  With that geometry: Settings = (177,790), search box = (750,149), first row y = 315,
  row Copy button x = 1120.
- Screenshot: `spectacle -b -n -m -o shot.png`; crop with `magick in.png -crop WxH+X+Y +repage`.

## Gotchas
- The list re-renders every 2 s (polling). Regression check for dialogs: type into a dialog
  field slower than that and confirm every key lands (`Modal` must focus only on open).
- Other windows (Konsole) can come to the front mid-run; re-place before clicking if a frame
  shows the wrong window.
- Row action buttons shift right when "Send to cloud" disappears (entry no longer local).
- Exit code 143 from the background app is just the SIGTERM used to stop it.
