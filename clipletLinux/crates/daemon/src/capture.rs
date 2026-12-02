//! Decides what to read from a clipboard selection and turns it into [`Item`]s, detecting the
//! type used by the search filter: text, image, color, file, link or unknown. The same rules
//! serve both backends: Wayland MIME types and X11 targets mostly share names, and the legacy
//! X11 text names are listed below.

use std::{
    fs::File,
    io::{self, Cursor, Read},
    path::Path,
};

use cliplet_core::classify::{self, Kind};

use crate::store::{Content, Item, Store};

pub type Error = Box<dyn std::error::Error>;

/// The current clipboard contents, as offered by its owner (a Wayland data-control offer or an
/// X11 selection).
pub trait Selection {
    /// MIME types (X11: target names) the owner offers.
    fn mime_types(&self) -> &[String];
    /// The content in `mime`.
    fn receive(&mut self, mime: &str) -> Result<Box<dyn Read + '_>, Error>;
}

const URI_LIST: &str = "text/uri-list";

/// Plain-text MIME types, best first (UTF-8 before the legacy X11 names). `STRING` is Latin-1.
const TEXT_MIMES: &[&str] = &[
    "text/plain;charset=utf-8",
    "UTF8_STRING",
    "text/plain",
    "STRING",
    "TEXT",
    "COMPOUND_TEXT",
];

fn is_text_mime(m: &str) -> bool {
    TEXT_MIMES.contains(&m) || m.starts_with("text/plain")
}

/// Offered types that describe the selection rather than hold content.
fn is_meta_mime(m: &str) -> bool {
    matches!(m, "TARGETS" | "SAVE_TARGETS" | "MULTIPLE" | "TIMESTAMP" | "DELETE" | "INCR")
        || m.starts_with("x-kde-")
        || m.starts_with("chromium/")
        || m.starts_with("application/x-qt-")
}

/// Reads the selection. Order:
/// 1. `text/uri-list` with local files (file manager copy) → one image/file item per file;
/// 2. an image, when no plain text is offered → image;
/// 3. plain text → text, color or link;
/// 4. any other type → unknown.
pub fn read(sel: &mut dyn Selection, store: &Store) -> Result<Vec<Item>, Error> {
    let mime_types = sel.mime_types().to_vec();
    if mime_types.iter().any(|m| m == URI_LIST) {
        let list = read_all(sel, URI_LIST)?;
        let items = files_from_uri_list(&String::from_utf8_lossy(&list), store)?;
        if !items.is_empty() {
            return Ok(items);
        }
        // No local files in it (e.g. only web URLs): the text rule below catches those.
    }

    let has_text = mime_types.iter().any(|m| is_text_mime(m));
    if !has_text {
        let image = mime_types
            .iter()
            .find(|m| m.as_str() == "image/png")
            .or_else(|| mime_types.iter().find(|m| m.starts_with("image/")));
        if let Some(mime) = image {
            let staged = store.stage(&mut sel.receive(mime)?, classify::ext_for_mime(mime))?;
            if staged.size == 0 {
                return Ok(vec![]);
            }
            return Ok(vec![Item {
                kind: Kind::Image,
                mime_type: Some(mime.clone()),
                file_name: None,
                preview_text: None,
                content: Content::File(staged),
            }]);
        }
    }

    if let Some(mime) = TEXT_MIMES
        .iter()
        .find(|t| mime_types.iter().any(|m| m == *t))
        .map(|t| t.to_string())
        .or_else(|| mime_types.iter().find(|m| is_text_mime(m)).cloned())
    {
        let bytes = read_all(sel, &mime)?;
        let text = decode_text(&mime, &bytes);
        if text.trim().is_empty() {
            return Ok(vec![]);
        }
        let class = classify::classify_text(&text);
        let content = if text.len() > store.inline_max {
            Content::File(store.stage(&mut Cursor::new(text.as_bytes()), "txt")?)
        } else {
            Content::Inline(text)
        };
        return Ok(vec![Item {
            kind: class.kind,
            mime_type: Some("text/plain".into()),
            file_name: None,
            preview_text: Some(class.preview),
            content,
        }]);
    }

    if let Some(mime) = mime_types.iter().find(|m| !is_meta_mime(m)) {
        let staged = store.stage(&mut sel.receive(mime)?, classify::ext_for_mime(mime))?;
        if staged.size == 0 {
            return Ok(vec![]);
        }
        return Ok(vec![Item {
            kind: Kind::Unknown,
            mime_type: Some(mime.clone()),
            file_name: None,
            preview_text: None,
            content: Content::File(staged),
        }]);
    }

    Ok(vec![])
}

fn read_all(sel: &mut dyn Selection, mime: &str) -> Result<Vec<u8>, Error> {
    let mut buf = Vec::new();
    sel.receive(mime)?.read_to_end(&mut buf)?;
    Ok(buf)
}

/// The X11 `STRING` target is Latin-1 by definition (ICCCM), and every Latin-1 byte is the
/// Unicode code point of the same value. Some apps put UTF-8 there anyway; Latin-1 text with
/// accents is almost never valid UTF-8, so valid UTF-8 is taken as such. Everything else is
/// treated as UTF-8.
fn decode_text(mime: &str, bytes: &[u8]) -> String {
    match std::str::from_utf8(bytes) {
        Ok(text) => text.to_owned(),
        Err(_) if mime == "STRING" => bytes.iter().map(|&b| char::from(b)).collect(),
        Err(_) => String::from_utf8_lossy(bytes).into_owned(),
    }
}

/// Local files named in a `text/uri-list` (RFC 2483: one URI per line, `#` starts a comment).
/// Directories and anything that isn't a readable regular file are skipped.
fn files_from_uri_list(list: &str, store: &Store) -> Result<Vec<Item>, Error> {
    let mut items = Vec::new();
    for line in list.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')) {
        let Ok(url) = url::Url::parse(line) else { continue };
        if url.scheme() != "file" {
            continue;
        }
        let Ok(path) = url.to_file_path() else { continue };
        match file_item(&path, store) {
            Ok(Some(item)) => items.push(item),
            Ok(None) => {}
            Err(e) => eprintln!("skipping {}: {e}", path.display()),
        }
    }
    Ok(items)
}

fn file_item(path: &Path, store: &Store) -> io::Result<Option<Item>> {
    if !path.metadata()?.is_file() {
        return Ok(None);
    }
    let ext = path
        .extension()
        .map(|e| e.to_string_lossy().to_ascii_lowercase())
        .unwrap_or_default();
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned());
    let kind = if classify::is_image_ext(&ext) { Kind::Image } else { Kind::File };
    let stored_ext = if ext.is_empty() || !ext.chars().all(|c| c.is_ascii_alphanumeric()) {
        "bin".to_string()
    } else {
        ext.clone()
    };

    let staged = store.stage(&mut File::open(path)?, &stored_ext)?;
    Ok(Some(Item {
        kind,
        mime_type: Some(classify::mime_for_ext(&ext).into()),
        file_name: name.clone(),
        preview_text: name,
        content: Content::File(staged),
    }))
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    /// A selection offering fixed content per type, in the given order.
    struct Fake {
        mime_types: Vec<String>,
        data: HashMap<String, Vec<u8>>,
        received: Vec<String>,
    }

    impl Fake {
        fn new(offers: &[(&str, &[u8])]) -> Self {
            Self {
                mime_types: offers.iter().map(|(m, _)| m.to_string()).collect(),
                data: offers.iter().map(|(m, d)| (m.to_string(), d.to_vec())).collect(),
                received: Vec::new(),
            }
        }
    }

    impl Selection for Fake {
        fn mime_types(&self) -> &[String] {
            &self.mime_types
        }
        fn receive(&mut self, mime: &str) -> Result<Box<dyn Read + '_>, Error> {
            self.received.push(mime.to_string());
            let data = self.data.get(mime).ok_or("not offered")?.clone();
            Ok(Box::new(Cursor::new(data)))
        }
    }

    fn store() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path().to_path_buf()).unwrap();
        (dir, store)
    }

    fn one(sel: &mut Fake, store: &Store) -> Item {
        let mut items = read(sel, store).unwrap();
        assert_eq!(items.len(), 1);
        items.remove(0)
    }

    fn inline(item: &Item) -> &str {
        match &item.content {
            Content::Inline(t) => t,
            Content::File(_) => panic!("expected inline text"),
        }
    }

    /// What a GTK or Qt app offers on X11 when text is copied.
    const X11_TEXT: &[&str] = &["TARGETS", "TIMESTAMP", "MULTIPLE", "SAVE_TARGETS", "STRING", "TEXT", "UTF8_STRING"];

    #[test]
    fn x11_text_prefers_utf8_string() {
        let (_d, s) = store();
        let mut offers: Vec<(&str, &[u8])> = X11_TEXT.iter().map(|m| (*m, b"wrong".as_slice())).collect();
        offers.retain(|(m, _)| *m != "UTF8_STRING");
        offers.push(("UTF8_STRING", "héllo wörld".as_bytes()));
        let mut sel = Fake::new(&offers);
        let item = one(&mut sel, &s);
        assert_eq!(item.kind, Kind::Text);
        assert_eq!(inline(&item), "héllo wörld");
        assert_eq!(sel.received, ["UTF8_STRING"]);
    }

    #[test]
    fn x11_string_is_latin1() {
        let (_d, s) = store();
        // "café" in Latin-1, from an old app that only offers STRING.
        let mut sel = Fake::new(&[("TARGETS", b""), ("STRING", b"caf\xe9")]);
        assert_eq!(inline(&one(&mut sel, &s)), "café");
        // UTF-8 put in STRING anyway is kept as UTF-8.
        let mut sel = Fake::new(&[("STRING", "café".as_bytes())]);
        assert_eq!(inline(&one(&mut sel, &s)), "café");
    }

    #[test]
    fn links_and_colors_from_x11_text() {
        let (_d, s) = store();
        let mut sel = Fake::new(&[("UTF8_STRING", b"https://example.com/a")]);
        assert_eq!(one(&mut sel, &s).kind, Kind::Link);
        let mut sel = Fake::new(&[("UTF8_STRING", b"#ff8800")]);
        assert_eq!(one(&mut sel, &s).kind, Kind::Color);
    }

    #[test]
    fn image_only_is_an_image_and_text_wins_over_image() {
        let (_d, s) = store();
        let mut sel = Fake::new(&[("TARGETS", b""), ("image/png", b"\x89PNG fake"), ("image/bmp", b"BM")]);
        let item = one(&mut sel, &s);
        assert_eq!(item.kind, Kind::Image);
        assert_eq!(item.mime_type.as_deref(), Some("image/png"));
        assert!(matches!(item.content, Content::File(_)));

        let mut sel = Fake::new(&[("image/png", b"\x89PNG fake"), ("UTF8_STRING", b"caption")]);
        assert_eq!(inline(&one(&mut sel, &s)), "caption");
    }

    #[test]
    fn uri_list_with_local_files() {
        let (d, s) = store();
        let file = d.path().join("notes.txt");
        std::fs::write(&file, "hello").unwrap();
        let list = format!("# comment\r\n{}\r\n", url::Url::from_file_path(&file).unwrap());
        let mut sel = Fake::new(&[
            ("x-special/gnome-copied-files", b"copy"),
            ("text/uri-list", list.as_bytes()),
            ("UTF8_STRING", b"ignored"),
        ]);
        let item = one(&mut sel, &s);
        assert_eq!(item.kind, Kind::File);
        assert_eq!(item.file_name.as_deref(), Some("notes.txt"));

        // Only web URLs: falls through to the text.
        let mut sel = Fake::new(&[("text/uri-list", b"https://example.com\r\n"), ("UTF8_STRING", b"https://example.com")]);
        assert_eq!(one(&mut sel, &s).kind, Kind::Link);
    }

    #[test]
    fn meta_targets_alone_give_nothing() {
        let (_d, s) = store();
        let mut sel = Fake::new(&[("TARGETS", b"x"), ("TIMESTAMP", b"x"), ("MULTIPLE", b"x"), ("SAVE_TARGETS", b"x")]);
        assert!(read(&mut sel, &s).unwrap().is_empty());
        assert!(sel.received.is_empty());
    }

    #[test]
    fn other_types_are_unknown() {
        let (_d, s) = store();
        let mut sel = Fake::new(&[("TARGETS", b""), ("application/x-blender", b"data")]);
        let item = one(&mut sel, &s);
        assert_eq!(item.kind, Kind::Unknown);
        assert_eq!(item.mime_type.as_deref(), Some("application/x-blender"));
    }

    #[test]
    fn empty_text_is_skipped() {
        let (_d, s) = store();
        let mut sel = Fake::new(&[("UTF8_STRING", b"  \n ")]);
        assert!(read(&mut sel, &s).unwrap().is_empty());
    }
}
