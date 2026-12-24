//! Whole folders, both ways, over lines that break the way real ones do.
//! Run with `scripts/test.sh servers`.

mod support;
#[path = "support/real.rs"]
mod real;

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use hop_core::application::transfers::TransferService;
use hop_core::domain::connection::Connector;
use hop_core::domain::file::{FileEntry, FileSystem};
use hop_core::domain::host_key::{HostKeyInfo, HostKeyVerifier};
use hop_core::domain::site::{Site, TransferProtocol::{self, *}};
use hop_core::domain::transfer::{ConflictAction, TransferState};
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::connector::ProtocolConnector;
use hop_core::infrastructure::known_hosts::KnownHosts;
use real::{Trouble, PASSWORD, USER};
use support::*;

struct Yes;
#[async_trait]
impl HostKeyVerifier for Yes {
    async fn trust_new_host(&self, _: HostKeyInfo) -> bool {
        true
    }
}

const BIG: usize = 34 << 20; // in parts on S3
const SMALL: usize = 24;
const SIZE: u64 = (BIG + SMALL * 3000) as u64;

struct Trip {
    kind: TransferProtocol,
    line: Trouble,
    queue: TransferService,
    watcher: Arc<Watcher>,
    id: u64,
    up: bool,
}

/// Sends a folder up over a line while `trouble` happens to it, checks it, and fetches it
/// back the same way; on every protocol at once.
fn there_and_back(name: &str, within: Duration, trouble: impl Fn(&Trip) + Sync) {
    let s = real::start(|_| {});
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join(name);
    std::fs::create_dir_all(src.join("sub/empty")).unwrap();
    std::fs::write(src.join("big"), noise(BIG, 5)).unwrap();
    (0..SMALL).for_each(|i| std::fs::write(src.join(format!("sub/{i}")), noise(3000, i as u64)).unwrap());
    let want = tree(&src);
    std::thread::scope(|scope| {
        let only = std::env::var("ONLY").unwrap_or_default();
        for (kind, port, home) in [(Sftp, "sftp", ""), (Ftp, "ftp", ""), (WebDav, "dav", "/dav"), (S3, "s3", "/bucket")] {
            if !format!("{kind:?}").contains(&only) {
                continue;
            }
            let (src, want, trouble, dir) = (&src, &want, &trouble, dir.path());
            scope.spawn(move || {
                for up in [true, false] {
                    let line = Trouble::new(s.port(port), kind == Ftp, 16 << 20);
                    let (c, site) = connect(dir, &format!("{kind:?}{up}"), kind, line.port, home);
                    let home = if home.is_empty() { "/" } else { home };
                    let back = dir.join(format!("{kind:?}"));
                    let watcher = Watcher::new(ConflictAction::Replace, true);
                    let queue = queue(c, watcher.clone(), 2);
                    let secret = Some(PASSWORD.to_string());
                    let id = if up {
                        queue.upload(site, secret, vec![text(src)], home.into())[0]
                    } else {
                        std::fs::create_dir(&back).unwrap();
                        queue.download(site, secret, vec![FileEntry { is_dir: true, ..FileEntry::new(home, name) }], text(&back))[0]
                    };
                    let trip = Trip { kind, line, queue, watcher, id, up };
                    let start = Instant::now();
                    trouble(&trip);
                    let way = if up { "up" } else { "down" };
                    let end = trip.watcher.end(id);
                    println!("{name}: {kind:?} {way} took {:.1} s, {} connections, {:.0}% sent", start.elapsed().as_secs_f64(), trip.line.opened(), trip.line.moved() as f64 * 100.0 / SIZE as f64);
                    assert_eq!(end.state, TransferState::Done, "{kind:?} {way}");
                    assert!(start.elapsed() < within, "{kind:?} {way}");
                    assert_eq!((end.files_done, end.bytes_done), (SMALL as u64 + 1, SIZE), "{kind:?} {way}: the count adds up");
                    if !up {
                        assert!(tree(&back.join(name)) == *want, "{kind:?}: came back different");
                    }
                    // WebDAV can't carry on an upload partway; S3 only by whole parts, six at a time.
                    let most = if !up || matches!(kind, Sftp | Ftp) { 115 } else { 200 };
                    if !(kind == WebDav && up) {
                        assert!(trip.line.moved() < SIZE * most / 100, "{kind:?} {way}: starts over instead of carrying on");
                    }
                }
            });
        }
    });
}

fn connect(dir: &Path, name: &str, protocol: TransferProtocol, port: u16, home: &str) -> (Arc<dyn Connector>, Site) {
    let site = Site { id: name.into(), protocol, host: "127.0.0.1".into(), port, username: USER.into(), remote_path: home.into(), region: "eu-west-1".into(), ..Site::local() };
    let hosts = KnownHosts { primary: dir.join(format!("hosts-{name}")), extra: vec![] };
    // The host key is asked about here, once, as a pane does before any transfer.
    let c = ProtocolConnector::new(hosts, Arc::new(MemoryLog::default()));
    tokio::runtime::Runtime::new().unwrap().block_on(async { c.open(&site, Some(PASSWORD.into()), Arc::new(Yes)).await.unwrap().close().await });
    (Arc::new(c), site)
}

fn nap(ms: u64) {
    std::thread::sleep(Duration::from_millis(ms));
}

/// Gone and back again, three times.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn blinks() {
    there_and_back("blinks", Duration::from_secs(40), |t| {
        for (after, away) in [(5 << 20, 300), (6 << 20, 100), (7 << 20, 900)] {
            t.line.after(after);
            t.line.refuse(true);
            t.line.cut();
            nap(away);
            t.line.refuse(false);
        }
    });
}

/// Nothing gets through for a while, but nothing is lost either: worth waiting for.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn a_short_freeze_costs_nothing() {
    there_and_back("freeze", Duration::from_secs(40), |t| {
        t.line.after(8 << 20);
        let before = t.line.opened();
        t.line.freeze(true);
        nap(6000);
        assert!(matches!(t.watcher.states(t.id).last(), Some(TransferState::Running)));
        assert_eq!(t.line.opened(), before, "{:?}: no needless reconnecting", t.kind);
        t.line.freeze(false);
    });
}

/// The network goes away without a word and comes back later, as when Wi-Fi drops.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn the_network_goes_and_comes_back() {
    there_and_back("loss", Duration::from_secs(60), |t| {
        t.line.after(8 << 20);
        t.line.refuse(true);
        t.line.strand();
        t.queue.network_changed(false);
        // An upload keeps filling this computer's own buffers for a while on such a line.
        let end = Instant::now() + Duration::from_secs(30);
        let offline = |s: &TransferState| matches!(s, TransferState::Waiting { message } if message.starts_with("No network"));
        while !t.watcher.states(t.id).last().is_some_and(offline) {
            assert!(Instant::now() < end, "{:?} up {}: {:?}", t.kind, t.up, t.watcher.states(t.id));
            nap(100);
        }
        t.line.refuse(false);
        t.queue.network_changed(true);
    });
}

/// Another network, or waking up: the old connections are dead but nobody says so.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn moving_to_another_network() {
    there_and_back("moving", Duration::from_secs(40), |t| {
        t.line.after(8 << 20);
        t.line.strand();
        t.queue.network_changed(true);
    });
}

/// The same, without even a hint from the system.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn dead_silence_is_noticed() {
    there_and_back("silence", Duration::from_secs(100), |t| {
        t.line.after(8 << 20);
        t.line.strand();
    });
}

/// Asking a server that has gone silent ends in an error, whatever is asked.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn no_question_waits_for_ever() {
    let s = real::start(|_| {});
    let dir = tempfile::tempdir().unwrap();
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let mut all = Vec::new();
        for (kind, port, home) in [(Sftp, "sftp", "/"), (Ftp, "ftp", "/"), (WebDav, "dav", "/dav"), (S3, "s3", "/bucket")] {
            for what in ["list", "stat", "mkdir", "remove", "rename"] {
                if (kind, what) == (WebDav, "rename") {
                    continue; // moving a big folder may take the server minutes, so this waits five
                }
                let line = Trouble::new(s.port(port), kind == Ftp, 16 << 20);
                let site = Site { protocol: kind, host: "127.0.0.1".into(), port: line.port, username: USER.into(), remote_path: home.into(), region: "eu-west-1".into(), ..Site::local() };
                let hosts = KnownHosts { primary: dir.path().join(format!("{kind:?}{what}")), extra: vec![] };
                all.push(async move {
                    let c = ProtocolConnector::new(hosts, Arc::new(MemoryLog::default()));
                    let fs: Arc<dyn FileSystem> = c.open(&site, Some(PASSWORD.into()), Arc::new(Yes)).await.unwrap();
                    line.freeze(true);
                    let p = format!("{}/x", home.trim_end_matches('/'));
                    let ask = async {
                        match what {
                            "list" => fs.list(home).await.map(drop),
                            "stat" => fs.stat(&p).await.map(drop),
                            "mkdir" => fs.mkdir(&p).await,
                            "remove" => fs.remove_file(&p).await,
                            _ => fs.rename(&p, &format!("{p}2")).await,
                        }
                    };
                    let start = Instant::now();
                    let r = tokio::time::timeout(Duration::from_secs(90), ask).await;
                    match r {
                        Err(_) => Some(format!("{kind:?} {what} still waits after 90 s")),
                        Ok(Err(e)) if e.is_connection_lost() => None,
                        Ok(r) => Some(format!("{kind:?} {what} after {:?}: {r:?}", start.elapsed())),
                    }
                });
            }
        }
        let bad: Vec<String> = futures::future::join_all(all).await.into_iter().flatten().collect();
        assert!(bad.is_empty(), "{bad:#?}");
    });
}
