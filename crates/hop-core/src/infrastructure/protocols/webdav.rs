//! WebDAV over HTTP or HTTPS (RFC 4918): PROPFIND to list, GET and PUT to
//! copy, MKCOL, MOVE and DELETE for the rest. Basic authentication only, and
//! only ever sent to the server the site names (redirects are not followed).

use std::path::Path;

use async_trait::async_trait;
use reqwest::{Method, StatusCode};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileSystem, Progress, Resume};
use super::http::{self, encode_path, Http};
use crate::domain::file::FileEntry;
use crate::domain::site::{Site, TransferProtocol};
use super::xml;
use crate::domain::path;

const PROPS: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>"#;

pub struct WebDavFs {
    http: Http,
    /// "https://host:port", without a trailing slash.
    origin: String,
    user: String,
    password: Option<String>,
    home: String,
}

impl WebDavFs {
    pub async fn connect(site: &Site, secret: Option<String>, timeout: std::time::Duration) -> Result<Self> {
        let scheme = if site.protocol == TransferProtocol::WebDav { "http" } else { "https" };
        let default = if scheme == "http" { 80 } else { 443 };
        let host = if site.host.contains(':') && !site.host.starts_with('[') { format!("[{}]", site.host) } else { site.host.clone() };
        let origin = if site.port == default || site.port == 0 { format!("{scheme}://{host}") } else { format!("{scheme}://{host}:{}", site.port) };
        let home = if site.remote_path.trim().is_empty() { "/".to_string() } else { format!("/{}", site.remote_path.trim().trim_matches('/')) };
        let fs = WebDavFs { http: Http::new(timeout)?, origin, user: site.username.clone(), password: secret, home: home.clone() };
        // Checks the address and the password before the pane opens.
        let resp = fs.request(Method::from_bytes(b"PROPFIND").unwrap(), &home)
            .header("Depth", "0")
            .header("Content-Type", "application/xml")
            .body(PROPS)
            .send()
            .await
            .map_err(|e| http::net_err(&format!("Couldn't connect to {}", site.host), e))?;
        match resp.status() {
            s if s.is_success() => Ok(fs),
            StatusCode::UNAUTHORIZED => Err(HopError::auth("the server didn't accept the user name or password.")),
            StatusCode::NOT_FOUND => Err(HopError::connection(format!("The folder {home} doesn't exist on {}.", site.host))),
            StatusCode::METHOD_NOT_ALLOWED | StatusCode::NOT_IMPLEMENTED => {
                Err(HopError::connection(format!("{} answers, but it isn't a WebDAV server.", site.host)))
            }
            s => Err(HopError::connection(format!("{} answered {s}.", site.host))),
        }
    }

    fn url(&self, p: &str) -> String {
        format!("{}{}", self.origin, encode_path(p))
    }

    fn request(&self, method: Method, p: &str) -> reqwest::RequestBuilder {
        let mut url = self.url(p);
        if method.as_str() == "PROPFIND" || method.as_str() == "MKCOL" {
            // Many servers want collections addressed with a trailing slash.
            if !url.ends_with('/') {
                url.push('/');
            }
        }
        let rb = self.http.request(method, url);
        if self.user.is_empty() { rb } else { rb.basic_auth(&self.user, self.password.as_deref()) }
    }

    async fn propfind(&self, p: &str, depth: &str) -> Result<Vec<FileEntry>> {
        let ctx = format!("Cannot list {p}");
        let resp = self.request(Method::from_bytes(b"PROPFIND").unwrap(), p)
            .header("Depth", depth)
            .header("Content-Type", "application/xml")
            .body(PROPS)
            .send()
            .await
            .map_err(|e| http::net_err(&ctx, e))?;
        let resp = check(resp, &ctx).await?;
        let body = http::text(resp, &ctx).await?;
        let base = p.trim_end_matches('/');
        let mut out = Vec::new();
        for r in xml::records(&body, "response") {
            let Some(href) = xml::get(&r, "href") else { continue };
            // The href may be a full URL or a path; keep the path and decode it.
            let href = match href.find("://") {
                Some(i) => href[i + 3..].find('/').map(|j| &href[i + 3 + j..]).unwrap_or("/"),
                None => href,
            };
            let decoded = http::decode(href);
            let item = decoded.trim_end_matches('/');
            let is_dir = xml::has(&r, "collection");
            if depth == "1" && item == base {
                continue;
            }
            let name = path::file_name(item);
            if depth == "1" && path::validate_name(&name).is_err() {
                continue;
            }
            let mut e = if depth == "0" { FileEntry::new(&path::parent(p), &path::file_name(p)) } else { FileEntry::new(p, &name) };
            e.is_dir = is_dir;
            e.size = xml::get(&r, "getcontentlength").and_then(|s| s.trim().parse().ok()).unwrap_or(0);
            e.modified = xml::get(&r, "getlastmodified").and_then(http::parse_http_date);
            out.push(e);
        }
        Ok(out)
    }

    async fn simple(&self, method: Method, p: &str, ctx: String) -> Result<reqwest::Response> {
        let resp = self.request(method, p).send().await.map_err(|e| http::net_err(&ctx, e))?;
        check(resp, &ctx).await
    }
}

async fn check(resp: reqwest::Response, ctx: &str) -> Result<reqwest::Response> {
    let status = resp.status();
    if status.is_success() {
        return Ok(resp);
    }
    let reason = match status {
        StatusCode::UNAUTHORIZED => "the server asked to sign in again".to_string(),
        StatusCode::FORBIDDEN => "permission denied".to_string(),
        StatusCode::NOT_FOUND => "no such file or folder".to_string(),
        StatusCode::METHOD_NOT_ALLOWED => "the server doesn't allow this here".to_string(),
        StatusCode::CONFLICT => "the folder it goes in doesn't exist".to_string(),
        StatusCode::PRECONDITION_FAILED => "something with that name is already there".to_string(),
        StatusCode::INSUFFICIENT_STORAGE => "the server is out of space".to_string(),
        StatusCode::LOCKED => "the item is locked by someone else".to_string(),
        s => format!("the server answered {s}"),
    };
    Err(http::refusal(status, format!("{ctx}: {reason}.")))
}

#[async_trait]
impl FileSystem for WebDavFs {
    fn home(&self) -> String {
        self.home.clone()
    }

    fn supports_attrs(&self) -> bool {
        false
    }

    fn parallel(&self) -> usize {
        6
    }

    async fn list(&self, p: &str) -> Result<Vec<FileEntry>> {
        self.propfind(p, "1").await
    }

    async fn stat(&self, p: &str) -> Result<FileEntry> {
        self.propfind(p, "0").await?.into_iter().next().ok_or_else(|| HopError::remote(format!("{p}: no such file or folder.")))
    }

    async fn create_file(&self, p: &str) -> Result<()> {
        let ctx = format!("Cannot create {p}");
        let resp = self.request(Method::PUT, p).header("If-None-Match", "*").header("Content-Length", "0")
            .send().await.map_err(|e| http::net_err(&ctx, e))?;
        check(resp, &ctx).await.map(drop)
    }

    async fn mkdir(&self, p: &str) -> Result<()> {
        self.simple(Method::from_bytes(b"MKCOL").unwrap(), p, format!("Cannot create {p}")).await.map(drop)
    }

    async fn remove_file(&self, p: &str) -> Result<()> {
        self.simple(Method::DELETE, p, format!("Cannot delete {p}")).await.map(drop)
    }

    async fn remove_dir(&self, p: &str) -> Result<()> {
        self.remove_file(&format!("{}/", p.trim_end_matches('/'))).await
    }

    /// DELETE on a collection removes everything in it in one request.
    fn deletes_folders_at_once(&self) -> bool { true }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        let ctx = format!("Cannot rename {from}");
        let resp = self.request(Method::from_bytes(b"MOVE").unwrap(), from)
            .header("Destination", self.url(to))
            .header("Overwrite", "F")
            .send()
            .await
            .map_err(|e| http::net_err(&ctx, e))?;
        check(resp, &ctx).await.map(drop)
    }

    async fn download(&self, p: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let ctx = format!("Download of {p} failed");
        let mut rb = self.request(Method::GET, p);
        for (k, v) in http::range_headers(dest, resume).await {
            rb = rb.header(k, v);
        }
        let mut resp = rb.send().await.map_err(|e| http::net_err(&ctx, e))?;
        if resp.status() == StatusCode::RANGE_NOT_SATISFIABLE {
            resume.clear();
            resp = self.request(Method::GET, p).send().await.map_err(|e| http::net_err(&ctx, e))?;
        }
        http::save_body(check(resp, &ctx).await?, dest, &ctx, resume, progress).await
    }

    /// WebDAV has no standard way to send part of a file, so this always starts from the beginning.
    async fn upload(&self, src: &Path, p: &str, _resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        let ctx = format!("Upload of {p} failed");
        let len = tokio::fs::metadata(src).await?.len();
        let resp = http::send_file(self.request(Method::PUT, p), src, 0, len, &ctx, progress).await?;
        check(resp, &ctx).await.map(drop)
    }
}
