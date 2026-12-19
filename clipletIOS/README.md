# Cliplet for iOS

iOS doesn't let apps watch the clipboard, so content gets into the history in two ways:

- **"Copy to clipboard history"** in the share sheet (an Action extension). Share text, a link, a
  color code, photos or files from any app and pick it from the list of actions.
- **The Paste button** in the app (the system `PasteButton`, so iOS shows no permission prompt).

Tap an entry to put it back on the clipboard; swipe to delete it.

Not yet: password copying, the Cliplet keyboard, boards/filters/search and cloud sync.

## Same database as the Linux app

The history is a local SQLite file built from the **same schema** as clipletLinux:
`ClipletKit/Sources/ClipletKit/Resources/schema.sql` is an exact copy of
`../clipletLinux/crates/core/schema.sql` (a test fails if they drift). It follows the same rules as
the Linux app:

- The same tables and the same `user_version` migration.
- Ids are lowercase UUIDv7.
- `content_hash` is the SHA-256 of the content, for dedup.
- `kind` detection is a port of `classify.rs`.
- Content up to `inline_max_bytes` goes in `text_content`; anything bigger goes in `media/<id>.<ext>`.
- Every entry starts `local_only` (nothing is uploaded).

iOS-specific values:

| Column | Value on iOS |
| --- | --- |
| `devices.platform` | `ios`, or `ipados` on iPad |
| `entries.source` | `share_sheet` (the action) or `clipboard` (the Paste button) |

The database and media live in the App Group container `group.com.matheusataide.cliplet`, in a
`cliplet/` folder laid out like `~/.local/share/cliplet` on Linux:

```
<App Group container>/cliplet/cliplet.db
<App Group container>/cliplet/media/<entry id>.<ext>
```

## Layout

```
project.yml            XcodeGen spec (the .xcodeproj is generated, not committed)
Config/                Base.xcconfig (+ your Local.xcconfig with the signing team)
ClipletKit/            Swift package shared by the app and the extension (GRDB)
  Sources/ClipletKit/  Database, Store (capture + dedup), Classify, Capture (share/paste), ...
  Tests/               swift test
App/                   SwiftUI app: history list, Paste button
CopyToHistory/         The "Copy to clipboard history" Action extension
```

## Building (on a Mac)

Requirements:
- Xcode 16 or newer, because GRDB 7 needs Swift 6 tools.
- XcodeGen: `brew install xcodegen`.

1. Set your signing team. Find your Team ID at developer.apple.com → Membership. Then run:

   ```sh
   echo 'DEVELOPMENT_TEAM = ABCDE12345' > Config/Local.xcconfig
   ```

2. Generate and open the project:

   ```sh
   cd clipletIOS
   xcodegen
   open Cliplet.xcodeproj
   ```

3. Register the App Group. With automatic signing, Xcode registers both bundle ids and the
   `group.com.matheusataide.cliplet` App Group the first time you build for a device. If it
   doesn't, add the group by hand in Signing & Capabilities for **both** targets.
4. Run the **Cliplet** scheme on an iOS 17+ simulator or device.

If you change the bundle id, change it in three places:
- `project.yml`
- both `.entitlements` files
- `Paths.appGroup`, `ChangeSignal.darwinName`

### Tests

```sh
cd clipletIOS/ClipletKit
swift test
```

The tests cover:
- the `classify.rs` cases, ported 1:1;
- the Linux SHA-256 vector;
- dedup (a duplicate is touched, not inserted again);
- large text going to a file;
- media-path guards;
- retention;
- the schema: migration, WAL, FTS5 without diacritics, and byte equality with the Linux `schema.sql`.

## Trying it

1. In Safari, share a page → **Copy to clipboard history** → a `link` entry.
2. In Notes, share some text → `text`. Share a line that is only `#ff5733` → `color` with a swatch.
3. In Photos, share two photos → two `image` entries with thumbnails. In Files, share a PDF → `file`.
4. Share the same text again → it isn't duplicated, it moves to the top.
5. Copy something anywhere, open Cliplet, tap **Paste** → a new entry (`source = clipboard`).
6. Tap an entry and paste it in another app.

To inspect the simulator's database:

```sh
cd "$(xcrun simctl get_app_container booted com.matheusataide.cliplet groups | awk '/cliplet/{print $2}')"
sqlite3 cliplet/cliplet.db "SELECT kind, source, preview_text FROM entries ORDER BY last_used_at DESC"
```

## How it works

- **Capture order.** It follows the Linux daemon (`crates/daemon/src/capture.rs`). Each shared item is
  read in this order:
  1. images and files: one entry each;
  2. otherwise a web URL;
  3. otherwise text;
  4. otherwise anything else, saved as `unknown`.

  Files are streamed into `media/` while being hashed, so large videos stay within the extension's
  memory limit.
- **Two processes.** The app and the extension can both write.
  - Every check-then-insert runs in an `IMMEDIATE` transaction, with a 5 s busy timeout.
  - The extension opens the database, saves, and closes it before it finishes.
  - The app releases its SQLite locks when it goes to the background (GRDB suspension). Otherwise
    iOS kills an app that is suspended while holding a lock in a shared container (0xdead10cc).
  - After saving, the extension posts a Darwin notification, and a running app reloads its list.
- **Gap.** `lab()`, `lch()`, `oklab()` and `oklch()` colors are classified as text on iOS. On Linux
  they are colors.
