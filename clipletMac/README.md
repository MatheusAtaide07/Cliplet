# Cliplet for Mac

A native SwiftUI app on the same [`ClipletKit`](../ClipletKit) as the iPhone app: storage, search,
boards and cloud sync are shared. It is meant to be a direct download, so it isn't sandboxed.

- **Capture**: what you copy in any app is saved by itself, also with the panel closed. Files over
  200 MB and folders are left out.
- **Passwords**: what an app marks as private, the way password managers do
  ([nspasteboard.org](https://nspasteboard.org)), is never read. An app that doesn't mark it can't be told apart.
- **Panel**: ⇧⌘V in any app, or the paperclip in the menu bar, brings up a Liquid Glass panel from the
  bottom of the screen (a blurred one before macOS 26). Click an entry to copy it; the app you were in
  stays in front, ready to paste into. Right-click one to put it in boards, send it to the cloud or delete
  it. The button in its corner opens it in full, to read and select; Esc goes back. Esc or a click
  outside closes the panel. Apps that use ⇧⌘V themselves don't get it while Cliplet is open.
- **Several at once**: ⌘-click entries, or the check mark next to the settings. They get numbers, and
  **Copy** (or Return) puts them on the clipboard in that order: texts as one text, a line each, and
  images and files as files. Both together are rich text, so an app that takes only plain text gets
  only the texts. **Delete** deletes them all. Searching meanwhile keeps the selection.
- **Boards**: at the top of the panel, with **+** for a new one. The **…** next to the one you are
  in, or a right-click on any, edits or deletes it.
- **Search**: the magnifying glass opens the search and the filters by type, date and device. Closing it clears them.
- **Menu bar**: right-click the paperclip to pause capturing, open the settings or quit.
- **Deleting** can be undone for five seconds, with the button or ⌘Z.
- **Settings**: the gear button. Theme (this Mac only), after how long unused entries are deleted (never the ones
  in a board or in the cloud), opening at login, which then starts without the panel, and the cloud.
- **Cloud sync**: **Settings → Cloud sync**, with your own Supabase project, as on the
  [iPhone](../clipletIOS/README.md#cloud-sync-supabase). For a new project, **Copy setup SQL** there and
  run it in Supabase's SQL Editor. The key is kept in the Keychain. A copied `sb_secret_…` key is not captured.
  **Connect a phone** there shows a code that connects Cliplet on an iPhone to the same project, after
  asking for Touch ID or the Mac's password. It holds the secret key, so don't share it.

macOS asks before an app reads what others copied. After the first time it asks, choose to always
allow Cliplet in **System Settings → Privacy & Security**. It also asks once before reading files
copied from the Desktop, Documents or Downloads folders.

The history is in `~/Library/Application Support/Cliplet` (`cliplet.db` and `media/`), with the
same schema as the iOS and Linux apps.

## Building

Needs Xcode 16 or newer and XcodeGen (`brew install xcodegen`). Runs on macOS 14 or newer.

```sh
cd clipletMac
xcodegen
open ClipletMac.xcodeproj
```

It builds without an Apple Developer team, signed to run on this Mac only. macOS then sees every build
as a new app, and may ask again for the clipboard, for files, and for the key in the Keychain. To give it to others it
needs a Developer ID signature and Apple's notarization; put the team in `Config/Local.xcconfig`:

```
DEVELOPMENT_TEAM = ABCDE12345
```
