//! Copies of files and folders next to the original: all of it, or nothing.

mod support;

use std::sync::atomic::Ordering::SeqCst;
use std::sync::Arc;
use std::time::Duration;

use hop_core::application::transfers::TransferService;
use hop_core::domain::error::HopError;
use hop_core::domain::file::FileEntry;
use hop_core::domain::site::Site;
use hop_core::domain::transfer::*;
use support::*;

const FILES: [(&str, usize); 4] = [("a", 5000), ("b", 0), (".hidden", 12_000), ("deep/er/c", 9000)];

/// `objects`: like S3, else like SFTP.
fn a_folder(objects: bool) -> (Arc<Server>, Arc<Watcher>, TransferService) {
    let (server, w) = (Server::new(), Watcher::new(ConflictAction::Skip, false));
    server.copies.store(objects, SeqCst);
    for f in ["/v1.2", "/v1.2/deep", "/v1.2/deep/er", "/v1.2/empty", "/v1.2x"] {
        server.folder(f);
    }
    for (i, (name, size)) in FILES.iter().enumerate() {
        server.file(&format!("/v1.2/{name}"), noise(*size, i as u64 + 1));
    }
    server.files.lock().unwrap().get_mut("/v1.2/a").unwrap().mode = Some(0o755);
    server.files.lock().unwrap().get_mut("/v1.2/deep").unwrap().mode = Some(0o700);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 2);
    (server, w, q)
}

fn folder() -> FileEntry {
    FileEntry { is_dir: true, permissions: Some(0o750), ..FileEntry::new("/", "v1.2") }
}

fn is_whole(server: &Server, at: &str) -> bool {
    FILES.iter().enumerate().all(|(i, (name, size))| server.read(&format!("{at}/{name}")) == Some(noise(*size, i as u64 + 1)))
        && server.files.lock().unwrap().contains_key(&format!("{at}/empty"))
}

/// What is there besides the original.
fn others(server: &Server) -> Vec<String> {
    server.files.lock().unwrap().keys().filter(|k| *k != "/" && *k != "/v1.2" && !k.starts_with("/v1.2/") && *k != "/v1.2x").cloned().collect()
}

#[test]
fn copies_everything_in_a_folder() {
    for objects in [false, true] {
        let (server, w, q) = a_folder(objects);
        // Names in the skip list belong in a duplicate too.
        q.set_options(TransferOptions { skip: vec![".hidden".into()], file_mode: Some(0o600), ..Default::default() });
        let end = w.done(q.duplicate(site(), None, folder()));
        assert_eq!((end.direction, end.files_done, end.destination.as_str()), (TransferDirection::Duplicate, 4, "/"));
        assert_eq!(end.bytes_done, end.bytes_total);
        assert!(is_whole(&server, "/v1.2 2") && is_whole(&server, "/v1.2"));
        assert_eq!(w.saved.lock().unwrap()[0].1.path, "/v1.2 2");
        assert!(others(&server).iter().all(|p| p.starts_with("/v1.2 2")), "{:?}", others(&server));
        if !objects {
            assert_eq!(server.node("/v1.2 2/a").mode, Some(0o755));
            assert_eq!(server.node("/v1.2 2/a").modified, Some(1_700_000_000));
            assert_eq!((server.node("/v1.2 2").mode, server.node("/v1.2 2/deep").mode), (Some(0o750), Some(0o700)));
        }
        w.done(q.duplicate(site(), None, folder()));
        assert!(is_whole(&server, "/v1.2 3"));
    }
}

#[test]
fn a_dead_line_costs_little() {
    for objects in [false, true] {
        let (server, w, q) = a_folder(objects);
        *server.cuts.lock().unwrap() = vec![4000, 9000, 6000];
        let end = w.done(q.duplicate(site(), None, folder()));
        assert!(is_whole(&server, "/v1.2 2"));
        assert_eq!((end.bytes_done, end.files_done), (end.bytes_total, 4), "nothing is counted twice");
        assert!(others(&server).iter().all(|p| p.starts_with("/v1.2 2") && !p.contains("unfinished")));
    }
}

#[test]
fn stopped_halfway_leaves_nothing() {
    for objects in [false, true] {
        let (server, w, q) = a_folder(objects);
        *server.pace.lock().unwrap() = Duration::from_millis(10);
        let id = q.duplicate(site(), None, folder());
        w.wait("some of it copied", |u| u.id == id && u.files_done > 0);
        if !objects {
            assert!(others(&server).iter().all(|p| p.starts_with("/v1.2 2 (unfinished)")), "its name says so");
        }
        q.cancel(id);
        assert_eq!(w.end(id).state, TransferState::Cancelled);
        assert_eq!(others(&server), [""; 0]);
        assert!(is_whole(&server, "/v1.2"));
        *server.pace.lock().unwrap() = Duration::ZERO;
        w.done(q.retry(id).unwrap());
        assert!(is_whole(&server, "/v1.2 2"));
    }
}

#[test]
fn a_file_that_cant_be_copied_leaves_nothing() {
    let (server, w, _) = a_folder(false);
    let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1);
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let id = q.duplicate(site(), None, folder());
    w.wait("under way", |u| u.id == id && u.files_done > 0);
    // The last one goes away.
    server.files.lock().unwrap().remove("/v1.2/deep/er/c");
    assert!(matches!(w.end(id).state, TransferState::Failed { .. }));
    assert_eq!(others(&server), [""; 0]);
}

#[test]
fn says_what_it_couldnt_delete() {
    let (server, w, q) = a_folder(true);
    *server.pace.lock().unwrap() = Duration::from_millis(10);
    *server.kept.lock().unwrap() = Some("/v1.2 2/a".into());
    let id = q.duplicate(site(), None, folder());
    w.wait("a copied", |u| u.id == id && server.read("/v1.2 2/a").is_some());
    q.cancel(id);
    let TransferState::Failed { message } = w.end(id).state else { panic!("should say so") };
    assert!(message.starts_with("Stopped. “v1.2 2” isn't complete"), "{message}");
}

#[test]
fn two_at_once_get_two_names() {
    let (server, w, q) = a_folder(false);
    let ids = [q.duplicate(site(), None, folder()), q.duplicate(site(), None, folder())];
    for id in ids {
        w.done(id);
    }
    assert!(is_whole(&server, "/v1.2 2") && is_whole(&server, "/v1.2 3"));
}

#[test]
fn a_name_taken_meanwhile_is_left_alone() {
    let (server, w, q) = a_folder(false);
    *server.pace.lock().unwrap() = Duration::from_millis(5);
    let id = q.duplicate(site(), None, folder());
    w.wait("under way", |u| u.id == id && u.files_done > 0);
    server.file("/v1.2 2", "theirs");
    w.done(id);
    assert_eq!(server.read("/v1.2 2").unwrap(), b"theirs");
    assert!(is_whole(&server, "/v1.2 3"));
}

#[test]
fn refuses_a_link_to_a_folder_it_cant_copy() {
    let (server, w, q) = a_folder(false);
    let TransferState::Failed { message } = w.end(q.duplicate(site(), None, FileEntry { is_symlink: true, ..folder() })).state else { panic!("should fail") };
    assert!(message.contains("“v1.2” is a link to a folder"), "{message}");
    assert_eq!(others(&server), [""; 0]);
}

#[test]
fn large_files_go_the_same_way() {
    let (server, w, q) = a_folder(false);
    w.done(q.duplicate(site(), None, FileEntry { size: 5000, modified: Some(1_700_000_000), permissions: Some(0o755), ..FileEntry::new("/v1.2", "a") }));
    assert_eq!(server.read("/v1.2/a 2").unwrap(), noise(5000, 1));
    assert_eq!(server.node("/v1.2/a 2").mode, Some(0o755));
}

/// On this Mac: links stay links, tags and other extras come along, and nothing is followed.
#[test]
fn on_this_computer() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("site");
    std::fs::create_dir_all(root.join("sub/closed")).unwrap();
    std::fs::write(root.join("sub/closed/f"), "deep").unwrap();
    std::fs::write(root.join("run.sh"), "x").unwrap();
    std::fs::set_permissions(root.join("run.sh"), std::fs::Permissions::from_mode(0o555)).unwrap();
    symlink("..", root.join("round")).unwrap();
    symlink("nowhere", root.join("broken")).unwrap();
    let tagged = std::process::Command::new("xattr").args(["-w", "com.example.note", "kept"]).arg(root.join("sub/closed/f")).status().unwrap();
    assert!(tagged.success());
    std::fs::set_permissions(root.join("sub/closed"), std::fs::Permissions::from_mode(0o555)).unwrap();

    let w = Watcher::new(ConflictAction::Skip, false);
    let hosts = hop_core::infrastructure::known_hosts::KnownHosts { primary: dir.path().join("none"), extra: vec![] };
    let log = Arc::new(hop_core::infrastructure::activity_log::MemoryLog::default());
    let q = queue(Arc::new(hop_core::infrastructure::connector::ProtocolConnector::new(hosts, log)), w.clone(), 2);
    let entry = |p: &std::path::Path| FileEntry { is_dir: true, permissions: Some(0o755), ..FileEntry::new(&dir.path().to_string_lossy(), &p.file_name().unwrap().to_string_lossy()) };
    let end = w.done(q.duplicate(Site::local(), None, entry(&root)));
    assert_eq!((end.files_done, end.bytes_done), (4, end.bytes_total));
    let copy = dir.path().join("site 2");
    assert_eq!(std::fs::read(copy.join("sub/closed/f")).unwrap(), b"deep");
    assert_eq!(std::fs::read_link(copy.join("round")).unwrap().to_str(), Some(".."));
    assert_eq!(std::fs::read_link(copy.join("broken")).unwrap().to_str(), Some("nowhere"));
    let mode = |p: &str| std::fs::metadata(copy.join(p)).unwrap().permissions().mode() & 0o777;
    assert_eq!((mode("run.sh"), mode("sub/closed")), (0o555, 0o555));
    let note = std::process::Command::new("xattr").args(["-p", "com.example.note"]).arg(copy.join("sub/closed/f")).output().unwrap();
    assert_eq!(String::from_utf8_lossy(&note.stdout).trim(), "kept");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 2);

    // A pipe has no end: refused, and nothing stays behind.
    assert!(std::process::Command::new("mkfifo").arg(root.join("pipe")).status().unwrap().success());
    assert!(matches!(w.end(q.duplicate(Site::local(), None, entry(&root))).state, TransferState::Failed { .. }));
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 2);
    for p in [&root, &copy] {
        std::fs::set_permissions(p.join("sub/closed"), std::fs::Permissions::from_mode(0o755)).unwrap();
    }
}

#[tokio::test]
async fn folders_need_the_queue() {
    let (server, _, _) = a_folder(false);
    let c = hop_core::application::file_commands::FileCommands { fs: Arc::new(MemoryFs(server)), disk: Arc::new(hop_core::infrastructure::local_disk::Disk) };
    assert!(matches!(c.duplicate(&folder()).await, Err(HopError::Local { .. })));
}

#[test]
fn copies_into_another_folder() {
    for objects in [false, true] {
        let (server, w, q) = a_folder(objects);
        server.folder("/to");
        w.done(q.copy_into(site(), None, folder(), "/to".into()));
        assert!(is_whole(&server, "/to/v1.2") && is_whole(&server, "/v1.2"), "it keeps its name");
        let end = w.done(q.copy_into(site(), None, folder(), "/to".into()));
        assert_eq!(end.destination, "/to");
        assert!(is_whole(&server, "/to/v1.2") && is_whole(&server, "/to/v1.2 2"), "and never replaces anything");
        let a = FileEntry { size: 5000, ..FileEntry::new("/v1.2", "a") };
        w.done(q.copy_into(site(), None, a, "/to".into()));
        assert_eq!(server.read("/to/a"), server.read("/v1.2/a"));
        for inside in ["/v1.2", "/v1.2/deep"] {
            assert!(matches!(w.end(q.copy_into(site(), None, folder(), inside.into())).state, TransferState::Failed { .. }), "not into itself");
        }
        assert!(others(&server).iter().all(|p| p.starts_with("/to")), "{:?}", others(&server));
    }
}
