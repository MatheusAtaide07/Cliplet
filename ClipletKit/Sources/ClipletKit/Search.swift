import Foundation
import GRDB

/// What the history list asks for. Every field is optional; nil means "no filter".
/// Mirrors `SearchQuery` in clipletLinux/crates/core/src/search.rs.
public struct SearchQuery: Equatable, Sendable {
    /// Words to look for in the preview, the text and the file name (accents ignored, each word
    /// matched as a prefix, all words must match).
    public var text: String?
    public var kind: Kind?
    public var boardId: String?
    public var deviceId: String?
    /// `last_used_at` range in epoch ms: `usedFrom <= last_used_at < usedTo`.
    public var usedFrom: Int64?
    public var usedTo: Int64?

    public init(text: String? = nil, kind: Kind? = nil, boardId: String? = nil, deviceId: String? = nil,
                usedFrom: Int64? = nil, usedTo: Int64? = nil) {
        self.text = text
        self.kind = kind
        self.boardId = boardId
        self.deviceId = deviceId
        self.usedFrom = usedFrom
        self.usedTo = usedTo
    }

    /// Turns what the user typed into an FTS5 query: every word quoted (so `-`, `:` or `"` are
    /// taken literally) and matched as a prefix. Nil when there is nothing to search for.
    static func ftsQuery(_ text: String) -> String? {
        let terms = text.split(whereSeparator: \.isWhitespace)
            .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }
}

/// The five date filters of the spec, applied to `last_used_at`.
/// Mirrors `dateRange` in clipletLinux/src/format.js.
public enum DateFilter: String, CaseIterable, Identifiable, Sendable {
    case today, yesterday, thisWeek, lastWeek, last30Days

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .thisWeek: "This week"
        case .lastWeek: "Last week"
        case .last30Days: "Last 30 days"
        }
    }

    /// `[from, to)` in epoch ms, in the calendar's time zone; weeks start on Monday. Days are
    /// calendar days, not 24 h steps, so they stay right across daylight saving changes.
    public func range(now: Date = Date(), calendar: Calendar = .current) -> (from: Int64, to: Int64?) {
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, from date: Date) -> Date {
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: date) ?? date)
        }
        let monday = day(-((calendar.component(.weekday, from: today) + 5) % 7), from: today) // Sunday = 1
        func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
        switch self {
        case .today: return (ms(today), nil)
        case .yesterday: return (ms(day(-1, from: today)), ms(today))
        case .thisWeek: return (ms(monday), nil)
        case .lastWeek: return (ms(day(-7, from: monday)), ms(monday))
        case .last30Days: return (ms(day(-29, from: today)), nil)
        }
    }
}

/// A device that can appear in the history.
public struct Device: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// ios, ipados, macos or linux.
    public let platform: String
    public let isCurrent: Bool

    public var platformLabel: String {
        switch platform {
        case "ios": "iPhone"
        case "ipados": "iPad"
        case "macos": "Mac"
        case "linux": "Linux"
        default: platform
        }
    }
}

extension Entries {
    /// One entry, or nil if it is gone.
    public static func find(_ db: Database, id: String) throws -> EntrySummary? {
        try search(db, SearchQuery(), limit: 1, id: id).first
    }

    /// Entries matching every filter, most recently used first. Includes entries whose content
    /// is only in the cloud; leaves out the ones being deleted there.
    public static func search(_ db: Database, _ q: SearchQuery, limit: Int = 500) throws -> [EntrySummary] {
        try search(db, q, limit: limit, id: nil)
    }

    private static func search(_ db: Database, _ q: SearchQuery, limit: Int, id: String?) throws -> [EntrySummary] {
        let fts = q.text.flatMap(SearchQuery.ftsQuery)
        return try Row.fetchAll(db, sql: """
            SELECT e.id, e.kind, e.source, e.preview_text, e.file_path, e.file_name, e.mime_type,
                   e.byte_size, e.last_used_at, e.sync_status, e.sync_error,
                   CASE WHEN e.file_path IS NULL THEN e.thumbnail END AS thumbnail,
                   d.name AS device_name, d.is_current,
                   (SELECT group_concat(eb.board_id, ',') FROM entry_boards eb
                     WHERE eb.entry_id = e.id) AS board_ids
              FROM entries e
              LEFT JOIN devices d ON d.id = e.device_id
             WHERE (:fts IS NULL OR e.seq IN (SELECT rowid FROM entries_fts WHERE entries_fts MATCH :fts))
               AND (:kind IS NULL OR e.kind = :kind)
               AND (:board IS NULL OR EXISTS (SELECT 1 FROM entry_boards eb
                                               WHERE eb.entry_id = e.id AND eb.board_id = :board))
               AND (:device IS NULL OR e.device_id = :device)
               AND (:from IS NULL OR e.last_used_at >= :from)
               AND (:to IS NULL OR e.last_used_at < :to)
               AND (:id IS NULL OR e.id = :id)
               AND e.sync_status <> 'pending_remote_delete'
             ORDER BY e.last_used_at DESC
             LIMIT :limit
            """, arguments: ["fts": fts, "kind": q.kind?.rawValue, "board": q.boardId,
                             "device": q.deviceId, "from": q.usedFrom, "to": q.usedTo, "id": id, "limit": limit])
            .map(EntrySummary.init(row:))
    }

    /// Devices for the filter, this one first (like `list_devices` on Linux).
    public static func devices(_ db: Database) throws -> [Device] {
        try Row.fetchAll(db, sql: """
            SELECT id, name, platform, is_current FROM devices
             WHERE revoked_at IS NULL
             ORDER BY is_current DESC, name
            """)
            .map { Device(id: $0["id"], name: $0["name"], platform: $0["platform"],
                          isCurrent: ($0["is_current"] as Int) == 1) }
    }
}
