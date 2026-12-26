//! The transfer queue's rules, against a pretend server that fails on cue.

mod support;

use std::path::Path;
use std::sync::atomic::Ordering::SeqCst;
use std::sync::Arc;
use std::time::{Duration, Instant};

use hop_core::domain::error::HopError;
use hop_core::domain::file::FileEntry;
use hop_core::domain::sync::*;
use hop_core::domain::transfer::*;
use support::*;

fn lost() -> HopError {
    HopError::connection("gone")
}

#[test]
fn a_folder_goes_up_and_comes_back_the_same() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("site");
    std::fs::create_dir_all(src.join("css/deep/er")).unwrap();
    std::fs::create_dir_all(src.join("empty")).unwrap();
    std::fs::write(src.join("index.html"), noise(5000, 1)).unwrap();
    std::fs::write(src.join("css/deep/er/ünï côdé 文.css"), noise(1, 2)).unwrap();
    std::fs::write(src.join("zero"), b"").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 3);

    let up = w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
    assert_eq!((up.files_done, up.files_total, up.bytes_done, up.bytes_total), (3, 3, 5001, 5001));
    assert!(server.node("/site/empty").data.is_none(), "empty folders are made too");

    let out = dir.path().join("out");
    std::fs::create_dir(&out).unwrap();
    let entry = FileEntry { is_dir: true, ..FileEntry::new("/", "site") };
    w.done(q.download(site(), None, vec![entry], text(&out))[0]);
    assert_eq!(tree(&out.join("site")), tree(&src));
    assert!(out.join("site/empty").is_dir());
    assert!(w.conflicts.lock().unwrap().is_empty());
}

#[test]
fn carries_on_where_the_line_went_dead() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("big");
    let data = noise(100_000, 3);
    std::fs::write(&src, &data).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);

    *server.cuts.lock().unwrap() = vec![40_000, 30_000];
    let up = w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
    assert_eq!(server.read("/big").unwrap(), data);
    assert_eq!(server.sent.load(SeqCst), 100_000, "nothing is sent twice");
    assert_eq!(up.bytes_done, 100_000, "nothing is counted twice");
    assert_eq!(server.opened.load(SeqCst), 3);

    server.sent.store(0, SeqCst);
    *server.cuts.lock().unwrap() = vec![55_000];
    let out = dir.path().join("out");
    std::fs::create_dir(&out).unwrap();
    let e = FileEntry { size: 100_000, ..FileEntry::new("/", "big") };
    w.done(q.download(site(), None, vec![e], text(&out))[0]);
    assert_eq!(tree(&out), [("big".to_string(), data)].into(), "and no leftovers");
    assert_eq!(server.sent.load(SeqCst), 100_000);
}

#[test]
fn gives_up_on_a_server_that_stays_away_but_can_be_retried() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("a");
    std::fs::write(&src, "a").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    *server.refusals.lock().unwrap() = vec![lost(); 4];
    let id = q.upload(site(), None, vec![text(&src)], "/".into())[0];
    assert_eq!(w.end(id).state, TransferState::Failed { message: "gone".into() });
    assert_eq!(server.opened.load(SeqCst), 4, "the first try and three more");
    let again = q.retry(id).unwrap();
    w.done(again);
    assert_eq!(q.retry(id), None, "a transfer is retried once");
}

#[test]
fn a_wrong_password_is_not_tried_again() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), "a").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    *server.refusals.lock().unwrap() = vec![HopError::auth("no")];
    let id = q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
    assert_eq!(server.opened.load(SeqCst), 1, "repeating it could lock the account");
}

#[test]
fn clashes_follow_the_setting_or_the_answer() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("d");
    std::fs::create_dir(&src).unwrap();
    for f in ["a.txt", "b.txt", "c.txt"] {
        std::fs::write(src.join(f), "new").unwrap();
    }
    let run = |policy, answer, all| {
        let (server, w) = (Server::new(), Watcher::new(answer, all));
        server.folder("/d");
        for f in ["a.txt", "b.txt"] {
            server.file(&format!("/d/{f}"), "old");
        }
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
        q.set_options(TransferOptions { conflict: policy, ..Default::default() });
        let u = w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
        assert_eq!((u.files_done, u.bytes_done), (3, u.bytes_total));
        let asked = w.conflicts.lock().unwrap().len();
        let read = |n: &str| server.read(&format!("/d/{n}")).map(|b| String::from_utf8(b).unwrap()).unwrap_or_default();
        (asked, read("a.txt"), read("b.txt"), read("b 2.txt"), read("c.txt"))
    };
    let s = |a: usize, x: &str, y: &str, z: &str| (a, x.to_string(), y.to_string(), z.to_string(), "new".to_string());
    use ConflictAction as A;
    use ConflictPolicy as P;
    assert_eq!(run(P::Replace, A::Skip, false), s(0, "new", "new", ""));
    assert_eq!(run(P::Skip, A::Replace, false), s(0, "old", "old", ""));
    assert_eq!(run(P::KeepBoth, A::Skip, false), s(0, "old", "old", "new"));
    assert_eq!(run(P::Ask, A::Replace, false), s(2, "new", "new", ""), "asked for each");
    assert_eq!(run(P::Ask, A::KeepBoth, true), s(1, "old", "old", "new"), "asked once for all");
}

#[test]
fn never_overwrites_unasked_when_the_check_for_clashes_fails() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), "new").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.file("/a", "precious");
    *server.list_errors.lock().unwrap() = vec![lost()];
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    w.done(q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0]);
    assert_eq!(server.read("/a").unwrap(), b"precious");
    assert_eq!(w.conflicts.lock().unwrap().len(), 1);
}

#[test]
fn a_hostile_server_cannot_write_outside_the_folder() {
    let dir = tempfile::tempdir().unwrap();
    let out = dir.path().join("in/side");
    std::fs::create_dir_all(&out).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Replace, false));
    server.folder("/d");
    server.file("/d/fine", "fine");
    *server.planted.lock().unwrap() =
        ["..", ".", "", "../../evil", "/etc/evil", "..\\evil", "a\nb", "nul\0", "x/../../y"].map(String::from).to_vec();
    let q = queue(Arc::new(Dial(server)), w.clone(), 1);
    let d = |name: &str, is_dir| FileEntry { is_dir, ..FileEntry::new("/", name) };
    w.done(q.download(site(), None, vec![d("d", true)], text(&out))[0]);
    assert_eq!(tree(dir.path()), [("in/side/d/fine".to_string(), b"fine".to_vec())].into());
    let id = q.download(site(), None, vec![d("../evil", false)], text(&out))[0];
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
}

#[test]
fn skip_list_permissions_and_dates() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("p");
    std::fs::create_dir_all(src.join("node_modules/x")).unwrap();
    for f in ["run.sh", "a.txt", ".DS_Store", "node_modules/x/y.js"] {
        std::fs::write(src.join(f), "1").unwrap();
    }
    let when = std::time::UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    std::fs::File::options().write(true).open(src.join("a.txt")).unwrap().set_modified(when).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    q.set_options(TransferOptions { file_mode: Some(0o600), ..Default::default() });
    q.set_site_options("s".into(), TransferOptions {
        skip: vec![".DS_Store".into(), "node_modules/".into()],
        file_mode: Some(0o640),
        dir_mode: Some(0o750),
        mode_rules: vec![ModeRule { patterns: vec!["*.sh".into()], mode: 0o755 }],
        ..Default::default()
    });
    let u = w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
    assert_eq!(server.names(), ["/p/a.txt", "/p/run.sh"]);
    assert_eq!(u.files_total, 2);
    assert_eq!(server.node("/p/a.txt").mode, Some(0o640), "the server's own options win over the general ones");
    assert_eq!(server.node("/p/a.txt").modified, Some(1_600_000_000));
    assert_eq!(server.node("/p/run.sh").mode, Some(0o755));
    assert_eq!(server.node("/p").mode, Some(0o750));
}

#[test]
fn runs_as_many_at_once_as_allowed() {
    let dir = tempfile::tempdir().unwrap();
    let paths: Vec<String> = (0..12)
        .map(|i| {
            let p = dir.path().join(format!("f{i}"));
            std::fs::write(&p, noise(5000, i)).unwrap();
            text(&p)
        })
        .collect();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 3);
    for id in q.upload(site(), None, paths, "/".into()) {
        w.done(id);
    }
    assert_eq!(server.busiest.load(SeqCst), 3);
    assert!(server.opened.load(SeqCst) <= 3, "connections are reused");
}

#[test]
fn pausing_holds_the_bytes_and_cancelling_cleans_up() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.file("/big", noise(400_000, 9));
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let e = FileEntry { size: 400_000, ..FileEntry::new("/", "big") };
    let id = q.download(site(), None, vec![e.clone(), e], text(dir.path()))[0];
    w.wait("some bytes", |u| u.id == id && u.bytes_done > 5000);
    q.pause(id);
    std::thread::sleep(Duration::from_millis(200));
    let held = server.sent.load(SeqCst);
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(server.sent.load(SeqCst), held);
    q.cancel_all();
    assert_eq!(w.end(id).state, TransferState::Cancelled);
    assert_eq!(w.end(id + 1).state, TransferState::Cancelled, "waiting ones stop too");
    assert!(tree(dir.path()).is_empty(), "no half files: {:?}", tree(dir.path()).keys());
    assert!(server.sent.load(SeqCst) < 400_000);
}

#[test]
fn forgetting_a_failed_upload_clears_its_parts_on_the_server() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), noise(200_000, 1)).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.multipart.store(true, SeqCst);
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let id = q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    w.wait("some bytes", |u| u.id == id && u.bytes_done > 3000);
    q.cancel(id);
    w.end(id);
    q.forget(id);
    let end = Instant::now() + Duration::from_secs(5);
    while server.discarded.load(SeqCst) == 0 && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(server.discarded.load(SeqCst), 1);
    assert_eq!(q.retry(id), None);
}

#[test]
fn quitting_leaves_nothing_unfinished() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), noise(200_000, 1)).unwrap();
    let into = dir.path().join("into");
    std::fs::create_dir(&into).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.multipart.store(true, SeqCst);
    server.file("/big", noise(200_000, 9));
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 2);
    let up = q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    let down = q.download(site(), None, vec![FileEntry { size: 200_000, ..FileEntry::new("/", "big") }], text(&into))[0];
    w.wait("part of the upload", |u| u.id == up && u.bytes_done > 3000);
    w.wait("part of the download", |u| u.id == down && u.bytes_done > 3000);
    assert_eq!(std::fs::read_dir(&into).unwrap().count(), 1, "the hidden partial file");
    let start = Instant::now();
    q.shut_down(Duration::from_secs(5));
    assert!(start.elapsed() < Duration::from_secs(6));
    assert_eq!(std::fs::read_dir(&into).unwrap().count(), 0);
    assert_eq!(server.discarded.load(SeqCst), 1);
    assert_eq!((q.retry(up), q.retry(down)), (None, None));
}

#[test]
fn speed_limit_holds() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), noise(300_000, 1)).unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server)), w.clone(), 1);
    q.set_options(TransferOptions { upload_limit: 300_000, ..Default::default() });
    let start = Instant::now();
    w.done(q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0]);
    assert!(start.elapsed() >= Duration::from_millis(700), "{:?}", start.elapsed());
}

#[test]
fn carries_out_a_sync_plan() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("new/deep")).unwrap();
    std::fs::write(dir.path().join("new/deep/f"), "up").unwrap();
    std::fs::write(dir.path().join("gone"), "x").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.folder("/r");
    server.file("/r/old", "x");
    server.file("/r/down", "down");
    let item = |p: &str, action, size| SyncItem { path: p.into(), action, size, reason: String::new() };
    let plan = SyncPlan {
        local_root: text(dir.path()),
        remote_root: "/r".into(),
        items: vec![
            item("new/deep/f", SyncAction::Upload, 2),
            item("sub/down", SyncAction::Download, 4),
            item("old", SyncAction::DeleteRemote, 1),
            item("gone", SyncAction::DeleteLocal, 1),
        ],
        unchanged: 0,
    };
    server.folder("/r/sub");
    server.file("/r/sub/down", "down");
    *server.cuts.lock().unwrap() = vec![3];
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let u = w.done(q.sync(site(), None, plan, "Sync".into()));
    assert_eq!((u.files_done, u.bytes_done, u.bytes_total), (4, 6, 6));
    assert_eq!(server.names(), ["/r/down", "/r/new/deep/f", "/r/sub/down"]);
    assert_eq!(std::fs::read(dir.path().join("sub/down")).unwrap(), b"down");
    assert!(!dir.path().join("gone").exists());
}

fn folder(name: &str) -> FileEntry {
    FileEntry { is_dir: true, ..FileEntry::new("/", name) }
}

/// A folder of `n` small files.
fn many(dir: &Path, n: usize) -> String {
    let src = dir.join("many");
    std::fs::create_dir(&src).unwrap();
    (0..n).for_each(|i| std::fs::write(src.join(format!("{i:03}")), noise(500, i as u64)).unwrap());
    text(&src)
}

#[test]
fn a_folders_files_go_side_by_side() {
    let dir = tempfile::tempdir().unwrap();
    let src = many(dir.path(), 60);
    // One connection that does eight things at once; and one at a time, so more connections.
    for (lanes, slots, busiest, opened) in [(8, 1, 8, 1), (1, 3, 3, 3), (1, 8, 4, 4)] {
        let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
        server.lanes.store(lanes, SeqCst);
        *server.pace.lock().unwrap() = Duration::from_millis(10);
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), slots);
        let u = w.done(q.upload(site(), None, vec![src.clone()], "/".into())[0]);
        assert_eq!((u.files_done, server.names().len()), (60, 60));
        assert_eq!((server.busiest.load(SeqCst), server.opened.load(SeqCst)), (busiest, opened), "{lanes} lanes, {slots} slots");
        assert!(w.updates.lock().unwrap().len() < 40, "the screen isn't flooded");
    }
}

#[test]
fn one_bad_file_does_not_stop_the_rest() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.folder("/d");
    (0..9).for_each(|i| server.file(&format!("/d/{i}"), "x"));
    *server.planted.lock().unwrap() = vec!["ghost".into()];
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let TransferState::Failed { message } = w.end(q.download(site(), None, vec![folder("d")], text(dir.path()))[0]).state else { panic!() };
    assert!(message.starts_with("1 of 10 files couldn't be copied.") && message.contains("ghost"), "{message}");
    assert_eq!(tree(dir.path()).len(), 9);
}

#[test]
fn a_sync_deletes_nothing_when_a_copy_failed() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.file("/old", "x");
    let item = |p: &str, action| SyncItem { path: p.into(), action, size: 1, reason: String::new() };
    let items = vec![item("old", SyncAction::DeleteRemote), item("missing", SyncAction::Upload)];
    let plan = SyncPlan { local_root: text(dir.path()), remote_root: "/".into(), items, unchanged: 0 };
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let TransferState::Failed { message } = w.end(q.sync(site(), None, plan, "Sync".into())).state else { panic!() };
    assert!(message.ends_with("Nothing was deleted, to be safe."), "{message}");
    assert_eq!(server.names(), ["/old"]);
}

#[test]
fn a_busy_server_is_tried_again_and_a_full_one_is_not() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), "a").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let up = || q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    *server.list_errors.lock().unwrap() = vec![HopError::busy("slow down")];
    w.done(up());
    assert_eq!(server.opened.load(SeqCst), 1, "on the same connection: nothing is wrong with it");
    *server.list_errors.lock().unwrap() = vec![HopError::busy("slow down"), HopError::busy("slow down")];
    let id = up();
    w.done(id);
    assert!(w.states(id).contains(&TransferState::Waiting { message: "slow down Trying again in 2 s.".into() }), "{:?}", w.states(id));
    let full = Server::new();
    *full.refusals.lock().unwrap() = vec![HopError::no_space("full")];
    let w2 = Watcher::new(ConflictAction::Skip, false);
    let q = queue(Arc::new(Dial(full.clone())), w2.clone(), 1);
    let id = q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    assert_eq!(w2.end(id).state, TransferState::Failed { message: "full".into() });
    assert_eq!(full.opened.load(SeqCst), 1);
}

#[test]
fn waits_for_the_network_and_goes_on_when_it_is_back() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), "a").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    *server.refusals.lock().unwrap() = vec![lost()];
    q.network_changed(false);
    let id = q.upload(site(), None, vec![text(&dir.path().join("a"))], "/".into())[0];
    w.wait("waiting", |u| u.id == id && matches!(&u.state, TransferState::Waiting { message } if message.starts_with("No network")));
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(server.opened.load(SeqCst), 1, "no pointless tries meanwhile");
    let start = Instant::now();
    q.network_changed(true);
    w.done(id);
    assert!(start.elapsed() < Duration::from_secs(5), "{:?}", start.elapsed());
}

/// "Online" comes before anything can be reached: joining a network takes a while.
#[test]
fn is_patient_while_a_network_settles() {
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.file("/a", "x");
    *server.refusals.lock().unwrap() = (0..4).map(|_| lost()).collect();
    let dir = tempfile::tempdir().unwrap();
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    q.network_changed(true);
    w.done(q.download(site(), None, vec![FileEntry::new("/", "a")], text(dir.path()))[0]);
    assert_eq!(server.opened.load(SeqCst), 5);
}

#[test]
fn a_stuck_server_can_be_stopped_at_once() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.stuck.store(true, SeqCst);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let id = q.download(site(), None, vec![folder("d")], text(dir.path()))[0];
    w.wait("running", |u| u.id == id && u.state == TransferState::Running);
    let start = Instant::now();
    q.cancel(id);
    assert_eq!(w.end(id).state, TransferState::Cancelled);
    assert!(start.elapsed() < Duration::from_secs(3), "{:?}", start.elapsed());
}

#[test]
fn a_bug_ends_the_transfer_instead_of_hanging_it() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.buggy.store(true, SeqCst);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    let id = q.download(site(), None, vec![folder("d")], text(dir.path()))[0];
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
    server.buggy.store(false, SeqCst);
    server.folder("/d");
    let end = Instant::now() + Duration::from_secs(5);
    let again = loop {
        match q.retry(id) {
            Some(again) => break again,
            None => assert!(Instant::now() < end, "it can be retried"),
        }
    };
    w.done(again);
}

#[test]
fn copies_never_land_on_each_other() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("d");
    std::fs::create_dir(&src).unwrap();
    std::fs::write(src.join("a.txt"), "new").unwrap();
    std::fs::write(src.join("a 2.txt"), "second").unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::KeepBoth, false));
    server.lanes.store(4, SeqCst);
    server.folder("/d");
    server.file("/d/a.txt", "old");
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
    let read = |n: &str| server.read(&format!("/d/{n}")).unwrap();
    assert_eq!((read("a.txt"), read("a 2.txt"), read("a 3.txt")), (b"old".to_vec(), b"second".to_vec(), b"new".to_vec()));

    // Names this Mac takes for the same one.
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Replace, true));
    server.lanes.store(4, SeqCst);
    server.folder("/c");
    ["Read.me", "READ.me", "read.me"].iter().for_each(|n| server.file(&format!("/c/{n}"), *n));
    let q = queue(Arc::new(Dial(server)), w.clone(), 1);
    w.done(q.download(site(), None, vec![folder("c")], text(dir.path()))[0]);
    let mut got: Vec<_> = tree(&dir.path().join("c")).into_values().collect();
    got.sort();
    assert_eq!(got, [b"READ.me".to_vec(), b"Read.me".to_vec(), b"read.me".to_vec()]);
}

/// A server file that was opened, and an edited copy of it here.
fn edited(server: &Server, dir: &Path) -> (std::path::PathBuf, FileEntry) {
    server.folder("/www");
    server.file("/www/run.sh", "old");
    server.files.lock().unwrap().get_mut("/www/run.sh").unwrap().mode = Some(0o750);
    let copy = dir.join("run.sh");
    std::fs::write(&copy, "edited").unwrap();
    (copy, FileEntry { size: 3, modified: Some(1_700_000_000), permissions: Some(0o750), ..FileEntry::new("/www", "run.sh") })
}

#[test]
fn an_edited_file_goes_back_where_it_came_from() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let (copy, opened) = edited(&server, dir.path());
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    // Settings and rules for ordinary uploads don't apply.
    q.set_options(TransferOptions { conflict: ConflictPolicy::KeepBoth, skip: vec!["*.sh".into()], file_mode: Some(0o600), ..Default::default() });

    let up = w.done(q.upload_edited(site(), None, text(&copy), opened));
    assert_eq!((up.name.as_str(), up.destination.as_str(), up.files_total), ("run.sh", "/www", 1));
    assert_eq!((server.read("/www/run.sh").unwrap(), server.node("/www/run.sh").mode), (b"edited".to_vec(), Some(0o750)));
    assert_eq!(server.names(), ["/www/run.sh"]);

    // What the server has now is what the next edit is compared with.
    let saved = w.saved.lock().unwrap()[0].1.clone();
    assert_eq!((saved.size, saved.permissions, saved.path.as_str()), (6, Some(0o750), "/www/run.sh"));
    std::fs::write(&copy, "edited again").unwrap();
    w.done(q.upload_edited(site(), None, text(&copy), saved));
    assert_eq!(server.read("/www/run.sh").unwrap(), b"edited again");
    assert!(w.conflicts.lock().unwrap().is_empty());
}

#[test]
fn asks_before_replacing_a_file_that_changed_on_the_server() {
    for (answer, left) in [(ConflictAction::Skip, "theirs"), (ConflictAction::KeepBoth, "theirs"), (ConflictAction::Replace, "edited")] {
        let dir = tempfile::tempdir().unwrap();
        let (server, w) = (Server::new(), Watcher::new(answer, true));
        let (copy, opened) = edited(&server, dir.path());
        server.file("/www/run.sh", "theirs");
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
        // Even when other clashes are settled by themselves.
        q.set_options(TransferOptions { conflict: ConflictPolicy::Replace, ..Default::default() });
        w.done(q.upload_edited(site(), None, text(&copy), opened));
        let asked = w.conflicts.lock().unwrap().clone();
        assert!(asked.len() == 1 && asked[0].changed_since_opened && asked[0].target_size == 6);
        assert_eq!(server.read("/www/run.sh").unwrap(), left.as_bytes());
        assert_eq!(server.names(), ["/www/run.sh"]);
        assert_eq!(w.saved.lock().unwrap().len(), (answer == ConflictAction::Replace) as usize, "only when it was uploaded");
    }
}

#[test]
fn a_changed_date_alone_is_a_change() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let (copy, opened) = edited(&server, dir.path());
    server.files.lock().unwrap().get_mut("/www/run.sh").unwrap().modified = Some(1_700_000_001);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    w.done(q.upload_edited(site(), None, text(&copy), opened));
    assert_eq!(server.read("/www/run.sh").unwrap(), b"old");
}

#[test]
fn an_edited_file_survives_a_dead_line_and_asks_once() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Replace, false));
    let (copy, opened) = edited(&server, dir.path());
    let data = noise(50_000, 5);
    std::fs::write(&copy, &data).unwrap();
    server.file("/www/run.sh", "theirs");
    server.cuts.lock().unwrap().extend([20_000, 10_000]);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    w.done(q.upload_edited(site(), None, text(&copy), opened));
    assert!(server.read("/www/run.sh").unwrap() == data);
    assert_eq!(w.conflicts.lock().unwrap().len(), 1);
}

#[test]
fn a_file_gone_from_the_server_is_put_back_and_any_doubt_stops_it() {
    let dir = tempfile::tempdir().unwrap();
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    let (copy, opened) = edited(&server, dir.path());
    server.files.lock().unwrap().remove("/www/run.sh");
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    w.done(q.upload_edited(site(), None, text(&copy), opened.clone()));
    assert_eq!((server.read("/www/run.sh").unwrap(), server.node("/www/run.sh").mode), (b"edited".to_vec(), Some(0o750)));

    // Its folder can't be listed, so nobody knows whether something is there.
    server.files.lock().unwrap().remove("/www/run.sh");
    server.list_errors.lock().unwrap().push(HopError::remote("denied"));
    let id = q.upload_edited(site(), None, text(&copy), opened.clone());
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
    assert!(server.names().is_empty() && copy.exists());

    // A folder took its name.
    server.folder("/www/run.sh");
    let id = q.upload_edited(site(), None, text(&copy), opened);
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
}

/// `edited`, on S3, where anyone can open the file.
fn edited_public(dir: &Path, w: &Arc<Watcher>) -> (Arc<Server>, hop_core::application::transfers::TransferService, std::path::PathBuf, FileEntry) {
    let server = Server::new();
    server.copies.store(true, SeqCst);
    let (copy, opened) = edited(&server, dir);
    server.public.lock().unwrap().insert("/www/run.sh".into());
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    (server, q, copy, opened)
}

#[test]
fn a_replaced_file_can_be_opened_by_the_same_people() {
    let dir = tempfile::tempdir().unwrap();
    let w = Watcher::new(ConflictAction::Replace, true);
    let (server, q, copy, opened) = edited_public(dir.path(), &w);
    let is_public = |p: &str| server.public.lock().unwrap().contains(p);
    std::fs::write(&copy, noise(9000, 1)).unwrap();
    server.cuts.lock().unwrap().push(4000);
    w.done(q.upload_edited(site(), None, text(&copy), opened));
    assert!(server.read("/www/run.sh").unwrap() == noise(9000, 1) && is_public("/www/run.sh"));

    let new = dir.path().join("new");
    std::fs::write(&new, "x").unwrap();
    for id in q.upload(site(), None, vec![text(&copy), text(&new)], "/www".into()) {
        w.done(id);
    }
    assert!(is_public("/www/run.sh") && !is_public("/www/new"));
    assert!(w.access_lost.lock().unwrap().is_empty());
}

#[test]
fn asks_before_an_upload_makes_a_file_private() {
    for hidden in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let w = Watcher::new(ConflictAction::Replace, true);
        let (server, q, copy, opened) = edited_public(dir.path(), &w);
        server.hides_access.store(hidden, SeqCst);
        server.fixes_access.store(!hidden, SeqCst);
        let id = q.upload_edited(site(), None, text(&copy), opened);
        assert_eq!(w.end(id).state, TransferState::Cancelled);
        assert_eq!(server.read("/www/run.sh").unwrap(), b"old", "asked before anything changed");
        assert_eq!(*w.access_lost.lock().unwrap(), ["/www/run.sh"]);
        w.go_on.store(true, SeqCst);
        w.done(q.retry(id).unwrap());
        assert_eq!(server.read("/www/run.sh").unwrap(), b"edited");
        assert_eq!(w.access_lost.lock().unwrap().len(), 2);
    }
}

#[test]
fn says_when_an_access_list_got_lost_after_all() {
    let dir = tempfile::tempdir().unwrap();
    let w = Watcher::new(ConflictAction::Replace, true);
    let (server, q, copy, opened) = edited_public(dir.path(), &w);
    std::fs::write(&copy, noise(30_000, 1)).unwrap();
    *server.pace.lock().unwrap() = std::time::Duration::from_millis(10);
    let id = q.upload_edited(site(), None, text(&copy), opened);
    w.wait("under way", |u| u.id == id && u.bytes_done > 0);
    server.fixes_access.store(true, SeqCst);
    let TransferState::Failed { message } = w.end(id).state else { panic!("should say so") };
    assert!(message.contains("didn't keep its access list"), "{message}");
}

/// The app deletes the originals of a move between two places only when this says so.
#[test]
fn says_whether_everything_is_there_under_its_name() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("d");
    std::fs::create_dir(&src).unwrap();
    for name in ["a", "b.tmp", ".DS_Store"] {
        std::fs::write(src.join(name), "mine").unwrap();
    }
    for (action, clash, skip, whole) in [
        (ConflictAction::Skip, false, "", true),
        (ConflictAction::Skip, false, ".DS_Store", true),
        (ConflictAction::Skip, false, "*.tmp", false),
        (ConflictAction::Skip, true, "", false),
        (ConflictAction::KeepBoth, true, "", false),
        (ConflictAction::Replace, true, "", true),
    ] {
        let (server, w) = (Server::new(), Watcher::new(action, false));
        if clash {
            server.folder("/d");
            server.file("/d/a", "them");
        }
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
        q.set_options(TransferOptions { skip: vec![skip.into()], ..Default::default() });
        assert_eq!(w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]).whole, whole, "up: {action:?} {clash} {skip}");
        let out = dir.path().join("out");
        std::fs::create_dir_all(out.join("d")).unwrap();
        if clash {
            std::fs::write(out.join("d/a"), "them").unwrap();
        }
        let down = w.done(q.download(site(), None, vec![folder("d")], text(&out))[0]);
        // What a rule kept from going up isn't there to be left out on the way back.
        assert_eq!(down.whole, whole || !skip.is_empty(), "down: {action:?} {clash} {skip}");
        std::fs::remove_dir_all(&out).unwrap();
    }
}
