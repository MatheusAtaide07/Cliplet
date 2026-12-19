import ClipletKit
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The history list and the actions on it. Reads the shared database in the App Group
/// container, the same one the "Copy to clipboard history" extension writes to.
@MainActor
@Observable
final class HistoryModel {
    private(set) var entries: [EntrySummary] = []
    /// Set when the database can't be opened (e.g. the App Group entitlement is missing).
    private(set) var openError: String?
    /// A short message shown at the bottom ("Copied", "Saved to Cliplet"…).
    private(set) var banner: String?

    @ObservationIgnored private var store: Store?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    func start() {
        guard store == nil else { return }
        do {
            let store = try Store.openShared(device: .current, observesSuspension: true)
            self.store = store
            openError = nil
            try store.purgeExpired() // like the Linux app at startup
        } catch {
            openError = error.localizedDescription
        }
        reload()
    }

    func reload() {
        guard let store else { return }
        do {
            entries = try store.recentEntries()
        } catch {
            flash(error.localizedDescription)
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            ClipletDatabase.resume()
            reload() // pick up what the extension saved meanwhile
        case .background:
            ClipletDatabase.suspend()
        default:
            break
        }
    }

    func mediaURL(for entry: EntrySummary) -> URL? {
        entry.filePath.flatMap { store?.mediaURL($0) }
    }

    /// The system Paste button handed us the clipboard's contents.
    func paste(_ providers: [NSItemProvider]) {
        guard let store else { return }
        Task {
            let result = await Capture(store: store, source: .clipboard).ingest(providers: providers)
            reload()
            flash(result.message)
        }
    }

    /// Puts an entry back on the clipboard and moves it to the top (Linux's `copy_entry`).
    func copy(_ entry: EntrySummary) {
        guard let store else { return }
        do {
            guard let src = try store.clipSource(id: entry.id) else {
                flash("This entry no longer exists")
                reload()
                return
            }
            try Pasteboard.put(src, store: store)
            try store.touch(id: entry.id)
            reload()
            flash("Copied")
        } catch {
            flash(error.localizedDescription)
        }
    }

    func delete(_ entry: EntrySummary) {
        guard let store else { return }
        entries.removeAll { $0.id == entry.id }
        do {
            try store.delete(id: entry.id)
        } catch {
            flash(error.localizedDescription)
            reload()
        }
    }

    private func flash(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { banner = nil }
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
