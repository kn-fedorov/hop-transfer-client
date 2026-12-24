//! Real work on every protocol, against real servers. Run with `scripts/test.sh servers`.
//! What a single operation must do is in `servers.rs`; broken lines are in `trouble.rs`.

mod support;
#[path = "support/real.rs"]
mod real;

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::Arc;

use async_trait::async_trait;
use hop_core::application::file_queries::FileQueries;
use hop_core::domain::connection::Connector;
use hop_core::domain::error::HopError;
use hop_core::domain::file::{FileEntry, FileSystem, Resume};
use hop_core::domain::host_key::{HostKeyInfo, HostKeyVerifier};
use hop_core::domain::site::{Site, TransferProtocol::{self, *}};
use hop_core::domain::sync::{SyncCompare, SyncDirection, SyncOptions};
use hop_core::domain::transfer::{ConflictAction, TransferState};
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::connector::ProtocolConnector;
use hop_core::infrastructure::known_hosts::KnownHosts;
use hop_core::infrastructure::local_disk::Disk;
use futures::future::{BoxFuture, FutureExt};
use futures::StreamExt;
use real::{Trouble, PASSWORD, USER};
use support::*;

struct Yes;
#[async_trait]
impl HostKeyVerifier for Yes {
    async fn trust_new_host(&self, _: HostKeyInfo) -> bool {
        true
    }
}

/// One protocol, its server's folder on this computer (if it has one), and a place to work.
struct Bench {
    kind: TransferProtocol,
    site: Site,
    connector: Arc<ProtocolConnector>,
    port: u16,
    home: &'static str,
    disk: Option<std::path::PathBuf>,
    dir: tempfile::TempDir,
}

impl Bench {
    fn new(kind: TransferProtocol) -> Self {
        let s = real::start(|_| {});
        let (name, home) = match kind {
            Sftp => ("sftp", "/"),
            Ftp => ("ftp", "/"),
            WebDav => ("dav", "/dav"),
            _ => ("s3", "/bucket"),
        };
        let dir = tempfile::tempdir().unwrap();
        let hosts = KnownHosts { primary: dir.path().join("known_hosts"), extra: vec![] };
        let site = Site { id: name.into(), protocol: kind, host: "127.0.0.1".into(), port: s.port(name), username: USER.into(), remote_path: home.into(), region: "eu-west-1".into(), ..Site::local() };
        Bench { kind, port: site.port, site, connector: Arc::new(ProtocolConnector::new(hosts, Arc::new(MemoryLog::default()))), home, disk: (kind != S3).then(|| s.home.join(name)), dir }
    }
    fn at(&self, p: &str) -> String {
        format!("{}/{p}", self.home.trim_end_matches('/'))
    }
    fn path(&self, p: &str) -> std::path::PathBuf {
        self.dir.path().join(p)
    }
    async fn open(&self) -> Arc<dyn FileSystem> {
        self.over(self.port).await
    }
    async fn over(&self, port: u16) -> Arc<dyn FileSystem> {
        let site = Site { port, ..self.site.clone() };
        self.connector.open(&site, Some(PASSWORD.into()), Arc::new(Yes)).await.unwrap()
    }
    fn line(&self, bytes_per_second: u64) -> Trouble {
        Trouble::new(self.port, self.kind == Ftp, bytes_per_second)
    }
    fn folder(&self, name: &str) -> FileEntry {
        FileEntry { is_dir: true, ..FileEntry::new(self.home, name) }
    }
}

macro_rules! on_each {
    ($($test:ident: $($name:ident $kind:ident),*;)*) => {$($(
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "needs the test servers: scripts/test.sh servers"]
        async fn $name() {
            $test(Bench::new($kind)).await;
        }
    )*)*};
}
on_each! {
    a_whole_site: whole_site_sftp Sftp, whole_site_ftp Ftp, whole_site_webdav WebDav, whole_site_s3 S3;
    a_long_list: long_list_sftp Sftp, long_list_ftp Ftp, long_list_webdav WebDav, long_list_s3 S3;
    carrying_on: carrying_on_sftp Sftp, carrying_on_ftp Ftp, carrying_on_webdav WebDav, carrying_on_s3 S3;
    many_things_at_once: at_once_sftp Sftp, at_once_ftp Ftp, at_once_webdav WebDav, at_once_s3 S3;
    // The S3 test server keeps its files in memory: nothing to lock, and no room for 5 GB.
    forbidden: forbidden_sftp Sftp, forbidden_ftp Ftp, forbidden_webdav WebDav;
    beyond_4_gb: beyond_4_gb_sftp Sftp, beyond_4_gb_ftp Ftp, beyond_4_gb_webdav WebDav;
}

fn write(p: &Path, data: &[u8]) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, data).unwrap();
}

/// Up, down, again without copying anything twice, then changed and mirrored.
async fn a_whole_site(b: Bench) {
    let kind = b.kind;
    let src = b.path("web site");
    for i in 0..150u64 {
        write(&src.join(format!("f{}/g {}/{i}.txt", i % 5, i % 15)), &noise((i * 131) as usize, i));
    }
    write(&src.join("ünï/côdé 文件/🎈.css"), b"balloon");
    write(&src.join("a&b=c+d/100% #1;x.js"), b"signs");
    write(&src.join("a/b/c/d/e/f/g/h/i/j/k/deep"), b"deep");
    std::fs::create_dir_all(src.join("nothing/here")).unwrap();
    let files = tree(&src).len() as u64;

    let w = Watcher::new(ConflictAction::Skip, true);
    let q = queue(b.connector.clone(), w.clone(), 4);
    b.open().await.close().await; // the host key is asked about here, once
    let secret = || Some(PASSWORD.to_string());
    let up = || q.upload(b.site.clone(), secret(), vec![text(&src)], b.home.into())[0];
    let down = |to: &str| {
        std::fs::create_dir_all(b.path(to)).unwrap();
        q.download(b.site.clone(), secret(), vec![b.folder("web site")], text(&b.path(to)))[0]
    };
    assert_eq!(w.done(up()).files_done, files, "{kind:?}");
    w.done(down("back"));
    assert!(tree(&b.path("back/web site")) == tree(&src), "{kind:?}: came back different");
    assert!(b.path("back/web site/nothing/here").is_dir(), "{kind:?}: empty folders count");

    w.done(up());
    assert_eq!(w.conflicts.lock().unwrap().len(), 1, "{kind:?}: asked once for them all");

    // Now make the server match a changed folder.
    write(&src.join("f0/g 0/0.txt"), b"longer than nothing");
    write(&src.join("brand/new.txt"), b"new");
    std::fs::remove_file(src.join("f1/g 1/1.txt")).unwrap();
    std::fs::remove_dir_all(src.join("ünï")).unwrap();
    let fs = b.open().await;
    let options = SyncOptions { direction: SyncDirection::Mirror, compare: SyncCompare::Size, delete_missing: true, skip: vec![] };
    let queries = FileQueries { fs: fs.clone(), disk: Arc::new(Disk) };
    let plan = async || queries.plan_sync(&text(&src), &b.at("web site"), &options).await.unwrap();
    let p = plan().await;
    assert_eq!((p.items.len(), p.unchanged), (4, files - 3), "{kind:?}: {:?}", p.items);
    w.done(q.sync(b.site.clone(), secret(), p, "Mirror".into()));
    let p = plan().await;
    assert_eq!(p.items, [], "{kind:?}: nothing is left to do");
    w.done(down("mirrored"));
    assert!(tree(&b.path("mirrored/web site")) == tree(&src), "{kind:?}: mirrored wrong");

    // A folder keeps its contents under a new name.
    let moved = b.at("moved site");
    match fs.rename(&b.at("web site"), &moved).await {
        Ok(()) => {
            assert_eq!(fs.stat(&format!("{moved}/a&b=c+d/100% #1;x.js")).await.unwrap().size, 5, "{kind:?}");
            assert!(fs.list(&b.at("web site")).await.map_or(true, |l| l.is_empty()), "{kind:?}: it's gone from the old one");
        }
        Err(e) => assert!(kind == S3 && !e.is_connection_lost(), "{kind:?}: {e}"),
    }
}

/// More than S3 gives in one answer.
async fn a_long_list(b: Bench) {
    const N: usize = 1500;
    let fs = b.open().await;
    fs.mkdir(&b.at("long")).await.unwrap();
    let name = |i: usize| format!("a rather long name & number {i:04}.txt");
    match &b.disk {
        Some(d) => (0..N).for_each(|i| std::fs::write(d.join("long").join(name(i)), b"x").unwrap()),
        None => {
            let src = b.path("long");
            (0..N).for_each(|i| write(&src.join(name(i)), b"x"));
            let w = Watcher::new(ConflictAction::Replace, true);
            w.done(queue(b.connector.clone(), w.clone(), 4).upload(b.site.clone(), Some(PASSWORD.into()), vec![text(&src)], b.home.into())[0]);
        }
    }
    let mut got: Vec<String> = fs.list(&b.at("long")).await.unwrap().into_iter().map(|e| e.name).collect();
    got.sort();
    assert!(got == (0..N).map(name).collect::<Vec<_>>(), "{:?}: {} listed", b.kind, got.len());
    fs.remove_recursive(&b.folder("long")).await.unwrap();
    assert!(!fs.list(b.home).await.unwrap().iter().any(|e| e.name == "long"), "{:?}", b.kind);
}

/// Skipped bytes, once told through `on_skip`.
fn counting() -> (Resume, Arc<AtomicU64>) {
    let skipped = Arc::new(AtomicU64::new(0));
    let s = skipped.clone();
    (Resume { on_skip: Some(Arc::new(move |n| { s.fetch_add(n, SeqCst); })), ..Default::default() }, skipped)
}

/// A copy cut off partway goes on from there, but never joins two versions of a file.
async fn carrying_on(b: Bench) {
    let (kind, src, dst, there) = (b.kind, b.path("src"), b.path("dst"), b.at("carry on"));
    // Enough for S3, which sends six parts of 8 MB at once, to have finished some when the line is cut.
    let big: usize = if kind == S3 { 96 << 20 } else { 24 << 20 };
    let fs = b.open().await;
    for changed in [false, true] {
        for up in [true, false] {
            let what = format!("{kind:?} up {up} changed {changed}");
            let (old, new) = (noise(big, 3), noise(big - 5, 4));
            let _ = fs.remove_file(&there).await;
            write(&src, &old);
            if !up {
                fs.upload(&src, &there, &mut Resume::default(), &|_: u64| true).await.unwrap();
            }
            let line = b.line(64 << 20);
            let shaky = b.over(line.port).await;
            let (mut resume, skipped) = counting();
            resume.size = big as u64; // as listed
            let cutter = { let line = line.clone(); std::thread::spawn(move || { line.after(big as u64 * 5 / 6); line.cut(); }) };
            let r = if up { shaky.upload(&src, &there, &mut resume, &|_: u64| true).await } else { shaky.download(&there, &dst, &mut resume, &|_: u64| true).await };
            cutter.join().unwrap();
            assert!(matches!(&r, Err(e) if e.is_connection_lost()), "{what}: {r:?}");
            assert!(up || !dst.exists(), "{what}: half a file must not look like a whole one");

            let want = if changed { &new } else { &old };
            if changed {
                write(&src, &new);
                if !up {
                    fs.upload(&src, &there, &mut Resume::default(), &|_: u64| true).await.unwrap();
                }
            }
            let again = b.open().await;
            let mut r = Err(HopError::Cancelled);
            // Starting over may take one more try, as the queue would give it.
            for _ in 0..2 {
                r = if up { again.upload(&src, &there, &mut resume, &|_: u64| true).await } else { again.download(&there, &dst, &mut resume, &|_: u64| true).await };
                if r.is_ok() {
                    break;
                }
            }
            r.unwrap_or_else(|e| panic!("{what}: {e}"));
            if up {
                fs.download(&there, &dst, &mut Resume::default(), &|_: u64| true).await.unwrap();
            }
            assert!(std::fs::read(&dst).unwrap() == *want, "{what}: the wrong contents");
            std::fs::remove_file(&dst).unwrap();
            let skipped = skipped.load(SeqCst);
            if changed || (up && kind == WebDav) {
                assert_eq!(skipped, 0, "{what}");
            } else {
                assert!(skipped >= 5 << 20, "{what}: only {skipped} bytes were kept");
            }
        }
    }
}

/// One connection, asked for many things at the same moment, mixes nothing up.
async fn many_things_at_once(b: Bench) {
    let kind = b.kind;
    let fs = b.open().await;
    fs.mkdir(&b.at("busy")).await.unwrap();
    let (fs, b) = (&fs, &b);
    let data = |i: usize| noise(200_000 + i * 1009, i as u64);
    // As many as the queue would ask for, and at least a few.
    let limit = fs.parallel().max(4);
    let at_once = async |all: Vec<BoxFuture<'_, ()>>| futures::stream::iter(all).buffer_unordered(limit).collect::<Vec<()>>().await;
    at_once((0..12).map(|i| async move {
        let src = b.path(&format!("u{i}"));
        write(&src, &data(i));
        fs.upload(&src, &b.at(&format!("busy/{i}")), &mut Resume::default(), &|_: u64| true).await.unwrap();
    }.boxed()).collect())
    .await;
    at_once((0..36).map(|n| async move {
        let i = n % 12;
        let there = b.at(&format!("busy/{i}"));
        match n / 12 {
            0 => {
                let dst = b.path(&format!("d{i}"));
                // Every third one is stopped halfway; the others mustn't notice.
                let left = AtomicU64::new(if i % 3 == 0 { 1 } else { u64::MAX });
                let r = fs.download(&there, &dst, &mut Resume::default(), &|_: u64| left.fetch_sub(1, SeqCst) > 1).await;
                if i % 3 == 0 {
                    assert_eq!(r, Err(HopError::Cancelled), "{kind:?}");
                } else {
                    r.unwrap_or_else(|e| panic!("{kind:?} {i}: {e}"));
                    assert!(std::fs::read(&dst).unwrap() == data(i), "{kind:?} {i}: mixed up");
                }
            }
            1 => assert_eq!(fs.stat(&there).await.unwrap().size, data(i).len() as u64, "{kind:?}"),
            _ => assert_eq!(fs.list(&b.at("busy")).await.unwrap().len(), 12, "{kind:?}"),
        }
    }.boxed()).collect())
    .await;
    assert_eq!(fs.list(&b.at("busy")).await.unwrap().len(), 12, "{kind:?}: still usable");
}

/// Files the server won't give are reported; the rest is copied, and the connection stays.
async fn forbidden(b: Bench) {
    use std::os::unix::fs::PermissionsExt;
    let disk = b.disk.as_ref().unwrap();
    let kind = b.kind;
    let lock = |p: &str, mode| std::fs::set_permissions(disk.join(p), std::fs::Permissions::from_mode(mode)).unwrap();
    (0..6).for_each(|i| write(&disk.join(format!("mixed/{i}")), &noise(5000, i)));
    write(&disk.join("closed/x"), b"x");
    lock("mixed/3", 0o000);
    lock("closed", 0o555);
    let fs = b.open().await;

    let w = Watcher::new(ConflictAction::Replace, true);
    let q = queue(b.connector.clone(), w.clone(), 2);
    std::fs::create_dir(b.path("got")).unwrap();
    let id = q.download(b.site.clone(), Some(PASSWORD.into()), vec![b.folder("mixed")], text(&b.path("got")))[0];
    let end = w.end(id);
    assert!(matches!(&end.state, TransferState::Failed { message } if message.contains("1 of 6")), "{kind:?}: {:?}", end.state);
    assert_eq!(tree(&b.path("got/mixed")).len(), 5, "{kind:?}: the others came");

    write(&b.path("new"), b"new");
    for (what, r) in [
        ("upload", fs.upload(&b.path("new"), &b.at("closed/new"), &mut Resume::default(), &|_: u64| true).await),
        ("mkdir", fs.mkdir(&b.at("closed/sub")).await),
        ("remove", fs.remove_file(&b.at("closed/x")).await),
        ("rename", fs.rename(&b.at("closed/x"), &b.at("closed/y")).await),
    ] {
        assert!(matches!(&r, Err(e) if !e.is_connection_lost()), "{kind:?} {what}: {r:?}");
    }
    assert_eq!(fs.list(&b.at("closed")).await.unwrap().len(), 1, "{kind:?}: nothing changed, and still connected");
    lock("closed", 0o755);
    lock("mixed/3", 0o644);
}

/// Sizes and positions that don't fit in 32 bits. The first part is skipped by carrying on near the end.
async fn beyond_4_gb(b: Bench) {
    use std::io::{Read, Seek, SeekFrom, Write};
    const SIZE: u64 = (5 << 30) + 12_345;
    let disk = b.disk.as_ref().unwrap();
    let (kind, there, dst) = (b.kind, b.at("huge"), b.path("huge"));
    let end = noise(2 << 20, 9);
    let mut f = std::fs::File::create(disk.join("huge")).unwrap();
    f.seek(SeekFrom::Start(SIZE - end.len() as u64)).unwrap();
    f.write_all(&end).unwrap();
    drop(f);

    assert_eq!(b.open().await.stat(&there).await.unwrap().size, SIZE, "{kind:?}");
    let line = b.line(64 << 20);
    let shaky = b.over(line.port).await;
    let (mut resume, skipped) = counting();
    resume.size = SIZE; // as listed
    let cutter = { let line = line.clone(); std::thread::spawn(move || { line.after(8 << 20); line.cut(); }) };
    assert!(shaky.download(&there, &dst, &mut resume, &|_: u64| true).await.is_err(), "{kind:?}");
    cutter.join().unwrap();
    assert!(resume.done > 0, "{kind:?}");
    // Pretend it got almost to the end before the cut: everything skipped is zeros.
    resume.done = SIZE - (1 << 20);
    std::fs::OpenOptions::new().write(true).open(resume.partial.as_ref().unwrap()).unwrap().set_len(resume.done).unwrap();
    let got = AtomicU64::new(0);
    b.open().await.download(&there, &dst, &mut resume, &|n: u64| { got.fetch_add(n, SeqCst); true }).await.unwrap_or_else(|e| panic!("{kind:?}: {e}"));
    assert_eq!((got.load(SeqCst), skipped.load(SeqCst)), (1 << 20, SIZE - (1 << 20)), "{kind:?}");
    let mut f = std::fs::File::open(&dst).unwrap();
    assert_eq!(f.metadata().unwrap().len(), SIZE, "{kind:?}");
    f.seek(SeekFrom::Start(SIZE - (1 << 20))).unwrap();
    let mut tail = Vec::new();
    f.read_to_end(&mut tail).unwrap();
    assert!(tail == end[1 << 20..], "{kind:?}: the end is wrong");
    std::fs::remove_file(disk.join("huge")).unwrap();
}
