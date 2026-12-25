//! SFTP over russh (pure Rust SSH).
//!
//! Speed comes from pipelining: downloads and uploads keep many SFTP read or
//! write requests in flight at once instead of waiting a round trip per chunk,
//! so throughput is bounded by bandwidth rather than latency.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures::stream::{FuturesOrdered, StreamExt};
use russh::client::{self, Handle, KeyboardInteractiveAuthResponse};
use russh::keys::{PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate};
use bytes::Bytes;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileSystem, Progress, Resume};
use crate::infrastructure::partial::{begin_partial, finish_partial, local_stamp, open_partial, partial_len};
use crate::domain::host_key::HostKeyVerifier;
use crate::infrastructure::known_hosts::KnownHosts;
use crate::domain::file::FileEntry;
use crate::domain::site::{AuthMethod, Site};
use crate::domain::path;
use super::super::container;
use super::sftp_proto::{flags, status, Attrs, Error as SftpError, SftpClient};

/// Bytes per read request. OpenSSH serves up to 255 KiB per read.
const READ_CHUNK: u32 = 255 * 1024;
/// Bytes per write request.
const WRITE_CHUNK: usize = 128 * 1024;
/// Requests kept in flight per transfer (about 8 MiB of reads, 4 MiB of writes).
const READ_INFLIGHT: usize = 32;
const WRITE_INFLIGHT: usize = 32;
/// More than this in one folder is a server gone wrong.
const MAX_ENTRIES: usize = 2_000_000;
/// Longest wait for signing in, which may mean a tap on a phone. The same as OpenSSH's own limit.
const SIGN_IN: Duration = Duration::from_secs(120);

struct ClientHandler {
    host: String,
    port: u16,
    known_hosts: KnownHosts,
    verifier: Arc<dyn HostKeyVerifier>,
    /// Why the host key was refused, so the caller gets a precise error.
    refusal: Arc<Mutex<Option<HopError>>>,
    /// Odd while the user is being asked, so that time doesn't count against the server.
    asking: Arc<AtomicUsize>,
}

impl client::Handler for ClientHandler {
    type Error = russh::Error;

    async fn check_server_key(&mut self, presented: &PublicKeyOrCertificate) -> std::result::Result<bool, Self::Error> {
        // Host certificates are pinned by their key like plain keys (CA trust is not supported yet).
        let key: PublicKey = match presented {
            PublicKeyOrCertificate::PublicKey { key, .. } => key.clone(),
            PublicKeyOrCertificate::Certificate(cert) => PublicKey::new(cert.public_key().clone(), ""),
        };
        self.asking.fetch_add(1, Ordering::Relaxed);
        let verdict = self.known_hosts.verify(&self.host, self.port, &key, &self.verifier).await;
        self.asking.fetch_add(1, Ordering::Relaxed);
        match verdict {
            Ok(()) => Ok(true),
            Err(e) => {
                *self.refusal.lock().unwrap() = Some(e);
                Ok(false)
            }
        }
    }
}

pub struct SftpFs {
    ssh: Handle<ClientHandler>,
    sftp: Arc<SftpClient>,
    home: String,
}

fn ssh_err(e: russh::Error) -> HopError {
    HopError::connection(format!("SSH error: {e}"))
}

fn sftp_err(context: &str, e: SftpError) -> HopError {
    match e {
        SftpError::Status { code, message } => {
            let reason = match code {
                status::NO_SUCH_FILE => "no such file or folder".to_string(),
                status::PERMISSION_DENIED => "permission denied".to_string(),
                status::OP_UNSUPPORTED => "the server does not support this".to_string(),
                status::FAILURE if !message.is_empty() => message,
                _ if !message.is_empty() => message,
                other => format!("server error {other}"),
            };
            HopError::remote(format!("{context}: {reason}."))
        }
        SftpError::Timeout => HopError::connection(format!("{context}: the server stopped responding.")),
        SftpError::Lost(m) => HopError::connection(format!("{context}: connection lost ({m}).")),
    }
}

fn is_eof(e: &SftpError) -> bool {
    e.is_eof()
}

fn expand_tilde(p: &str) -> PathBuf {
    match p.strip_prefix("~/") {
        Some(rest) => dirs::home_dir().map(|h| h.join(rest)).unwrap_or_else(|| PathBuf::from(p)),
        None => PathBuf::from(p),
    }
}

const S_IFMT: u32 = 0o170000;
const S_IFDIR: u32 = 0o040000;
const S_IFLNK: u32 = 0o120000;

fn entry_from(dir: &str, name: &str, a: &Attrs) -> FileEntry {
    let mode = a.permissions.unwrap_or(0);
    FileEntry {
        name: name.to_string(),
        path: path::join(dir, name),
        is_dir: mode & S_IFMT == S_IFDIR,
        is_symlink: mode & S_IFMT == S_IFLNK,
        size: a.size.unwrap_or(0),
        modified: a.mtime.map(i64::from),
        permissions: a.permissions.map(|p| p & 0o7777),
    }
}

impl SftpFs {
    pub async fn connect(
        site: &Site,
        secret: Option<String>,
        known_hosts: KnownHosts,
        verifier: Arc<dyn HostKeyVerifier>,
        timeout: Duration,
        keep_alive: bool,
    ) -> Result<Self> {
        let config = Arc::new(client::Config {
            inactivity_timeout: None,
            keepalive_interval: keep_alive.then(|| Duration::from_secs(20)),
            keepalive_max: 3,
            // A large window keeps the pipe full on fast, high-latency links.
            window_size: 32 * 1024 * 1024,
            nodelay: true,
            ..Default::default()
        });
        let refusal = Arc::new(Mutex::new(None));
        let handler = ClientHandler {
            host: site.host.clone(),
            port: site.port,
            known_hosts,
            verifier,
            refusal: refusal.clone(),
            asking: Arc::default(),
        };
        let asking = handler.asking.clone();
        let timed_out = || HopError::connection(format!("Timed out connecting to {}:{}.", site.host, site.port));

        let connecting = client::connect(config, (site.host.as_str(), site.port), handler);
        tokio::pin!(connecting);
        let connected = loop {
            let before = asking.load(Ordering::Relaxed);
            match tokio::time::timeout(timeout, &mut connecting).await {
                Ok(r) => break r,
                // The user was reading the server's fingerprint: start the clock again.
                Err(_) if before % 2 == 1 || asking.load(Ordering::Relaxed) != before => {}
                Err(_) => return Err(timed_out()),
            }
        };
        let mut ssh = match connected {
            Err(e) => {
                if let Some(refused) = refusal.lock().unwrap().take() {
                    return Err(refused);
                }
                return Err(HopError::connection(format!("Could not connect to {}:{}: {e}", site.host, site.port)));
            }
            Ok(h) => h,
        };

        tokio::time::timeout(SIGN_IN, authenticate(&mut ssh, site, secret)).await.map_err(|_| timed_out())??;

        let opening = async {
            let channel = ssh.channel_open_session().await.map_err(ssh_err)?;
            channel.request_subsystem(true, "sftp").await.map_err(ssh_err)?;
            Ok::<_, HopError>(channel)
        };
        let channel = tokio::time::timeout(timeout, opening).await.map_err(|_| timed_out())??;
        let sftp = SftpClient::start(channel.into_stream(), Duration::from_secs(60))
            .await
            .map_err(|e| sftp_err("The server does not provide SFTP", e))?;
        let sftp = Arc::new(sftp);

        let start = if site.remote_path.is_empty() { "." } else { site.remote_path.as_str() };
        let home = match sftp.realpath(start).await {
            Ok(p) => p,
            Err(_) => sftp.realpath(".").await.unwrap_or_else(|_| "/".into()),
        };

        Ok(SftpFs { ssh, sftp, home })
    }

    /// Fetches [offset, end) one request at a time. Used to fill short reads.
    async fn read_range(&self, handle: &Bytes, mut offset: u64, end: u64, out: &mut tokio::fs::File, progress: Progress<'_>) -> Result<u64> {
        while offset < end {
            let len = (end - offset).min(READ_CHUNK as u64) as u32;
            let data = match self.sftp.read(handle, offset, len).await {
                Ok(d) => d,
                Err(e) if is_eof(&e) => break,
                Err(e) => return Err(sftp_err("Download failed", e)),
            };
            if data.is_empty() {
                break;
            }
            out.write_all(&data).await?;
            offset += data.len() as u64;
            if !progress.moved(data.len() as u64).await {
                return Err(HopError::Cancelled);
            }
        }
        Ok(offset)
    }

    async fn download_inner(&self, handle: &Bytes, start: u64, size: u64, out: &mut tokio::fs::File, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let read = |offset: u64| {
            let sftp = self.sftp.clone();
            let handle = handle.clone();
            async move {
                let len = READ_CHUNK;
                (offset, len, sftp.read(&handle, offset, len).await)
            }
        };

        let mut next = start;
        let mut inflight = FuturesOrdered::new();
        while next < size && inflight.len() < READ_INFLIGHT {
            inflight.push_back(read(next));
            next += READ_CHUNK as u64;
        }

        // Files that grew, or report no size (like /proc files), go on past it. Asked along
        // with the rest, so finding the end doesn't cost small files another round trip.
        let mut asked_past = false;
        if next >= size {
            inflight.push_back(read(size));
            asked_past = true;
        }

        let mut written = start;
        while let Some((offset, len, result)) = inflight.next().await {
            let data = match result {
                Ok(d) => d,
                Err(e) if is_eof(&e) => Bytes::new(),
                Err(e) => return Err(sftp_err("Download failed", e)),
            };
            if offset == size {
                if !data.is_empty() {
                    out.write_all(&data).await?;
                    if !progress.moved(data.len() as u64).await {
                        return Err(HopError::Cancelled);
                    }
                    self.read_range(handle, size + data.len() as u64, u64::MAX, out, progress).await?;
                }
                break;
            }
            debug_assert_eq!(offset, written);
            // The last request can reach past the listed size: what's there now is read below.
            let data = data.slice(..data.len().min((size - offset) as usize));
            out.write_all(&data).await?;
            written += data.len() as u64;
            resume.reached(written);
            if !progress.moved(data.len() as u64).await {
                return Err(HopError::Cancelled);
            }
            let chunk_end = (offset + len as u64).min(size);
            if written < chunk_end {
                // Short read (server limit or file shrank): fill the gap before moving on.
                written = self.read_range(handle, written, chunk_end, out, progress).await?;
                if written < chunk_end {
                    break; // reached EOF early: the file shrank
                }
            }
            if next < size {
                inflight.push_back(read(next));
                next += READ_CHUNK as u64;
            } else if !asked_past {
                inflight.push_back(read(size));
                asked_past = true;
            }
        }
        Ok(())
    }
}

async fn authenticate(ssh: &mut Handle<ClientHandler>, site: &Site, secret: Option<String>) -> Result<()> {
    let user = site.username.as_str();
    let ok = match &site.auth {
        AuthMethod::Password => {
            let pass = secret.unwrap_or_default();
            let res = ssh.authenticate_password(user, &pass).await.map_err(ssh_err)?;
            if res.success() {
                true
            } else {
                // Many servers only accept passwords through keyboard-interactive.
                let mut resp = ssh
                    .authenticate_keyboard_interactive_start(user, None::<String>)
                    .await
                    .map_err(ssh_err)?;
                let mut rounds = 0;
                loop {
                    match resp {
                        KeyboardInteractiveAuthResponse::Success => break true,
                        KeyboardInteractiveAuthResponse::Failure { .. } => break false,
                        KeyboardInteractiveAuthResponse::InfoRequest { prompts, .. } => {
                            rounds += 1;
                            if rounds > 5 {
                                break false;
                            }
                            // The password only answers what is typed hidden, as a password is.
                            let answers = prompts.iter().map(|p| if p.echo { String::new() } else { pass.clone() }).collect();
                            resp = ssh.authenticate_keyboard_interactive_respond(answers).await.map_err(ssh_err)?;
                        }
                    }
                }
            }
        }
        AuthMethod::PrivateKey { path } => {
            let key_path = expand_tilde(path);
            // It may be one of Hop's own, in its container.
            let key = container::read(&key_path)
                .map_err(russh::keys::Error::from)
                .and_then(|text| russh::keys::decode_secret_key(&String::from_utf8_lossy(&text), secret.as_deref()))
                .map_err(|e| HopError::auth(format!("Cannot load key {}: {e}", key_path.display())))?;
            let hash = ssh.best_supported_rsa_hash().await.map_err(ssh_err)?.flatten();
            let res = ssh
                .authenticate_publickey(user, PrivateKeyWithHashAlg::new(Arc::new(key), hash))
                .await
                .map_err(ssh_err)?;
            res.success()
        }
        AuthMethod::Agent => {
            let mut agent = russh::keys::agent::client::AgentClient::connect_env()
                .await
                .map_err(|e| HopError::auth(format!("ssh-agent is not available: {e}")))?;
            let identities = agent
                .request_identities()
                .await
                .map_err(|e| HopError::auth(format!("ssh-agent error: {e}")))?;
            let hash = ssh.best_supported_rsa_hash().await.map_err(ssh_err)?.flatten();
            let mut ok = false;
            for id in identities {
                let res = ssh.authenticate_publickey_with(user, id.public_key().into_owned(), hash, &mut agent).await;
                if matches!(res, Ok(ref r) if r.success()) {
                    ok = true;
                    break;
                }
            }
            ok
        }
    };
    if ok {
        Ok(())
    } else {
        Err(HopError::auth(format!("the server rejected the credentials for {user}.")))
    }
}

#[async_trait]
impl FileSystem for SftpFs {
    fn is_closed(&self) -> bool {
        self.ssh.is_closed()
    }

    fn home(&self) -> String { self.home.clone() }

    fn parallel(&self) -> usize { 16 }

    async fn list(&self, dir: &str) -> Result<Vec<FileEntry>> {
        let ctx = format!("Cannot open {dir}");
        let handle = self.sftp.opendir(dir).await.map_err(|e| sftp_err(&ctx, e))?;
        let mut entries = Vec::new();
        let result = loop {
            match self.sftp.readdir(&handle).await {
                Ok(batch) if batch.is_empty() => break Ok(()),
                Ok(_) if entries.len() > MAX_ENTRIES => break Err(HopError::remote(format!("{ctx}: the server's list has no end."))),
                Ok(batch) => {
                    for f in batch {
                        if f.name == "." || f.name == ".." || path::validate_name(&f.name).is_err() {
                            continue;
                        }
                        entries.push(entry_from(dir, &f.name, &f.attrs));
                    }
                }
                Err(e) if is_eof(&e) => break Ok(()),
                Err(e) => break Err(sftp_err(&ctx, e)),
            }
        };
        let _ = self.sftp.close(&handle).await;
        result?;

        // Resolve symlinks concurrently so links to folders browse like folders.
        let links: Vec<usize> = entries.iter().enumerate().filter(|(_, e)| e.is_symlink).map(|(i, _)| i).collect();
        if !links.is_empty() {
            let stats = futures::future::join_all(links.iter().map(|&i| self.sftp.stat(&entries[i].path))).await;
            for (&i, st) in links.iter().zip(stats) {
                if let Ok(st) = st {
                    let target = entry_from(dir, &entries[i].name, &st);
                    entries[i].is_dir = target.is_dir;
                    entries[i].size = target.size;
                    entries[i].modified = target.modified.or(entries[i].modified);
                }
            }
        }
        Ok(entries)
    }

    async fn stat(&self, p: &str) -> Result<FileEntry> {
        let st = self.sftp.stat(p).await.map_err(|e| sftp_err(&format!("Cannot read {p}"), e))?;
        Ok(entry_from(&path::parent(p), &path::file_name(p), &st))
    }

    async fn create_file(&self, p: &str) -> Result<()> {
        let ctx = format!("Cannot create {p}");
        let h = self.sftp.open(p, flags::WRITE | flags::CREAT | flags::EXCL, None).await.map_err(|e| sftp_err(&ctx, e))?;
        self.sftp.close(&h).await.map_err(|e| sftp_err(&ctx, e))
    }

    async fn mkdir(&self, p: &str) -> Result<()> {
        self.sftp.mkdir(p).await.map_err(|e| sftp_err(&format!("Cannot create {p}"), e))?;
        Ok(())
    }

    async fn remove_file(&self, p: &str) -> Result<()> {
        self.sftp.remove(p).await.map_err(|e| sftp_err(&format!("Cannot delete {p}"), e))?;
        Ok(())
    }

    async fn remove_dir(&self, p: &str) -> Result<()> {
        self.sftp.rmdir(p).await.map_err(|e| sftp_err(&format!("Cannot delete {p}"), e))?;
        Ok(())
    }

    async fn set_attrs(&self, p: &str, permissions: Option<u32>, modified: Option<i64>) -> Result<()> {
        let mtime = modified.map(|m| m.clamp(0, u32::MAX as i64) as u32);
        self.sftp.setstat(p, permissions, mtime).await.map_err(|e| sftp_err(&format!("Cannot change {p}"), e))
    }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        self.sftp.rename(from, to).await.map_err(|e| sftp_err(&format!("Cannot rename {from}"), e))?;
        Ok(())
    }

    fn copies_links(&self) -> bool { true }

    async fn copy_link(&self, from: &str, to: &str) -> Result<()> {
        let ctx = format!("Cannot copy the link {from}");
        let target = self.sftp.readlink(from).await.map_err(|e| sftp_err(&ctx, e))?;
        self.sftp.symlink(&target, to).await.map_err(|e| sftp_err(&ctx, e))
    }

    async fn download(&self, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let ctx = format!("Cannot open {p}");
        let handle = self
            .sftp
            .open(p, flags::READ, None)
            .await
            .map_err(|e| sftp_err(&ctx, e))?;
        let attrs = match self.sftp.fstat(&handle).await.map_err(|e| sftp_err(&ctx, e)) {
            Err(e) if e.is_connection_lost() => return Err(e),
            r => r.unwrap_or_default(),
        };
        let size = attrs.size.unwrap_or(0);
        let stamp = attrs.size.zip(attrs.mtime).map(|(s, m)| format!("{s}@{m}"));
        let start = resume.offset(&stamp).min(partial_len(dest).await).min(size);

        let result = match open_partial(dest, start, resume).await {
            Ok(mut out) => {
                begin_partial(dest, start, &stamp, resume);
                let copied = self.download_inner(&handle, start, size, &mut out, resume, progress).await;
                finish_partial(copied, out, dest, stamp, resume).await
            }
            Err(e) => Err(e),
        };
        if !matches!(&result, Err(e) if e.is_connection_lost()) {
            let _ = self.sftp.close(&handle).await;
        }
        if let (Ok(()), Some(mtime)) = (&result, attrs.mtime) {
            let t = std::time::UNIX_EPOCH + Duration::from_secs(mtime as u64);
            let _ = std::fs::File::options().write(true).open(dest).and_then(|f| f.set_modified(t));
        }
        result
    }

    async fn upload(&self, src: &Path, p: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let mut input = tokio::fs::File::open(src).await?;
        let meta = input.metadata().await?;
        let stamp = local_stamp(&meta);
        let ctx = format!("Cannot create {p}");

        // Carry on in the file an earlier attempt left, if it's still there and plausible.
        let mut start = resume.offset(&stamp);
        let mut opened = None;
        if start > 0 {
            match self.sftp.open(p, flags::WRITE, None).await {
                Ok(h) => {
                    let there = match self.sftp.fstat(&h).await.map_err(|e| sftp_err(&ctx, e)) {
                        Err(e) if e.is_connection_lost() => return Err(e),
                        r => r.ok().and_then(|a| a.size).unwrap_or(0),
                    };
                    start = if there > meta.len() { 0 } else { start.min(there) };
                    if start > 0 {
                        opened = Some(h);
                    } else {
                        let _ = self.sftp.close(&h).await;
                    }
                }
                Err(e) => {
                    let e = sftp_err(&ctx, e);
                    if e.is_connection_lost() {
                        return Err(e);
                    }
                    start = 0;
                }
            }
        }
        let handle = match opened {
            Some(h) => h,
            None => self
                .sftp
                .open(p, flags::WRITE | flags::CREAT | flags::TRUNC, Some(0o644))
                .await
                .map_err(|e| sftp_err(&ctx, e))?,
        };
        if start > 0 {
            input.seek(std::io::SeekFrom::Start(start)).await?;
            resume.skipped(start);
        }
        resume.save(stamp.clone(), start);

        let write = |offset: u64, data: Vec<u8>| {
            let sftp = self.sftp.clone();
            let handle = handle.clone();
            async move {
                let n = data.len() as u64;
                sftp.write(&handle, offset, &data).await.map(|_| n)
            }
        };

        // Confirmed by the server, in order, so everything before it is there.
        let mut confirmed = start;
        let result: Result<()> = async {
            let mut inflight = FuturesOrdered::new();
            let mut offset = start;
            let mut eof = false;
            loop {
                while !eof && inflight.len() < WRITE_INFLIGHT {
                    let mut buf = vec![0u8; WRITE_CHUNK];
                    let mut filled = 0;
                    while filled < WRITE_CHUNK {
                        let n = input.read(&mut buf[filled..]).await?;
                        if n == 0 {
                            eof = true;
                            break;
                        }
                        filled += n;
                    }
                    if filled == 0 {
                        break;
                    }
                    buf.truncate(filled);
                    inflight.push_back(write(offset, buf));
                    offset += filled as u64;
                }
                match inflight.next().await {
                    None => break,
                    Some(Ok(n)) => {
                        confirmed += n;
                        resume.reached(confirmed);
                        if !progress.moved(n).await {
                            return Err(HopError::Cancelled);
                        }
                    }
                    Some(Err(e)) => return Err(sftp_err(&format!("Upload of {p} failed"), e)),
                }
            }
            Ok(())
        }
        .await;
        if matches!(&result, Err(e) if e.is_connection_lost()) {
            resume.save(stamp, confirmed);
            return result;
        }
        let closed = self.sftp.close(&handle).await;
        if matches!(result, Err(HopError::Cancelled)) {
            // Stopped, but it can still be picked up again with Retry.
            resume.save(stamp, confirmed);
            return result;
        }
        result?;
        if let Err(e) = closed {
            let e = sftp_err(&format!("Upload of {p} failed"), e);
            if e.is_connection_lost() {
                resume.save(stamp, confirmed);
            } else {
                resume.clear();
            }
            return Err(e);
        }
        resume.clear();
        Ok(())
    }

    async fn close(&self) {
        let _ = self.ssh.disconnect(russh::Disconnect::ByApplication, "", "en").await;
    }
}
