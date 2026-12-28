# Cliplet for Mac

A native SwiftUI app on the same [`ClipletKit`](../ClipletKit) as the iPhone app: storage, search,
boards and cloud sync are shared. It is meant to be a direct download, so it isn't sandboxed.

So far it opens its database and shows the history, with search. Next: capturing what you copy,
the menu bar icon, the quick panel and cloud sync.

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
