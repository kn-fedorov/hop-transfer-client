//! Writes what each connection does to the connection log.
//!
//! Every connection is wrapped in `LoggedFs`, so browsing and transfers are
//! recorded the same way.

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use async_trait::async_trait;

use crate::domain::activity::{ActivityLog, LogLevel};
use crate::domain::error::Result;
use crate::domain::file::{remove_tree, FileEntry, FileSystem, Meter, Progress, Resume, Stored, Access};

/// A file system that writes each operation and its outcome to the log.
pub struct LoggedFs {
    inner: Arc<dyn FileSystem>,
    host: String,
    log: Arc<dyn ActivityLog>,
}

impl LoggedFs {
    pub fn wrap(inner: Arc<dyn FileSystem>, host: &str, log: Arc<dyn ActivityLog>) -> Arc<dyn FileSystem> {
        if inner.is_local() {
            return inner;
        }
        Arc::new(LoggedFs { inner, host: host.to_string(), log })
    }

    fn done<T>(&self, result: Result<T>, ok: impl FnOnce(&T) -> String) -> Result<T> {
        match &result {
            Ok(v) => self.record(LogLevel::Reply, ok(v)),
            Err(e) => self.record(LogLevel::Error, e.to_string()),
        }
        result
    }

    fn record(&self, level: LogLevel, message: impl Into<String>) {
        self.log.record(&self.host, level, message.into());
    }

    fn cmd(&self, text: String) {
        self.record(LogLevel::Command, text);
    }
}

/// Counts what passes on its way to the real meter.
struct Count<'a> {
    bytes: AtomicU64,
    then: Progress<'a>,
}

#[async_trait]
impl Meter for Count<'_> {
    async fn moved(&self, n: u64) -> bool {
        self.bytes.fetch_add(n, Ordering::Relaxed);
        self.then.moved(n).await
    }
}

fn carrying_on(r: &Resume) -> String {
    if r.done > 0 { format!(" (carrying on, {} already copied)", size(r.done)) } else { String::new() }
}

fn size(n: u64) -> String {
    match n {
        n if n >= 1 << 30 => format!("{:.1} GB", n as f64 / (1u64 << 30) as f64),
        n if n >= 1 << 20 => format!("{:.1} MB", n as f64 / (1u64 << 20) as f64),
        n if n >= 1 << 10 => format!("{:.0} KB", n as f64 / 1024.0),
        n => format!("{n} bytes"),
    }
}

#[async_trait]
impl FileSystem for LoggedFs {
    fn home(&self) -> String {
        self.inner.home()
    }

    fn parallel(&self) -> usize {
        self.inner.parallel()
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>> {
        self.cmd(format!("List {path}"));
        let r = self.inner.list(path).await;
        self.done(r, |v| format!("{} items", v.len()))
    }

    async fn stat(&self, path: &str) -> Result<FileEntry> {
        self.cmd(format!("Info {path}"));
        let r = self.inner.stat(path).await;
        self.done(r, |e| if e.is_dir { "Folder".into() } else { size(e.size) })
    }

    async fn create_file(&self, path: &str) -> Result<()> {
        self.cmd(format!("New file {path}"));
        let r = self.inner.create_file(path).await;
        self.done(r, |_| "Created".into())
    }

    async fn mkdir(&self, path: &str) -> Result<()> {
        self.cmd(format!("New folder {path}"));
        let r = self.inner.mkdir(path).await;
        // Uploads try mkdir on folders that may exist; that is not worth an error line.
        match &r {
            Ok(()) => self.record(LogLevel::Reply, "Created"),
            Err(_) => self.record(LogLevel::Reply, "Not created (it may already exist)"),
        }
        r
    }

    async fn remove_file(&self, path: &str) -> Result<()> {
        self.cmd(format!("Delete {path}"));
        let r = self.inner.remove_file(path).await;
        self.done(r, |_| "Deleted".into())
    }

    async fn remove_dir(&self, path: &str) -> Result<()> {
        self.cmd(format!("Delete folder {path}"));
        let r = self.inner.remove_dir(path).await;
        self.done(r, |_| "Deleted".into())
    }

    async fn remove_recursive(&self, entry: &FileEntry) -> Result<()> {
        // Through this wrapper, so each step of a folder delete is logged.
        if entry.is_dir && !entry.is_symlink && !self.inner.deletes_folders_at_once() {
            return remove_tree(self, entry).await;
        }
        if entry.is_dir { self.remove_dir(&entry.path).await } else { self.remove_file(&entry.path).await }
    }

    fn deletes_folders_at_once(&self) -> bool {
        self.inner.deletes_folders_at_once()
    }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        self.cmd(format!("Rename {from} to {to}"));
        let r = self.inner.rename(from, to).await;
        self.done(r, |_| "Renamed".into())
    }

    fn moves_slowly(&self, entry: &FileEntry) -> bool {
        self.inner.moves_slowly(entry)
    }

    async fn stored(&self, path: &str, folder: bool) -> Result<Vec<Stored>> {
        self.cmd(format!("List everything {} {path}", if folder { "in" } else { "at" }));
        let r = self.inner.stored(path, folder).await;
        self.done(r, |v| format!("{} objects", v.len()))
    }

    async fn copy_stored(&self, item: &Stored, to: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        self.cmd(format!("Copy {} to {to}{}", item.path, carrying_on(resume)));
        let r = self.inner.copy_stored(item, to, resume, progress).await;
        self.done(r, |_| format!("Copied {}", size(item.size)))
    }

    fn stores_objects(&self) -> bool {
        self.inner.stores_objects()
    }

    fn copies_files(&self) -> bool {
        self.inner.copies_files()
    }

    async fn copy_file(&self, from: &str, to: &str, progress: Progress<'_>) -> Result<()> {
        self.cmd(format!("Copy {from} to {to}"));
        let r = self.inner.copy_file(from, to, progress).await;
        self.done(r, |_| "Copied".into())
    }

    fn copies_links(&self) -> bool {
        self.inner.copies_links()
    }

    async fn copy_link(&self, from: &str, to: &str) -> Result<()> {
        self.cmd(format!("Copy the link {from} to {to}"));
        let r = self.inner.copy_link(from, to).await;
        self.done(r, |_| "Copied".into())
    }

    async fn access(&self, path: &str) -> Result<Option<Access>> {
        self.cmd(format!("Read the access list of {path}"));
        let r = self.inner.access(path).await;
        self.done(r, |a| if a.is_some() { "Shared with others" } else { "Not shared" }.into())
    }

    async fn set_access(&self, path: &str, access: &Access) -> Result<()> {
        self.cmd(format!("Set the access list of {path}"));
        let r = self.inner.set_access(path, access).await;
        self.done(r, |_| "Done".into())
    }

    async fn keepable_access(&self, path: &str) -> Result<Option<Access>> {
        self.cmd(format!("Check the access list of {path}"));
        let r = self.inner.keepable_access(path).await;
        self.done(r, |a| if a.is_some() { "Shared with others" } else { "Not shared" }.into())
    }

    async fn remove_stored(&self, path: &str) -> Result<()> {
        self.cmd(format!("Delete {path}"));
        let r = self.inner.remove_stored(path).await;
        self.done(r, |_| "Deleted".into())
    }

    async fn download(&self, path: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        self.cmd(format!("Download {path}{}", carrying_on(resume)));
        let start = std::time::Instant::now();
        let count = Count { bytes: AtomicU64::new(0), then: progress };
        let r = self.inner.download(path, dest, resume, &count).await;
        let n = count.bytes.into_inner();
        self.done(r, |_| format!("Received {} in {:.1} s", size(n), start.elapsed().as_secs_f64()))
    }

    async fn upload(&self, src: &Path, path: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        self.cmd(format!("Upload {path}{}", carrying_on(resume)));
        let start = std::time::Instant::now();
        let count = Count { bytes: AtomicU64::new(0), then: progress };
        let r = self.inner.upload(src, path, resume, &count).await;
        let n = count.bytes.into_inner();
        self.done(r, |_| format!("Sent {} in {:.1} s", size(n), start.elapsed().as_secs_f64()))
    }

    async fn set_attrs(&self, path: &str, permissions: Option<u32>, modified: Option<i64>) -> Result<()> {
        let mut what = Vec::new();
        if let Some(p) = permissions {
            what.push(format!("permissions {p:o}"));
        }
        if modified.is_some() {
            what.push("date".to_string());
        }
        self.cmd(format!("Set {} on {path}", what.join(" and ")));
        let r = self.inner.set_attrs(path, permissions, modified).await;
        self.done(r, |_| "Done".into())
    }

    async fn discard(&self, resume: &Resume) {
        self.inner.discard(resume).await
    }

    fn is_closed(&self) -> bool {
        self.inner.is_closed()
    }

    fn supports_attrs(&self) -> bool {
        self.inner.supports_attrs()
    }

    async fn close(&self) {
        self.record(LogLevel::Info, "Disconnected");
        self.inner.close().await
    }
}
