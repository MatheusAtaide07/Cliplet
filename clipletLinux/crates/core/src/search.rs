//! History search (linuxre.md, "Filtros de busca"): free text plus filters by type, board,
//! device and the date the entry was last used.

use rusqlite::{Connection, params};
use serde::{Deserialize, Serialize};

/// At most this many rows are returned, most recently used first.
pub const LIMIT: i64 = 200;

/// What the UI asks for. Every field is optional; `None` means "no filter".
#[derive(Debug, Clone, Default, Deserialize)]
pub struct SearchQuery {
    /// Words to look for in the preview, the text and the file name (accents ignored,
    /// each word matched as a prefix, all words must match).
    pub text: Option<String>,
    /// One of text, image, color, file, link, unknown.
    pub kind: Option<String>,
    pub board_id: Option<String>,
    pub device_id: Option<String>,
    /// `last_used_at` range in epoch ms: `used_from <= last_used_at < used_to`.
    pub used_from: Option<i64>,
    pub used_to: Option<i64>,
    /// How many rows to return, kept within `1..=LIMIT`; `None` means [`LIMIT`].
    pub limit: Option<i64>,
}

/// One row of `entries`, as the UI receives it (field names stay snake_case in JS).
#[derive(Debug, Clone, Serialize)]
pub struct EntryRow {
    pub id: String,
    pub kind: String,
    pub preview_text: Option<String>,
    /// Inline content, cut to 300 characters to keep the IPC message small.
    pub text_content: Option<String>,
    /// Relative to the data dir, e.g. `media/<id>.png`.
    pub file_path: Option<String>,
    pub file_name: Option<String>,
    pub mime_type: Option<String>,
    pub byte_size: i64,
    pub created_at: i64,
    pub last_used_at: i64,
    pub sync_status: String,
    /// Why the last upload or download of this entry failed, if it did.
    pub sync_error: Option<String>,
    pub device_id: String,
    pub device_name: String,
    pub device_platform: String,
    /// Boards this entry belongs to.
    pub board_ids: Vec<String>,
}

/// Turns what the user typed into an FTS5 query: every word quoted (so `-`, `:` or `"` are
/// taken literally) and matched as a prefix. `None` when there is nothing to search for.
pub fn fts_query(text: &str) -> Option<String> {
    let terms: Vec<String> = text
        .split_whitespace()
        .map(|w| format!("\"{}\"*", w.replace('"', "\"\"")))
        .collect();
    (!terms.is_empty()).then(|| terms.join(" "))
}

pub fn search(conn: &Connection, q: &SearchQuery) -> rusqlite::Result<Vec<EntryRow>> {
    let fts = q.text.as_deref().and_then(fts_query);
    let limit = q.limit.unwrap_or(LIMIT).clamp(1, LIMIT);
    let mut stmt = conn.prepare_cached(
        "SELECT e.id, e.kind, e.preview_text, substr(e.text_content, 1, 300), e.file_path,
                e.file_name, e.mime_type, e.byte_size, e.created_at, e.last_used_at,
                e.sync_status, e.device_id, d.name, d.platform,
                (SELECT group_concat(eb.board_id, ',') FROM entry_boards eb
                  WHERE eb.entry_id = e.id),
                e.sync_error
           FROM entries e
           JOIN devices d ON d.id = e.device_id
          WHERE (?1 IS NULL OR e.seq IN (SELECT rowid FROM entries_fts WHERE entries_fts MATCH ?1))
            AND (?2 IS NULL OR e.kind = ?2)
            AND (?3 IS NULL OR EXISTS (SELECT 1 FROM entry_boards eb
                                        WHERE eb.entry_id = e.id AND eb.board_id = ?3))
            AND (?4 IS NULL OR e.device_id = ?4)
            AND (?5 IS NULL OR e.last_used_at >= ?5)
            AND (?6 IS NULL OR e.last_used_at < ?6)
            AND e.sync_status <> 'pending_remote_delete'
          ORDER BY e.last_used_at DESC
          LIMIT ?7",
    )?;
    let rows = stmt.query_map(
        params![fts, q.kind, q.board_id, q.device_id, q.used_from, q.used_to, limit],
        |r| {
            let boards: Option<String> = r.get(14)?;
            Ok(EntryRow {
                id: r.get(0)?,
                kind: r.get(1)?,
                preview_text: r.get(2)?,
                text_content: r.get(3)?,
                file_path: r.get(4)?,
                file_name: r.get(5)?,
                mime_type: r.get(6)?,
                byte_size: r.get(7)?,
                created_at: r.get(8)?,
                last_used_at: r.get(9)?,
                sync_status: r.get(10)?,
                sync_error: r.get(15)?,
                device_id: r.get(11)?,
                device_name: r.get(12)?,
                device_platform: r.get(13)?,
                board_ids: boards
                    .map(|b| b.split(',').map(str::to_string).collect())
                    .unwrap_or_default(),
            })
        },
    )?;
    rows.collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{boards, classify::Kind, db, testutil::add};

    fn ids(rows: &[EntryRow]) -> Vec<&str> {
        rows.iter().map(|r| r.id.as_str()).collect()
    }

    fn text(t: &str) -> SearchQuery {
        SearchQuery { text: Some(t.into()), ..Default::default() }
    }

    #[test]
    fn fts_query_quotes_and_prefixes() {
        assert_eq!(fts_query("  "), None);
        assert_eq!(fts_query("foo bar").as_deref(), Some("\"foo\"* \"bar\"*"));
        assert_eq!(fts_query("a\"b").as_deref(), Some("\"a\"\"b\"*"));
        assert_eq!(fts_query("-x OR:y").as_deref(), Some("\"-x\"* \"OR:y\"*"));
    }

    #[test]
    fn no_filter_returns_all_newest_first() {
        let conn = db::open_in_memory().unwrap();
        let a = add(&conn, Kind::Text, "first", None, 1);
        let b = add(&conn, Kind::Link, "https://example.com", None, 3);
        let c = add(&conn, Kind::Color, "#ff0000", None, 2);
        let rows = search(&conn, &SearchQuery::default()).unwrap();
        assert_eq!(ids(&rows), vec![b.as_str(), c.as_str(), a.as_str()]);
        assert_eq!(rows[0].device_platform, "linux");
        assert!(rows[0].board_ids.is_empty());
        assert_eq!(rows[0].sync_status, "local_only");
    }

    #[test]
    fn text_search_prefix_accents_and_all_words() {
        let conn = db::open_in_memory().unwrap();
        let a = add(&conn, Kind::Text, "Reunião amanhã às dez", None, 1);
        add(&conn, Kind::Text, "outra coisa", None, 2);
        assert_eq!(ids(&search(&conn, &text("reuniao")).unwrap()), vec![a.as_str()]);
        assert_eq!(ids(&search(&conn, &text("reun aman")).unwrap()), vec![a.as_str()]);
        assert!(search(&conn, &text("reun coisa")).unwrap().is_empty());
        // Characters that mean something to FTS5 don't break the query.
        assert!(search(&conn, &text("\"(*-:")).unwrap().is_empty());
    }

    #[test]
    fn kind_device_and_date_filters() {
        let conn = db::open_in_memory().unwrap();
        let t = add(&conn, Kind::Text, "t", None, 100);
        let l = add(&conn, Kind::Link, "https://x.dev", None, 200);
        let rows = search(&conn, &SearchQuery { kind: Some("link".into()), ..Default::default() })
            .unwrap();
        assert_eq!(ids(&rows), vec![l.as_str()]);

        let dev = db::current_device(&conn).unwrap();
        let q = SearchQuery { device_id: Some(dev), ..Default::default() };
        assert_eq!(search(&conn, &q).unwrap().len(), 2);
        let q = SearchQuery { device_id: Some("other".into()), ..Default::default() };
        assert!(search(&conn, &q).unwrap().is_empty());

        // Lower bound included, upper bound excluded.
        let q = SearchQuery { used_from: Some(100), used_to: Some(200), ..Default::default() };
        assert_eq!(ids(&search(&conn, &q).unwrap()), vec![t.as_str()]);
        let q = SearchQuery { used_from: Some(101), ..Default::default() };
        assert_eq!(ids(&search(&conn, &q).unwrap()), vec![l.as_str()]);
    }

    #[test]
    fn board_filter_and_board_ids() {
        let conn = db::open_in_memory().unwrap();
        let a = add(&conn, Kind::Text, "in board", None, 1);
        add(&conn, Kind::Text, "loose", None, 2);
        let b1 = boards::create(&conn, "Work", "#3B82F6", 0).unwrap();
        let b2 = boards::create(&conn, "Home", "#22C55E", 0).unwrap();
        boards::add_entry(&conn, &a, &b1.id, 0).unwrap();
        boards::add_entry(&conn, &a, &b2.id, 0).unwrap();

        let rows = search(&conn, &SearchQuery { board_id: Some(b1.id.clone()), ..Default::default() })
            .unwrap();
        assert_eq!(ids(&rows), vec![a.as_str()]);
        let mut got = rows[0].board_ids.clone();
        got.sort();
        let mut want = vec![b1.id, b2.id];
        want.sort();
        assert_eq!(got, want);
    }

    #[test]
    fn limit_keeps_the_most_recent_and_is_clamped() {
        let conn = db::open_in_memory().unwrap();
        let ids_by_age: Vec<String> =
            (0..8).map(|i| add(&conn, Kind::Text, &format!("e{i}"), None, i)).collect();
        let newest = |n: usize| -> Vec<&str> {
            ids_by_age.iter().rev().take(n).map(String::as_str).collect()
        };
        let q = |limit| SearchQuery { limit: Some(limit), ..Default::default() };

        assert_eq!(ids(&search(&conn, &q(5)).unwrap()), newest(5));
        // 0 or negative would return nothing or everything in SQLite: at least one row instead.
        assert_eq!(ids(&search(&conn, &q(0)).unwrap()), newest(1));
        assert_eq!(ids(&search(&conn, &q(-1)).unwrap()), newest(1));
        assert_eq!(search(&conn, &q(LIMIT + 1)).unwrap().len(), 8);
        assert_eq!(search(&conn, &SearchQuery::default()).unwrap().len(), 8);
    }

    #[test]
    fn hides_pending_remote_delete() {
        let conn = db::open_in_memory().unwrap();
        let a = add(&conn, Kind::Text, "gone soon", None, 1);
        conn.execute(
            "UPDATE entries SET sync_status = 'pending_remote_delete' WHERE id = ?1",
            [&a],
        )
        .unwrap();
        assert!(search(&conn, &SearchQuery::default()).unwrap().is_empty());
    }
}
