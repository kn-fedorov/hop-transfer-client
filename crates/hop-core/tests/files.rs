//! What the panes can do to files and folders, and sync plans, against a pretend server.

mod support;

use std::sync::Arc;

use hop_core::application::file_commands::FileCommands;
use hop_core::application::file_queries::FileQueries;
use hop_core::domain::error::HopError;
use hop_core::domain::file::FileSystem;
use hop_core::domain::sync::*;
use hop_core::infrastructure::local_disk::Disk;
use support::*;

fn open(server: &Arc<Server>) -> (FileCommands, FileQueries) {
    let fs: Arc<dyn FileSystem> = Arc::new(MemoryFs(server.clone()));
    (FileCommands { fs: fs.clone(), disk: Arc::new(Disk) }, FileQueries { fs, disk: Arc::new(Disk) })
}

fn options(direction: SyncDirection, delete_missing: bool) -> SyncOptions {
    SyncOptions { direction, compare: SyncCompare::Size, delete_missing, skip: vec![".DS_Store".into()] }
}

#[tokio::test]
async fn new_folder_rename_duplicate_delete() {
    let server = Server::new();
    server.file("/a.txt", "hello");
    let (c, q) = open(&server);
    assert_eq!(c.create_folder("/", "docs").await.unwrap(), "/docs");
    for bad in ["", "..", "a/b", "x\ny"] {
        assert!(matches!(c.create_folder("/", bad).await, Err(HopError::InvalidName { .. })), "{bad:?}");
    }
    let find = |v: Vec<hop_core::domain::file::FileEntry>, n: &str| v.into_iter().find(|e| e.name == n).unwrap();
    let a = find(q.list("/").await.unwrap(), "a.txt");
    assert!(matches!(c.rename(&a, "../a").await, Err(HopError::InvalidName { .. })));
    assert_eq!(c.duplicate(&a).await.unwrap(), "/a 2.txt");
    assert_eq!(c.duplicate(&a).await.unwrap(), "/a 3.txt");
    assert_eq!(server.read("/a 3.txt").unwrap(), b"hello");
    assert_eq!(server.node("/a 3.txt").mode, Some(0o644));
    c.rename(&a, "b.txt").await.unwrap();
    c.set_permissions(&find(q.list("/").await.unwrap(), "b.txt"), 0o600).await.unwrap();
    assert_eq!(server.node("/b.txt").mode, Some(0o600));
    server.folder("/docs/sub");
    server.file("/docs/sub/x", "x");
    server.file("/docsy", "a neighbour");
    let docs = find(q.list("/").await.unwrap(), "docs");
    assert!(c.duplicate(&docs).await.is_err());
    c.delete(&[docs]).await.unwrap();
    assert_eq!(server.names(), ["/a 2.txt", "/a 3.txt", "/b.txt", "/docsy"]);
}

#[tokio::test]
async fn plans_each_direction() {
    let (server, dir) = (Server::new(), tempfile::tempdir().unwrap());
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    std::fs::write(dir.path().join("sub/mine"), "1").unwrap();
    std::fs::write(dir.path().join("same"), "1").unwrap();
    std::fs::write(dir.path().join(".DS_Store"), "1").unwrap();
    server.folder("/r");
    server.file("/r/same", "2");
    server.file("/r/theirs", "22");
    let (_, q) = open(&server);
    let plan = async |o| {
        let p = q.plan_sync(&text(dir.path()), "/r", &o).await.unwrap();
        assert_eq!(p.unchanged, 1);
        p.items.into_iter().map(|i| (i.path, i.action)).collect::<Vec<_>>()
    };
    use SyncAction::*;
    let mine = |a| ("sub/mine".to_string(), a);
    let theirs = |a| ("theirs".to_string(), a);
    assert_eq!(plan(options(SyncDirection::Upload, false)).await, [mine(Upload)]);
    assert_eq!(plan(options(SyncDirection::Upload, true)).await, [mine(Upload), theirs(DeleteRemote)]);
    assert_eq!(plan(options(SyncDirection::Mirror, false)).await, [mine(Upload), theirs(DeleteRemote)]);
    assert_eq!(plan(options(SyncDirection::Download, false)).await, [theirs(Download)]);
    assert_eq!(plan(options(SyncDirection::Download, true)).await, [theirs(Download), mine(DeleteLocal)]);
}

/// An unreadable server folder must never look like an empty one: a sync
/// from it with "delete missing" would then empty the local folder.
#[tokio::test]
async fn a_folder_that_cannot_be_read_is_not_an_empty_one() {
    let (server, dir) = (Server::new(), tempfile::tempdir().unwrap());
    std::fs::write(dir.path().join("precious"), "1").unwrap();
    let (_, q) = open(&server);
    let here = text(dir.path());
    let missing = q.plan_sync(&here, "/not-there", &options(SyncDirection::Download, true)).await;
    assert!(missing.is_err(), "{missing:?}");
    for d in [SyncDirection::Upload, SyncDirection::Mirror, SyncDirection::Download] {
        *server.list_errors.lock().unwrap() = vec![HopError::connection("gone")];
        assert!(q.plan_sync(&here, "/", &options(d, true)).await.is_err(), "{d:?}");
    }
    // Uploading to a folder that isn't there yet is fine: everything is new.
    let plan = q.plan_sync(&here, "/not-there", &options(SyncDirection::Mirror, true)).await.unwrap();
    assert_eq!(plan.items.len(), 1);
}
