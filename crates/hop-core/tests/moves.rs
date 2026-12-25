//! Moving on a server by copying: whatever happens on the way, nothing is lost or replaced.

mod support;

use std::sync::atomic::Ordering::SeqCst;
use std::sync::Arc;
use std::time::Duration;

use hop_core::application::file_commands::FileCommands;
use hop_core::application::transfers::TransferService;
use hop_core::domain::file::FileEntry;
use hop_core::domain::transfer::*;
use hop_core::infrastructure::local_disk::Disk;
use support::*;

const FILES: [(&str, usize); 4] = [("a", 5000), ("b", 0), ("deep/er/c", 12_000), ("d", 3000)];
const ALL: u64 = 20_000;

fn a_folder() -> (Arc<Server>, Arc<Watcher>, TransferService) {
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Replace, true));
    server.copies.store(true, SeqCst);
    for f in ["/site", "/site/deep", "/site/deep/er", "/site/empty", "/site2", "/old"] {
        server.folder(f);
    }
    for (i, (name, size)) in FILES.iter().enumerate() {
        server.file(&format!("/site/{name}"), noise(*size, i as u64 + 1));
    }
    server.file("/site2/next to it", "stays");
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 2);
    (server, w, q)
}

fn folder(name: &str) -> FileEntry {
    FileEntry { is_dir: true, ..FileEntry::new("/", name) }
}

fn is_whole(server: &Server, at: &str) -> bool {
    FILES.iter().enumerate().all(|(i, (name, size))| server.read(&format!("{at}/{name}")) == Some(noise(*size, i as u64 + 1)))
}

fn gone(server: &Server, at: &str) -> bool {
    !server.files.lock().unwrap().keys().any(|k| k == at || k.starts_with(&format!("{at}/")))
}

#[test]
fn copies_all_of_it_before_deleting_any() {
    let (server, w, q) = a_folder();
    let end = w.done(q.move_item(site(), None, folder("site"), "/old/site".into()));
    assert!(is_whole(&server, "/old/site") && gone(&server, "/site"));
    assert!(server.files.lock().unwrap().contains_key("/old/site/empty"), "empty folders come along");
    assert_eq!(server.read("/site2/next to it").unwrap(), b"stays");
    assert_eq!((end.direction, end.destination.as_str(), end.files_done, end.bytes_done), (TransferDirection::Move, "/old", 4, ALL));
    let moves = server.moves.lock().unwrap().clone();
    let first = moves.iter().position(|m| m.starts_with("delete")).unwrap();
    assert!(moves[..first].iter().all(|m| m.starts_with("copy")) && moves[first..].iter().all(|m| m.starts_with("delete")));
    assert_eq!(first * 2, moves.len(), "{moves:?}");
}

#[test]
fn a_dead_line_costs_nothing() {
    let (server, w, q) = a_folder();
    *server.cuts.lock().unwrap() = vec![4000, 6000, 3000];
    let end = w.done(q.move_item(site(), None, folder("site"), "/renamed".into()));
    assert!(is_whole(&server, "/renamed") && gone(&server, "/site"));
    assert_eq!((server.sent.load(SeqCst), end.bytes_done, end.files_done), (ALL, ALL, 4), "nothing is copied or counted twice");
}

#[test]
fn never_lands_on_something_else() {
    let (server, w, q) = a_folder();
    server.file("/old/site/x", "theirs");
    server.file("/plain", "a file");
    for to in ["/old/site", "/plain", "/site", "/site/deep/site", "/site2"] {
        let end = w.end(q.move_item(site(), None, folder("site"), to.into()));
        assert!(matches!(end.state, TransferState::Failed { .. }), "{to}");
        assert!(is_whole(&server, "/site"), "{to}");
    }
    assert!(server.moves.lock().unwrap().is_empty() && w.conflicts.lock().unwrap().is_empty());
    assert_eq!(server.read("/old/site/x").unwrap(), b"theirs");
}

#[test]
fn stopped_halfway_everything_is_still_there() {
    let (server, w, q) = a_folder();
    *server.pace.lock().unwrap() = Duration::from_millis(15);
    let id = q.move_item(site(), None, folder("site"), "/renamed".into());
    w.wait("some of it copied", |u| u.id == id && u.files_done > 0);
    q.cancel(id);
    assert_eq!(w.end(id).state, TransferState::Cancelled);
    assert!(is_whole(&server, "/site"));
    // Trying again finishes it, without taking its own copies for someone else's.
    *server.pace.lock().unwrap() = Duration::ZERO;
    w.done(q.retry(id).unwrap());
    assert!(is_whole(&server, "/renamed") && gone(&server, "/site"));
}

#[test]
fn what_changes_meanwhile_comes_along() {
    let (server, w, q) = a_folder();
    *server.meanwhile.lock().unwrap() = Some(Box::new(|s| {
        s.file("/site/a", "a newer a");
        s.file("/site/new", "just uploaded");
    }));
    w.done(q.move_item(site(), None, folder("site"), "/renamed".into()));
    assert_eq!(server.read("/renamed/a").unwrap(), b"a newer a");
    assert_eq!(server.read("/renamed/new").unwrap(), b"just uploaded");
    assert!(gone(&server, "/site"));
}

#[test]
fn a_missing_copy_keeps_the_originals() {
    let (server, w, q) = a_folder();
    // Someone deletes a copy before the end: it is made again before any original goes.
    *server.meanwhile.lock().unwrap() = Some(Box::new(|s| {
        s.files.lock().unwrap().retain(|k, _| !k.starts_with("/renamed"));
    }));
    w.done(q.move_item(site(), None, folder("site"), "/renamed".into()));
    assert!(is_whole(&server, "/renamed"));
}

#[test]
fn originals_that_cant_be_deleted_are_reported() {
    let (server, w, q) = a_folder();
    *server.kept.lock().unwrap() = Some("/site/d".into());
    let id = q.move_item(site(), None, folder("site"), "/renamed".into());
    let TransferState::Failed { message } = w.end(id).state else { panic!("should fail") };
    assert!(message.contains("not all originals could be deleted"), "{message}");
    assert!(is_whole(&server, "/renamed") && server.read("/site/d").is_some());
    *server.kept.lock().unwrap() = None;
    w.done(q.retry(id).unwrap());
    assert!(is_whole(&server, "/renamed") && gone(&server, "/site"));
}

#[test]
fn two_things_never_end_up_in_one_place() {
    let (server, w, q) = a_folder();
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let ids = [q.move_item(site(), None, folder("site"), "/both".into()), q.move_item(site(), None, folder("site2"), "/both".into())];
    let done: Vec<bool> = ids.iter().map(|id| w.end(*id).state == TransferState::Done).collect();
    assert_ne!(done[0], done[1], "exactly one gets the place");
    assert_ne!(is_whole(&server, "/site"), done[0]);
    assert_ne!(server.read("/site2/next to it").is_some(), done[1]);
}

#[tokio::test]
async fn a_plain_move_never_replaces_anything() {
    let (server, _, _) = a_folder();
    server.file("/old/a", "theirs");
    let c = FileCommands { fs: Arc::new(MemoryFs(server.clone())), disk: Arc::new(Disk) };
    let a = FileEntry::new("/site", "a");
    // The pretend server would replace it without a word.
    assert!(c.move_to(&a, "/old").await.is_err());
    assert!(c.move_to(&a, "/site").await.is_err(), "it is there already");
    assert!(c.move_to(&a, "/nowhere").await.is_err());
    assert!(c.move_to(&folder("site"), "/site/deep").await.is_err(), "not into itself");
    assert_eq!(server.read("/old/a").unwrap(), b"theirs");
    assert_eq!(c.move_to(&a, "/site2").await.unwrap(), "/site2/a");
    assert!(server.read("/site/a").is_none() && server.read("/site2/a").is_some());
}

#[test]
fn public_files_stay_public() {
    let (server, w, q) = a_folder();
    server.public.lock().unwrap().extend(["/site/a".to_string(), "/site/deep/er/c".into()]);
    w.done(q.move_item(site(), None, folder("site"), "/renamed".into()));
    let public = server.public.lock().unwrap();
    assert!(public.contains("/renamed/a") && public.contains("/renamed/deep/er/c") && !public.contains("/renamed/d"));
    assert!(w.access_lost.lock().unwrap().is_empty());
}

#[test]
fn asks_once_before_an_access_list_gets_lost() {
    for (hidden, asked_about) in [(true, None), (false, Some("/site/a"))] {
        let (server, w, q) = a_folder();
        server.public.lock().unwrap().extend(["/site/a".to_string()]);
        server.hides_access.store(hidden, SeqCst);
        server.fixes_access.store(!hidden, SeqCst);
        let id = q.move_item(site(), None, folder("site"), "/renamed".into());
        assert_eq!(w.end(id).state, TransferState::Cancelled);
        assert!(is_whole(&server, "/site"), "nothing was deleted");
        assert!(!server.moves.lock().unwrap().iter().any(|m| m.starts_with("delete")));
        assert_eq!(w.access_lost.lock().unwrap().len(), 1);
        if let Some(file) = asked_about {
            assert_eq!(w.access_lost.lock().unwrap()[0], file);
        }
        // Yes counts for all of it.
        w.go_on.store(true, SeqCst);
        w.done(q.retry(id).unwrap());
        assert!(is_whole(&server, "/renamed") && gone(&server, "/site"));
        assert_eq!(w.access_lost.lock().unwrap().len(), 2);
    }
}
