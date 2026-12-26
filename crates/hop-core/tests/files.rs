//! What the panes can do to files and folders, and sync plans, against a pretend server.

mod support;

use std::sync::Arc;

use hop_core::application::file_commands::FileCommands;
use hop_core::application::file_queries::FileQueries;
use hop_core::domain::error::HopError;
use hop_core::application::search::{self, SearchEnd, SearchLimits, SearchReport, SearchWatcher};
use hop_core::application::permissions::{PermissionProgress, PermissionReport, PermissionWatcher, PermissionsInside};
use hop_core::domain::file::{FileEntry, FileSystem, Progress, PutBack, Resume};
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

/// Files exactly as given, Run too.
fn all(folders: u32, files: u32) -> PermissionsInside {
    PermissionsInside { folders, files, kept_in_files: 0 }
}

/// Stops once so many items are changed.
struct Until(u64);
impl PermissionWatcher for Until {
    fn goes_on(&self, p: PermissionProgress) -> bool {
        assert!(p.done + p.failed <= p.found, "{p:?}");
        p.done < self.0
    }
}

/// Stops while Hop is still looking for what there is.
struct WhileLooking(u64);
impl PermissionWatcher for WhileLooking {
    fn goes_on(&self, p: PermissionProgress) -> bool {
        assert!(!p.found_all, "goes no further");
        p.found < self.0
    }
}

#[tokio::test]
async fn files_keep_their_run_setting() {
    let server = Server::new();
    server.folder("/site");
    for (f, mode) in [("/site/run.sh", Some(0o755)), ("/site/plain", Some(0o664)), ("/site/mine", Some(0o4700)), ("/site/unknown", None)] {
        server.file(f, "x");
        server.files.lock().unwrap().get_mut(f).unwrap().mode = mode;
    }
    let mode = |p: &str| server.node(p).mode;
    let (c, _) = open(&server);
    let site = FileEntry { is_dir: true, ..FileEntry::new("/", "site") };
    let r = c.set_permissions_inside(&site, PermissionsInside { kept_in_files: 0o111, ..all(0o750, 0o640) }, &Until(u64::MAX)).await.unwrap();
    assert_eq!((mode("/site/run.sh"), mode("/site/plain"), mode("/site/mine")), (Some(0o751), Some(0o640), Some(0o4740)));
    assert_eq!((r.done, r.failed, mode("/site/unknown"), mode("/site")), (4, 1, None, Some(0o750)));
    assert!(r.reason.unwrap().contains("/site/unknown"));
    // One of the three chosen, the others left.
    c.set_permissions_inside(&site, PermissionsInside { kept_in_files: 0o011, ..all(0o750, 0o740) }, &Until(u64::MAX)).await.unwrap();
    assert_eq!((mode("/site/run.sh"), mode("/site/plain")), (Some(0o751), Some(0o740)));
}

#[tokio::test]
async fn stopping_permissions_halfway() {
    let server = Server::new();
    server.folder("/site");
    server.folder("/site/sub");
    for n in 0..100 {
        server.file(&format!("/site/sub/{n}"), "x");
    }
    let changed = || server.files.lock().unwrap().iter().filter(|(p, n)| p.starts_with("/site") && matches!(n.mode, Some(0o600 | 0o700))).count() as u64;
    let (c, _) = open(&server);
    let site = FileEntry { is_dir: true, ..FileEntry::new("/", "site") };
    let r = c.set_permissions_inside(&site, all(0o700, 0o600), &WhileLooking(2)).await.unwrap();
    assert_eq!((r.stopped, r.done, r.total, changed()), (true, 0, None, 0));
    let r = c.set_permissions_inside(&site, all(0o700, 0o600), &Until(40)).await.unwrap();
    assert!(r.stopped && (40..100).contains(&r.done), "{r:?}");
    assert_eq!((r.failed, r.total, changed()), (0, Some(102), r.done), "says what was really changed");
    let r = c.set_permissions_inside(&site, all(0o700, 0o600), &Until(102)).await.unwrap();
    assert_eq!((r.stopped, r.done, changed()), (false, 102, 102));
}

#[tokio::test]
async fn permissions_for_everything_inside() {
    let server = Server::new();
    for f in ["/site", "/site/sub", "/site/sub/deep", "/site2"] {
        server.folder(f);
    }
    for f in ["/site/a", "/site/run.sh", "/site/sub/deep/b", "/site2/c"] {
        server.file(f, "x");
    }
    let mode = |p: &str| server.node(p).mode;
    server.files.lock().unwrap().get_mut("/site/run.sh").unwrap().mode = Some(0o4755);
    let (c, _) = open(&server);
    let site = FileEntry { is_dir: true, permissions: Some(0o2755), ..FileEntry::new("/", "site") };
    let r = c.set_permissions_inside(&site, all(0o750, 0o640), &Until(u64::MAX)).await.unwrap();
    assert_eq!(r, PermissionReport { done: 6, total: Some(6), ..Default::default() });
    assert_eq!((mode("/site"), mode("/site/sub"), mode("/site/sub/deep")), (Some(0o2750), Some(0o750), Some(0o750)));
    assert_eq!((mode("/site/a"), mode("/site/run.sh"), mode("/site/sub/deep/b")), (Some(0o640), Some(0o4640), Some(0o640)));
    assert_eq!(mode("/site2/c"), Some(0o644), "a neighbour");

    // What fails is counted, and the rest is still changed.
    server.attr_errors.lock().unwrap().extend([("/site/a".to_string(), HopError::remote("not yours")), ("/site/sub/deep".into(), HopError::remote("not yours either"))]);
    let r = c.set_permissions_inside(&site, all(0o700, 0o600), &Until(u64::MAX)).await.unwrap();
    assert_eq!((r.done, r.failed, r.reason.as_deref()), (4, 2, Some("not yours")));
    assert_eq!((mode("/site/a"), mode("/site/sub/deep/b"), mode("/site")), (Some(0o640), Some(0o600), Some(0o2700)));

    // A lost connection ends it, and says how far it got.
    server.attr_errors.lock().unwrap().insert("/site/sub".into(), HopError::connection("gone"));
    let e = c.set_permissions_inside(&site, all(0o755, 0o644), &Until(u64::MAX)).await.unwrap_err();
    assert!(e.is_connection_lost() && e.to_string().contains("Only 4 of 6 items were changed"), "{e}");
}

/// On a real disk: links stay alone, closed folders open first, and closing them works too.
#[tokio::test]
async fn permissions_inside_on_this_computer() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let (root, outside) = (dir.path().join("root"), dir.path().join("outside"));
    std::fs::create_dir_all(root.join("sub/closed")).unwrap();
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(outside.join("f"), "x").unwrap();
    std::fs::write(root.join("sub/closed/f"), "x").unwrap();
    symlink(&outside, root.join("sub/out")).unwrap();
    symlink(outside.join("f"), root.join("out")).unwrap();
    symlink("..", root.join("round")).unwrap();
    let chmod = |p: &std::path::Path, m: u32| std::fs::set_permissions(p, std::fs::Permissions::from_mode(m)).unwrap();
    let mode = |p: &std::path::Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    chmod(&outside.join("f"), 0o604);
    chmod(&outside, 0o705);
    chmod(&root.join("sub/closed"), 0);

    let fs: Arc<dyn FileSystem> = Arc::new(hop_core::infrastructure::protocols::local::LocalFs::new(None));
    let c = FileCommands { fs, disk: Arc::new(Disk) };
    let folder = FileEntry { is_dir: true, ..FileEntry::new(&text(dir.path()), "root") };
    let r = c.set_permissions_inside(&folder, all(0o755, 0o600), &Until(u64::MAX)).await.unwrap();
    assert_eq!(r, PermissionReport { done: 4, links: 3, total: Some(4), ..Default::default() });
    assert_eq!((mode(&root.join("sub/closed")), mode(&root.join("sub/closed/f"))), (0o755, 0o600));
    assert_eq!((mode(&outside), mode(&outside.join("f"))), (0o705, 0o604));

    let r = c.set_permissions_inside(&folder, all(0o400, 0o400), &Until(u64::MAX)).await.unwrap();
    assert_eq!((r.done, r.failed), (4, 0));
    assert_eq!(mode(&root), 0o400);
    // Read but not entered: it looks empty, which must not pass for done.
    let folder = FileEntry { permissions: Some(0o400), ..folder };
    let r = c.set_permissions_inside(&folder, all(0o400, 0o644), &Until(u64::MAX)).await.unwrap();
    assert_eq!((r.done, r.failed), (0, 1), "{r:?}");
    let r = c.set_permissions_inside(&folder, all(0o755, 0o644), &Until(u64::MAX)).await.unwrap();
    assert_eq!((r.done, r.failed, mode(&root.join("sub/closed/f"))), (4, 0, 0o644));
}

#[tokio::test]
async fn new_file() {
    let server = Server::new();
    server.file("/a.txt", "hello");
    let (c, _) = open(&server);
    assert_eq!(c.create_file("/", "b.txt").await.unwrap(), "/b.txt");
    assert_eq!(server.read("/b.txt").unwrap(), b"");
    let e = c.create_file("/", "a.txt").await.unwrap_err();
    assert!(e.to_string().contains("already has something called “a.txt”"), "{e}");
    for bad in ["", "..", "a/b", "x\ny"] {
        assert!(matches!(c.create_file("/", bad).await, Err(HopError::InvalidName { .. })), "{bad:?}");
    }
    assert_eq!(server.read("/a.txt").unwrap(), b"hello");

    let dir = tempfile::tempdir().unwrap();
    let c = FileCommands { fs: Arc::new(hop_core::infrastructure::protocols::local::LocalFs::new(None)), disk: Arc::new(Disk) };
    let here = text(dir.path());
    std::os::unix::fs::symlink("nowhere", dir.path().join("broken")).unwrap();
    assert_eq!(std::fs::read(c.create_file(&here, "new").await.unwrap()).unwrap(), b"");
    std::fs::write(dir.path().join("new"), "mine").unwrap();
    assert!(c.create_file(&here, "new").await.is_err() && c.create_file(&here, "broken").await.is_err());
    assert_eq!(std::fs::read(dir.path().join("new")).unwrap(), b"mine");
    assert!(!dir.path().join("nowhere").exists());
}

#[tokio::test]
async fn puts_back_only_what_is_as_it_was() {
    let server = Server::new();
    server.folder("/docs");
    server.file("/a", "one");
    server.file("/b", "two");
    let (c, q) = open(&server);
    let left = |path: &str| { let (q, path) = (q.clone(), path.to_string()); async move { q.stat(&path).await.unwrap() } };
    let back = |left: FileEntry, to: &str| PutBack { left, to: to.into() };

    // The second took the name that the first gave up.
    c.rename(&left("/a").await, "x").await.unwrap();
    c.rename(&left("/b").await, "a").await.unwrap();
    c.put_back(&[back(left("/a").await, "/b"), back(left("/x").await, "/a")]).await.unwrap();
    assert_eq!((server.read("/a").unwrap(), server.read("/b").unwrap()), (b"one".to_vec(), b"two".to_vec()));

    let moved = c.move_to(&left("/b").await, "/docs").await.unwrap();
    let step = back(left(&moved).await, "/b");
    // Its old place was taken.
    server.file("/b", "theirs");
    let why = c.put_back(std::slice::from_ref(&step)).await.unwrap_err().to_string();
    assert!(why.contains("already has something called “b”"), "{why}");
    server.files.lock().unwrap().remove("/b");
    // It was changed.
    server.file("/docs/b", "longer than before");
    let why = c.put_back(std::slice::from_ref(&step)).await.unwrap_err().to_string();
    assert!(why.contains("“b” was changed since"), "{why}");
    // It is gone, and then nothing else goes back either.
    server.files.lock().unwrap().remove("/docs/b");
    let why = c.put_back(&[back(left("/a").await, "/a2"), step]).await.unwrap_err().to_string();
    assert!(why.contains("“b” isn’t there any more"), "{why}");
    assert_eq!(server.names(), ["/a"]);
}

#[tokio::test]
async fn removes_only_what_is_still_empty() {
    let server = Server::new();
    let (c, q) = open(&server);
    let folder = q.stat(&c.create_folder("/", "new").await.unwrap()).await.unwrap();
    let file = q.stat(&c.create_file("/", "note").await.unwrap()).await.unwrap();
    server.file("/new/x", "x");
    server.file("/note", "text");
    assert!(c.remove_untouched(&folder).await.unwrap_err().to_string().contains("“new” isn’t empty any more"));
    assert!(c.remove_untouched(&file).await.unwrap_err().to_string().contains("“note” was changed since"));
    assert_eq!(server.names(), ["/new/x", "/note"]);
    server.files.lock().unwrap().remove("/new/x");
    server.files.lock().unwrap().get_mut("/new").unwrap().mode = Some(0o700);
    assert!(c.remove_untouched(&folder).await.is_err(), "its permissions were changed");
    server.files.lock().unwrap().remove("/note");
    server.folder("/note");
    assert!(c.remove_untouched(&file).await.is_err(), "it is a folder now");
    let now = q.stat("/new").await.unwrap();
    c.remove_untouched(&now).await.unwrap();
    let left: Vec<_> = q.list("/").await.unwrap().into_iter().map(|e| e.path).collect();
    assert_eq!(left, ["/note"]);
}

#[tokio::test]
async fn lists_everything_in_a_folder_or_fails() {
    let server = Server::new();
    server.folder("/d");
    server.folder("/d/empty");
    server.file("/d/a", "12");
    let (c, q) = open(&server);
    let d = q.stat("/d").await.unwrap();
    let all: Vec<_> = c.contents(&d).await.unwrap().into_iter().map(|e| (e.path, e.size)).collect();
    assert_eq!(all, [("/d".into(), 0), ("/d/a".into(), 2), ("/d/empty".into(), 0)]);
    server.list_errors.lock().unwrap().push(HopError::remote("no"));
    assert!(c.contents(&d).await.is_err());
    // A name that a transfer leaves out.
    server.planted.lock().unwrap().push("../up".into());
    assert!(c.contents(&d).await.is_err());
}

/// Looks for a piece of a name, and stops after so many folders.
struct Looking {
    text: &'static str,
    stop_after: u64,
    found: std::sync::Mutex<Vec<String>>,
}

impl Looking {
    fn new(text: &'static str, stop_after: u64) -> Self {
        Self { text, stop_after, found: Default::default() }
    }
    fn found(&self) -> Vec<String> {
        self.found.lock().unwrap().clone()
    }
}

impl SearchWatcher for Looking {
    fn matching(&self, names: Vec<String>) -> Vec<u32> {
        (0..).zip(&names).filter(|(_, n)| n.contains(self.text)).map(|(i, _)| i).collect()
    }
    fn found(&self, items: Vec<FileEntry>, folders: u64) -> bool {
        self.found.lock().unwrap().extend(items.into_iter().map(|e| e.path));
        folders < self.stop_after
    }
}

#[tokio::test]
async fn searches_subfolders_nearest_first() {
    let server = Server::new();
    for d in ["/site", "/site/a", "/site/a/note folder", "/site/a/deep", "/site/.git", "/other"] {
        server.folder(d);
    }
    for f in ["/site/note", "/site/a/note.txt", "/site/a/deep/my note", "/site/a/deep/else", "/site/.git/note", "/other/note"] {
        server.file(f, "x");
    }
    let (_, q) = open(&server);
    let l = Looking::new("note", u64::MAX);
    let r = q.search_inside("/site", false, &l).await.unwrap();
    assert_eq!(l.found(), ["/site/note", "/site/a/note folder", "/site/a/note.txt", "/site/a/deep/my note"]);
    assert_eq!(r, SearchReport { folders: 4, ..Default::default() });
    let l = Looking::new("note", u64::MAX);
    assert_eq!(q.search_inside("/site", true, &l).await.unwrap().folders, 5);
    assert!(l.found().contains(&"/site/.git/note".to_string()));

    // Names that would lead elsewhere are neither found nor entered.
    server.planted.lock().unwrap().extend(["../note".to_string(), "note/../..".into()]);
    let l = Looking::new("note", u64::MAX);
    q.search_inside("/site", false, &l).await.unwrap();
    assert_eq!(l.found().len(), 4);
}

#[tokio::test]
async fn a_search_says_what_it_left_out() {
    let server = Server::new();
    for n in 0..20 {
        server.folder(&format!("/d{n:02}"));
        server.file(&format!("/d{n:02}/note"), "x");
    }
    let (_, q) = open(&server);
    let fs = MemoryFs(server.clone());
    let few = SearchLimits { at_once: 1, folders: 100, results: 100 };

    let l = Looking::new("note", 6);
    let r = q.search_inside("/", false, &l).await.unwrap();
    assert_eq!((r.end, r.folders, l.found().len()), (Some(SearchEnd::Stopped), 6, 5));
    // Too late to leave anything out.
    assert_eq!(q.search_inside("/", false, &Looking::new("note", 21)).await.unwrap().end, None);

    let l = Looking::new("note", u64::MAX);
    let r = search::inside(&fs, "/", false, SearchLimits { folders: 8, ..few }, &l).await.unwrap();
    assert_eq!((r.end, r.folders, l.found().len()), (Some(SearchEnd::TooManyFolders), 8, 7));
    let r = search::inside(&fs, "/", false, SearchLimits { folders: 21, ..few }, &Looking::new("note", u64::MAX)).await.unwrap();
    assert_eq!((r.end, r.folders), (None, 21));
    let l = Looking::new("note", u64::MAX);
    let r = search::inside(&fs, "/", false, SearchLimits { results: 3, ..few }, &l).await.unwrap();
    assert_eq!((r.end, l.found().len()), (Some(SearchEnd::TooManyResults), 3));
    let r = search::inside(&fs, "/", false, SearchLimits { results: 20, ..few }, &Looking::new("note", u64::MAX)).await.unwrap();
    assert_eq!(r.end, None);
}

#[tokio::test]
async fn a_search_goes_on_past_closed_folders_but_not_without_a_connection() {
    /// Refuses one folder, loses the connection at another, and counts what goes on at once.
    struct Picky {
        inner: MemoryFs,
        now: std::sync::atomic::AtomicUsize,
        most: std::sync::atomic::AtomicUsize,
    }
    #[async_trait::async_trait]
    impl FileSystem for Picky {
        fn home(&self) -> String { "/".into() }
        fn parallel(&self) -> usize { 16 }
        async fn list(&self, p: &str) -> hop_core::domain::error::Result<Vec<FileEntry>> {
            use std::sync::atomic::Ordering::SeqCst;
            self.most.fetch_max(self.now.fetch_add(1, SeqCst) + 1, SeqCst);
            tokio::time::sleep(std::time::Duration::from_millis(2)).await;
            self.now.fetch_sub(1, SeqCst);
            match p {
                "/closed" => Err(HopError::remote("/closed: permission denied")),
                "/x/gone" => Err(HopError::connection("The server hung up.")),
                _ => self.inner.list(p).await,
            }
        }
        async fn stat(&self, p: &str) -> hop_core::domain::error::Result<FileEntry> { self.inner.stat(p).await }
        async fn create_file(&self, _: &str) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn mkdir(&self, _: &str) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn remove_file(&self, _: &str) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn remove_dir(&self, _: &str) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn rename(&self, _: &str, _: &str) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn download(&self, _: &str, _: &std::path::Path, _: &mut Resume, _: Progress<'_>) -> hop_core::domain::error::Result<()> { unreachable!() }
        async fn upload(&self, _: &std::path::Path, _: &str, _: &mut Resume, _: Progress<'_>) -> hop_core::domain::error::Result<()> { unreachable!() }
    }
    let server = Server::new();
    server.folder("/closed");
    for n in 0..12 {
        server.folder(&format!("/d{n}"));
        server.file(&format!("/d{n}/note"), "x");
    }
    let fs = Picky { inner: MemoryFs(server.clone()), now: Default::default(), most: Default::default() };
    let l = Looking::new("note", u64::MAX);
    let r = search::inside(&fs, "/", false, SearchLimits::of(&fs), &l).await.unwrap();
    assert_eq!((r.folders, r.unread, r.end, l.found().len()), (13, 1, None, 12));
    assert!(r.reason.unwrap().contains("permission denied"));
    assert_eq!(fs.most.load(std::sync::atomic::Ordering::SeqCst), 3, "goes easy on the server");

    assert!(search::inside(&fs, "/closed", false, SearchLimits::of(&fs), &l).await.is_err(), "nothing was looked at");
    server.folder("/x");
    server.folder("/x/gone");
    assert!(search::inside(&fs, "/", false, SearchLimits::of(&fs), &l).await.unwrap_err().is_connection_lost());
}
