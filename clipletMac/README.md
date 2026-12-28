# Cliplet for Mac

A native SwiftUI app on the same [`ClipletKit`](../ClipletKit) as the iPhone app: storage, search,
boards and cloud sync are shared. It is meant to be a direct download, so it isn't sandboxed.

- **Capture**: what you copy in any app is saved by itself, also with the window closed. Files over
  200 MB and folders are left out.
- **Passwords**: what an app marks as private, the way password managers do
  ([nspasteboard.org](https://nspasteboard.org)), is never read. An app that doesn't mark it can't be told apart.
- **Menu bar**: the paperclip opens the window, pauses capturing and quits.
- **Window**: the entries as squares, with search. Click one to copy it, right-click to delete it.

Not yet: the quick panel and its shortcut, opening at login, boards, filters and cloud sync.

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

It builds without an Apple Developer team, signed to run on this Mac only. To give it to others it
needs a Developer ID signature and Apple's notarization; put the team in `Config/Local.xcconfig`:

```
DEVELOPMENT_TEAM = ABCDE12345
```
