//! How fast whole folders go over a slow line: 50 ms there and back, 20 MB/s per connection.
//! Prints a table. Run with `scripts/test.sh speed`.

mod support;
#[path = "support/real.rs"]
mod real;

use std::sync::Arc;
use std::time::{Duration, Instant};

use hop_core::domain::connection::Connector;
use hop_core::domain::file::FileEntry;
use hop_core::domain::host_key::{HostKeyInfo, HostKeyVerifier};
use hop_core::domain::site::{Site, TransferProtocol};
use hop_core::domain::sync::{SyncCompare, SyncDirection, SyncOptions};
use hop_core::domain::transfer::ConflictAction;
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::connector::ProtocolConnector;
use hop_core::infrastructure::known_hosts::KnownHosts;
use hop_core::infrastructure::local_disk::Disk;
use hop_core::application::file_commands::FileCommands;
use hop_core::application::file_queries::FileQueries;
use real::{line, Line, PASSWORD, USER};
use support::*;

struct Yes;
#[async_trait::async_trait]
impl HostKeyVerifier for Yes {
    async fn trust_new_host(&self, _: HostKeyInfo) -> bool {
        true
    }
}

#[test]
#[ignore = "takes minutes: scripts/test.sh speed"]
fn speed() {
    let s = real::start(|_| {});
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("speed");
    for d in 0..20 {
        std::fs::create_dir_all(src.join(format!("d{d}"))).unwrap();
        (0..10).for_each(|f| std::fs::write(src.join(format!("d{d}/{f}.txt")), noise(4000, f)).unwrap());
    }
    std::fs::write(dir.path().join("large"), noise(100 << 20, 7)).unwrap();
    println!("\n{:<8}{:>10}{:>10}{:>10}{:>10}{:>10}{:>10}   seconds; 200 small files, one of 100 MB", "", "up", "compare", "down", "delete", "big up", "big down");
    use TransferProtocol::*;
    let (s, dir, src) = (&s, dir.path(), &src);
    std::thread::scope(|scope| [(Sftp, "sftp", ""), (WebDav, "dav", "/dav"), (S3, "s3", "/bucket")].map(|(kind, name, home)| scope.spawn(move || {
        let port = line(s.port(name), Line { delay: Duration::from_millis(25), bytes_per_second: 20 << 20 });
        let site = Site { protocol: kind, host: "127.0.0.1".into(), port, username: USER.into(), remote_path: home.into(), region: "eu-west-1".into(), ..Site::local() };
        let hosts = KnownHosts { primary: dir.join(format!("known_hosts-{name}")), extra: vec![] };
        let c = Arc::new(ProtocolConnector::new(hosts, Arc::new(MemoryLog::default())));
        let rt = tokio::runtime::Runtime::new().unwrap();
        let fs = rt.block_on(c.open(&site, Some(PASSWORD.into()), Arc::new(Yes))).unwrap();
        let home = fs.home();
        let w = Watcher::new(ConflictAction::Replace, false);
        let q = queue(c, w.clone(), 4);
        let out = dir.join(format!("out-{name}"));
        std::fs::create_dir(&out).unwrap();
        let time = |f: &mut dyn FnMut()| {
            let t = Instant::now();
            f();
            t.elapsed().as_secs_f64()
        };
        let secret = || Some(PASSWORD.to_string());
        let up = |p: &str| q.upload(site.clone(), secret(), vec![text(&dir.join(p))], home.clone())[0];
        let folder = FileEntry { is_dir: true, ..FileEntry::new(&home, "speed") };
        let big = FileEntry { size: 100 << 20, ..FileEntry::new(&home, "large") };
        let down = |e: &FileEntry| q.download(site.clone(), secret(), vec![e.clone()], text(&out))[0];
        // One small transfer first, so signing in isn't counted.
        std::fs::write(dir.join(format!("warm-{name}")), "x").unwrap();
        w.done(up(&format!("warm-{name}")));
        let a = time(&mut || drop(w.done(up("speed"))));
        let options = SyncOptions { direction: SyncDirection::Upload, compare: SyncCompare::Size, delete_missing: true, skip: vec![] };
        let files = FileQueries { fs: fs.clone(), disk: Arc::new(Disk) };
        let b = time(&mut || {
            let plan = rt.block_on(files.plan_sync(&text(src), &folder.path, &options)).unwrap();
            assert_eq!((plan.items.len(), plan.unchanged), (0, 200));
        });
        let c = time(&mut || drop(w.done(down(&folder))));
        assert!(tree(&out.join("speed")) == tree(src));
        let commands = FileCommands { fs: fs.clone(), disk: Arc::new(Disk) };
        let d = time(&mut || rt.block_on(commands.delete(std::slice::from_ref(&folder))).unwrap());
        let e = time(&mut || drop(w.done(up("large"))));
        let f = time(&mut || drop(w.done(down(&big))));
        assert!(std::fs::read(out.join("large")).unwrap() == std::fs::read(dir.join("large")).unwrap());
        println!("{name:<8}{a:>10.1}{b:>10.1}{c:>10.1}{d:>10.1}{e:>10.1}{f:>10.1}");
    })).into_iter().for_each(|t| t.join().unwrap()));
}
