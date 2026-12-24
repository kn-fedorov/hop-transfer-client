//! Amazon S3 and S3-compatible storage (MinIO, Cloudflare R2, Backblaze B2,
//! Wasabi, DigitalOcean Spaces...), signed with AWS Signature Version 4.
//!
//! Hop shows storage as folders: "/" lists the buckets, "/bucket/a/b.txt"
//! is the object "a/b.txt". Folders are key prefixes; a new empty folder is
//! kept as a zero-byte "a/" marker object, as the AWS console does.
//! Requests use path-style addresses, which every compatible service accepts.

use std::path::Path;

use async_trait::async_trait;
use futures::StreamExt;
use aws_lc_rs::{digest, hmac};
use percent_encoding::utf8_percent_encode;
use reqwest::{Method, StatusCode};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileSystem, Multipart, Progress, Resume};
use crate::infrastructure::partial::local_stamp;
use super::http::{self, Http, SEGMENT};
use crate::domain::file::FileEntry;
use crate::domain::site::Site;
use super::xml;
use crate::domain::path;

const EMPTY_SHA: &str = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
/// Files from this size up go in parts, so a dropped connection costs one part, not the file.
const MULTIPART_FROM: u64 = 16 * 1024 * 1024;
const MIN_PART: u64 = 8 * 1024 * 1024;

/// Parts of one file sent at once.
const PARTS_AT_ONCE: usize = 6;
/// More than this in one folder is a server gone wrong.
const MAX_ENTRIES: usize = 2_000_000;

pub struct S3Fs {
    http: Http,
    scheme: &'static str,
    /// Host header value: "host" or "host:port".
    authority: String,
    region: String,
    access_key: String,
    secret_key: String,
    home: String,
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha256_hex(data: &[u8]) -> String {
    hex(digest::digest(&digest::SHA256, data).as_ref())
}

fn hmac_sha256(key: &[u8], data: &str) -> Vec<u8> {
    hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), data.as_bytes()).as_ref().to_vec()
}

fn enc(s: &str) -> String {
    utf8_percent_encode(s, SEGMENT).to_string()
}

/// "/bucket/a/b" -> ("bucket", "a/b").
fn split(p: &str) -> (String, String) {
    let t = p.trim_start_matches('/');
    match t.find('/') {
        Some(i) => (t[..i].to_string(), t[i + 1..].trim_end_matches('/').to_string()),
        None => (t.to_string(), String::new()),
    }
}

fn is_loopback(host: &str) -> bool {
    matches!(host, "localhost" | "127.0.0.1" | "::1" | "[::1]") || host.ends_with(".localhost")
}

impl S3Fs {
    pub async fn connect(site: &Site, secret: Option<String>, timeout: std::time::Duration) -> Result<Self> {
        let region = if site.region.trim().is_empty() { "us-east-1".to_string() } else { site.region.trim().to_string() };
        let host = if site.host.trim().is_empty() { format!("s3.{region}.amazonaws.com") } else { site.host.trim().to_string() };
        // HTTPS always, except a test server on this Mac on a non-HTTPS port.
        let scheme = if is_loopback(&host) && site.port != 443 { "http" } else { "https" };
        let default = if scheme == "http" { 80 } else { 443 };
        let authority = if site.port == 0 || site.port == default { host.clone() } else { format!("{host}:{}", site.port) };
        let home = if site.remote_path.trim().is_empty() { "/".to_string() } else { format!("/{}", site.remote_path.trim().trim_matches('/')) };
        let Some(secret_key) = secret.filter(|s| !s.is_empty()) else {
            return Err(HopError::auth("enter the secret access key."));
        };
        if site.username.trim().is_empty() {
            return Err(HopError::auth("enter the access key ID as the user name."));
        }
        let fs = S3Fs {
            http: Http::new(timeout)?,
            scheme,
            authority,
            region,
            access_key: site.username.trim().to_string(),
            secret_key,
            home,
        };
        // Checks the keys: list the buckets, or the bucket the site opens in.
        let (bucket, _) = split(&fs.home);
        let probe = if bucket.is_empty() {
            fs.send(Method::GET, "", "", &[], &[], None).await
        } else {
            fs.send(Method::GET, &bucket, "", &[("list-type", "2"), ("max-keys", "1")], &[], None).await
        };
        let resp = probe.map_err(|e| match e {
            HopError::Connection { message } => HopError::connection(message.replace("S3 request", &format!("Couldn't connect to {host}"))),
            other => other,
        })?;
        match resp.status() {
            s if s.is_success() => Ok(fs),
            _ => Err(error_from(resp, "Couldn't sign in", true).await),
        }
    }

    /// Signs and sends one request. `key` is the object key, unencoded.
    async fn send(
        &self,
        method: Method,
        bucket: &str,
        key: &str,
        query: &[(&str, &str)],
        headers: &[(&str, String)],
        body: Option<Vec<u8>>,
    ) -> Result<reqwest::Response> {
        let (rb, _) = self.signed(method, bucket, key, query, headers, body.as_deref().map(sha256_hex))?;
        let rb = match body {
            Some(b) => rb.body(b),
            None => rb,
        };
        http::answer(rb, "S3 request").await
    }

    /// Builds a signed request; `payload` is the body's SHA-256, or None for an unsigned streamed body.
    fn signed(
        &self,
        method: Method,
        bucket: &str,
        key: &str,
        query: &[(&str, &str)],
        headers: &[(&str, String)],
        payload: Option<String>,
    ) -> Result<(reqwest::RequestBuilder, String)> {
        let mut uri = String::from("/");
        if !bucket.is_empty() {
            uri.push_str(&enc(bucket));
            if !key.is_empty() {
                uri.push('/');
                uri.push_str(&key.split('/').map(enc).collect::<Vec<_>>().join("/"));
            }
        }
        let mut q: Vec<(String, String)> = query.iter().map(|(k, v)| (enc(k), enc(v))).collect();
        q.sort();
        let query_string = q.iter().map(|(k, v)| format!("{k}={v}")).collect::<Vec<_>>().join("&");

        let now = http::now_secs();
        let amz_date = http::amz_date(now);
        let day = &amz_date[..8];
        let payload = payload.unwrap_or_else(|| if method == Method::PUT { "UNSIGNED-PAYLOAD".into() } else { EMPTY_SHA.into() });

        let mut signed: Vec<(String, String)> = vec![
            ("host".into(), self.authority.clone()),
            ("x-amz-content-sha256".into(), payload.clone()),
            ("x-amz-date".into(), amz_date.clone()),
        ];
        for (k, v) in headers {
            signed.push((k.to_ascii_lowercase(), v.trim().to_string()));
        }
        signed.sort();
        let canonical_headers: String = signed.iter().map(|(k, v)| format!("{k}:{v}\n")).collect();
        let signed_names = signed.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>().join(";");
        let canonical = format!("{}\n{uri}\n{query_string}\n{canonical_headers}\n{signed_names}\n{payload}", method.as_str());
        let scope = format!("{day}/{}/s3/aws4_request", self.region);
        let to_sign = format!("AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}", sha256_hex(canonical.as_bytes()));
        let k = hmac_sha256(format!("AWS4{}", self.secret_key).as_bytes(), day);
        let k = hmac_sha256(&k, &self.region);
        let k = hmac_sha256(&k, "s3");
        let k = hmac_sha256(&k, "aws4_request");
        let signature = hex(&hmac_sha256(&k, &to_sign));
        let auth = format!("AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed_names}, Signature={signature}", self.access_key);

        let url = if query_string.is_empty() {
            format!("{}://{}{uri}", self.scheme, self.authority)
        } else {
            format!("{}://{}{uri}?{query_string}", self.scheme, self.authority)
        };
        let mut rb = self.http.request(method, url)
            .header("x-amz-content-sha256", payload)
            .header("x-amz-date", amz_date)
            .header("Authorization", auth);
        for (k, v) in headers {
            rb = rb.header(*k, v.as_str());
        }
        Ok((rb, uri))
    }

    async fn list_buckets(&self) -> Result<Vec<FileEntry>> {
        let resp = self.send(Method::GET, "", "", &[], &[], None).await?;
        let body = ok_text(resp, "Cannot list buckets").await?;
        Ok(xml::records(&body, "Bucket")
            .into_iter()
            .filter_map(|r| {
                let name = xml::get(&r, "Name")?.to_string();
                let mut e = FileEntry::new("/", &name);
                e.is_dir = true;
                e.modified = xml::get(&r, "CreationDate").and_then(http::parse_iso);
                Some(e)
            })
            .collect())
    }

    /// One level of a bucket: objects and common prefixes under `prefix`.
    async fn list_level(&self, bucket: &str, prefix: &str, max: Option<&str>) -> Result<Vec<FileEntry>> {
        let dir = if prefix.is_empty() { format!("/{bucket}") } else { format!("/{bucket}/{prefix}") };
        let ctx = format!("Cannot list {dir}");
        let p = if prefix.is_empty() { String::new() } else { format!("{prefix}/") };
        let mut out = Vec::new();
        let mut token: Option<String> = None;
        loop {
            let mut q: Vec<(&str, &str)> = vec![("list-type", "2"), ("delimiter", "/"), ("prefix", &p)];
            if let Some(t) = &token {
                q.push(("continuation-token", t));
            }
            if let Some(m) = max {
                q.push(("max-keys", m));
            }
            let resp = self.send(Method::GET, bucket, "", &q, &[], None).await?;
            let body = ok_text(resp, &ctx).await?;
            for r in xml::records(&body, "CommonPrefixes") {
                let Some(full) = xml::get(&r, "Prefix") else { continue };
                let name = full.strip_prefix(p.as_str()).unwrap_or(full).trim_end_matches('/');
                if path::validate_name(name).is_ok() {
                    let mut e = FileEntry::new(&dir, name);
                    e.is_dir = true;
                    out.push(e);
                }
            }
            for r in xml::records(&body, "Contents") {
                let Some(key) = xml::get(&r, "Key") else { continue };
                let name = key.strip_prefix(p.as_str()).unwrap_or(key);
                // The folder's own marker, and names a file system can't hold.
                if name.is_empty() || path::validate_name(name).is_err() {
                    continue;
                }
                let mut e = FileEntry::new(&dir, name);
                e.size = xml::get(&r, "Size").and_then(|s| s.trim().parse().ok()).unwrap_or(0);
                e.modified = xml::get(&r, "LastModified").and_then(http::parse_iso);
                out.push(e);
            }
            let truncated = xml::first(&body, "IsTruncated").is_some_and(|t| t.trim() == "true");
            let before = token.take();
            token = xml::first(&body, "NextContinuationToken").filter(|t| !t.is_empty());
            if (token.is_some() && token == before) || out.len() > MAX_ENTRIES {
                return Err(HopError::remote(format!("{ctx}: the server's list has no end.")));
            }
            if !truncated || token.is_none() || max.is_some() {
                break;
            }
        }
        Ok(out)
    }

    async fn put_object(&self, src: &Path, bucket: &str, key: &str, len: u64, progress: Progress<'_>, ctx: &str) -> Result<()> {
        let (rb, _) = self.signed(Method::PUT, bucket, key, &[], &[], None)?;
        let resp = http::send_file(rb, src, 0, len, ctx, progress).await?;
        if resp.status().is_success() { Ok(()) } else { Err(error_from(resp, ctx, false).await) }
    }

    async fn put_multipart(&self, src: &Path, bucket: &str, key: &str, resume: &mut Resume, progress: Progress<'_>, ctx: &str) -> Result<()> {
        let meta = tokio::fs::metadata(src).await?;
        let len = meta.len();
        let stamp = local_stamp(&meta);
        let carrying_on = resume.offset(&stamp) > 0 && resume.multipart.as_ref().is_some_and(|m| m.bucket == bucket && m.key == key);
        if carrying_on {
            let r = self.send_parts(src, len, stamp.clone(), resume, progress, ctx).await;
            // S3 may have dropped the unfinished upload (or completed it just as the
            // connection broke). Then the next try starts over.
            if !matches!(r, Err(HopError::Remote { .. })) {
                return r;
            }
            return Err(HopError::connection(format!("{ctx}: the server no longer has the first part.")));
        }
        self.discard(resume).await;
        resume.clear();
        let resp = self.send(Method::POST, bucket, key, &[("uploads", "")], &[], None).await?;
        let body = ok_text(resp, ctx).await?;
        let upload_id = xml::first(&body, "UploadId").filter(|s| !s.is_empty())
            .ok_or_else(|| HopError::remote(format!("{ctx}: the server didn't start the upload.")))?;
        let part_size = MIN_PART.max(len.div_ceil(9_000));
        resume.multipart = Some(Multipart {
            bucket: bucket.into(),
            key: key.into(),
            upload_id,
            // At most 10,000 parts: grow the part size for very large files.
            part_size,
            etags: vec![None; len.div_ceil(part_size) as usize],
        });
        self.send_parts(src, len, stamp, resume, progress, ctx).await
    }

    /// Sends the parts `resume` doesn't have yet, several at once, then completes the upload.
    /// Every part that makes it is noted right away, so stopping at any moment loses only those under way.
    async fn send_parts(&self, src: &Path, len: u64, stamp: Option<String>, resume: &mut Resume, progress: Progress<'_>, ctx: &str) -> Result<()> {
        let m = resume.multipart.clone().expect("a started upload");
        let m = &m;
        let size_of = |i: usize| m.part_size.min(len - i as u64 * m.part_size);
        let mut etags = m.etags.clone();
        let mut done: u64 = (0..etags.len()).filter(|&i| etags[i].is_some()).map(size_of).sum();
        resume.skipped(done);
        let missing: Vec<usize> = (0..etags.len()).filter(|&i| etags[i].is_none()).collect();
        let result: Result<()> = async {
            let mut parts = futures::stream::iter(missing.into_iter().map(|i| async move {
                let n = (i + 1).to_string();
                let (rb, _) = self.signed(Method::PUT, &m.bucket, &m.key, &[("partNumber", &n), ("uploadId", &m.upload_id)], &[], None)?;
                let resp = http::send_file(rb, src, i as u64 * m.part_size, size_of(i), ctx, progress).await?;
                if !resp.status().is_success() {
                    return Err(error_from(resp, ctx, false).await);
                }
                Ok((i, resp.headers().get("ETag").and_then(|v| v.to_str().ok()).unwrap_or("").to_string()))
            }))
            .buffer_unordered(PARTS_AT_ONCE);
            while let Some(part) = parts.next().await {
                let (i, etag) = part?;
                done += size_of(i);
                etags[i] = Some(etag);
                resume.save(stamp.clone(), done);
                resume.multipart = Some(Multipart { etags: etags.clone(), ..m.clone() });
            }
            let mut doc = String::from("<CompleteMultipartUpload>");
            for (i, tag) in etags.iter().flatten().enumerate() {
                doc.push_str(&format!("<Part><PartNumber>{}</PartNumber><ETag>{}</ETag></Part>", i + 1, xml::escape(tag)));
            }
            doc.push_str("</CompleteMultipartUpload>");
            let resp = self.send(Method::POST, &m.bucket, &m.key, &[("uploadId", &m.upload_id)], &[], Some(doc.into_bytes())).await?;
            let body = ok_text(resp, ctx).await?;
            // S3 can report a failure inside a 200 answer.
            if body.contains("<Error>") {
                return Err(HopError::busy(format!("{ctx}: {}", xml::first(&body, "Message").unwrap_or_default())));
            }
            Ok(())
        }
        .await;
        match &result {
            Ok(()) => resume.clear(),
            Err(e) if e.may_pass() => {}
            Err(_) => {
                self.discard(resume).await;
                resume.clear();
            }
        }
        result
    }

    /// Whether something is there, or the error when the server can't say right now.
    async fn exists(&self, p: &str) -> Result<bool> {
        match self.stat(p).await {
            Ok(_) => Ok(true),
            Err(e) if e.may_pass() => Err(e),
            Err(_) => Ok(false),
        }
    }
}

async fn ok_text(resp: reqwest::Response, ctx: &str) -> Result<String> {
    if !resp.status().is_success() {
        return Err(error_from(resp, ctx, false).await);
    }
    http::text(resp, ctx).await
}

async fn error_from(resp: reqwest::Response, ctx: &str, signing_in: bool) -> HopError {
    let status = resp.status();
    let body = http::error_text(resp).await;
    let code = xml::first(&body, "Code").unwrap_or_default();
    let message = xml::first(&body, "Message").unwrap_or_default();
    let reason = match code.as_str() {
        "InvalidAccessKeyId" => return HopError::auth("the access key ID isn't known to this service."),
        "SignatureDoesNotMatch" => return HopError::auth("the secret access key is wrong."),
        "AuthorizationHeaderMalformed" if message.contains("region") => {
            return HopError::connection(format!("{ctx}: wrong region. {message}"));
        }
        "AccessDenied" if signing_in => return HopError::auth("these keys aren't allowed to list this storage."),
        "AccessDenied" => "permission denied".to_string(),
        "RequestTimeTooSkewed" => "this computer's clock is wrong, so the server refuses the signature".to_string(),
        "NoSuchBucket" => "no such bucket".to_string(),
        "NoSuchKey" => "no such file".to_string(),
        "BucketNotEmpty" => "the bucket isn't empty".to_string(),
        "BucketAlreadyExists" | "BucketAlreadyOwnedByYou" => "that bucket name is taken".to_string(),
        _ if !message.is_empty() => message,
        _ if status == StatusCode::NOT_FOUND => "no such file or folder".to_string(),
        _ => format!("the server answered {status}"),
    };
    let message = format!("{ctx}: {reason}.");
    match code.as_str() {
        "SlowDown" | "InternalError" | "ServiceUnavailable" | "RequestTimeout" | "OperationAborted" => HopError::busy(message),
        _ => http::refusal(status, message),
    }
}

#[async_trait]
impl FileSystem for S3Fs {
    fn home(&self) -> String {
        self.home.clone()
    }

    fn supports_attrs(&self) -> bool {
        false
    }

    fn parallel(&self) -> usize {
        16
    }

    async fn list(&self, p: &str) -> Result<Vec<FileEntry>> {
        let (bucket, prefix) = split(p);
        if bucket.is_empty() {
            return self.list_buckets().await;
        }
        self.list_level(&bucket, &prefix, None).await
    }

    async fn stat(&self, p: &str) -> Result<FileEntry> {
        let (bucket, key) = split(p);
        let mut e = FileEntry::new(&path::parent(p), &path::file_name(p));
        e.path = p.to_string();
        if bucket.is_empty() || key.is_empty() {
            e.is_dir = true;
            return Ok(e);
        }
        let resp = self.send(Method::HEAD, &bucket, &key, &[], &[], None).await?;
        if resp.status().is_success() {
            e.size = resp.headers().get("Content-Length").and_then(|v| v.to_str().ok()).and_then(|s| s.parse().ok()).unwrap_or(0);
            e.modified = resp.headers().get("Last-Modified").and_then(|v| v.to_str().ok()).and_then(http::parse_http_date);
            return Ok(e);
        }
        if let e @ HopError::Busy { .. } = http::refusal(resp.status(), format!("Cannot read {p}: the server is busy.")) {
            return Err(e);
        }
        // No object by that name: it's a folder if anything is inside it.
        let marker = self.send(Method::HEAD, &bucket, &format!("{key}/"), &[], &[], None).await?;
        if marker.status().is_success() || !self.list_level(&bucket, &key, Some("1")).await?.is_empty() {
            e.is_dir = true;
            return Ok(e);
        }
        Err(HopError::remote(format!("{p}: no such file or folder.")))
    }

    async fn mkdir(&self, p: &str) -> Result<()> {
        let (bucket, key) = split(p);
        let ctx = format!("Cannot create {p}");
        let resp = if key.is_empty() {
            let body = if self.region == "us-east-1" {
                None
            } else {
                Some(format!(
                    "<CreateBucketConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LocationConstraint>{}</LocationConstraint></CreateBucketConfiguration>",
                    xml::escape(&self.region)
                ).into_bytes())
            };
            self.send(Method::PUT, &bucket, "", &[], &[], body.or(Some(Vec::new()))).await?
        } else {
            // Like mkdir, refuse when something is already there.
            if self.exists(p).await? {
                return Err(HopError::remote(format!("{ctx}: it already exists.")));
            }
            self.send(Method::PUT, &bucket, &format!("{key}/"), &[], &[], Some(Vec::new())).await?
        };
        if resp.status().is_success() { Ok(()) } else { Err(error_from(resp, &ctx, false).await) }
    }

    async fn remove_file(&self, p: &str) -> Result<()> {
        let (bucket, key) = split(p);
        let ctx = format!("Cannot delete {p}");
        let resp = self.send(Method::DELETE, &bucket, &key, &[], &[], None).await?;
        if resp.status().is_success() { Ok(()) } else { Err(error_from(resp, &ctx, false).await) }
    }

    async fn remove_dir(&self, p: &str) -> Result<()> {
        let (bucket, key) = split(p);
        let ctx = format!("Cannot delete {p}");
        let resp = if key.is_empty() {
            self.send(Method::DELETE, &bucket, "", &[], &[], None).await?
        } else {
            self.send(Method::DELETE, &bucket, &format!("{key}/"), &[], &[], None).await?
        };
        // Deleting a marker that was never there is fine: the folder is gone once it's empty.
        if resp.status().is_success() || resp.status() == StatusCode::NOT_FOUND { Ok(()) } else { Err(error_from(resp, &ctx, false).await) }
    }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        let (fb, fk) = split(from);
        let (tb, tk) = split(to);
        let ctx = format!("Cannot rename {from}");
        if fk.is_empty() || tk.is_empty() {
            return Err(HopError::remote(format!("{ctx}: buckets can't be renamed.")));
        }
        if self.stat(from).await?.is_dir {
            return Err(HopError::remote(format!("{ctx}: S3 can't rename folders; copy and delete it instead.")));
        }
        if self.exists(to).await? {
            return Err(HopError::remote(format!("{ctx}: something with that name is already there.")));
        }
        let source = format!("/{}/{}", enc(&fb), fk.split('/').map(enc).collect::<Vec<_>>().join("/"));
        let resp = self.send(Method::PUT, &tb, &tk, &[], &[("x-amz-copy-source", source)], Some(Vec::new())).await?;
        let body = ok_text(resp, &ctx).await?;
        if body.contains("<Error>") {
            return Err(HopError::remote(format!("{ctx}: {}", xml::first(&body, "Message").unwrap_or_default())));
        }
        self.remove_file(from).await
    }

    async fn download(&self, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let (bucket, key) = split(p);
        let ctx = format!("Download of {p} failed");
        let range = http::range_headers(dest, resume).await;
        let mut resp = self.send(Method::GET, &bucket, &key, &[], &range, None).await?;
        if resp.status() == StatusCode::RANGE_NOT_SATISFIABLE {
            resume.clear();
            resp = self.send(Method::GET, &bucket, &key, &[], &[], None).await?;
        }
        if !resp.status().is_success() {
            return Err(error_from(resp, &ctx, false).await);
        }
        http::save_body(resp, dest, &ctx, resume, progress).await
    }

    async fn upload(&self, src: &Path, p: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let (bucket, key) = split(p);
        let ctx = format!("Upload of {p} failed");
        if key.is_empty() {
            return Err(HopError::remote(format!("{ctx}: open a bucket first; files can't sit beside buckets.")));
        }
        let len = tokio::fs::metadata(src).await?.len();
        if len >= MULTIPART_FROM {
            self.put_multipart(src, &bucket, &key, resume, progress, &ctx).await
        } else {
            self.put_object(src, &bucket, &key, len, progress, &ctx).await
        }
    }

    async fn discard(&self, resume: &Resume) {
        if let Some(m) = &resume.multipart {
            let _ = self.send(Method::DELETE, &m.bucket, &m.key, &[("uploadId", &m.upload_id)], &[], None).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_paths() {
        assert_eq!(split("/"), (String::new(), String::new()));
        assert_eq!(split("/b"), ("b".into(), String::new()));
        assert_eq!(split("/b/a/c.txt"), ("b".into(), "a/c.txt".into()));
        assert_eq!(split("/b/a/"), ("b".into(), "a".into()));
    }

    /// The signing key example from the AWS Signature Version 4 documentation.
    #[test]
    fn derives_signing_key() {
        let k = hmac_sha256(b"AWS4wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", "20120215");
        let k = hmac_sha256(&k, "us-east-1");
        let k = hmac_sha256(&k, "iam");
        let k = hmac_sha256(&k, "aws4_request");
        assert_eq!(hex(&k), "f4780e2d9f65fa895f9c67b32ce1baf0b0d8a43505a000a1a9e090d414db404d");
    }
}
