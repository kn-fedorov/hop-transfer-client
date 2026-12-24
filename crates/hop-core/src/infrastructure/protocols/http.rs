//! Shared pieces of the HTTP-based backends (WebDAV and S3).

use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use futures::{SinkExt, StreamExt};
use reqwest::{Method, StatusCode};
use percent_encoding::{utf8_percent_encode, AsciiSet, NON_ALPHANUMERIC};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{Progress, Resume};
use crate::infrastructure::partial::{begin_partial, finish_partial, open_partial, partial_len};

/// Characters left as they are in a path segment (RFC 3986 unreserved).
pub const SEGMENT: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');

/// Small enough that a slow line shared by many files still moves one well within `STALL`.
const CHUNK: usize = 64 * 1024;

/// An upload that moves nothing for this long is treated as gone.
const STALL: Duration = Duration::from_secs(60);
/// Longest wait for the answer once a whole file is sent: some servers check or copy it first.
const ANSWER: Duration = Duration::from_secs(300);
/// Largest listing, and largest error text, taken from a server.
const MAX_TEXT: usize = 256 << 20;
const MAX_ERROR: usize = 64 << 10;

/// One client for questions and downloads, one for uploads. The library counts the time
/// a request body takes as time without an answer, so uploads watch for stalls themselves.
pub struct Http {
    ask: reqwest::Client,
    send: reqwest::Client,
}

impl Http {
    pub fn new(timeout: Duration) -> Result<Self> {
        Ok(Http { ask: client(timeout, Some(timeout.max(Duration::from_secs(30))))?, send: client(timeout, None)? })
    }
}

fn client(timeout: Duration, silence: Option<Duration>) -> Result<reqwest::Client> {
    let mut builder = reqwest::Client::builder();
    if let Some(silence) = silence {
        builder = builder.read_timeout(silence);
    }
    builder
        .connect_timeout(timeout)
        .tcp_keepalive(Duration::from_secs(30))
        .pool_idle_timeout(Duration::from_secs(60))
        .user_agent(concat!("Hop/", env!("CARGO_PKG_VERSION")))
        // Never follow a redirect to another host with our credentials.
        .redirect(reqwest::redirect::Policy::none())
        .https_only(false)
        .build()
        .map_err(|e| HopError::connection(format!("Couldn't set up HTTPS: {e}")))
}

impl Http {
    /// Starts a request. Moving, or deleting a folder (its address ends in a slash), can
    /// take the server a while, so those get longer for the answer.
    pub fn request(&self, method: Method, url: String) -> reqwest::RequestBuilder {
        let slow = match method.as_str() {
            "PUT" | "POST" | "MOVE" => true,
            "DELETE" => url.ends_with('/'),
            _ => false,
        };
        if slow { self.send.request(method, url) } else { self.ask.request(method, url) }
    }
}

/// Sends a request that carries no file, and waits a limited time for the answer.
pub async fn answer(request: reqwest::RequestBuilder, context: &str) -> Result<reqwest::Response> {
    match tokio::time::timeout(ANSWER, request.send()).await {
        Ok(sent) => sent.map_err(|e| net_err(context, e)),
        Err(_) => Err(silent(context)),
    }
}

/// Encodes each segment of an absolute "/"-separated path for a URL.
pub fn encode_path(path: &str) -> String {
    let mut out = String::new();
    for seg in path.split('/').filter(|s| !s.is_empty()) {
        out.push('/');
        out.extend(utf8_percent_encode(seg, SEGMENT));
    }
    if out.is_empty() {
        out.push('/');
    }
    out
}

pub fn decode(s: &str) -> String {
    percent_encoding::percent_decode_str(s).decode_utf8_lossy().into_owned()
}

pub fn net_err(context: &str, e: reqwest::Error) -> HopError {
    let mut msg = e.to_string();
    let mut src = std::error::Error::source(&e);
    while let Some(s) = src {
        msg = format!("{msg}: {s}");
        src = s.source();
    }
    if e.is_timeout() {
        return HopError::connection(format!("{context}: the server didn't answer in time."));
    }
    HopError::connection(format!("{context}: {msg}"))
}

/// The body as text, refusing one that would fill the memory.
pub async fn text(mut resp: reqwest::Response, context: &str) -> Result<String> {
    let mut body = Vec::new();
    loop {
        let chunk = tokio::time::timeout(STALL, resp.chunk()).await.map_err(|_| silent(context))?;
        let Some(chunk) = chunk.map_err(|e| net_err(context, e))? else { break };
        if body.len() + chunk.len() > MAX_TEXT {
            return Err(HopError::remote(format!("{context}: the server's answer is too long.")));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(String::from_utf8_lossy(&body).into_owned())
}

/// The start of an error's body.
pub async fn error_text(mut resp: reqwest::Response) -> String {
    let mut body = Vec::new();
    while let Ok(Ok(Some(chunk))) = tokio::time::timeout(STALL, resp.chunk()).await {
        body.extend_from_slice(&chunk[..chunk.len().min(MAX_ERROR - body.len())]);
        if body.len() >= MAX_ERROR {
            break;
        }
    }
    String::from_utf8_lossy(&body).into_owned()
}

/// Turns a refusal into an error: some pass by themselves, and a full disk is told apart.
pub fn refusal(status: StatusCode, message: String) -> HopError {
    match status.as_u16() {
        408 | 425 | 429 | 500 | 502 | 503 | 504 => HopError::busy(message),
        507 => HopError::no_space(message),
        _ => HopError::remote(message),
    }
}

fn header<'a>(resp: &'a reqwest::Response, name: &str) -> Option<&'a str> {
    resp.headers().get(name).and_then(|v| v.to_str().ok())
}

/// "bytes 100-199/200" to (100, 200).
fn parse_content_range(v: &str) -> Option<(u64, u64)> {
    let (range, total) = v.trim().strip_prefix("bytes ")?.split_once('/')?;
    Some((range.split_once('-')?.0.trim().parse().ok()?, total.trim().parse().ok()?))
}

/// Identifies the exact version of a file a response carries: its strong ETag
/// (or date), and its full size. None when the server gives nothing to go by.
fn stamp_of(resp: &reqwest::Response) -> Option<String> {
    let tag = header(resp, "ETag").filter(|t| t.starts_with('"')).or_else(|| header(resp, "Last-Modified"))?;
    let total = match header(resp, "Content-Range") {
        Some(r) => parse_content_range(r)?.1,
        None => header(resp, "Content-Length")?.trim().parse().ok()?,
    };
    Some(format!("{tag}\n{total}"))
}

/// Request headers asking for the rest of an interrupted download, and only if
/// the file is still the same. Empty when there is nothing to carry on from.
pub async fn range_headers(dest: &Path, resume: &Resume) -> Vec<(&'static str, String)> {
    let Some((tag, total)) = resume.stamp.as_deref().and_then(|s| s.split_once('\n')) else { return vec![] };
    let total: u64 = total.parse().unwrap_or(0);
    // Always ask for at least one byte: an empty range is an error.
    let start = resume.done.min(partial_len(dest).await).min(total.saturating_sub(1));
    if start == 0 {
        return vec![];
    }
    vec![("Range", format!("bytes={start}-")), ("If-Range", tag.to_string())]
}

/// Writes a response body to `dest`, through a hidden partial file. A 206
/// answer to `range_headers` is added to what is already there.
pub async fn save_body(resp: reqwest::Response, dest: &Path, context: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
    let stamp = stamp_of(&resp);
    let mut start = 0;
    if resp.status() == reqwest::StatusCode::PARTIAL_CONTENT {
        let from = header(&resp, "Content-Range").and_then(parse_content_range).map(|r| r.0);
        // Checked here too: some servers ignore If-Range.
        match from {
            Some(n) if n <= resume.offset(&stamp) && n <= partial_len(dest).await => start = n,
            _ => {
                resume.clear();
                return Err(HopError::connection(format!("{context}: the file changed on the server while it was being copied.")));
            }
        }
    }
    let mut out = open_partial(dest, start, resume).await?;
    begin_partial(dest, start, &stamp, resume);
    let mut have = start;
    let copied: Result<()> = async {
        let mut body = resp.bytes_stream();
        while let Some(chunk) = body.next().await {
            let chunk = chunk.map_err(|e| net_err(context, e))?;
            out.write_all(&chunk).await?;
            have += chunk.len() as u64;
            resume.reached(have);
            if !progress.moved(chunk.len() as u64).await {
                return Err(HopError::Cancelled);
            }
        }
        Ok(())
    }
    .await;
    finish_partial(copied, out, dest, stamp, resume).await
}

/// Sends a local file as a request body while counting progress.
///
/// The body is fed through a small channel from this task, so the progress
/// callback (which borrows from the caller) never has to outlive the call.
pub async fn send_file(
    request: reqwest::RequestBuilder,
    src: &Path,
    offset: u64,
    len: u64,
    context: &str,
    progress: Progress<'_>,
) -> Result<reqwest::Response> {
    let (mut tx, rx) = futures::channel::mpsc::channel::<std::result::Result<bytes::Bytes, std::io::Error>>(4);
    let request = request
        .header(reqwest::header::CONTENT_LENGTH, len)
        .body(reqwest::Body::wrap_stream(rx))
        .send();
    let feed = async {
        let mut file = tokio::fs::File::open(src).await?;
        if offset > 0 {
            use tokio::io::AsyncSeekExt;
            file.seek(std::io::SeekFrom::Start(offset)).await?;
        }
        let mut left = len;
        let mut buf = vec![0u8; CHUNK];
        while left > 0 {
            let want = buf.len().min(left as usize);
            let n = file.read(&mut buf[..want]).await?;
            if n == 0 {
                return Err(HopError::local(format!("{} got shorter while it was being sent.", src.display())));
            }
            left -= n as u64;
            match tokio::time::timeout(STALL, tx.send(Ok(bytes::Bytes::copy_from_slice(&buf[..n])))).await {
                Ok(Ok(())) => {}
                // The request ended early; its own error says why.
                Ok(Err(_)) => return Ok(()),
                Err(_) => return Err(silent(context)),
            }
            if !progress.moved(n as u64).await {
                return Err(HopError::Cancelled);
            }
        }
        drop(tx);
        Ok(())
    };
    tokio::pin!(request);
    // An error on this side drops the request, so the server never takes half a file for a whole one.
    tokio::select! {
        sent = &mut request => return sent.map_err(|e| net_err(context, e)),
        fed = feed => fed?,
    }
    match tokio::time::timeout(ANSWER, request).await {
        Ok(sent) => sent.map_err(|e| net_err(context, e)),
        Err(_) => Err(silent(context)),
    }
}

fn silent(context: &str) -> HopError {
    HopError::connection(format!("{context}: the server stopped responding."))
}

/// Seconds since the epoch, now.
pub fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// Days since 1970-01-01 to (year, month, day). Howard Hinnant's civil_from_days.
fn civil(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + if m <= 2 { 1 } else { 0 }, m, d)
}

fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m = m as i64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// "20261221T035251Z" for S3 signing.
pub fn amz_date(secs: i64) -> String {
    let (y, m, d) = civil(secs.div_euclid(86_400));
    let t = secs.rem_euclid(86_400);
    format!("{y:04}{m:02}{d:02}T{:02}{:02}{:02}Z", t / 3600, t % 3600 / 60, t % 60)
}

/// Parses "2026-12-20T09:40:00.000Z" (S3's LastModified).
pub fn parse_iso(s: &str) -> Option<i64> {
    let s = s.trim();
    let num = |a: usize, b: usize| s.get(a..b)?.parse::<i64>().ok();
    let (y, mo, d) = (num(0, 4)?, num(5, 7)?, num(8, 10)?);
    let (h, mi, se) = (num(11, 13)?, num(14, 16)?, num(17, 19)?);
    Some(days_from_civil(y, mo as u32, d as u32) * 86_400 + h * 3600 + mi * 60 + se)
}

/// Parses an HTTP date (WebDAV's getlastmodified).
pub fn parse_http_date(s: &str) -> Option<i64> {
    httpdate::parse_http_date(s.trim()).ok()?.duration_since(UNIX_EPOCH).ok().map(|d| d.as_secs() as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_content_range() {
        assert_eq!(parse_content_range("bytes 100-199/200"), Some((100, 200)));
        assert_eq!(parse_content_range("bytes 0-0/*"), None);
        assert_eq!(parse_content_range("bytes */200"), None);
    }

    #[test]
    fn dates_round_trip() {
        assert_eq!(amz_date(0), "19700101T000000Z");
        assert_eq!(amz_date(1_798_084_371), "20261224T035251Z");
        assert_eq!(parse_iso("2026-12-24T03:52:51.000Z"), Some(1_798_084_371));
        assert_eq!(parse_http_date("Thu, 24 Dec 2026 03:52:51 GMT"), Some(1_798_084_371));
    }

    #[test]
    fn encodes_paths() {
        assert_eq!(encode_path("/a b/c&d.txt"), "/a%20b/c%26d.txt");
        assert_eq!(encode_path("/"), "/");
        assert_eq!(decode("/a%20b"), "/a b");
    }

    proptest::proptest! {
        #![proptest_config(proptest::prelude::ProptestConfig { cases: 3000, failure_persistence: None, ..Default::default() })]

        #[test]
        fn any_header_is_safe(s in proptest::prelude::any::<String>(), d in "[-+0-9TZ:. ]{0,30}") {
            parse_content_range(&s);
            parse_http_date(&s);
            decode(&s);
            for x in [&s, &d] { parse_iso(x); }
        }

        #[test]
        fn any_name_survives_a_url(names in proptest::collection::vec("[^/]{1,12}", 1..4)) {
            let p = format!("/{}", names.join("/"));
            let url = encode_path(&p);
            proptest::prop_assert!(url.bytes().all(|b| b.is_ascii_alphanumeric() || b"-._~%/".contains(&b)));
            proptest::prop_assert_eq!(decode(&url), p);
        }

        #[test]
        fn dates_agree_with_each_other(secs in 0i64..253_402_300_800) {
            let a = amz_date(secs);
            let iso = format!("{}-{}-{}T{}:{}:{}Z", &a[..4], &a[4..6], &a[6..8], &a[9..11], &a[11..13], &a[13..15]);
            proptest::prop_assert_eq!(parse_iso(&iso), Some(secs));
            let http = httpdate::fmt_http_date(UNIX_EPOCH + Duration::from_secs(secs as u64));
            proptest::prop_assert_eq!(parse_http_date(&http), Some(secs));
        }
    }
}
