//! Sync scenarios between computers that share one (fake) cloud. Each computer has its own
//! database file and media folder, like the real app.

use std::{fs, path::PathBuf};

use cliplet_core::{
    boards,
    classify::Kind,
    db::{self, Connection, NewEntry},
    entries,
    hash::hash_bytes,
};

use crate::{
    engine::{AUTO_DOWNLOAD_MAX, Engine, PAGE, Report},
    fake::Fake,
    remote::RemoteError,
};

struct Computer {
    engine: Engine<Fake>,
    dir: PathBuf,
}

impl Drop for Computer {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

impl Computer {
    fn new(cloud: &Fake) -> Self {
        Self::on_project(cloud, "https://test.supabase.co")
    }

    fn on_project(cloud: &Fake, project: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("cliplet-sync-{}", uuid::Uuid::now_v7()));
        fs::create_dir_all(dir.join("media")).unwrap();
        let conn = db::open(&dir.join("cliplet.db")).unwrap();
        let engine = Engine::new(conn, dir.clone(), cloud.clone(), project).unwrap();
        Computer { engine, dir }
    }

    fn db(&self) -> &Connection {
        self.engine.connection()
    }

    fn sync(&mut self) -> Report {
        self.engine.sync(false).unwrap()
    }

    /// Copies text, like the daemon would.
    fn copy_text(&self, text: &str, used: i64) -> String {
        let id = uuid::Uuid::now_v7().to_string();
        let e = NewEntry {
            id: id.clone(),
            device_id: db::current_device(self.db()).unwrap(),
            kind: Kind::Text,
            content_hash: hash_bytes(text.as_bytes()),
            preview_text: Some(text.into()),
            text_content: Some(text.into()),
            file_path: None,
            file_name: None,
            mime_type: Some("text/plain".into()),
            byte_size: text.len() as i64,
        };
        db::insert_entry(self.db(), &e, used).unwrap();
        id
    }

    /// Copies an image, stored in media/ like the daemon does. `size` is what the row claims.
    fn copy_image(&self, bytes: &[u8], size: i64) -> String {
        let id = uuid::Uuid::now_v7().to_string();
        let rel = format!("media/{id}.png");
        fs::write(self.dir.join(&rel), bytes).unwrap();
        let e = NewEntry {
            id: id.clone(),
            device_id: db::current_device(self.db()).unwrap(),
            kind: Kind::Image,
            content_hash: hash_bytes(bytes),
            preview_text: None,
            text_content: None,
            file_path: Some(rel),
            file_name: Some("shot.png".into()),
            mime_type: Some("image/png".into()),
            byte_size: size,
        };
        db::insert_entry(self.db(), &e, 1).unwrap();
        id
    }

    fn send(&self, id: &str) {
        assert!(entries::queue_upload(self.db(), id).unwrap());
    }

    fn status(&self, id: &str) -> Option<String> {
        self.db()
            .query_row("SELECT sync_status FROM entries WHERE id = ?1", [id], |r| r.get(0))
            .ok()
    }

    fn col<T: db::types::FromSql>(&self, id: &str, col: &str) -> T {
        self.db()
            .query_row(&format!("SELECT {col} FROM entries WHERE id = ?1"), [id], |r| r.get(0))
            .unwrap()
    }

    fn ids(&self) -> Vec<String> {
        let mut stmt = self.db().prepare("SELECT id FROM entries ORDER BY id").unwrap();
        stmt.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
    }

    fn board_ids(&self, entry: &str) -> Vec<String> {
        let mut stmt = self
            .db()
            .prepare("SELECT board_id FROM entry_boards WHERE entry_id = ?1 ORDER BY board_id")
            .unwrap();
        stmt.query_map([entry], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
    }
}

#[test]
fn text_reaches_the_other_computer() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = a.copy_text("hello from A", 10);
    let kept = a.copy_text("never sent", 11);
    a.send(&id);

    assert_eq!(a.sync().uploaded, 1);
    assert_eq!(a.status(&id).as_deref(), Some("synced"));
    assert_eq!(a.status(&kept).as_deref(), Some("local_only"));
    assert_eq!(cloud.state().entries.len(), 1);

    assert_eq!(b.sync().received, 1);
    assert_eq!(b.status(&id).as_deref(), Some("synced"));
    let text: String = b.col(&id, "text_content");
    assert_eq!(text, "hello from A");
    let a_dev = db::current_device(a.db()).unwrap();
    let devices = entries::list_devices(b.db()).unwrap();
    assert!(devices.iter().any(|d| d.id == a_dev && !d.is_current));

    // Nothing left to do on either side.
    assert_eq!(a.sync(), Report::default());
    assert_eq!(b.sync(), Report::default());
}

#[test]
fn images_are_uploaded_and_downloaded() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let png = b"\x89PNG fake image bytes";
    let id = a.copy_image(png, png.len() as i64);
    a.send(&id);
    a.sync();
    assert_eq!(cloud.state().objects.get(&format!("{id}.png")).unwrap(), png);

    let r = b.sync();
    assert_eq!((r.received, r.downloaded), (1, 1));
    let rel: String = b.col(&id, "file_path");
    assert_eq!(rel, format!("media/{id}.png"));
    assert_eq!(fs::read(b.dir.join(&rel)).unwrap(), png);
    assert_eq!(b.status(&id).as_deref(), Some("synced"));
}

#[test]
fn large_files_wait_until_asked() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = a.copy_image(b"big", AUTO_DOWNLOAD_MAX + 1);
    a.send(&id);
    a.sync();

    assert_eq!(b.sync().downloaded, 0);
    assert_eq!(b.status(&id).as_deref(), Some("remote_only"));
    assert!(entries::queue_download(b.db(), &id).unwrap());
    assert_eq!(b.sync().downloaded, 1);
    assert_eq!(b.status(&id).as_deref(), Some("synced"));
}

#[test]
fn damaged_downloads_are_refused() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = a.copy_image(b"original", 8);
    a.send(&id);
    a.sync();
    cloud.state().objects.insert(format!("{id}.png"), b"tampered".to_vec());

    let r = b.sync();
    assert_eq!((r.downloaded, r.failed), (0, 1));
    assert_eq!(b.status(&id).as_deref(), Some("remote_only"));
    let err: Option<String> = b.col(&id, "sync_error");
    assert!(err.unwrap().contains("doesn't match"));
    assert!(fs::read_dir(b.dir.join("media")).unwrap().next().is_none(), "no file left behind");

    // Fixed in the cloud, then retried by the user.
    cloud.state().objects.insert(format!("{id}.png"), b"original".to_vec());
    assert_eq!(b.engine.sync(true).unwrap().downloaded, 1);
}

#[test]
fn boards_and_membership_sync_both_ways() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = a.copy_text("in a board", 1);
    let work = boards::create(a.db(), "Work", "#3B82F6", 1).unwrap();
    let local = boards::create(a.db(), "Private", "#EC4899", 1).unwrap();
    boards::add_entry(a.db(), &id, &work.id, 2).unwrap();
    a.send(&id);
    a.sync();

    b.sync();
    let names: Vec<String> = boards::list(b.db()).unwrap().into_iter().map(|b| b.name).collect();
    assert_eq!(names, ["Work"], "boards without cloud entries stay local");
    assert_eq!(b.board_ids(&id), std::slice::from_ref(&work.id));

    // B takes it out of the board and renames the board.
    boards::remove_entry(b.db(), &id, &work.id).unwrap();
    boards::update(b.db(), &work.id, "Office", "#22C55E", 3).unwrap();
    let r = b.sync();
    assert_eq!(r.updated, 2);
    a.sync();
    assert!(a.board_ids(&id).is_empty());
    let a_boards = boards::list(a.db()).unwrap();
    assert!(a_boards.iter().any(|x| x.id == work.id && x.name == "Office" && x.color == "#22C55E"));

    // A puts it in the private board: that board goes to the cloud now.
    boards::add_entry(a.db(), &id, &local.id, 4).unwrap();
    a.sync();
    b.sync();
    assert_eq!(b.board_ids(&id), std::slice::from_ref(&local.id));
    assert_eq!(a.sync(), Report::default());
    assert_eq!(b.sync(), Report::default());
}

#[test]
fn deletes_reach_the_other_computer() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let img = a.copy_image(b"img", 3);
    let txt = a.copy_text("bye", 2);
    let board = boards::create(a.db(), "B", "#FF0000", 0).unwrap();
    boards::add_entry(a.db(), &txt, &board.id, 0).unwrap();
    a.send(&img);
    a.send(&txt);
    a.sync();
    b.sync();
    let b_file = b.dir.join(format!("media/{img}.png"));
    assert!(b_file.exists());

    // B deletes the image and the board; A deletes the text.
    assert!(entries::delete(b.db(), &b.dir, &img).unwrap());
    assert!(boards::delete(b.db(), &board.id).unwrap());
    assert!(entries::delete(a.db(), &a.dir, &txt).unwrap());
    assert_eq!(b.status(&img).as_deref(), Some("pending_remote_delete"));
    assert!(!b_file.exists());

    b.sync();
    assert_eq!(b.status(&img), None);
    assert!(cloud.state().objects.is_empty(), "the file is deleted in the cloud");
    assert!(cloud.state().entries[&img].deleted_at.is_some());
    assert!(cloud.state().boards[&board.id].deleted_at.is_some());

    a.sync();
    b.sync();
    assert!(a.ids().is_empty());
    assert!(b.ids().is_empty());
    assert!(!a.dir.join(format!("media/{img}.png")).exists());
    assert!(boards::list(a.db()).unwrap().is_empty());
    assert!(cloud.state().entries[&txt].text_content.is_none(), "no content kept for deleted rows");
}

#[test]
fn last_use_travels_and_only_moves_forward() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = a.copy_text("reused", 100);
    a.send(&id);
    a.sync();
    b.sync();

    db::touch(b.db(), &id, 500).unwrap();
    db::touch(a.db(), &id, 300).unwrap();
    assert_eq!(b.sync().updated, 1);
    a.sync();
    let used: i64 = a.col(&id, "last_used_at");
    assert_eq!(used, 500);
    assert_eq!(cloud.state().entries[&id].last_used_at, 500);
    b.sync();
    let used: i64 = b.col(&id, "last_used_at");
    assert_eq!(used, 500);
    assert_eq!(a.sync(), Report::default());
}

#[test]
fn same_content_on_both_computers_is_merged() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let png = b"same picture";
    let theirs = b.copy_image(png, png.len() as i64);
    b.send(&theirs);
    b.sync();

    let mine = a.copy_image(png, png.len() as i64);
    let text_mine = a.copy_text("shared text", 900);
    let board = boards::create(a.db(), "Mine", "#000000", 0).unwrap();
    boards::add_entry(a.db(), &text_mine, &board.id, 0).unwrap();
    let text_theirs = b.copy_text("shared text", 50);
    b.send(&text_theirs);
    b.sync();

    let r = a.sync();
    assert_eq!(r.downloaded, 0, "the local copy of the file is reused");
    assert_eq!(a.ids().len(), 2);
    assert_eq!(a.status(&mine), None);
    assert_eq!(a.status(&text_mine), None);
    assert_eq!(a.status(&theirs).as_deref(), Some("synced"));
    assert!(a.dir.join(format!("media/{theirs}.png")).exists());
    assert!(!a.dir.join(format!("media/{mine}.png")).exists());
    // The local copy's board and later use carried over, and went up to the cloud.
    assert_eq!(a.board_ids(&text_theirs), std::slice::from_ref(&board.id));
    let used: i64 = a.col(&text_theirs, "last_used_at");
    assert_eq!(used, 900);
    a.sync();
    assert_eq!(cloud.state().entries[&text_theirs].board_ids, std::slice::from_ref(&board.id));
    assert_eq!(cloud.state().entries[&text_theirs].last_used_at, 900);
    b.sync();
    assert_eq!(b.board_ids(&text_theirs), std::slice::from_ref(&board.id));
}

#[test]
fn deleted_here_while_uploading() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let id = a.copy_image(b"img", 3);
    a.send(&id);
    let db_path = a.dir.join("cliplet.db");
    let dir = a.dir.clone();
    let deleted = id.clone();
    cloud.state().during_upsert_entry = Some(Box::new(move || {
        let other = db::open(&db_path).unwrap();
        assert!(entries::delete(&other, &dir, &deleted).unwrap());
    }));

    a.sync();
    assert_eq!(a.status(&id), None);
    assert!(cloud.state().entries[&id].deleted_at.is_some());
    assert!(cloud.state().objects.is_empty());
}

#[test]
fn board_changed_while_uploading_goes_up_next() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let id = a.copy_text("x", 1);
    let board = boards::create(a.db(), "B", "#FF0000", 0).unwrap();
    a.send(&id);
    let db_path = a.dir.join("cliplet.db");
    let (e, b) = (id.clone(), board.id.clone());
    cloud.state().during_upsert_entry = Some(Box::new(move || {
        let other = db::open(&db_path).unwrap();
        boards::add_entry(&other, &e, &b, 5).unwrap();
    }));

    a.sync();
    // The new board list went up in the same pass, and the board before it.
    let dirty: bool = a.col(&id, "dirty");
    assert!(!dirty);
    assert_eq!(cloud.state().entries[&id].board_ids, std::slice::from_ref(&board.id));
    let board_seq = cloud.state().boards[&board.id].server_seq;
    assert!(board_seq < cloud.state().entries[&id].server_seq);
    assert_eq!(a.sync(), Report::default());
}

#[test]
fn network_errors_stop_the_pass_and_change_nothing() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let id = a.copy_text("later", 1);
    a.send(&id);
    cloud.state().fail_all = Some(RemoteError::Network("offline".into()));
    assert!(matches!(a.engine.sync(false), Err(RemoteError::Network(_))));
    assert_eq!(a.status(&id).as_deref(), Some("pending_upload"));
    let err: Option<String> = a.col(&id, "sync_error");
    assert_eq!(err, None);

    cloud.state().fail_all = None;
    assert_eq!(a.sync().uploaded, 1);
}

#[test]
fn a_refused_file_marks_only_that_entry() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let img = a.copy_image(b"huge", 4);
    let txt = a.copy_text("fine", 2);
    a.send(&img);
    a.send(&txt);
    cloud.state().reject_puts = true;

    let r = a.sync();
    assert_eq!((r.uploaded, r.failed), (1, 1));
    assert_eq!(a.status(&txt).as_deref(), Some("synced"));
    let err: Option<String> = a.col(&img, "sync_error");
    assert!(err.unwrap().contains("413"));
    // Not retried by itself...
    assert_eq!(a.sync().failed, 0);
    assert_eq!(a.status(&img).as_deref(), Some("pending_upload"));
    // ...only when the user asks.
    cloud.state().reject_puts = false;
    assert_eq!(a.engine.sync(true).unwrap().uploaded, 1);
    let err: Option<String> = a.col(&img, "sync_error");
    assert_eq!(err, None);
}

#[test]
fn a_missing_file_is_reported() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let img = a.copy_image(b"x", 1);
    fs::remove_file(a.dir.join(format!("media/{img}.png"))).unwrap();
    a.send(&img);
    assert_eq!(a.sync().failed, 1);
    let err: Option<String> = a.col(&img, "sync_error");
    assert!(err.unwrap().contains("missing"));
}

#[test]
fn pulls_more_than_one_page() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let n = PAGE + PAGE / 2;
    for i in 0..n {
        let id = a.copy_text(&format!("entry {i}"), i as i64);
        a.send(&id);
    }
    assert_eq!(a.sync().uploaded, n);
    assert_eq!(b.sync().received, n);
    assert_eq!(b.ids().len(), n);
}

#[test]
fn another_project_starts_over() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let mine = a.copy_text("mine", 1);
    a.send(&mine);
    a.sync();
    let theirs = b.copy_image(b"big", AUTO_DOWNLOAD_MAX + 1);
    b.send(&theirs);
    b.sync();
    a.sync();
    assert_eq!(a.status(&theirs).as_deref(), Some("remote_only"));

    // Same database, another project.
    let other = Fake::default();
    let conn = db::open(&a.dir.join("cliplet.db")).unwrap();
    let mut engine = Engine::new(conn, a.dir.clone(), other.clone(), "https://other.supabase.co").unwrap();
    assert_eq!(a.status(&mine).as_deref(), Some("local_only"));
    assert_eq!(a.status(&theirs), None, "only in the old cloud: gone");
    assert_eq!(engine.sync(false).unwrap(), Report::default());
    assert!(other.state().entries.is_empty());
}

#[test]
fn entries_from_other_devices_can_be_sent_again() {
    // After a project switch, an entry received from another computer is local here; sending
    // it to the new project needs that computer's row there first.
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    let mut b = Computer::new(&cloud);
    let id = b.copy_text("from B", 1);
    b.send(&id);
    b.sync();
    a.sync();

    let other = Fake::default();
    let conn = db::open(&a.dir.join("cliplet.db")).unwrap();
    let mut engine = Engine::new(conn, a.dir.clone(), other.clone(), "https://other.supabase.co").unwrap();
    assert!(entries::queue_upload(engine.connection(), &id).unwrap());
    assert_eq!(engine.sync(false).unwrap().uploaded, 1);
    let b_dev = db::current_device(b.db()).unwrap();
    assert!(other.state().devices.contains_key(&b_dev));
}

#[test]
fn a_removed_device_stops_syncing() {
    let cloud = Fake::default();
    let mut a = Computer::new(&cloud);
    a.sync();
    let me = db::current_device(a.db()).unwrap();
    cloud.state().devices.get_mut(&me).unwrap().revoked_at = Some(1);
    // The next pass sees it when pulling devices...
    cloud.state().devices.get_mut(&me).unwrap().server_seq = 1_000;
    assert!(matches!(a.engine.sync(false), Err(RemoteError::Auth(_))));
    // ...and when registering again after that.
    assert!(matches!(a.engine.sync(false), Err(RemoteError::Auth(_))));
}

#[test]
fn setup_problems_are_reported_and_checked_again() {
    let cloud = Fake::default();
    cloud.state().not_set_up = true;
    let mut a = Computer::new(&cloud);
    assert!(matches!(a.engine.sync(false), Err(RemoteError::Setup(_))));
    cloud.state().not_set_up = false;
    a.sync();
}

/// The same flow against a real Supabase project (or a local stack). Run with
/// `CLIPLET_LIVE_URL=... CLIPLET_LIVE_KEY=... cargo test -p cliplet-sync live -- --ignored`
/// after running setup.sql there. It adds rows and files to that project.
#[test]
#[ignore]
fn live_supabase_round_trip() {
    use crate::{config::CloudConfig, supabase::Supabase};

    let url = std::env::var("CLIPLET_LIVE_URL").expect("CLIPLET_LIVE_URL");
    let key = std::env::var("CLIPLET_LIVE_KEY").expect("CLIPLET_LIVE_KEY");
    let cfg = CloudConfig { url: crate::config::normalize_url(&url).unwrap(), key };
    let open = || {
        let dir = std::env::temp_dir().join(format!("cliplet-live-{}", uuid::Uuid::now_v7()));
        fs::create_dir_all(dir.join("media")).unwrap();
        let conn = db::open(&dir.join("cliplet.db")).unwrap();
        (Engine::new(conn, dir.clone(), Supabase::new(&cfg), &cfg.url).unwrap(), dir)
    };
    let (mut a, a_dir) = open();
    let (mut b, b_dir) = open();
    let status = |e: &Engine<Supabase>, id: &str| -> Option<String> {
        e.connection()
            .query_row("SELECT sync_status FROM entries WHERE id = ?1", [id], |r| r.get(0))
            .ok()
    };
    // B starts from what is already in the project.
    b.sync(false).unwrap();

    // Text and an image, one in a board.
    let text = format!("live test {}", uuid::Uuid::now_v7());
    let txt = uuid::Uuid::now_v7().to_string();
    let dev = db::current_device(a.connection()).unwrap();
    db::insert_entry(
        a.connection(),
        &NewEntry {
            id: txt.clone(),
            device_id: dev.clone(),
            kind: Kind::Text,
            content_hash: hash_bytes(text.as_bytes()),
            preview_text: Some(text.clone()),
            text_content: Some(text.clone()),
            file_path: None,
            file_name: None,
            mime_type: Some("text/plain".into()),
            byte_size: text.len() as i64,
        },
        1_000,
    )
    .unwrap();
    let png: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    let img = uuid::Uuid::now_v7().to_string();
    fs::write(a_dir.join(format!("media/{img}.png")), &png).unwrap();
    db::insert_entry(
        a.connection(),
        &NewEntry {
            id: img.clone(),
            device_id: dev,
            kind: Kind::Image,
            content_hash: hash_bytes(&png),
            preview_text: None,
            text_content: None,
            file_path: Some(format!("media/{img}.png")),
            file_name: Some("live.png".into()),
            mime_type: Some("image/png".into()),
            byte_size: png.len() as i64,
        },
        1_000,
    )
    .unwrap();
    let board = boards::create(a.connection(), "Live", "#3B82F6", 1).unwrap();
    boards::add_entry(a.connection(), &txt, &board.id, 2).unwrap();
    entries::queue_upload(a.connection(), &txt).unwrap();
    entries::queue_upload(a.connection(), &img).unwrap();

    let r = a.sync(false).unwrap();
    assert_eq!((r.uploaded, r.failed), (2, 0), "{r:?}");
    assert_eq!(status(&a, &txt).as_deref(), Some("synced"));
    assert_eq!(a.sync(false).unwrap(), Report::default(), "nothing left after one pass");

    let r = b.sync(false).unwrap();
    assert_eq!((r.received, r.downloaded, r.failed), (2, 1, 0), "{r:?}");
    let got: String = b
        .connection()
        .query_row("SELECT text_content FROM entries WHERE id = ?1", [&txt], |r| r.get(0))
        .unwrap();
    assert_eq!(got, text);
    assert_eq!(fs::read(b_dir.join(format!("media/{img}.png"))).unwrap(), png);
    let linked: String = b
        .connection()
        .query_row("SELECT board_id FROM entry_boards WHERE entry_id = ?1", [&txt], |r| r.get(0))
        .unwrap();
    assert_eq!(linked, board.id);

    // Use on B, delete on A.
    db::touch(b.connection(), &txt, 9_000).unwrap();
    b.sync(false).unwrap();
    a.sync(false).unwrap();
    let used: i64 = a
        .connection()
        .query_row("SELECT last_used_at FROM entries WHERE id = ?1", [&txt], |r| r.get(0))
        .unwrap();
    assert_eq!(used, 9_000);

    assert!(entries::delete(a.connection(), &a_dir, &img).unwrap());
    assert!(entries::delete(a.connection(), &a_dir, &txt).unwrap());
    assert!(boards::delete(a.connection(), &board.id).unwrap());
    a.sync(false).unwrap();
    b.sync(false).unwrap();
    assert_eq!(status(&a, &img), None);
    assert_eq!(status(&b, &img), None);
    assert_eq!(status(&b, &txt), None);
    assert!(!b_dir.join(format!("media/{img}.png")).exists());
    assert!(boards::list(b.connection()).unwrap().iter().all(|x| x.id != board.id));

    let _ = fs::remove_dir_all(a_dir);
    let _ = fs::remove_dir_all(b_dir);
}
