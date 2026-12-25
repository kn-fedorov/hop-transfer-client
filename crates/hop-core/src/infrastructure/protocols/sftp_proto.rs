//! A minimal, pipelined SFTP v3 client (draft-ietf-secsh-filexfer-02) over any
//! byte stream, normally an SSH "sftp" subsystem channel.
//!
//! Requests are tagged with ids and may be issued concurrently from many tasks;
//! one reader task routes each reply to its waiter. Handles are kept as raw
//! bytes (servers commonly use binary handles), and replies larger than
//! `MAX_PACKET` are refused so a hostile server cannot exhaust memory.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::{Buf, Bytes};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot, Semaphore};
use tokio::time::Instant;

const MAX_PACKET: usize = 4 * 1024 * 1024;

mod ty {
    pub const INIT: u8 = 1;
    pub const VERSION: u8 = 2;
    pub const OPEN: u8 = 3;
    pub const CLOSE: u8 = 4;
    pub const READ: u8 = 5;
    pub const WRITE: u8 = 6;
    pub const FSTAT: u8 = 8;
    pub const SETSTAT: u8 = 9;
    pub const OPENDIR: u8 = 11;
    pub const READDIR: u8 = 12;
    pub const REMOVE: u8 = 13;
    pub const MKDIR: u8 = 14;
    pub const RMDIR: u8 = 15;
    pub const REALPATH: u8 = 16;
    pub const STAT: u8 = 17;
    pub const RENAME: u8 = 18;
    pub const READLINK: u8 = 19;
    pub const SYMLINK: u8 = 20;
    pub const STATUS: u8 = 101;
    pub const HANDLE: u8 = 102;
    pub const DATA: u8 = 103;
    pub const NAME: u8 = 104;
    pub const ATTRS: u8 = 105;
}

pub mod flags {
    pub const READ: u32 = 0x01;
    pub const WRITE: u32 = 0x02;
    pub const CREAT: u32 = 0x08;
    pub const TRUNC: u32 = 0x10;
    /// With CREAT: fail if it is there.
    pub const EXCL: u32 = 0x20;
}

pub mod status {
    pub const OK: u32 = 0;
    pub const EOF: u32 = 1;
    pub const NO_SUCH_FILE: u32 = 2;
    pub const PERMISSION_DENIED: u32 = 3;
    pub const FAILURE: u32 = 4;
    pub const OP_UNSUPPORTED: u32 = 8;
}

const ATTR_SIZE: u32 = 0x01;
const ATTR_UIDGID: u32 = 0x02;
const ATTR_PERMISSIONS: u32 = 0x04;
const ATTR_ACMODTIME: u32 = 0x08;
const ATTR_EXTENDED: u32 = 0x8000_0000;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Attrs {
    pub size: Option<u64>,
    pub permissions: Option<u32>,
    pub mtime: Option<u32>,
}

#[derive(Debug, Clone)]
pub struct NameEntry {
    pub name: String,
    pub attrs: Attrs,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// The server answered with an error status.
    Status { code: u32, message: String },
    /// The channel closed or a reply was malformed.
    Lost(String),
    Timeout,
}

impl Error {
    pub fn is_eof(&self) -> bool {
        matches!(self, Error::Status { code: status::EOF, .. })
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Status { code, message } => write!(f, "status {code}: {message}"),
            Error::Lost(m) => write!(f, "connection lost: {m}"),
            Error::Timeout => write!(f, "the server stopped responding"),
        }
    }
}

pub type Result<T> = std::result::Result<T, Error>;

enum Reply {
    Status(u32, String),
    Handle(Bytes),
    Data(Bytes),
    Name(Vec<NameEntry>),
    Attrs(Attrs),
}

type Pending = Arc<Mutex<Option<HashMap<u32, oneshot::Sender<Reply>>>>>;

pub struct SftpClient {
    out: mpsc::UnboundedSender<Vec<u8>>,
    pending: Pending,
    next_id: AtomicU32,
    /// Longest silence before the server counts as gone.
    timeout: Duration,
    /// When the server last said anything.
    heard: Arc<Mutex<Instant>>,
    /// Whether a request for a link names its target first, once that is known.
    target_first: tokio::sync::OnceCell<bool>,
    /// Bounds the data under way on the whole connection, however many files share it.
    data: Semaphore,
}

/// Reads and writes under way at once on one connection (at most 16 MiB).
const DATA_REQUESTS: usize = 64;

// MARK: Encoding

struct Packet(Vec<u8>);

impl Packet {
    fn new(kind: u8, id: Option<u32>) -> Self {
        let mut v = Vec::with_capacity(64);
        v.extend_from_slice(&[0, 0, 0, 0, kind]);
        let mut p = Packet(v);
        if let Some(id) = id {
            p.u32(id);
        }
        p
    }
    fn u32(&mut self, n: u32) -> &mut Self {
        self.0.extend_from_slice(&n.to_be_bytes());
        self
    }
    fn u64(&mut self, n: u64) -> &mut Self {
        self.0.extend_from_slice(&n.to_be_bytes());
        self
    }
    fn bytes(&mut self, b: &[u8]) -> &mut Self {
        self.u32(b.len() as u32);
        self.0.extend_from_slice(b);
        self
    }
    fn empty_attrs(&mut self) -> &mut Self {
        self.u32(0)
    }
    fn finish(mut self) -> Vec<u8> {
        let len = (self.0.len() - 4) as u32;
        self.0[..4].copy_from_slice(&len.to_be_bytes());
        self.0
    }
}

// MARK: Decoding

fn need(b: &Bytes, n: usize) -> Result<()> {
    if b.remaining() < n {
        Err(Error::Lost("truncated reply".into()))
    } else {
        Ok(())
    }
}
fn get_u32(b: &mut Bytes) -> Result<u32> {
    need(b, 4)?;
    Ok(b.get_u32())
}
fn get_u64(b: &mut Bytes) -> Result<u64> {
    need(b, 8)?;
    Ok(b.get_u64())
}
fn get_bytes(b: &mut Bytes) -> Result<Bytes> {
    let n = get_u32(b)? as usize;
    need(b, n)?;
    Ok(b.split_to(n))
}
fn get_string(b: &mut Bytes) -> Result<String> {
    Ok(String::from_utf8_lossy(&get_bytes(b)?).into_owned())
}

fn get_attrs(b: &mut Bytes) -> Result<Attrs> {
    let flags = get_u32(b)?;
    let mut a = Attrs::default();
    if flags & ATTR_SIZE != 0 {
        a.size = Some(get_u64(b)?);
    }
    if flags & ATTR_UIDGID != 0 {
        get_u32(b)?;
        get_u32(b)?;
    }
    if flags & ATTR_PERMISSIONS != 0 {
        a.permissions = Some(get_u32(b)?);
    }
    if flags & ATTR_ACMODTIME != 0 {
        get_u32(b)?; // atime
        a.mtime = Some(get_u32(b)?);
    }
    if flags & ATTR_EXTENDED != 0 {
        for _ in 0..get_u32(b)? {
            get_bytes(b)?;
            get_bytes(b)?;
        }
    }
    Ok(a)
}

fn parse_reply(kind: u8, mut b: Bytes) -> Result<Reply> {
    Ok(match kind {
        ty::STATUS => {
            let code = get_u32(&mut b)?;
            let msg = if b.has_remaining() { get_string(&mut b).unwrap_or_default() } else { String::new() };
            Reply::Status(code, msg)
        }
        ty::HANDLE => Reply::Handle(get_bytes(&mut b)?),
        ty::DATA => Reply::Data(get_bytes(&mut b)?),
        ty::NAME => {
            let count = get_u32(&mut b)? as usize;
            let mut names = Vec::with_capacity(count.min(4096));
            for _ in 0..count {
                let name = get_string(&mut b)?;
                let _longname = get_bytes(&mut b)?;
                let attrs = get_attrs(&mut b)?;
                names.push(NameEntry { name, attrs });
            }
            Reply::Name(names)
        }
        ty::ATTRS => Reply::Attrs(get_attrs(&mut b)?),
        other => return Err(Error::Lost(format!("unexpected reply type {other}"))),
    })
}

async fn read_packet<R: AsyncRead + Unpin>(r: &mut R) -> Result<(u8, Bytes)> {
    let len = r.read_u32().await.map_err(|e| Error::Lost(e.to_string()))? as usize;
    if len == 0 || len > MAX_PACKET {
        return Err(Error::Lost(format!("invalid packet length {len}")));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).await.map_err(|e| Error::Lost(e.to_string()))?;
    let mut b = Bytes::from(buf);
    let kind = b.get_u8();
    Ok((kind, b))
}

// MARK: Client

impl SftpClient {
    /// Negotiates SFTP v3 and starts the reader and writer tasks.
    pub async fn start<S>(stream: S, timeout: Duration) -> Result<Self>
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        let (mut reader, mut writer) = tokio::io::split(stream);

        let mut init = Packet::new(ty::INIT, None);
        init.u32(3);
        writer.write_all(&init.finish()).await.map_err(|e| Error::Lost(e.to_string()))?;
        writer.flush().await.map_err(|e| Error::Lost(e.to_string()))?;
        let (kind, mut body) = tokio::time::timeout(timeout, read_packet(&mut reader)).await.map_err(|_| Error::Timeout)??;
        if kind != ty::VERSION || get_u32(&mut body)? < 3 {
            return Err(Error::Lost("the server does not speak SFTP version 3".into()));
        }

        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
        tokio::spawn(async move {
            while let Some(first) = rx.recv().await {
                if writer.write_all(&first).await.is_err() {
                    return;
                }
                // Coalesce queued requests into one flush.
                while let Ok(more) = rx.try_recv() {
                    if writer.write_all(&more).await.is_err() {
                        return;
                    }
                }
                if writer.flush().await.is_err() {
                    return;
                }
            }
            let _ = writer.shutdown().await;
        });

        let pending: Pending = Arc::new(Mutex::new(Some(HashMap::new())));
        let routes = pending.clone();
        let heard = Arc::new(Mutex::new(Instant::now()));
        let hearing = heard.clone();
        tokio::spawn(async move {
            loop {
                let (kind, mut body) = match read_packet(&mut reader).await {
                    Ok(p) => p,
                    Err(_) => break,
                };
                *hearing.lock().unwrap() = Instant::now();
                let Ok(id) = get_u32(&mut body) else { break };
                let Ok(reply) = parse_reply(kind, body) else { break };
                let waiter = routes.lock().unwrap().as_mut().and_then(|m| m.remove(&id));
                if let Some(w) = waiter {
                    let _ = w.send(reply);
                }
            }
            // Fail everything still waiting, and any later request.
            routes.lock().unwrap().take();
        });

        Ok(SftpClient { out: tx, pending, next_id: AtomicU32::new(1), timeout, heard, target_first: tokio::sync::OnceCell::new(), data: Semaphore::new(DATA_REQUESTS) })
    }

    async fn request(&self, kind: u8, build: impl FnOnce(&mut Packet)) -> Result<Reply> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut p = Packet::new(kind, Some(id));
        build(&mut p);
        let (tx, mut rx) = oneshot::channel();
        let asked = Instant::now();
        match self.pending.lock().unwrap().as_mut() {
            Some(map) => {
                map.insert(id, tx);
            }
            None => return Err(Error::Lost("the SFTP channel is closed".into())),
        }
        if self.out.send(p.finish()).is_err() {
            return Err(Error::Lost("the SFTP channel is closed".into()));
        }
        // On a slow line an answer may queue behind others for long; only silence means trouble.
        loop {
            let since = (*self.heard.lock().unwrap()).max(asked);
            match tokio::time::timeout_at(since + self.timeout, &mut rx).await {
                Ok(Ok(reply)) => return Ok(reply),
                Ok(Err(_)) => return Err(Error::Lost("the SFTP channel closed".into())),
                Err(_) if *self.heard.lock().unwrap() > since && asked.elapsed() < self.timeout * 10 => {}
                Err(_) => {
                    if let Some(m) = self.pending.lock().unwrap().as_mut() {
                        m.remove(&id);
                    }
                    return Err(Error::Timeout);
                }
            }
        }
    }

    fn status(reply: Reply) -> Result<()> {
        match reply {
            Reply::Status(status::OK, _) => Ok(()),
            Reply::Status(code, message) => Err(Error::Status { code, message }),
            _ => Err(Error::Lost("unexpected reply".into())),
        }
    }

    fn expect<T>(reply: Reply, pick: impl FnOnce(Reply) -> Option<T>) -> Result<T> {
        match reply {
            Reply::Status(code, message) => Err(Error::Status { code, message }),
            other => pick(other).ok_or_else(|| Error::Lost("unexpected reply".into())),
        }
    }

    pub async fn open(&self, path: &str, pflags: u32, mode: Option<u32>) -> Result<Bytes> {
        let r = self
            .request(ty::OPEN, |p| {
                p.bytes(path.as_bytes()).u32(pflags);
                match mode {
                    Some(m) => p.u32(ATTR_PERMISSIONS).u32(m),
                    None => p.empty_attrs(),
                };
            })
            .await?;
        Self::expect(r, |r| if let Reply::Handle(h) = r { Some(h) } else { None })
    }

    pub async fn opendir(&self, path: &str) -> Result<Bytes> {
        let r = self.request(ty::OPENDIR, |p| { p.bytes(path.as_bytes()); }).await?;
        Self::expect(r, |r| if let Reply::Handle(h) = r { Some(h) } else { None })
    }

    /// Returns the next batch of entries, or an EOF status error at the end.
    pub async fn readdir(&self, handle: &Bytes) -> Result<Vec<NameEntry>> {
        let r = self.request(ty::READDIR, |p| { p.bytes(handle); }).await?;
        Self::expect(r, |r| if let Reply::Name(n) = r { Some(n) } else { None })
    }

    pub async fn close(&self, handle: &Bytes) -> Result<()> {
        Self::status(self.request(ty::CLOSE, |p| { p.bytes(handle); }).await?)
    }

    /// Reads up to `len` bytes; an empty result or EOF error means end of file.
    pub async fn read(&self, handle: &Bytes, offset: u64, len: u32) -> Result<Bytes> {
        let _turn = self.data.acquire().await;
        let r = self.request(ty::READ, |p| { p.bytes(handle).u64(offset).u32(len); }).await?;
        Self::expect(r, |r| if let Reply::Data(d) = r { Some(d) } else { None })
    }

    pub async fn write(&self, handle: &Bytes, offset: u64, data: &[u8]) -> Result<()> {
        let _turn = self.data.acquire().await;
        Self::status(self.request(ty::WRITE, |p| { p.bytes(handle).u64(offset).bytes(data); }).await?)
    }

    pub async fn fstat(&self, handle: &Bytes) -> Result<Attrs> {
        let r = self.request(ty::FSTAT, |p| { p.bytes(handle); }).await?;
        Self::expect(r, |r| if let Reply::Attrs(a) = r { Some(a) } else { None })
    }

    pub async fn stat(&self, path: &str) -> Result<Attrs> {
        let r = self.request(ty::STAT, |p| { p.bytes(path.as_bytes()); }).await?;
        Self::expect(r, |r| if let Reply::Attrs(a) = r { Some(a) } else { None })
    }

    pub async fn realpath(&self, path: &str) -> Result<String> {
        let r = self.request(ty::REALPATH, |p| { p.bytes(path.as_bytes()); }).await?;
        Self::expect(r, |r| if let Reply::Name(mut n) = r { n.drain(..).next().map(|e| e.name) } else { None })
    }

    /// Where a link points, as it is written in the link.
    pub async fn readlink(&self, path: &str) -> Result<String> {
        let r = self.request(ty::READLINK, |p| { p.bytes(path.as_bytes()); }).await?;
        Self::expect(r, |r| if let Reply::Name(mut n) = r { n.drain(..).next().map(|e| e.name) } else { None })
    }

    /// Makes a link at `link` that says `target`.
    ///
    /// OpenSSH takes the two in the opposite order from the standard, and most servers do the same,
    /// but some only for clients they know. The wrong way round would leave a link in some other
    /// place, so the first time a link next to this one shows which order this server takes.
    pub async fn symlink(&self, target: &str, link: &str) -> Result<()> {
        let target_first = *self.target_first.get_or_try_init(|| async {
            let (a, b) = (format!("{link}.hop-a"), format!("{link}.hop-b"));
            self.symlink_raw(&a, &b).await?;
            let target_first = self.readlink(&b).await.is_ok();
            self.remove(if target_first { &b } else { &a }).await?;
            Ok::<_, Error>(target_first)
        })
        .await?;
        if target_first { self.symlink_raw(target, link).await } else { self.symlink_raw(link, target).await }
    }

    async fn symlink_raw(&self, first: &str, second: &str) -> Result<()> {
        Self::status(self.request(ty::SYMLINK, |p| { p.bytes(first.as_bytes()).bytes(second.as_bytes()); }).await?)
    }

    pub async fn mkdir(&self, path: &str) -> Result<()> {
        Self::status(self.request(ty::MKDIR, |p| { p.bytes(path.as_bytes()).empty_attrs(); }).await?)
    }

    pub async fn rmdir(&self, path: &str) -> Result<()> {
        Self::status(self.request(ty::RMDIR, |p| { p.bytes(path.as_bytes()); }).await?)
    }

    pub async fn remove(&self, path: &str) -> Result<()> {
        Self::status(self.request(ty::REMOVE, |p| { p.bytes(path.as_bytes()); }).await?)
    }

    /// Sets permissions and/or the modification time (also used as the access time).
    pub async fn setstat(&self, path: &str, permissions: Option<u32>, mtime: Option<u32>) -> Result<()> {
        Self::status(self.request(ty::SETSTAT, |p| {
            let flags = permissions.map_or(0, |_| 0x4) | mtime.map_or(0, |_| 0x8);
            p.bytes(path.as_bytes()).u32(flags);
            if let Some(m) = permissions { p.u32(m); }
            if let Some(t) = mtime { p.u32(t).u32(t); }
        }).await?)
    }

    pub async fn rename(&self, from: &str, to: &str) -> Result<()> {
        Self::status(self.request(ty::RENAME, |p| { p.bytes(from.as_bytes()).bytes(to.as_bytes()); }).await?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The server that comes with macOS, which is OpenSSH's.
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn makes_links_on_openssh() {
        let (ours, theirs) = std::os::unix::net::UnixStream::pair().unwrap();
        let output: std::os::fd::OwnedFd = theirs.try_clone().unwrap().into();
        // It ends when this end of the line closes.
        let _server = std::process::Command::new("/usr/libexec/sftp-server")
            .stdin(std::os::fd::OwnedFd::from(theirs)).stdout(output).spawn().unwrap();
        ours.set_nonblocking(true).unwrap();
        let stream = tokio::net::UnixStream::from_std(ours).unwrap();
        let sftp = SftpClient::start(stream, Duration::from_secs(10)).await.unwrap();
        let dir = tempfile::tempdir().unwrap();
        let link = dir.path().join("link");
        sftp.symlink("../nowhere", link.to_str().unwrap()).await.unwrap();
        assert_eq!(std::fs::read_link(&link).unwrap().to_str(), Some("../nowhere"));
        assert_eq!(sftp.readlink(link.to_str().unwrap()).await.unwrap(), "../nowhere");
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1, "nothing else is left");
    }

    #[test]
    fn encodes_lengths_and_strings() {
        let mut p = Packet::new(ty::OPEN, Some(7));
        p.bytes(b"/a").u32(flags::READ).empty_attrs();
        let v = p.finish();
        assert_eq!(&v[..4], &((v.len() - 4) as u32).to_be_bytes());
        assert_eq!(v[4], ty::OPEN);
        assert_eq!(&v[5..9], &7u32.to_be_bytes());
        assert_eq!(&v[9..13], &2u32.to_be_bytes());
        assert_eq!(&v[13..15], b"/a");
    }

    #[test]
    fn decodes_binary_handles_exactly() {
        // A handle that is not valid UTF-8 must survive untouched.
        let mut b = Vec::new();
        b.extend_from_slice(&4u32.to_be_bytes());
        b.extend_from_slice(&[0, 0, 0, 0x80]);
        match parse_reply(ty::HANDLE, Bytes::from(b)).unwrap() {
            Reply::Handle(h) => assert_eq!(&h[..], &[0, 0, 0, 0x80]),
            _ => panic!(),
        }
    }

    #[test]
    fn decodes_attrs_and_rejects_truncation() {
        let mut b = Vec::new();
        b.extend_from_slice(&(ATTR_SIZE | ATTR_PERMISSIONS | ATTR_ACMODTIME).to_be_bytes());
        b.extend_from_slice(&42u64.to_be_bytes());
        b.extend_from_slice(&0o100644u32.to_be_bytes());
        b.extend_from_slice(&1u32.to_be_bytes());
        b.extend_from_slice(&2u32.to_be_bytes());
        let a = get_attrs(&mut Bytes::from(b.clone())).unwrap();
        assert_eq!(a, Attrs { size: Some(42), permissions: Some(0o100644), mtime: Some(2) });
        b.truncate(b.len() - 2);
        assert!(get_attrs(&mut Bytes::from(b)).is_err());
    }
}
