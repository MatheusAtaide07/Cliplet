import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#else
import AppKit // RTF, in the tests on a Mac
#endif

/// What a capture saved, for the confirmation message.
public struct CaptureResult: Sendable, Equatable {
    public var saved = 0
    public var duplicates = 0
    public var failures: [String] = []

    public init() {}

    public var nothingFound: Bool { saved == 0 && duplicates == 0 && failures.isEmpty }

    /// "Saved 2 items", "Already in your history", … for the extension and the app.
    public var message: String {
        switch (saved, duplicates) {
        case (0, 0): failures.isEmpty ? "Nothing to save" : "Couldn't save it"
        case (0, _): "Already in your history — moved to the top"
        case (1, 0): "Saved to Cliplet"
        case (_, 0): "Saved \(saved) items to Cliplet"
        default: "Saved \(saved), \(duplicates) already in your history"
        }
    }
}

/// Turns shared or pasted content (`NSItemProvider`s) into history entries. Used by the
/// "Copy to clipboard history" action extension and by the app's Paste button.
///
/// For each group of providers (one `NSExtensionItem`, or one paste), the order follows the
/// Linux daemon (crates/daemon/src/capture.rs):
/// 1. images and files → one image/file entry each;
/// 2. otherwise a web URL → a link (the page title Safari adds is not saved);
/// 3. otherwise text → text, color or link;
/// 4. otherwise any other type → an `unknown` entry.
public struct Capture {
    public let store: Store
    public let source: ClipletDatabase.Source

    public init(store: Store, source: ClipletDatabase.Source) {
        self.store = store
        self.source = source
    }

    /// Types the Paste button accepts.
    public static let pasteTypes: [UTType] = [.image, .movie, .audio, .pdf, .fileURL, .url, .text, .data]

    /// Everything shared through the extension.
    public func ingest(extensionItems: [NSExtensionItem]) async -> CaptureResult {
        var result = CaptureResult()
        for item in extensionItems {
            let providers = item.attachments ?? []
            if providers.isEmpty {
                // Some apps share text only as the item's content text.
                if let text = item.attributedContentText?.string {
                    save({ try store.textItem(text).map { [$0] } ?? [] }, into: &result)
                }
                continue
            }
            await ingest(group: providers, into: &result)
        }
        return result
    }

    /// One paste (all the items on the clipboard).
    public func ingest(providers: [NSItemProvider]) async -> CaptureResult {
        var result = CaptureResult()
        await ingest(group: providers, into: &result)
        return result
    }

    private func ingest(group providers: [NSItemProvider], into result: inout CaptureResult) async {
        let fileLike = providers.compactMap { p in Self.filePlan(for: p).map { (p, $0) } }
        if !fileLike.isEmpty {
            for (provider, plan) in fileLike {
                do {
                    let item = try await fileItem(provider, plan)
                    try save(item: item, into: &result)
                } catch {
                    result.failures.append(error.localizedDescription)
                }
            }
            return
        }

        if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            do {
                let url = try await loadURL(from: p)
                if url.isFileURL {
                    let item = try await fileItem(p, .fileURL)
                    try save(item: item, into: &result)
                } else {
                    save({ try store.textItem(url.absoluteString).map { [$0] } ?? [] }, into: &result)
                }
                return
            } catch {
                // Fall through to text: some providers say "URL" but only give a string.
            }
        }

        if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.text.identifier) }) {
            do {
                let text = try await loadText(from: p)
                save({ try store.textItem(text).map { [$0] } ?? [] }, into: &result)
            } catch {
                result.failures.append(error.localizedDescription)
            }
            return
        }

        if let p = providers.first, let type = p.registeredTypeIdentifiers.first {
            do {
                let item = try await fileItem(p, .data(type), kind: .unknown)
                try save(item: item, into: &result)
            } catch {
                result.failures.append(error.localizedDescription)
            }
        }
    }

    private func save(_ make: () throws -> [Item], into result: inout CaptureResult) {
        do {
            for item in try make() { try save(item: item, into: &result) }
        } catch {
            result.failures.append(error.localizedDescription)
        }
    }

    private func save(item: Item, into result: inout CaptureResult) throws {
        switch try store.ingest(item, source: source) {
        case .new: result.saved += 1
        case .duplicate: result.duplicates += 1
        }
    }

    // MARK: - Images and files

    enum FilePlan: Equatable {
        /// An image type, best first.
        case image(String)
        /// A file reference (Files app).
        case fileURL
        /// Some other content type that isn't text or a URL (PDF, video, zip…).
        case data(String)
    }

    static func filePlan(for p: NSItemProvider) -> FilePlan? {
        let types = p.registeredTypeIdentifiers.compactMap { UTType($0) }
        if let image = types.first(where: { $0.conforms(to: .image) }) {
            return .image(image.identifier)
        }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return .fileURL
        }
        let isTextOrURL = p.hasItemConformingToTypeIdentifier(UTType.text.identifier)
            || p.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        if !isTextOrURL, let data = types.first(where: { $0.conforms(to: .data) }) {
            return .data(data.identifier)
        }
        return nil
    }

    private func fileItem(_ p: NSItemProvider, _ plan: FilePlan, kind forcedKind: Kind? = nil) async throws -> Item {
        switch plan {
        case .image(let type):
            do {
                return try await loadFile(p, type: type, kind: forcedKind)
            } catch {
                // Images held only in memory (e.g. from Markup) may have no file to hand out.
                return try await inMemoryImage(p, type: type, fallbackError: error)
            }
        case .data(let type):
            return try await loadFile(p, type: type, kind: forcedKind)
        case .fileURL:
            let url = try await loadObject(URL.self, from: p)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try makeFileItem(at: url, name: url.lastPathComponent,
                                    type: UTType(filenameExtension: url.pathExtension),
                                    kind: forcedKind)
        }
    }

    /// The provider's file for `type`, staged while it still exists (it is deleted when the
    /// completion handler returns). Streams, so big files stay within the extension's memory limit.
    private func loadFile(_ p: NSItemProvider, type: String, kind: Kind?) async throws -> Item {
        let utType = UTType(type)
        let suggested = p.suggestedName
        return try await withCheckedThrowingContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    cont.resume(throwing: error ?? ClipletError.noContent)
                    return
                }
                do {
                    // An archived image object, not an image file: `inMemoryImage` reads those.
                    if utType?.conforms(to: .image) == true, SharedData.isPropertyList(url) {
                        throw ClipletError.noContent
                    }
                    let name = Self.fileName(suggested: suggested, fallback: url.lastPathComponent,
                                             type: utType ?? UTType(filenameExtension: url.pathExtension))
                    cont.resume(returning: try makeFileItem(at: url, name: name, type: utType, kind: kind))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// An image/file item for the file at `url`, staged into `media/`.
    private func makeFileItem(at url: URL, name: String, type: UTType?, kind forcedKind: Kind?) throws -> Item {
        let nameExt = (name as NSString).pathExtension
        let type = type ?? UTType(filenameExtension: nameExt)
        let mime = type?.preferredMIMEType ?? Classify.mimeForExt(nameExt)
        let isImage = type?.conforms(to: .image) ?? Classify.isImageExt(nameExt)
        let ext = Self.ext(mime: mime, type: type, nameExt: nameExt)
        let staged = try store.stage(contentsOf: url, ext: ext)
        if staged.size == 0 { throw ClipletError.noContent }
        return Item(kind: forcedKind ?? (isImage ? .image : .file), mimeType: mime,
                    fileName: name, previewText: name, content: .file(staged))
    }

    private func inMemoryImage(_ p: NSItemProvider, type: String, fallbackError: Error) async throws -> Item {
        let data = (try? await loadData(p, type: type)) ?? Data()
        #if canImport(UIKit)
        if SharedData.isArchive(data) {
            guard let image = SharedData.unarchive(data, [UIImage.self]) as? UIImage, let png = image.pngData() else {
                throw fallbackError
            }
            return Item(kind: .image, mimeType: "image/png", fileName: nil, previewText: p.suggestedName,
                        content: .file(try store.stage(data: png, ext: "png")))
        }
        #endif
        if !data.isEmpty, !SharedData.isArchive(data) {
            let utType = UTType(type)
            let mime = utType?.preferredMIMEType ?? "application/octet-stream"
            let staged = try store.stage(data: data, ext: Self.ext(mime: mime, type: utType, nameExt: ""))
            return Item(kind: .image, mimeType: mime, fileName: nil, previewText: p.suggestedName,
                        content: .file(staged))
        }
        #if canImport(UIKit)
        if p.canLoadObject(ofClass: UIImage.self) {
            let png: Data? = try await withCheckedThrowingContinuation { cont in
                _ = p.loadObject(ofClass: UIImage.self) { object, error in
                    if let image = object as? UIImage {
                        cont.resume(returning: image.pngData())
                    } else {
                        cont.resume(throwing: error ?? ClipletError.noContent)
                    }
                }
            }
            if let png, !png.isEmpty {
                return Item(kind: .image, mimeType: "image/png", fileName: nil,
                            previewText: p.suggestedName,
                            content: .file(try store.stage(data: png, ext: "png")))
            }
        }
        #endif
        throw fallbackError
    }

    /// `suggestedName` with the type's extension added when it has none.
    static func fileName(suggested: String?, fallback: String, type: UTType?) -> String {
        guard let suggested, !suggested.isEmpty else { return fallback }
        if !(suggested as NSString).pathExtension.isEmpty { return suggested }
        if let ext = type?.preferredFilenameExtension { return "\(suggested).\(ext)" }
        return suggested
    }

    /// Extension for `media/<id>.<ext>`: the Linux table first (so `image/jpeg` → `jpg` on both
    /// platforms), then the type's own, then the file name's.
    static func ext(mime: String, type: UTType?, nameExt: String) -> String {
        let fromMime = Classify.extForMime(mime)
        if fromMime != "bin" { return fromMime }
        return Classify.storedExt(type?.preferredFilenameExtension ?? nameExt)
    }

    // MARK: - NSItemProvider async wrappers

    private func loadObject<T: _ObjectiveCBridgeable>(_: T.Type, from p: NSItemProvider) async throws -> T
    where T._ObjectiveCType: NSItemProviderReading {
        try await withCheckedThrowingContinuation { cont in
            _ = p.loadObject(ofClass: T.self) { value, error in
                if let value { cont.resume(returning: value) }
                else { cont.resume(throwing: error ?? ClipletError.noContent) }
            }
        }
    }

    private func loadData(_ p: NSItemProvider, type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            _ = p.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let data { cont.resume(returning: data) }
                else { cont.resume(throwing: error ?? ClipletError.noContent) }
            }
        }
    }

    /// The text of the provider: as a string if it can give one, else from its data.
    private func loadText(from p: NSItemProvider) async throws -> String {
        if p.canLoadObject(ofClass: String.self), let s = try? await loadObject(String.self, from: p),
           !SharedData.isArchive(Data(s.utf8)) {
            return s
        }
        let type = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .text) == true }
            ?? UTType.plainText.identifier
        let data = try await loadData(p, type: type)
        guard let text = SharedData.text(data, type: UTType(type)) else { throw ClipletError.unreadableText }
        return text
    }

    private func loadURL(from p: NSItemProvider) async throws -> URL {
        if let data = try? await loadData(p, type: UTType.url.identifier), SharedData.isArchive(data) {
            guard let text = SharedData.text(data, type: .url), let url = URL(string: text) else {
                throw ClipletError.noContent
            }
            return url
        }
        return try await loadObject(URL.self, from: p)
    }
}

/// Reads the data of an `NSItemProvider`. An app that shares an object with
/// `NSItemProvider(item:typeIdentifier:)` gives a keyed archive of that object (`bplist00…`)
/// whatever the type says, so the content has to be taken out of it.
enum SharedData {
    static func isArchive(_ data: Data) -> Bool {
        data.starts(with: Data("bplist00".utf8)) && data.range(of: Data("NSKeyedArchiver".utf8)) != nil
    }

    /// Nil when this isn't text.
    static func text(_ data: Data, type: UTType?) -> String? {
        if isArchive(data) {
            switch unarchive(data, [NSString.self, NSAttributedString.self, NSURL.self]) {
            case let s as String: return s
            case let s as NSAttributedString: return s.string
            case let u as URL: return u.absoluteString
            default: return nil
            }
        }
        if type?.conforms(to: .rtf) == true {
            return try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                           documentAttributes: nil).string
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) || type == .utf16PlainText {
            return String(data: data, encoding: .utf16)
        }
        if data.contains(0) { return nil } // binary
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    static func unarchive(_ data: Data, _ classes: [AnyClass]) -> Any? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data)
    }

    /// Whether a file starts like a binary property list, which no image does.
    static func isPropertyList(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 8)) == Data("bplist00".utf8)
    }
}
