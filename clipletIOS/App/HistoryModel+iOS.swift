import ClipletKit
import ClipletUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What the history needs only on iOS: the Paste button, and releasing the database in the
/// background. The database is in the App Group container, the same one the "Copy to clipboard
/// history" extension writes to.
extension HistoryModel {
    /// The system Paste button handed us the clipboard's contents.
    func paste(_ providers: [NSItemProvider]) {
        guard let store else { return }
        Task {
            let result = await Capture(store: store, source: .clipboard).ingest(providers: providers)
            reload()
            flash(result.message)
            cloud?.syncSoon() // new entries may be set to go up by themselves
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            ClipletDatabase.resume()
            reload() // pick up what the extension saved meanwhile
            cloud?.activate()
        case .background:
            finishDeleting()
            suspendWhenIdle()
        default:
            break
        }
    }

    /// Lets a running sync finish (iOS allows some seconds), then releases the database locks:
    /// iOS kills an app suspended while holding one in a shared container.
    private func suspendWhenIdle() {
        var background = UIBackgroundTaskIdentifier.invalid
        func end() {
            if cloud?.isActive != true { ClipletDatabase.suspend() }
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            background = .invalid
        }
        guard let cloud, cloud.isSyncing else {
            cloud?.deactivate()
            ClipletDatabase.suspend()
            return
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "sync") {
            MainActor.assumeIsolated { end() } // out of time: the next sync picks it up
        }
        cloud.deactivate()
        Task {
            await cloud.waitUntilIdle()
            end()
        }
    }
}

/// Writes an entry's stored content to the system clipboard: the exact stored bytes, so
/// pasting it back into Cliplet matches the existing entry instead of adding a duplicate.
enum Pasteboard {
    static func put(_ src: ClipSource, store: Store) throws {
        let pb = UIPasteboard.general
        if let text = src.textContent {
            pb.string = text
            return
        }
        guard let rel = src.filePath, let url = store.mediaURL(rel) else {
            throw ClipletError.invalidMediaPath
        }
        switch src.kind {
        case .text, .link, .color:
            // Text over inline_max_bytes, stored as a .txt file.
            pb.string = try String(contentsOf: url, encoding: .utf8)
        case .image:
            let data = try Data(contentsOf: url)
            let type = src.mimeType.flatMap { UTType(mimeType: $0) }
                ?? UTType(filenameExtension: url.pathExtension)
                ?? .data
            pb.setData(data, forPasteboardType: type.identifier)
        case .file, .unknown:
            // As a file, so apps that take attachments get it with its name.
            guard let provider = NSItemProvider(contentsOf: url) else { throw ClipletError.noContent }
            provider.suggestedName = src.fileName
            pb.setItemProviders([provider], localOnly: false, expirationDate: nil)
        }
    }
}
