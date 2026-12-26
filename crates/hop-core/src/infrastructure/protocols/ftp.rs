//! FTP and FTPS (explicit and implicit TLS) over suppaftp with rustls.
//!
//! TLS certificates are checked with the operating system's verifier (the
//! macOS trust store on a Mac); there is no "accept any certificate" switch.

use std::path::Path;
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use async_trait::async_trait;
use suppaftp::list::File as ListFile;
use suppaftp::types::FileType;
use suppaftp::tokio::{AsyncRustlsConnector, AsyncRustlsFtpStream};
use suppaftp::{FtpError, Status};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{Mutex, MutexGuard};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileSystem, Progress, Resume};
use crate::infrastructure::partial::{begin_partial, finish_partial, local_stamp, open_partial, partial_len};
use crate::domain::file::FileEntry;
use crate::domain::site::{Site, TransferProtocol};
use crate::domain::path;

const BUF: usize = 1 << 20;
/// Smaller files just start over: checking whether they can carry on costs more round trips.
const RESUME_FROM: u64 = 1 << 20;
/// A data connection that moves nothing for this long is treated as gone.
const STALL: Duration = Duration::from_secs(60);

/// Runs one read or write on a data connection, giving up when it stalls.
async fn data_io<T>(ctx: &str, io: impl std::future::Future<Output = std::io::Result<T>>) -> Result<T> {
    match tokio::time::timeout(STALL, io).await {
        Ok(r) => r.map_err(|e| HopError::connection(format!("{ctx}: {e}"))),
        Err(_) => Err(HopError::connection(format!("{ctx}: the server stopped responding."))),
    }
}

/// Runs one command, giving up when no answer comes.
async fn answer<T>(ctx: &str, command: impl std::future::Future<Output = std::result::Result<T, FtpError>>) -> Result<T> {
    match tokio::time::timeout(STALL, command).await {
        Ok(r) => r.map_err(|e| ftp_err(ctx, e)),
        Err(_) => Err(HopError::connection(format!("{ctx}: the server stopped responding."))),
    }
}

/// Largest listing taken from a server.
const MAX_LISTING: usize = 256 << 20;

/// The control connection, taken for one operation. When the operation doesn't get to
/// `finish` (it was dropped halfway, or lost the line), replies may be out of step with
/// commands, so the connection isn't used again.
struct Session<'a> {
    stream: MutexGuard<'a, AsyncRustlsFtpStream>,
    broken: &'a AtomicBool,
    /// Set when a stopped transfer left replies out of step, though its own error is another one.
    spoiled: bool,
}

impl Session<'_> {
    fn finish<T>(self, result: Result<T>) -> Result<T> {
        if !self.spoiled && !matches!(&result, Err(e) if e.is_connection_lost()) {
            self.broken.store(false, Ordering::Relaxed);
        }
        result
    }

    /// Everything a listing command sends, as lines.
    async fn lines(&mut self, ctx: &str, command: String) -> Result<Vec<String>> {
        let opened = self.stream.custom_data_command(command, &[Status::AboutToSend, Status::AlreadyOpen]);
        let (_, mut data) = answer(ctx, opened).await?;
        let (mut all, mut buf) = (Vec::new(), vec![0u8; 64 << 10]);
        loop {
            let n = data_io(ctx, data.read(&mut buf)).await?;
            if n == 0 {
                break;
            }
            if all.len() + n > MAX_LISTING {
                return Err(HopError::connection(format!("{ctx}: the server's list has no end.")));
            }
            all.extend_from_slice(&buf[..n]);
        }
        answer(ctx, self.stream.finalize_retr_stream(data)).await?;
        Ok(String::from_utf8_lossy(&all).lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
    }
}

pub struct FtpFs {
    stream: Mutex<AsyncRustlsFtpStream>,
    /// Set while an operation runs; still set afterwards if it didn't end properly.
    broken: AtomicBool,
    home: String,
    /// Some servers lack MLSD; remember and use LIST after the first failure.
    mlsd_unsupported: AtomicBool,
}

fn ftp_err(context: &str, e: FtpError) -> HopError {
    match e {
        FtpError::ConnectionError(io) => HopError::connection(format!("{context}: connection lost ({io}).")),
        FtpError::SecureError(m) => HopError::connection(format!(
            "{context}: secure connection failed ({m}). Hop will not connect to a server whose certificate cannot be verified."
        )),
        FtpError::UnexpectedResponse(r) => {
            let body = String::from_utf8_lossy(&r.body).trim().to_string();
            match r.status {
                // The server is closing the session, or the data connection broke.
                Status::NotAvailable | Status::TransferAborted => HopError::connection(format!("{context}: {body}")),
                Status::CannotOpenDataConnection => HopError::busy(format!("{context}: {body}")),
                Status::RequestedActionNotTaken | Status::ExceededStorage => HopError::no_space(format!("{context}: {body}")),
                _ => HopError::remote(format!("{context}: {body}")),
            }
        }
        // What a closed control connection looks like: an empty reply. Garbled replies
        // also leave the session out of step, so either way it can't be used again.
        FtpError::BadResponse => HopError::connection(format!("{context}: connection lost.")),
        other => HopError::remote(format!("{context}: {other}")),
    }
}

fn tls_connector() -> Result<AsyncRustlsConnector> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    use rustls_platform_verifier::ConfigVerifierExt;
    let config = rustls::ClientConfig::with_platform_verifier()
        .map_err(|e| HopError::connection(format!("TLS setup failed: {e}")))?;
    Ok(AsyncRustlsConnector::from(tokio_rustls::TlsConnector::from(Arc::new(config))))
}

/// Only a plain no means a wrong password. A server that is full, or out of step, is worth
/// trying again, and must not make the user doubt their password.
fn refused_login(e: FtpError) -> HopError {
    let FtpError::UnexpectedResponse(r) = e else { return ftp_err("Login failed", e) };
    let body = String::from_utf8_lossy(&r.body).trim().to_string();
    match r.status.code() {
        400..500 => HopError::busy(format!("Login failed: {body}")),
        500..600 => {
            let body = body.to_lowercase();
            if body.contains("tls") || body.contains("ssl") {
                HopError::auth("the server requires FTPS. Change the site's protocol to FTPS.")
            } else {
                HopError::auth("the server rejected the user name or password.")
            }
        }
        _ => HopError::connection(format!("Login failed: the server gave an answer that doesn't fit ({body}).")),
    }
}

impl FtpFs {
    pub async fn connect(site: &Site, secret: Option<String>, timeout: Duration) -> Result<Self> {
        // Signing in counts too: a server can accept the connection and then go quiet.
        tokio::time::timeout(timeout, Self::sign_in(site, secret))
            .await
            .map_err(|_| HopError::connection(format!("Timed out connecting to {}:{}.", site.host, site.port)))?
    }

    async fn sign_in(site: &Site, secret: Option<String>) -> Result<Self> {
        let addr = format!("{}:{}", site.host, site.port);
        let ctx = format!("Could not connect to {addr}");
        let connecting = async {
            let mut stream = match site.protocol {
                TransferProtocol::FtpsImplicit => AsyncRustlsFtpStream::connect_secure_implicit(&addr, tls_connector()?, &site.host)
                    .await
                    .map_err(|e| ftp_err(&ctx, e))?,
                _ => AsyncRustlsFtpStream::connect(&addr).await.map_err(|e| ftp_err(&ctx, e))?,
            };
            if site.protocol == TransferProtocol::FtpsExplicit {
                stream = stream
                    .into_secure(tls_connector()?, &site.host)
                    .await
                    .map_err(|e| match e {
                        FtpError::UnexpectedResponse(_) => HopError::connection("The server does not support FTPS (explicit TLS)."),
                        other => ftp_err("Could not secure the connection", other),
                    })?;
            }
            Ok::<_, HopError>(stream)
        };
        let mut stream = connecting.await?;

        let user = if site.username.is_empty() { "anonymous" } else { site.username.as_str() };
        stream
            .login(user, secret.as_deref().unwrap_or(""))
            .await
            .map_err(refused_login)?;
        stream.transfer_type(FileType::Binary).await.map_err(|e| ftp_err("Login failed", e))?;
        // Ask for UTF-8 file names; harmless if unsupported.
        let _ = stream.opts("UTF8", Some("ON")).await;
        // And for permissions in listings, which many leave out until asked.
        let _ = stream.opts("MLST", Some("type;size;modify;UNIX.mode;")).await;

        let home = if site.remote_path.is_empty() {
            stream.pwd().await.unwrap_or_else(|_| "/".into())
        } else {
            site.remote_path.clone()
        };
        // Data connections go to the server itself, whatever address it names: a hostile
        // one could send them elsewhere, and one behind a router names an address of its own.
        stream.set_passive_nat_workaround(true);
        Ok(FtpFs { stream: Mutex::new(stream), broken: AtomicBool::new(false), home, mlsd_unsupported: Default::default() })
    }

    async fn list_with(&self, s: &mut Session<'_>, dir: &str, ctx: &str) -> Result<Vec<FileEntry>> {
        if !self.mlsd_unsupported.load(Ordering::Relaxed) {
            match s.lines(ctx, format!("MLSD {dir}")).await {
                Ok(lines) => return Ok(lines.iter().filter_map(|l| entry_from_mlsd(dir, l)).collect()),
                Err(HopError::Remote { .. }) => self.mlsd_unsupported.store(true, Ordering::Relaxed),
                Err(e) => return Err(e),
            }
        }
        let lines = s.lines(ctx, format!("LIST {dir}")).await?;
        Ok(lines
            .iter()
            .filter_map(|l| Some((ListFile::from_str(l).ok()?, mode_from_letters(l))))
            .filter(|(f, _)| f.name() != "." && f.name() != "..")
            .filter_map(|(f, mode)| Some(FileEntry { permissions: mode, ..entry_from_list(dir, &f)? }))
            .collect())
    }

    async fn session(&self, ctx: &str) -> Result<Session<'_>> {
        let stream = self.stream.lock().await;
        if self.broken.swap(true, Ordering::Relaxed) {
            return Err(HopError::connection(format!("{ctx}: connection lost.")));
        }
        Ok(Session { stream, broken: &self.broken, spoiled: false })
    }
}

fn entry_from_list(dir: &str, f: &ListFile) -> Option<FileEntry> {
    let name = f.name();
    path::validate_name(name).ok()?;
    Some(FileEntry {
        name: name.to_string(),
        path: path::join(dir, name),
        is_dir: f.is_directory(),
        is_symlink: f.is_symlink(),
        size: if f.is_directory() { 0 } else { f.size() as u64 },
        modified: f.modified().duration_since(UNIX_EPOCH).ok().map(|d| d.as_secs() as i64),
        permissions: None,
    })
}

/// The permissions at the start of a line like "-rwxr-xr-x 1 web web 5 Dec 20 09:40 run.sh".
fn mode_from_letters(line: &str) -> Option<u32> {
    let letters = line.as_bytes().get(1..10)?;
    let mut mode = 0;
    for (i, &c) in letters.iter().enumerate() {
        let (bit, special) = (0o400 >> i, 0o4000 >> (i / 3));
        mode |= match (c, i % 3) {
            (b'-', _) => 0,
            (b'r', 0) | (b'w', 1) | (b'x', 2) => bit,
            // Setuid, setgid and sticky share the box with x; small means that x is set too.
            (b's', 2) if i < 8 => bit | special,
            (b'S', 2) if i < 8 => special,
            (b't', 2) if i == 8 => bit | special,
            (b'T', 2) if i == 8 => special,
            _ => return None,
        };
    }
    Some(mode)
}

/// One MLSD line (RFC 3659): facts, a space, then the name just as it is, which
/// may itself hold `;`, `=` or spaces: `type=file;size=5;modify=20261220094000; a;b.txt`.
fn entry_from_mlsd(dir: &str, line: &str) -> Option<FileEntry> {
    let (facts, name) = line.trim_end_matches(['\r', '\n']).split_once(' ')?;
    path::validate_name(name).ok()?;
    let mut e = FileEntry::new(dir, name);
    for fact in facts.split(';') {
        let Some((key, value)) = fact.split_once('=') else { continue };
        let value_lower = value.to_ascii_lowercase();
        match key.to_ascii_lowercase().as_str() {
            "type" => match value_lower.as_str() {
                "dir" => e.is_dir = true,
                // The folder itself and the one above it.
                "cdir" | "pdir" => return None,
                "link" => e.is_symlink = true,
                t if t.starts_with("os.unix=slink") || t.starts_with("os.unix=symlink") => e.is_symlink = true,
                _ => {}
            },
            "size" => e.size = value.parse().unwrap_or(0),
            "modify" => e.modified = mlsd_time(value),
            // "0644", and from some servers "0o644".
            "unix.mode" => e.permissions = u32::from_str_radix(value_lower.trim_start_matches("0o"), 8).ok().map(|m| m & 0o7777),
            _ => {}
        }
    }
    if e.is_dir {
        e.size = 0;
    }
    Some(e)
}

/// "20261220094000" or "20261220094000.123", in UTC.
fn mlsd_time(s: &str) -> Option<i64> {
    let d = s.get(..14).filter(|d| d.bytes().all(|b| b.is_ascii_digit()))?;
    super::http::parse_iso(&format!("{}-{}-{}T{}:{}:{}", &d[..4], &d[4..6], &d[6..8], &d[8..10], &d[10..12], &d[12..]))
}

#[async_trait]
impl FileSystem for FtpFs {
    fn home(&self) -> String { self.home.clone() }

    async fn list(&self, dir: &str) -> Result<Vec<FileEntry>> {
        path::validate_ftp_path(dir)?;
        let ctx = format!("Cannot list {dir}");
        let mut s = self.session(&ctx).await?;
        let r = self.list_with(&mut s, dir, &ctx).await;
        s.finish(r)
    }

    async fn stat(&self, p: &str) -> Result<FileEntry> {
        if p == "/" {
            return Ok(FileEntry { is_dir: true, ..FileEntry::new("/", "/") });
        }
        let name = path::file_name(p);
        self.list(&path::parent(p))
            .await?
            .into_iter()
            .find(|e| e.name == name)
            .ok_or_else(|| HopError::remote(format!("{p} does not exist.")))
    }

    /// STOR would empty a file that is there. APPE adds nothing to it, and makes one that isn't.
    async fn create_file(&self, p: &str) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Cannot create {p}");
        let mut s = self.session(&ctx).await?;
        let r = async {
            let data = answer(&ctx, s.stream.append_with_stream(p)).await?;
            answer(&ctx, s.stream.finalize_put_stream(data)).await
        }
        .await;
        s.finish(r)
    }

    async fn mkdir(&self, p: &str) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Cannot create {p}");
        let mut s = self.session(&ctx).await?;
        let r = answer(&ctx, s.stream.mkdir(p)).await;
        s.finish(r)
    }

    async fn remove_file(&self, p: &str) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Cannot delete {p}");
        let mut s = self.session(&ctx).await?;
        let r = answer(&ctx, s.stream.rm(p)).await;
        s.finish(r)
    }

    async fn remove_dir(&self, p: &str) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Cannot delete {p}");
        let mut s = self.session(&ctx).await?;
        let r = answer(&ctx, s.stream.rmdir(p)).await;
        s.finish(r)
    }

    async fn set_attrs(&self, p: &str, permissions: Option<u32>, _modified: Option<i64>) -> Result<()> {
        path::validate_ftp_path(p)?;
        // FTP has no portable way to set dates; permissions go through SITE CHMOD.
        if let Some(mode) = permissions {
            let ctx = format!("Cannot change permissions of {p}");
            let mut s = self.session(&ctx).await?;
            let r = answer(&ctx, s.stream.site(format!("CHMOD {:o} {p}", mode & 0o7777))).await;
            s.finish(r)?;
        }
        Ok(())
    }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        path::validate_ftp_path(from)?;
        path::validate_ftp_path(to)?;
        // Most servers would replace what's there without a word.
        match self.stat(to).await {
            Ok(_) => return Err(HopError::remote(format!("Cannot rename {from}: something with that name is already there."))),
            Err(e) if e.may_pass() => return Err(e),
            Err(_) => {}
        }
        let ctx = format!("Cannot rename {from}");
        let mut s = self.session(&ctx).await?;
        let r = answer(&ctx, s.stream.rename(from, to)).await;
        s.finish(r)
    }

    async fn download(&self, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Download of {p} failed");
        let mut s = self.session(&ctx).await?;
        let r = fetch(&mut s, p, dest, resume, progress, &ctx).await;
        s.finish(r)
    }

    async fn upload(&self, src: &Path, p: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        path::validate_ftp_path(p)?;
        let ctx = format!("Upload of {p} failed");
        let mut s = self.session(&ctx).await?;
        let r = store(&mut s, src, p, resume, progress, &ctx).await;
        s.finish(r)
    }

    fn is_closed(&self) -> bool {
        // While an operation runs the flag says nothing yet.
        self.broken.load(Ordering::Relaxed) && self.stream.try_lock().is_ok()
    }

    async fn close(&self) {
        // Out of step or gone: just hang up.
        if let Ok(mut s) = self.session("").await {
            let _ = tokio::time::timeout(Duration::from_secs(5), s.stream.quit()).await;
        }
    }
}

/// Ends a transfer halfway. True when the connection can be used again.
///
/// Servers answer a stop with one reply or two, depending on whether the file had just
/// ended by itself. So this asks for something harmless and reads until its answer.
async fn stop<R: tokio::io::AsyncRead + Unpin + 'static>(s: &mut AsyncRustlsFtpStream, data: R) -> bool {
    let stray = |r: &std::result::Result<_, FtpError>| matches!(r, Err(FtpError::UnexpectedResponse(_)));
    let stopping = async {
        let aborted = s.abort(data).await.map(drop);
        if aborted.is_err() && !stray(&aborted) {
            return false;
        }
        let mut reply = s.custom_command("NOOP", &[Status::CommandOk]).await.map(drop);
        for _ in 0..3 {
            if !stray(&reply) {
                break;
            }
            reply = s.read_response(Status::CommandOk).await.map(drop);
        }
        reply.is_ok()
    };
    tokio::time::timeout(STALL, stopping).await.unwrap_or(false)
}

/// What the server gave, or None if it refused. Losing the line is still an error.
fn refused<T>(r: Result<T>) -> Result<Option<T>> {
    match r {
        Ok(v) => Ok(Some(v)),
        Err(e) if e.is_connection_lost() => Err(e),
        Err(_) => Ok(None),
    }
}

async fn fetch(session: &mut Session<'_>, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>, ctx: &str) -> Result<()> {
    let Session { stream: s, spoiled, .. } = session;
    let mut stamp = None;
    let mut size = 0;
    if resume.size >= RESUME_FROM {
        if let (Ok(n), Ok(t)) = (answer(ctx, s.size(p)).await, answer(ctx, s.mdtm(p)).await) {
            size = n as u64;
            stamp = Some(format!("{n}@{t}"));
        }
    }
    let mut start = resume.offset(&stamp).min(partial_len(dest).await).min(size);
    if start > 0 && refused(answer(ctx, s.resume_transfer(start as usize)).await)?.is_none() {
        start = 0;
    }
    let mut data = answer(ctx, s.retr_as_stream(p)).await?;
    let mut out = match open_partial(dest, start, resume).await {
        Ok(f) => f,
        Err(e) => {
            *spoiled = !stop(s, data).await;
            return Err(e);
        }
    };
    begin_partial(dest, start, &stamp, resume);
    let mut have = start;
    let copied: Result<()> = async {
        let mut buf = vec![0u8; BUF];
        loop {
            let n = data_io(ctx, data.read(&mut buf)).await?;
            if n == 0 {
                return Ok(());
            }
            out.write_all(&buf[..n]).await?;
            have += n as u64;
            resume.reached(have);
            if !progress.moved(n as u64).await {
                return Err(HopError::Cancelled);
            }
        }
    }
    .await;
    let copied = match copied {
        // The server's closing reply tells a finished file from a broken connection.
        Ok(()) => match answer(ctx, s.finalize_retr_stream(data)).await {
            Ok(()) if stamp.is_some() && have < size => {
                Err(HopError::connection(format!("{ctx}: the server sent only {have} of {size} bytes.")))
            }
            r => r,
        },
        Err(e) => {
            if !e.is_connection_lost() {
                // Abandon the data connection; ABOR resynchronizes the control channel.
                *spoiled = !stop(s, data).await;
            }
            Err(e)
        }
    };
    finish_partial(copied, out, dest, stamp, resume).await
}

async fn store(session: &mut Session<'_>, src: &Path, p: &str, resume: &mut Resume, progress: Progress<'_>, ctx: &str) -> Result<()> {
    let Session { stream: s, spoiled, .. } = session;
    let mut input = tokio::fs::File::open(src).await?;
    let meta = input.metadata().await?;
    let len = meta.len();
    let stamp = if len >= RESUME_FROM { local_stamp(&meta) } else { None };
    let there = if stamp.is_some() { refused(answer(ctx, s.size(p)).await)?.map(|n| n as u64) } else { None };
    let mut start = match there {
        // Some servers show the old file until the new one is complete; its
        // size gives that away, and then there is nothing to carry on from.
        Some(n) if n <= len && resume.before != Some(n) => resume.offset(&stamp).min(n),
        _ => 0,
    };
    if start > 0 && refused(answer(ctx, s.resume_transfer(start as usize)).await)?.is_none() {
        start = 0;
    }
    if start == 0 {
        resume.clear();
        resume.before = there;
    }
    let mut data = answer(ctx, s.put_with_stream(p)).await?;
    resume.skipped(start);
    resume.save(stamp.clone(), start);
    let mut sent_to = start;
    let sent: Result<()> = async {
        input.seek(std::io::SeekFrom::Start(start)).await?;
        let mut buf = vec![0u8; BUF];
        loop {
            let n = input.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            // In small pieces, so a slow line isn't taken for a dead one.
            for piece in buf[..n].chunks(64 << 10) {
                data_io(ctx, data.write_all(piece)).await?;
            }
            sent_to += n as u64;
            resume.reached(sent_to);
            if !progress.moved(n as u64).await {
                return Err(HopError::Cancelled);
            }
        }
        data_io(ctx, data.flush()).await
    }
    .await;
    let result = match sent {
        Ok(()) => answer(ctx, s.finalize_put_stream(data)).await,
        Err(e) => {
            if !e.is_connection_lost() {
                *spoiled = !stop(s, data).await;
            }
            Err(e)
        }
    };
    match &result {
        Ok(()) => {
            let resumed = start > 0;
            resume.clear();
            // Not every server gets REST + STOR right, so check the outcome.
            if resumed && answer(ctx, s.size(p)).await.is_ok_and(|n| n as u64 != len) {
                return Err(HopError::connection(format!("{ctx}: the file didn't arrive complete.")));
            }
        }
        Err(e) if e.is_connection_lost() || matches!(e, HopError::Cancelled) => resume.save(stamp, sent_to),
        Err(_) => resume.clear(),
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_plain_no_is_a_wrong_password() {
        let answer = |status, body: &str| refused_login(FtpError::UnexpectedResponse(suppaftp::types::Response::new(status, body.into())));
        assert!(matches!(answer(Status::NotLoggedIn, "530 Login incorrect."), HopError::Authentication { .. }));
        assert!(matches!(answer(Status::NotAvailable, "421 Too many users, try later."), HopError::Busy { .. }));
        assert!(answer(Status::Ready, "220 Welcome.").is_connection_lost());
        let e = answer(Status::NotLoggedIn, "530 Must use TLS first.");
        assert!(e.to_string().contains("FTPS"), "{e}");
    }

    #[test]
    fn reads_mlsd_lines() {
        let e = entry_from_mlsd("/d", "Type=file;Size=5;Modify=20261224035251.123;UNIX.mode=0644; a;size=9 b=c.txt\r").unwrap();
        assert_eq!((e.path.as_str(), e.size, e.modified, e.is_dir), ("/d/a;size=9 b=c.txt", 5, Some(1_798_084_371), false));
        assert_eq!(e.permissions, Some(0o644));
        for (fact, mode) in [("UNIX.mode=0o755;", Some(0o755)), ("unix.mode=100600;", Some(0o600)), ("unix.mode=rw;", None), ("", None)] {
            assert_eq!(entry_from_mlsd("/", &format!("type=file;{fact} a")).unwrap().permissions, mode, "{fact}");
        }
        assert!(entry_from_mlsd("/", "type=dir;sizd=4096; sub").unwrap().is_dir);
        assert!(entry_from_mlsd("/", "type=OS.unix=slink:/etc; link").unwrap().is_symlink);
        assert_eq!(entry_from_mlsd("/", "type=file;  two spaces").unwrap().name, " two spaces");
        for none in ["type=cdir; /d", "type=pdir; ..", "type=file; ..", "type=file; a/b", "type=file;", ""] {
            assert!(entry_from_mlsd("/", none).is_none(), "{none:?}");
        }
    }

    #[test]
    fn reads_permission_letters() {
        for (line, mode) in [("-rwxr-xr-x 1 web web 5 Dec 20 09:40 run.sh", Some(0o755)), ("drwxrws--T+ 2 a b 0 Dec 20 09:40 d", Some(0o3770)),
                             ("-rwSr--r-t 1 a b 0 Dec 20 09:40 x", Some(0o5645)), ("---------- 1 a b 0 Dec 20 09:40 x", Some(0)),
                             ("12-20-26  09:40AM  <DIR>  windows", None), ("-rwxr-x", None), ("-é", None), ("", None)] {
            assert_eq!(mode_from_letters(line), mode, "{line}");
        }
    }

    proptest::proptest! {
        #![proptest_config(proptest::prelude::ProptestConfig { cases: 3000, failure_persistence: None, ..Default::default() })]

        #[test]
        fn any_line_is_safe(l in "(type=|size=|modify=|;| |[0-9]{1,16}|é|dir|\\.\\.|/){0,12}", junk in proptest::prelude::any::<String>()) {
            for line in [&l, &junk] {
                if let Some(e) = entry_from_mlsd("/d", line) {
                    proptest::prop_assert!(path::validate_name(&e.name).is_ok());
                }
            }
        }
    }
}
