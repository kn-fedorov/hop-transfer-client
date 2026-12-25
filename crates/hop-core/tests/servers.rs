//! Hop against real servers. Run with `scripts/test.sh servers`.
//!
//! One contract, the same for every protocol: whatever a pane or a transfer
//! relies on must hold on each of them.

mod support;
#[path = "support/real.rs"]
mod real;

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, OnceLock};

use async_trait::async_trait;
use hop_core::domain::activity::ActivityLog;
use hop_core::domain::connection::{ConnectionSettings, Connector};
use hop_core::domain::error::{HopError, Result};
use hop_core::domain::file::{FileEntry, FileSystem, Resume};
use hop_core::domain::host_key::{HostKeyInfo, HostKeyVerifier};
use hop_core::domain::site::{AuthMethod, Site, TransferProtocol};
use hop_core::domain::ssh_key::{KeyKind, SshKeyStore};
use hop_core::domain::transfer::ConflictAction;
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::connector::ProtocolConnector;
use hop_core::infrastructure::known_hosts::KnownHosts;
use hop_core::infrastructure::ssh_keys::SshKeyFolder;
use real::{Servers, PASSWORD, USER};
use support::*;

const PASSPHRASE: &str = "open sesame";

/// Keys made by Hop itself: plain and protected, each allowed on the server.
struct Keys(Vec<(String, Option<String>)>);
static KEYS: OnceLock<Keys> = OnceLock::new();

fn servers() -> &'static Servers {
    real::start(|home| {
        let store = SshKeyFolder::new(home.join("keys"));
        let mut allowed = String::new();
        let mut keys = Vec::new();
        for (kind, pass) in [(KeyKind::Ed25519, None), (KeyKind::Ecdsa, None), (KeyKind::Rsa, None), (KeyKind::Ed25519, Some(PASSPHRASE.to_string()))] {
            let k = store.generate("test", kind, pass.clone()).unwrap();
            allowed += &format!("{}\n", k.public_key);
            keys.push((k.path, pass));
        }
        std::fs::write(home.join("authorized_keys"), allowed).unwrap();
        let _ = KEYS.set(Keys(keys));
    })
}

struct Says(bool, AtomicUsize);
#[async_trait]
impl HostKeyVerifier for Says {
    async fn trust_new_host(&self, _: HostKeyInfo) -> bool {
        self.1.fetch_add(1, SeqCst);
        self.0
    }
}
fn says(yes: bool) -> Arc<Says> {
    Arc::new(Says(yes, AtomicUsize::new(0)))
}

/// A Hop with its own known hosts and log.
struct Hop {
    dir: tempfile::TempDir,
    log: Arc<MemoryLog>,
    connector: Arc<ProtocolConnector>,
}

impl Hop {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let log = Arc::new(MemoryLog::default());
        let hosts = KnownHosts { primary: dir.path().join("known_hosts"), extra: vec![] };
        Hop { connector: Arc::new(ProtocolConnector::new(hosts, log.clone())), log, dir }
    }
    async fn open(&self, site: &Site, secret: &str) -> Result<Arc<dyn FileSystem>> {
        self.connector.open(site, Some(secret.into()), says(true)).await
    }
    fn known_hosts(&self) -> String {
        std::fs::read_to_string(self.dir.path().join("known_hosts")).unwrap_or_default()
    }
}

fn site(protocol: TransferProtocol, port: u16, folder: &str) -> Site {
    Site { id: format!("{protocol:?}"), protocol, host: "127.0.0.1".into(), port, username: USER.into(), remote_path: folder.into(), region: "eu-west-1".into(), ..Site::local() }
}

fn sites() -> Vec<Site> {
    use TransferProtocol::*;
    let s = servers();
    vec![site(Sftp, s.port("sftp"), ""), site(Ftp, s.port("ftp"), ""), site(WebDav, s.port("dav"), "/dav"), site(S3, s.port("s3"), "/bucket")]
}

fn under(home: &str, name: &str) -> String {
    format!("{}/{name}", home.trim_end_matches('/'))
}

async fn put(fs: &dyn FileSystem, from: &Path, data: &[u8], to: &str) -> Result<()> {
    std::fs::write(from, data).unwrap();
    let moved = AtomicU64::new(0);
    fs.upload(from, to, &mut Resume::default(), &|n: u64| { moved.fetch_add(n, SeqCst); true }).await?;
    assert_eq!(moved.into_inner(), data.len() as u64, "progress adds up");
    Ok(())
}

async fn get(fs: &dyn FileSystem, from: &str, to: &Path) -> Result<Vec<u8>> {
    fs.download(from, to, &mut Resume::default(), &|_: u64| true).await?;
    Ok(std::fs::read(to).unwrap())
}

fn sorted(mut v: Vec<FileEntry>) -> Vec<(String, bool, u64)> {
    v.sort_by(|a, b| a.name.cmp(&b.name));
    v.into_iter().map(|e| (e.name, e.is_dir, e.size)).collect()
}

async fn contract(fs: Arc<dyn FileSystem>, kind: TransferProtocol) {
    let tmp = tempfile::tempdir().unwrap();
    let (src, dst) = (tmp.path().join("src"), tmp.path().join("dst"));
    let root = under(&fs.home(), "contract");
    let _ = fs.mkdir(&root).await;
    assert_eq!(fs.list(&root).await.unwrap(), [], "{kind:?}: a new folder is empty");

    // Contents of every awkward size, under every awkward name.
    let files = [
        ("empty", 0),
        ("one", 1),
        ("a b&c+d%20e.txt", 1000),
        ("ünï côdé 文件 🎈.txt", 65_536),
        ("#hash?query=1;x'y\"z", 65_537),
        ("-rf", 10),
        (".hidden", 11),
        ("big", 34 << 20), // more than one part on S3, many packets on SFTP
    ];
    for (i, (name, size)) in files.iter().enumerate() {
        let data = noise(*size, i as u64 + 7);
        let there = under(&root, name);
        put(&*fs, &src, &data, &there).await.unwrap_or_else(|e| panic!("{kind:?} upload {name}: {e}"));
        assert!(get(&*fs, &there, &dst).await.unwrap() == data, "{kind:?}: {name} came back different");
        let s = fs.stat(&there).await.unwrap();
        assert_eq!((s.name.as_str(), s.is_dir, s.size), (*name, false, *size as u64), "{kind:?}");
    }
    let mut want: Vec<_> = files.iter().map(|(n, s)| (n.to_string(), false, *s as u64)).collect();
    want.sort();
    let list = fs.list(&root).await.unwrap();
    assert!(list.iter().all(|e| e.path == under(&root, &e.name)), "{kind:?}");
    assert!(list.iter().all(|e| e.modified.is_some()), "{kind:?}: dates are listed");
    assert_eq!(sorted(list), want, "{kind:?}");

    // Replacing with something shorter leaves none of the old behind.
    let one = under(&root, "one");
    put(&*fs, &src, &noise(5000, 1), &one).await.unwrap();
    put(&*fs, &src, b"short", &one).await.unwrap();
    assert_eq!(get(&*fs, &one, &dst).await.unwrap(), b"short", "{kind:?}");

    // Renaming works, and never lands on something else.
    let two = under(&root, "two words");
    fs.rename(&one, &two).await.unwrap();
    assert_eq!(get(&*fs, &two, &dst).await.unwrap(), b"short", "{kind:?}");
    assert!(fs.stat(&one).await.is_err(), "{kind:?}: the old name is gone");
    let clash = fs.rename(&two, &under(&root, "empty")).await;
    assert!(clash.is_err(), "{kind:?}: renamed over another file");
    assert_eq!(fs.stat(&under(&root, "empty")).await.unwrap().size, 0, "{kind:?}");

    // What isn't there is an ordinary error, not a lost connection.
    let nothing = under(&root, "nothing");
    for (what, r) in [
        ("stat", fs.stat(&nothing).await.map(drop)),
        ("download", get(&*fs, &nothing, &dst).await.map(drop)),
        ("upload", put(&*fs, &src, b"x", &under(&nothing, "x")).await),
    ] {
        match r {
            Err(e) => assert!(!e.is_connection_lost(), "{kind:?} {what}: {e:?}"),
            Ok(()) => assert!(kind == TransferProtocol::S3 && what == "upload", "{kind:?} {what} should fail"),
        }
    }

    // Stopping a download leaves nothing on this Mac.
    let quiet = tmp.path().join("quiet");
    std::fs::create_dir(&quiet).unwrap();
    let stopped = fs.download(&under(&root, "big"), &quiet.join("big"), &mut Resume::default(), &|_| false).await;
    assert_eq!(stopped, Err(HopError::Cancelled), "{kind:?}");
    assert!(tree(&quiet).is_empty(), "{kind:?}");

    if fs.supports_attrs() && kind != TransferProtocol::Ftp {
        fs.set_attrs(&two, Some(0o640), Some(1_600_000_000)).await.unwrap();
        let s = fs.stat(&two).await.unwrap();
        assert_eq!((s.permissions, s.modified), (Some(0o640), Some(1_600_000_000)), "{kind:?}");
    }

    // A folder goes with everything in it, and nothing next to it.
    let deep = under(&root, "deep");
    fs.mkdir(&deep).await.unwrap();
    fs.mkdir(&under(&deep, "er")).await.unwrap();
    put(&*fs, &src, b"x", &under(&deep, "er/x")).await.unwrap();
    put(&*fs, &src, b"x", &under(&root, "deeper")).await.unwrap();
    let find = |v: Vec<FileEntry>, n: &str| v.into_iter().find(|e| e.name == n).unwrap_or_else(|| panic!("{kind:?}: no {n}"));
    let e = find(fs.list(&root).await.unwrap(), "deep");
    assert!(e.is_dir, "{kind:?}");
    fs.remove_recursive(&e).await.unwrap();
    let left: Vec<String> = fs.list(&root).await.unwrap().into_iter().map(|e| e.name).collect();
    assert!(!left.contains(&"deep".into()) && left.contains(&"deeper".into()), "{kind:?}: {left:?}");
    fs.remove_recursive(&FileEntry { is_dir: true, ..FileEntry::new(&fs.home(), "contract") }).await.unwrap();
    assert!(!fs.list(&fs.home()).await.unwrap().iter().any(|e| e.name == "contract"), "{kind:?}");
    fs.close().await;
}

macro_rules! contract {
    ($($name:ident $n:literal),*) => {$(
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "needs the test servers: scripts/test.sh servers"]
        async fn $name() {
            let site = &sites()[$n];
            contract(Hop::new().open(site, PASSWORD).await.unwrap(), site.protocol).await;
        }
    )*};
}
contract!(contract_sftp 0, contract_ftp 1, contract_webdav 2, contract_s3 3);

#[tokio::test(flavor = "multi_thread")]
async fn contract_this_mac() {
    let dir = tempfile::tempdir().unwrap();
    let site = Site { local_path: text(dir.path()), ..Site::local() };
    contract(Hop::new().open(&site, "").await.unwrap(), site.protocol).await;
}

/// The right error for a wrong password, on every protocol; and no password in the log.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn wrong_passwords_are_refused_and_never_logged() {
    let d = Hop::new();
    for s in sites() {
        let e = d.open(&s, "hunter2-wrong").await.err().unwrap();
        assert!(matches!(e, HopError::Authentication { .. }), "{:?}: {e:?}", s.protocol);
        assert!(!format!("{e:?}").contains("hunter2"));
        d.open(&s, PASSWORD).await.unwrap().list(&d.open(&s, PASSWORD).await.unwrap().home()).await.unwrap();
    }
    let log = d.log.lines(None);
    assert!(log.len() > 8, "something was logged");
    for l in log {
        assert!(!l.message.contains("hunter2") && !l.message.contains(PASSWORD), "{}", l.message);
    }
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn signs_in_with_keys_hop_made() {
    let d = Hop::new();
    let base = &sites()[0];
    for (path, pass) in &KEYS.get().unwrap().0 {
        let s = Site { auth: AuthMethod::PrivateKey { path: path.clone() }, ..base.clone() };
        let open = async |p: Option<&str>| d.connector.open(&s, p.map(String::from), says(true)).await;
        open(pass.as_deref()).await.unwrap_or_else(|e| panic!("{path}: {e}"));
        if pass.is_some() {
            assert!(open(Some("wrong")).await.is_err());
            assert!(open(None).await.is_err());
        }
    }
    let stranger = SshKeyFolder::new(d.dir.path().join("keys")).generate("stranger", KeyKind::Ed25519, None).unwrap();
    let s = Site { auth: AuthMethod::PrivateKey { path: stranger.path }, ..base.clone() };
    assert!(matches!(d.connector.open(&s, None, says(true)).await, Err(HopError::Authentication { .. })));
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn asks_once_about_a_new_host_and_refuses_a_changed_one() {
    let (d, s) = (Hop::new(), &sites()[0]);
    let open = |v: Arc<Says>| d.connector.open(s, Some(PASSWORD.into()), v);
    let no = says(false);
    assert!(matches!(open(no.clone()).await, Err(HopError::HostKeyRejected { .. })));
    assert_eq!((no.1.load(SeqCst), d.known_hosts().as_str()), (1, ""), "refused, so not remembered");

    let yes = says(true);
    open(yes.clone()).await.unwrap();
    open(yes.clone()).await.unwrap();
    assert_eq!(yes.1.load(SeqCst), 1, "remembered after the first time");
    assert_eq!(d.known_hosts().lines().filter(|l| !l.is_empty()).count(), 1);

    // Someone else's key under this server's name.
    let other = SshKeyFolder::new(d.dir.path().join("k")).generate("x", KeyKind::Ed25519, None).unwrap().public_key;
    let line = format!("[127.0.0.1]:{} {}\n", s.port, other.split(' ').take(2).collect::<Vec<_>>().join(" "));
    std::fs::write(d.dir.path().join("known_hosts"), &line).unwrap();
    let yes = says(true);
    assert!(matches!(open(yes.clone()).await, Err(HopError::HostKeyChanged { line: 1, .. })));
    assert_eq!(yes.1.load(SeqCst), 0, "a changed key is never put to the user");
    assert_eq!(d.known_hosts(), line);
}

/// Reading a fingerprint takes a person longer than a server gets to answer.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn takes_its_time_over_a_new_host() {
    struct Slow;
    #[async_trait]
    impl HostKeyVerifier for Slow {
        async fn trust_new_host(&self, _: HostKeyInfo) -> bool {
            tokio::time::sleep(std::time::Duration::from_secs(8)).await;
            true
        }
    }
    let d = Hop::new();
    d.connector.configure(ConnectionSettings::new(5, false));
    d.connector.open(&sites()[0], Some(PASSWORD.into()), Arc::new(Slow)).await.unwrap();
}

/// Encrypted connections to servers that can't prove who they are.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn refuses_certificates_nobody_vouches_for() {
    let d = Hop::new();
    for s in [site(TransferProtocol::FtpsExplicit, servers().port("ftps"), ""), site(TransferProtocol::WebDavs, servers().port("davs"), "/dav")] {
        let e = d.open(&s, PASSWORD).await.err().unwrap();
        assert!(matches!(e, HopError::Connection { .. }), "{:?}: {e:?}", s.protocol);
        assert!(e.to_string().to_lowercase().contains("certificate"), "says why: {e}");
    }
    // And a server that insists on encryption never gets the password in the clear.
    let plain = site(TransferProtocol::Ftp, servers().port("ftps"), "");
    assert!(d.open(&plain, PASSWORD).await.is_err());
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the test servers: scripts/test.sh servers"]
async fn nasty_names_from_a_real_server_are_ignored() {
    let d = Hop::new();
    let s = Site { username: "hostile".into(), ..sites()[0].clone() };
    let names: Vec<String> = d.open(&s, PASSWORD).await.unwrap().list("/").await.unwrap().into_iter().map(|e| e.name).collect();
    assert_eq!(names, ["fine.txt"]);
}

/// Forwards a port, cutting every connection each time `after` bytes have passed, `cuts` times.
fn flaky(to: u16, after: u64, cuts: usize) -> (u16, Arc<AtomicUsize>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    let made = Arc::new(AtomicUsize::new(0));
    let (count, passed, open) = (made.clone(), Arc::new(AtomicU64::new(0)), Arc::new(std::sync::Mutex::new(Vec::<TcpStream>::new())));
    std::thread::spawn(move || {
        for a in l.incoming().flatten() {
            let Ok(b) = TcpStream::connect(("127.0.0.1", to)) else { return };
            open.lock().unwrap().extend([a.try_clone().unwrap(), b.try_clone().unwrap()]);
            for (mut r, mut w) in [(a.try_clone().unwrap(), b.try_clone().unwrap()), (b, a)] {
                let (count, passed, open) = (count.clone(), passed.clone(), open.clone());
                std::thread::spawn(move || {
                    let mut buf = vec![0; 64 << 10];
                    while let Ok(n @ 1..) = r.read(&mut buf) {
                        if w.write_all(&buf[..n]).is_err() {
                            break;
                        }
                        if passed.fetch_add(n as u64, SeqCst) > after && count.load(SeqCst) < cuts {
                            passed.store(0, SeqCst);
                            count.fetch_add(1, SeqCst);
                            for s in open.lock().unwrap().drain(..) {
                                let _ = s.shutdown(std::net::Shutdown::Both);
                            }
                        }
                    }
                    let _ = w.shutdown(std::net::Shutdown::Write);
                });
            }
        }
    });
    (port, made)
}

/// Whole folders, both ways, over a line that keeps going dead.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn transfers_survive_a_flaky_line() {
    std::thread::scope(|scope| {
        // FTP opens a new port for each file, which a simple forwarder can't follow.
        for s in sites().into_iter().filter(|s| s.protocol != TransferProtocol::Ftp) {
            scope.spawn(move || {
                let kind = s.protocol;
                let dir = tempfile::tempdir().unwrap();
                let src = dir.path().join("flaky");
                std::fs::create_dir_all(src.join("sub")).unwrap();
                std::fs::write(src.join("big"), noise(40 << 20, 5)).unwrap();
                (0..20).for_each(|i| std::fs::write(src.join(format!("sub/{i}")), noise(i * 997, i as u64)).unwrap());
                let d = Hop::new();
                let go = |up: bool| {
                    let (port, cuts) = flaky(s.port, 15 << 20, 2);
                    let site = Site { port, ..s.clone() };
                    let rt = tokio::runtime::Runtime::new().unwrap();
                    let home = rt.block_on(async { d.open(&site, PASSWORD).await.unwrap().home() });
                    let w = Watcher::new(ConflictAction::Replace, false);
                    let q = queue(d.connector.clone(), w.clone(), 2);
                    let id = if up {
                        q.upload(site, Some(PASSWORD.into()), vec![text(&src)], home)[0]
                    } else {
                        let e = FileEntry { is_dir: true, ..FileEntry::new(&home, "flaky") };
                        std::fs::create_dir(dir.path().join("back")).unwrap();
                        q.download(site, Some(PASSWORD.into()), vec![e], text(&dir.path().join("back")))[0]
                    };
                    w.done(id);
                    assert_eq!(cuts.load(SeqCst), 2, "{kind:?}: the line did go dead");
                };
                go(true);
                go(false);
                assert!(tree(&dir.path().join("back/flaky")) == tree(&src), "{kind:?}: came back different");
            });
        }
    });
}

/// Editing a server file: it goes back in place, twice in a row without a question, and
/// with one as soon as someone else has changed it.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn edited_files_go_back_in_place() {
    for s in sites() {
        let kind = s.protocol;
        let dir = tempfile::tempdir().unwrap();
        let (copy, theirs) = (dir.path().join("page.html"), dir.path().join("theirs"));
        let d = Hop::new();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let fs = rt.block_on(d.open(&s, PASSWORD)).unwrap();
        let folder = under(&fs.home(), "edited");
        let remote = under(&folder, "page.html");
        let opened = rt.block_on(async {
            fs.mkdir(&folder).await.unwrap();
            put(&*fs, &theirs, b"as it was", &remote).await.unwrap();
            if fs.supports_attrs() {
                let _ = fs.set_attrs(&remote, Some(0o640), Some(1_600_000_000)).await;
            }
            fs.stat(&remote).await.unwrap()
        });
        let w = Watcher::new(ConflictAction::Skip, false);
        let q = queue(d.connector.clone(), w.clone(), 2);
        q.set_options(hop_core::domain::transfer::TransferOptions { file_mode: Some(0o600), ..Default::default() });
        let edit = |text_: &str, opened: FileEntry| {
            std::fs::write(&copy, text_).unwrap();
            w.done(q.upload_edited(s.clone(), Some(PASSWORD.into()), text(&copy), opened));
            rt.block_on(get(&*fs, &remote, &dir.path().join("back"))).unwrap()
        };
        assert_eq!(edit("my first edit", opened.clone()), b"my first edit", "{kind:?}");
        let saved = w.saved.lock().unwrap().last().unwrap().1.clone();
        assert_eq!(saved, FileEntry { is_symlink: opened.is_symlink, ..rt.block_on(fs.stat(&remote)).unwrap() }, "{kind:?}");
        assert_eq!(saved.permissions, opened.permissions, "{kind:?}: permissions stay");
        assert_eq!(edit("my second edit, longer", saved), b"my second edit, longer", "{kind:?}");
        assert!(w.conflicts.lock().unwrap().is_empty(), "{kind:?}: {:?}", w.conflicts.lock().unwrap());

        let saved = w.saved.lock().unwrap().last().unwrap().1.clone();
        rt.block_on(put(&*fs, &theirs, b"someone else's work", &remote)).unwrap();
        assert_eq!(edit("my third edit", saved), b"someone else's work", "{kind:?}: replaced without a yes");
        assert_eq!(w.conflicts.lock().unwrap().len(), 1, "{kind:?}");

        rt.block_on(async {
            let names: Vec<String> = fs.list(&folder).await.unwrap().into_iter().map(|e| e.name).collect();
            assert_eq!(names, ["page.html"], "{kind:?}");
            fs.remove_recursive(&FileEntry { is_dir: true, ..FileEntry::new(&fs.home(), "edited") }).await.unwrap();
            fs.close().await;
        });
    }
}
