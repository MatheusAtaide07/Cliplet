//! What a copy from the panel puts on the clipboard, for one entry or several at once.

use std::path::{Path, PathBuf};

use base64::{Engine, engine::general_purpose::STANDARD as BASE64};
use cliplet_core::{
    db::Connection,
    entries::{self, ClipSource},
    paths,
};
use wl_clipboard_rs::copy::{MimeSource, MimeType, Source};

use crate::err;

/// Above this many bytes of images, a mixed copy has no rich text version: it would embed them all.
const MAX_EMBEDDED: u64 = 30 * 1024 * 1024;

/// The clipboard offers for these entries, in the order given.
pub fn sources(conn: &Connection, ids: &[String]) -> Result<Vec<MimeSource>, String> {
    match ids {
        [] => Err("nothing selected".into()),
        [id] => Ok(vec![single(load(conn, id)?)?]),
        _ => {
            let parts = ids
                .iter()
                .map(|id| part(load(conn, id)?))
                .collect::<Result<Vec<_>, _>>()?;
            combine(parts)
        }
    }
}

fn load(conn: &Connection, id: &str) -> Result<ClipSource, String> {
    entries::clip_source(conn, id)
        .map_err(err)?
        .ok_or_else(|| "this entry no longer exists".into())
}

fn stored_file(src: &ClipSource) -> Result<PathBuf, String> {
    let rel = src.file_path.as_ref().ok_or("this entry has no content on this device")?;
    entries::media_path(&paths::data_dir(), rel).ok_or_else(|| "invalid media path".into())
}

fn read(path: &Path) -> Result<Vec<u8>, String> {
    std::fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))
}

fn is_text(kind: &str) -> bool {
    matches!(kind, "text" | "link" | "color")
}

/// One entry: the exact stored bytes, so when the daemon sees the copy its hash matches the
/// existing row and it only touches it instead of saving a duplicate.
fn single(src: ClipSource) -> Result<MimeSource, String> {
    if let Some(text) = src.text_content {
        return Ok(text_source(text.into_bytes()));
    }
    let path = stored_file(&src)?;
    if src.kind == "file" {
        // Offered as a file, like a file manager copy, so it can be pasted as one.
        return uri_list([path.as_path()]);
    }
    let bytes = read(&path)?;
    if is_text(&src.kind) {
        return Ok(text_source(bytes));
    }
    let mime = src.mime_type.unwrap_or_else(|| "application/octet-stream".into());
    Ok(MimeSource { source: Source::Bytes(bytes.into()), mime_type: MimeType::Specific(mime) })
}

/// An entry's share of a copy of several.
enum Part {
    Text(Vec<u8>),
    Image { path: PathBuf, mime: String },
    File { path: PathBuf, name: Option<String> },
}

impl Part {
    fn file(&self) -> Option<&Path> {
        match self {
            Part::Text(_) => None,
            Part::Image { path, .. } | Part::File { path, .. } => Some(path),
        }
    }
}

fn part(src: ClipSource) -> Result<Part, String> {
    if let Some(text) = src.text_content {
        return Ok(Part::Text(text.into_bytes()));
    }
    let path = stored_file(&src)?;
    if is_text(&src.kind) {
        return Ok(Part::Text(read(&path)?));
    }
    // A listed file that is gone would only fail later, when pasting.
    if !path.is_file() {
        return Err(format!("cannot read {}: file not found", path.display()));
    }
    Ok(match src.mime_type {
        Some(mime) if src.kind == "image" => Part::Image { path, mime },
        _ => Part::File { path, name: src.file_name },
    })
}

/// Texts, links and colors are joined, one per line; images and files become a file list. Texts
/// with images also get a rich text version that has both. The app pasted into takes the format
/// it prefers.
fn combine(parts: Vec<Part>) -> Result<Vec<MimeSource>, String> {
    let texts: Vec<&[u8]> = parts
        .iter()
        .filter_map(|p| match p {
            Part::Text(t) => Some(t.as_slice()),
            _ => None,
        })
        .collect();
    let mut sources = Vec::new();
    // The text must come first: wl-clipboard-rs also offers the first `text/*` source under the
    // other plain text names (UTF8_STRING...), and it counts text/uri-list and text/html as such.
    if !texts.is_empty() {
        sources.push(text_source(texts.join(&b'\n')));
        if let Some(html) = rich_text(&parts)? {
            sources.push(MimeSource {
                source: Source::Bytes(html.into_bytes().into()),
                mime_type: MimeType::Specific("text/html".into()),
            });
        }
    }
    if parts.iter().any(|p| p.file().is_some()) {
        sources.push(uri_list(parts.iter().filter_map(Part::file))?);
    }
    Ok(sources)
}

/// The parts as HTML, in order, with the images embedded: other apps can't be expected to read
/// Cliplet's files. `None` without images, or when they are too large.
fn rich_text(parts: &[Part]) -> Result<Option<String>, String> {
    let mut size = 0;
    for part in parts {
        if let Part::Image { path, .. } = part {
            size += path.metadata().map_err(err)?.len();
        }
    }
    if size == 0 || size > MAX_EMBEDDED {
        return Ok(None);
    }

    let mut html = String::from("<meta charset=\"utf-8\">");
    for part in parts {
        html.push_str("<p>");
        match part {
            Part::Text(text) => {
                let text = String::from_utf8_lossy(text);
                // HTML collapses runs of spaces, which would lose the indentation of code.
                let shown = escape(&text)
                    .replace("\r\n", "\n")
                    .replace('\n', "<br>")
                    .replace('\t', "    ")
                    .replace("  ", "&nbsp; ");
                let url = text.trim();
                let is_link = (url.starts_with("https://") || url.starts_with("http://"))
                    && !url.contains(char::is_whitespace);
                if is_link {
                    html.push_str(&format!("<a href=\"{}\">{shown}</a>", escape(url)));
                } else {
                    html.push_str(&shown);
                }
            }
            Part::Image { path, mime } => {
                let data = BASE64.encode(read(path)?);
                html.push_str(&format!("<img src=\"data:{};base64,{data}\">", escape(mime)));
            }
            Part::File { name, .. } => html.push_str(&escape(name.as_deref().unwrap_or("File"))),
        }
        html.push_str("</p>");
    }
    Ok(Some(html))
}

fn escape(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

fn text_source(bytes: Vec<u8>) -> MimeSource {
    MimeSource { source: Source::Bytes(bytes.into()), mime_type: MimeType::Text }
}

fn uri_list<'a>(files: impl IntoIterator<Item = &'a Path>) -> Result<MimeSource, String> {
    let mut list = String::new();
    for path in files {
        let url = url::Url::from_file_path(path).map_err(|_| "invalid media path")?;
        list.push_str(url.as_str());
        list.push_str("\r\n");
    }
    Ok(MimeSource {
        source: Source::Bytes(list.into_bytes().into()),
        mime_type: MimeType::Specific("text/uri-list".into()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(s: &str) -> Part {
        Part::Text(s.into())
    }

    fn offers(parts: Vec<Part>) -> Vec<(MimeType, String)> {
        combine(parts)
            .unwrap()
            .into_iter()
            .map(|s| match s.source {
                Source::Bytes(b) => (s.mime_type, String::from_utf8(b.into_vec()).unwrap()),
                _ => panic!("expected bytes"),
            })
            .collect()
    }

    fn list(s: &str) -> (MimeType, String) {
        (MimeType::Specific("text/uri-list".into()), s.into())
    }

    #[test]
    fn texts_are_joined_in_the_order_picked() {
        assert_eq!(offers(vec![text("b"), text("a\nc"), text("#FF0000")]), [(MimeType::Text, "b\na\nc\n#FF0000".into())]);
    }

    fn file(path: &str, name: &str) -> Part {
        Part::File { path: path.into(), name: Some(name.into()) }
    }

    #[test]
    fn files_become_one_list() {
        let files = vec![file("/m/1.zip", "a.zip"), file("/m/two words.pdf", "b.pdf")];
        assert_eq!(offers(files), [list("file:///m/1.zip\r\nfile:///m/two%20words.pdf\r\n")]);
    }

    #[test]
    fn text_goes_before_the_file_list() {
        let parts = vec![file("/m/x.pdf", "x.pdf"), text("a"), text("b")];
        assert_eq!(offers(parts), [(MimeType::Text, "a\nb".into()), list("file:///m/x.pdf\r\n")]);
    }

    #[test]
    fn text_with_images_has_a_rich_version_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("i.png");
        std::fs::write(&path, b"png").unwrap();
        let image = Part::Image { path: path.clone(), mime: "image/png".into() };
        let parts = vec![text("1 < 2\n    next"), image, text("https://a.b/?x=1&y=2"), file("/m/x.pdf", "r&d.pdf")];

        let html = "<meta charset=\"utf-8\"><p>1 &lt; 2<br>&nbsp; &nbsp; next</p>\
                    <p><img src=\"data:image/png;base64,cG5n\"></p>\
                    <p><a href=\"https://a.b/?x=1&amp;y=2\">https://a.b/?x=1&amp;y=2</a></p>\
                    <p>r&amp;d.pdf</p>";
        assert_eq!(
            offers(parts),
            [
                (MimeType::Text, "1 < 2\n    next\nhttps://a.b/?x=1&y=2".into()),
                (MimeType::Specific("text/html".into()), html.into()),
                list(&format!("file://{}\r\nfile:///m/x.pdf\r\n", path.display())),
            ]
        );
    }
}
