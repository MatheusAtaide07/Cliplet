import Foundation

/// Where the local data lives, laid out like `$XDG_DATA_HOME/cliplet` on Linux:
///
///     <data dir>/cliplet.db
///     <data dir>/media/<entry id>.<ext>
///
/// On iOS the data dir is `cliplet/` in the App Group container, which the app, the action
/// extension (and later the keyboard) share. The Mac app isn't sandboxed and shares it with
/// nothing, so there it is `~/Library/Application Support/Cliplet`.
public enum Paths {
    public static let appGroup = "group.com.matheusataide.cliplet"
    public static let dbFile = "cliplet.db"
    /// `entries.file_path` is relative to the data dir and always starts with this folder.
    public static let mediaDir = "media"

    /// The data folder, created if missing.
    public static func dataDir() throws -> URL {
        #if os(macOS)
        let dir = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Cliplet", isDirectory: true)
        #else
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        else { throw ClipletError.noAppGroup }
        let dir = container.appendingPathComponent("cliplet", isDirectory: true)
        #endif
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func dbURL(in dataDir: URL) -> URL {
        dataDir.appendingPathComponent(dbFile, isDirectory: false)
    }

    /// `media/<something>` with only plain components (no `..`, `.`, empty parts or leading `/`),
    /// so a bad `file_path` row can't make the app read or delete other files.
    /// Same rule as `is_media_path` in clipletLinux/crates/core/src/retention.rs.
    public static func isMediaPath(_ rel: String) -> Bool {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == Substring(mediaDir) else { return false }
        return parts.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// `dataDir/rel`, only for paths inside `media/`.
    public static func mediaURL(_ rel: String, in dataDir: URL) -> URL? {
        isMediaPath(rel) ? dataDir.appendingPathComponent(rel, isDirectory: false) : nil
    }
}

public enum ClipletError: LocalizedError {
    case noAppGroup
    case schemaMissing
    case noContent
    case unreadableText
    case invalidMediaPath
    case noCurrentDevice

    public var errorDescription: String? {
        switch self {
        case .noAppGroup: "The shared App Group container is missing. Check the App Group entitlement."
        case .schemaMissing: "schema.sql is missing from the ClipletKit bundle."
        case .noContent: "There was nothing to save."
        case .unreadableText: "The app shared text in a format Cliplet can't read."
        case .invalidMediaPath: "This entry points outside the media folder."
        case .noCurrentDevice: "This device is missing from the database."
        }
    }
}

/// Current time in epoch milliseconds, the unit every timestamp column uses.
public func nowMs() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
}
