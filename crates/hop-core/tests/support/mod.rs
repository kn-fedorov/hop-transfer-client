//! A pretend server that lives in memory and fails on cue, and an observer that remembers.
#![allow(dead_code)]

use std::collections::{BTreeMap, HashMap};
use std::io::{Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use hop_core::application::transfers::TransferService;
use hop_core::domain::connection::{ConnectionSettings, Connector};
use hop_core::domain::error::{HopError, Result};
use hop_core::domain::file::{FileEntry, FileSystem, Multipart, Progress, Resume, Stored, Access, Grantee};
use hop_core::domain::host_key::HostKeyVerifier;
use hop_core::domain::path;
use hop_core::domain::site::{Site, TransferProtocol};
use hop_core::domain::transfer::*;
use hop_core::infrastructure::local_disk::Disk;
use hop_core::infrastructure::runtime;

#[derive(Clone, Default)]
pub struct Node {
    pub data: Option<Vec<u8>>, // None for a folder
    pub modified: Option<i64>,
    pub mode: Option<u32>,
}

/// The server: its files, its faults, and a count of what was asked of it.
#[derive(Default)]
pub struct Server {
    pub files: Mutex<BTreeMap<String, Node>>,
    /// Extra names every listing reports, however bad they are.
    pub planted: Mutex<Vec<String>>,
    /// Drop the connection after this many more bytes, once per entry.
    pub cuts: Mutex<Vec<u64>>,
    /// Answers to the next connection attempts; connects once they run out.
    pub refusals: Mutex<Vec<HopError>>,
    /// Errors for the next listings.
    pub list_errors: Mutex<Vec<HopError>>,
    pub opened: AtomicUsize,
    /// File bytes that crossed the wire, both ways.
    pub sent: AtomicU64,
    pub busy: AtomicUsize,
    pub busiest: AtomicUsize,
    pub discarded: AtomicUsize,
    /// Pretend uploads leave unfinished parts behind when they fail, like S3.
    pub multipart: AtomicBool,
    pub pace: Mutex<Duration>,
    /// How many things one connection does at once; 0 and 1 mean one.
    pub lanes: AtomicUsize,
    /// Listings never answer.
    pub stuck: AtomicBool,
    /// Folders can only be moved by copying, like on S3.
    pub copies: AtomicBool,
    /// Every object copied or deleted for a move, in order.
    pub moves: Mutex<Vec<String>>,
    /// Objects that everyone may read.
    pub public: Mutex<std::collections::HashSet<String>>,
    /// Access lists can't be read, or can't be set.
    pub hides_access: AtomicBool,
    /// What changing the permissions or date of a path answers, once.
    pub attr_errors: Mutex<std::collections::HashMap<String, HopError>>,
    pub fixes_access: AtomicBool,
    /// Refuses to delete this one.
    pub kept: Mutex<Option<String>>,
    /// Runs once, after the first copy.
    pub meanwhile: Mutex<Option<Box<dyn FnOnce(&Server) + Send>>>,
    /// Listings hit a bug.
    pub buggy: AtomicBool,
}

impl Server {
    pub fn new() -> Arc<Self> {
        let s = Arc::new(Server::default());
        s.folder("/");
        s
    }
    pub fn folder(&self, p: &str) {
        self.files.lock().unwrap().insert(p.into(), Node::default());
    }
    pub fn file(&self, p: &str, data: impl Into<Vec<u8>>) {
        self.files.lock().unwrap().insert(p.into(), Node { data: Some(data.into()), modified: Some(1_700_000_000), mode: Some(0o644) });
    }
    pub fn read(&self, p: &str) -> Option<Vec<u8>> {
        self.files.lock().unwrap().get(p).and_then(|n| n.data.clone())
    }
    pub fn node(&self, p: &str) -> Node {
        self.files.lock().unwrap().get(p).cloned().unwrap_or_else(|| panic!("no {p}"))
    }
    /// Paths of the files, sorted.
    pub fn names(&self) -> Vec<String> {
        self.files.lock().unwrap().iter().filter(|(_, n)| n.data.is_some()).map(|(p, _)| p.clone()).collect()
    }
    /// Counts the bytes, and says how many get through before the line goes dead.
    async fn wire(&self, n: u64) -> std::result::Result<(), HopError> {
        let pace = *self.pace.lock().unwrap();
        if !pace.is_zero() {
            tokio::time::sleep(pace).await;
        }
        let mut cuts = self.cuts.lock().unwrap();
        if let Some(left) = cuts.first_mut() {
            if *left < n {
                cuts.remove(0);
                return Err(HopError::connection("the line went dead"));
            }
            *left -= n;
        }
        self.sent.fetch_add(n, SeqCst);
        Ok(())
    }
}

pub struct Dial(pub Arc<Server>);

#[async_trait]
impl Connector for Dial {
    async fn open(&self, _: &Site, _: Option<String>, _: Arc<dyn HostKeyVerifier>) -> Result<Arc<dyn FileSystem>> {
        self.0.opened.fetch_add(1, SeqCst);
        let mut r = self.0.refusals.lock().unwrap();
        if !r.is_empty() {
            return Err(r.remove(0));
        }
        Ok(Arc::new(MemoryFs(self.0.clone())))
    }
    fn configure(&self, _: ConnectionSettings) {}
}

pub struct MemoryFs(pub Arc<Server>);

const CHUNK: usize = 1000;

#[async_trait]
impl FileSystem for MemoryFs {
    fn home(&self) -> String {
        "/".into()
    }
    fn parallel(&self) -> usize {
        self.0.lanes.load(SeqCst).max(1)
    }
    async fn list(&self, p: &str) -> Result<Vec<FileEntry>> {
        assert!(!self.0.buggy.load(SeqCst), "a bug");
        if self.0.stuck.load(SeqCst) {
            std::future::pending::<()>().await;
        }
        {
            let mut e = self.0.list_errors.lock().unwrap();
            if !e.is_empty() {
                return Err(e.remove(0));
            }
        }
        let files = self.0.files.lock().unwrap();
        if !files.get(p).is_some_and(|n| n.data.is_none()) {
            return Err(HopError::remote(format!("{p}: no such folder")));
        }
        let mut out: Vec<FileEntry> = files.iter().filter(|(k, _)| k.as_str() != "/" && path::parent(k) == p).map(|(k, n)| entry(k, n)).collect();
        out.extend(self.0.planted.lock().unwrap().iter().map(|name| FileEntry { size: 4, ..FileEntry::new(p, name) }));
        Ok(out)
    }
    async fn stat(&self, p: &str) -> Result<FileEntry> {
        self.0.files.lock().unwrap().get(p).map(|n| entry(p, n)).ok_or_else(|| HopError::remote(format!("{p}: no such file")))
    }
    async fn create_file(&self, p: &str) -> Result<()> {
        let mut files = self.0.files.lock().unwrap();
        if files.contains_key(p) || !files.contains_key(&path::parent(p)) {
            return Err(HopError::remote(format!("{p}: can't create")));
        }
        files.insert(p.into(), Node { data: Some(vec![]), ..Default::default() });
        Ok(())
    }
    async fn mkdir(&self, p: &str) -> Result<()> {
        let mut files = self.0.files.lock().unwrap();
        if files.contains_key(p) || !files.contains_key(&path::parent(p)) {
            return Err(HopError::remote(format!("{p}: can't create")));
        }
        files.insert(p.into(), Node::default());
        Ok(())
    }
    async fn remove_file(&self, p: &str) -> Result<()> {
        self.0.files.lock().unwrap().remove(p).map(drop).ok_or_else(|| HopError::remote("no such file"))
    }
    async fn remove_dir(&self, p: &str) -> Result<()> {
        let mut files = self.0.files.lock().unwrap();
        if files.keys().any(|k| k != p && path::parent(k) == p) {
            return Err(HopError::remote(format!("{p}: not empty")));
        }
        files.remove(p).map(drop).ok_or_else(|| HopError::remote("no such folder"))
    }
    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        let mut files = self.0.files.lock().unwrap();
        let n = files.remove(from).ok_or_else(|| HopError::remote("no such file"))?;
        let inside: Vec<String> = files.keys().filter(|k| k.starts_with(&format!("{from}/"))).cloned().collect();
        for k in inside {
            let n = files.remove(&k).unwrap();
            files.insert(format!("{to}{}", &k[from.len()..]), n);
        }
        files.insert(to.into(), n);
        Ok(())
    }
    fn stores_objects(&self) -> bool {
        self.0.copies.load(SeqCst)
    }
    fn moves_slowly(&self, e: &FileEntry) -> bool {
        self.0.copies.load(SeqCst) && e.is_dir
    }
    async fn stored(&self, p: &str, folder: bool) -> Result<Vec<Stored>> {
        let files = self.0.files.lock().unwrap();
        let object = |k: &String, n: &Node| Stored {
            path: if n.data.is_some() { k.clone() } else { format!("{k}/") },
            size: n.data.as_ref().map_or(0, |d| d.len() as u64),
            etag: format!("{:?}", n.data.as_ref().map(|d| d.iter().fold(7u64, |h, b| h.wrapping_mul(31).wrapping_add(*b as u64)))),
            modified: format!("{:?}", n.modified),
            class: None,
        };
        let mut all: Vec<Stored> = files.iter().map(|(k, n)| object(k, n)).collect();
        all.retain(|s| if folder { s.path.starts_with(&format!("{p}/")) } else { s.path == p });
        Ok(all)
    }
    async fn copy_stored(&self, item: &Stored, to: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let stamp = Some(item.etag.clone());
        let mut at = resume.offset(&stamp);
        resume.skipped(at);
        while at < item.size {
            let n = (CHUNK as u64).min(item.size - at);
            if let Err(e) = self.0.wire(n).await {
                resume.save(stamp, at);
                return Err(e);
            }
            at += n;
            if !progress.moved(n).await {
                return Err(HopError::Cancelled);
            }
        }
        let key = |p: &str| p.trim_end_matches('/').to_string();
        {
            let mut files = self.0.files.lock().unwrap();
            let node = files.get(&key(&item.path)).cloned().ok_or_else(|| HopError::remote("no such file"))?;
            files.insert(key(to), node);
        }
        self.0.moves.lock().unwrap().push(format!("copy {to}"));
        if let Some(f) = self.0.meanwhile.lock().unwrap().take() {
            f(&self.0);
        }
        Ok(())
    }
    async fn access(&self, p: &str) -> Result<Option<Access>> {
        if self.0.hides_access.load(SeqCst) {
            return Err(HopError::access(format!("Can't tell who may open {p}.")));
        }
        let everyone = (Grantee::Group("everyone".into()), "READ".to_string());
        Ok(self.0.public.lock().unwrap().contains(p).then(|| Access { owner: "me".into(), grants: [everyone].into() }))
    }
    async fn set_access(&self, p: &str, _: &Access) -> Result<()> {
        if self.0.fixes_access.load(SeqCst) {
            return Err(HopError::access("Anyone can open it now."));
        }
        self.0.public.lock().unwrap().insert(p.to_string());
        Ok(())
    }
    async fn remove_stored(&self, p: &str) -> Result<()> {
        if self.0.kept.lock().unwrap().as_deref() == Some(p) {
            return Err(HopError::remote("permission denied"));
        }
        self.0.moves.lock().unwrap().push(format!("delete {p}"));
        self.0.files.lock().unwrap().remove(p.trim_end_matches('/'));
        Ok(())
    }
    async fn download(&self, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let _busy = Busy::new(&self.0);
        let data = self.0.read(p).ok_or_else(|| HopError::remote(format!("{p}: no such file")))?;
        let stamp = Some(format!("{}", data.len()));
        let part = dest.with_file_name(format!(".{}.part", dest.file_name().unwrap().to_string_lossy()));
        let mut at = resume.offset(&stamp) as usize;
        resume.skipped(at as u64);
        let mut f = std::fs::OpenOptions::new().create(true).write(true).truncate(at == 0).open(&part)?;
        f.seek(SeekFrom::Start(at as u64))?;
        while at < data.len() {
            let n = CHUNK.min(data.len() - at);
            if let Err(e) = self.0.wire(n as u64).await {
                resume.save(stamp, at as u64);
                resume.partial = Some(part);
                return Err(e);
            }
            f.write_all(&data[at..at + n])?;
            at += n;
            if !progress.moved(n as u64).await {
                let _ = std::fs::remove_file(&part);
                return Err(HopError::Cancelled);
            }
        }
        std::fs::rename(part, dest)?;
        Ok(())
    }
    async fn upload(&self, src: &Path, p: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let _busy = Busy::new(&self.0);
        let data = std::fs::read(src)?;
        let stamp = Some(format!("{}", data.len()));
        let mut at = resume.offset(&stamp) as usize;
        resume.skipped(at as u64);
        while at < data.len() {
            let n = CHUNK.min(data.len() - at);
            if let Err(e) = self.0.wire(n as u64).await {
                resume.save(stamp, at as u64);
                self.leave_parts(p, resume);
                return Err(e);
            }
            at += n;
            if !progress.moved(n as u64).await {
                self.leave_parts(p, resume);
                return Err(HopError::Cancelled);
            }
        }
        let mut files = self.0.files.lock().unwrap();
        if !files.contains_key(&path::parent(p)) {
            return Err(HopError::remote(format!("{p}: no such folder")));
        }
        files.insert(p.into(), Node { data: Some(data), modified: Some(1), mode: None });
        if self.stores_objects() {
            // S3 makes every new version private.
            self.0.public.lock().unwrap().remove(p);
        }
        Ok(())
    }
    async fn discard(&self, r: &Resume) {
        if r.multipart.is_some() {
            self.0.discarded.fetch_add(1, SeqCst);
        }
    }
    async fn set_attrs(&self, p: &str, permissions: Option<u32>, modified: Option<i64>) -> Result<()> {
        if let Some(e) = self.0.attr_errors.lock().unwrap().remove(p) {
            return Err(e);
        }
        let mut files = self.0.files.lock().unwrap();
        let n = files.get_mut(p).ok_or_else(|| HopError::remote("no such file"))?;
        n.mode = permissions.or(n.mode);
        n.modified = modified.or(n.modified);
        Ok(())
    }
}

impl MemoryFs {
    fn leave_parts(&self, p: &str, r: &mut Resume) {
        if self.0.multipart.load(SeqCst) {
            r.multipart = Some(Multipart { bucket: "b".into(), key: p.into(), upload_id: "u".into(), part_size: 1, etags: vec![] });
        }
    }
}

struct Busy<'a>(&'a Server);
impl<'a> Busy<'a> {
    fn new(s: &'a Server) -> Self {
        s.busiest.fetch_max(s.busy.fetch_add(1, SeqCst) + 1, SeqCst);
        Busy(s)
    }
}
impl Drop for Busy<'_> {
    fn drop(&mut self) {
        self.0.busy.fetch_sub(1, SeqCst);
    }
}

fn entry(p: &str, n: &Node) -> FileEntry {
    FileEntry {
        is_dir: n.data.is_none(),
        size: n.data.as_ref().map_or(0, |d| d.len() as u64),
        modified: n.modified,
        permissions: n.mode,
        ..FileEntry::new(&path::parent(p), &path::file_name(p))
    }
}

/// Remembers every update, and gives one fixed answer to clashes.
pub struct Watcher {
    pub updates: Mutex<Vec<TransferUpdate>>,
    pub conflicts: Mutex<Vec<TransferConflict>>,
    pub saved: Mutex<Vec<(u64, FileEntry)>>,
    pub answer: ConflictReply,
    /// Files whose access list would get lost, and whether to go on then.
    pub access_lost: Mutex<Vec<String>>,
    pub go_on: AtomicBool,
}

impl Watcher {
    pub fn new(action: ConflictAction, apply_to_all: bool) -> Arc<Self> {
        Arc::new(Watcher { updates: Mutex::default(), conflicts: Mutex::default(), saved: Mutex::default(), answer: ConflictReply { action, apply_to_all }, access_lost: Mutex::default(), go_on: AtomicBool::default() })
    }
    pub fn wait(&self, what: &str, f: impl Fn(&TransferUpdate) -> bool) -> TransferUpdate {
        let end = Instant::now() + Duration::from_secs(110);
        while Instant::now() < end {
            if let Some(u) = self.updates.lock().unwrap().iter().find(|u| f(u)) {
                return u.clone();
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("timed out waiting for: {what}; last: {:?}", self.updates.lock().unwrap().last());
    }
    pub fn end(&self, id: u64) -> TransferUpdate {
        self.wait("the end", |u| u.id == id && matches!(u.state, TransferState::Done | TransferState::Failed { .. } | TransferState::Cancelled))
    }
    pub fn done(&self, id: u64) -> TransferUpdate {
        let u = self.end(id);
        assert_eq!(u.state, TransferState::Done, "{}", u.name);
        u
    }
    pub fn states(&self, id: u64) -> Vec<TransferState> {
        let mut s: Vec<_> = self.updates.lock().unwrap().iter().filter(|u| u.id == id).map(|u| u.state.clone()).collect();
        s.dedup();
        s
    }
}

impl TransferObserver for Watcher {
    fn on_update(&self, u: TransferUpdate) {
        self.updates.lock().unwrap().push(u);
    }
    fn on_saved(&self, id: u64, file: FileEntry) {
        self.saved.lock().unwrap().push((id, file));
    }
    fn on_conflict(&self, c: TransferConflict) -> ConflictReply {
        self.conflicts.lock().unwrap().push(c);
        self.answer
    }
    fn on_access_lost(&self, _: u64, file: String, _: String) -> bool {
        self.access_lost.lock().unwrap().push(file);
        self.go_on.load(SeqCst)
    }
}

pub fn queue(connector: Arc<dyn Connector>, watcher: Arc<Watcher>, at_once: u32) -> TransferService {
    TransferService::new(connector, Arc::new(Disk), runtime::handle(), watcher, at_once)
}

pub fn site() -> Site {
    Site { id: "s".into(), protocol: TransferProtocol::Sftp, host: "example.test".into(), port: 22, ..Site::local() }
}

/// Every file below `root`, by relative path.
pub fn tree(root: &Path) -> HashMap<String, Vec<u8>> {
    let mut out = HashMap::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        for e in std::fs::read_dir(d).unwrap().flatten() {
            if e.path().is_dir() {
                stack.push(e.path());
            } else {
                out.insert(e.path().strip_prefix(root).unwrap().to_string_lossy().into_owned(), std::fs::read(e.path()).unwrap());
            }
        }
    }
    out
}

pub fn text(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

/// Bytes that differ everywhere, so a misplaced block shows.
pub fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut x = seed | 1;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}
