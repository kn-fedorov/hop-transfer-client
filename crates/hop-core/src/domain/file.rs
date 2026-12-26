//! Files, and the port every kind of server implements.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use futures::stream::{self, FuturesUnordered, StreamExt, TryStreamExt};

use super::error::{HopError, Result};
use super::path;

#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub is_symlink: bool,
    pub size: u64,
    /// Seconds since the Unix epoch, if the server reported it.
    pub modified: Option<i64>,
    /// Unix permission bits (0o7777), if known.
    pub permissions: Option<u32>,
}

/// One step back: what was moved or renamed, as it was right after that, and where it came from.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PutBack {
    pub left: FileEntry,
    pub to: String,
}

impl FileEntry {
    pub fn new(dir: &str, name: &str) -> Self {
        FileEntry {
            name: name.to_string(),
            path: path::join(dir, name),
            is_dir: false,
            is_symlink: false,
            size: 0,
            modified: None,
            permissions: None,
        }
    }
}

/// Tells one version of a file from another: its size and date.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileVersion {
    pub size: u64,
    pub modified: Option<i64>,
}

impl From<&FileEntry> for FileVersion {
    fn from(e: &FileEntry) -> Self {
        FileVersion { size: e.size, modified: e.modified }
    }
}

/// One object as a server without real folders keeps it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stored {
    /// Exactly as stored. One that ends in "/" only marks a folder.
    pub path: String,
    pub size: u64,
    /// What the server calls this version of it.
    pub etag: String,
    pub modified: String,
    /// How it is stored, when that isn't the usual way.
    pub class: Option<String>,
}

impl Stored {
    pub fn is_folder(&self) -> bool {
        self.path.ends_with('/')
    }
}

/// Who may open an object, where a server keeps a list of that for each one.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Access {
    pub owner: String,
    /// Who, and what they may do.
    pub grants: BTreeSet<(Grantee, String)>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub enum Grantee {
    Account(String),
    /// A group, such as everyone.
    Group(String),
}

impl Access {
    /// Only the owner may do anything, as with every new object.
    pub fn is_private(&self) -> bool {
        self.grants.iter().all(|(who, _)| *who == Grantee::Account(self.owner.clone()))
    }
}

/// Told about bytes as they move.
#[async_trait]
pub trait Meter: Send + Sync {
    /// `bytes` more are across. Waits while the transfer is paused or ahead of its speed limit,
    /// without holding a thread. False means stop.
    async fn moved(&self, bytes: u64) -> bool;
}

#[async_trait]
impl<F: Fn(u64) -> bool + Send + Sync> Meter for F {
    async fn moved(&self, bytes: u64) -> bool {
        self(bytes)
    }
}

pub type Progress<'a> = &'a dyn Meter;

/// One connection to one file system: this machine, an SFTP server, an FTP server.
///
/// A backend may serialize its operations internally; callers that want
/// parallel transfers open several connections (see `application::transfers::pool`).
#[async_trait]
pub trait FileSystem: Send + Sync {
    /// Where browsing starts: the login folder, or the site's configured folder.
    fn home(&self) -> String;
    fn is_local(&self) -> bool { false }

    /// How many operations are worth having under way at once on this one connection.
    /// 1 when it can only do one thing at a time; more then takes more connections.
    fn parallel(&self) -> usize { 1 }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>>;
    async fn stat(&self, path: &str) -> Result<FileEntry>;
    async fn mkdir(&self, path: &str) -> Result<()>;
    /// Makes an empty file. Leaves what is there alone, even if it came up a moment ago.
    async fn create_file(&self, path: &str) -> Result<()>;
    async fn remove_file(&self, path: &str) -> Result<()>;
    async fn remove_dir(&self, path: &str) -> Result<()>;
    async fn rename(&self, from: &str, to: &str) -> Result<()>;

    /// True when `rename` can't do this one, or not soon: S3 has to copy and delete every object.
    /// Such things are moved by a transfer, with the three commands below.
    fn moves_slowly(&self, _entry: &FileEntry) -> bool { false }
    /// All that is stored as this file, or as this folder and everything in it. Empty when there is nothing.
    async fn stored(&self, _path: &str, _folder: bool) -> Result<Vec<Stored>> { Err(no_copies()) }
    /// Copies one object to another place on the server, with its details. `resume` as for `download`.
    async fn copy_stored(&self, _item: &Stored, _to: &str, _resume: &mut Resume, _progress: Progress<'_>) -> Result<()> { Err(no_copies()) }
    /// Who may open this object, or None when only its owner may, or the server keeps no such lists.
    /// `HopError::Access` when that can't be told.
    async fn access(&self, _path: &str) -> Result<Option<Access>> { Ok(None) }
    /// Lets the same people open this object. `HopError::Access` when that isn't possible.
    async fn set_access(&self, _path: &str, _access: &Access) -> Result<()> { Ok(()) }
    /// The access list of a file that is about to be replaced, once it is sure that it can be set
    /// again: this sets what is already there. None when there is no such file, or nothing to lose.
    async fn keepable_access(&self, path: &str) -> Result<Option<Access>> {
        let access = self.access(path).await?;
        if let Some(a) = &access {
            self.set_access(path, a).await?;
        }
        Ok(access)
    }
    async fn remove_stored(&self, _path: &str) -> Result<()> { Err(no_copies()) }

    /// True for storage of objects, which has no real folders and can't rename: a folder is copied
    /// there with `stored` and `copy_stored`.
    fn stores_objects(&self) -> bool { false }
    /// True when files can be copied right here with `copy_file`, all details included.
    fn copies_files(&self) -> bool { false }
    async fn copy_file(&self, _from: &str, _to: &str, _progress: Progress<'_>) -> Result<()> { Err(no_copies()) }
    /// True when `copy_link` can make a link that points where another one does.
    fn copies_links(&self) -> bool { false }
    async fn copy_link(&self, _from: &str, _to: &str) -> Result<()> { Err(no_copies()) }

    /// Copies `path` to the local file `dest`, replacing it only once complete.
    /// When the connection drops, `resume` remembers how far it got; passing it
    /// again carries on from there if the source hasn't changed.
    async fn download(&self, path: &str, dest: &Path, resume: &mut Resume, progress: Progress<'_>) -> Result<()>;
    /// Copies the local file `src` to `path`, replacing it. `resume` as for `download`.
    async fn upload(&self, src: &Path, path: &str, resume: &mut Resume, progress: Progress<'_>) -> Result<()>;

    /// Removes what an abandoned upload left on the server (S3 keeps unfinished parts, and bills for them).
    async fn discard(&self, _resume: &Resume) {}

    /// Deletes a file, or a folder and everything in it.
    async fn remove_recursive(&self, entry: &FileEntry) -> Result<()> {
        if entry.is_dir && !entry.is_symlink {
            if self.deletes_folders_at_once() { self.remove_dir(&entry.path).await } else { remove_tree(self, entry).await }
        } else {
            self.remove_file(&entry.path).await
        }
    }

    /// True when `remove_dir` takes a folder's contents with it (WebDAV, S3 buckets don't).
    fn deletes_folders_at_once(&self) -> bool { false }

    /// Sets permission bits and/or the modification time (seconds since the epoch).
    async fn set_attrs(&self, path: &str, permissions: Option<u32>, modified: Option<i64>) -> Result<()> {
        let _ = (path, permissions, modified);
        Err(HopError::remote("This server doesn't let Hop change file attributes."))
    }

    /// False when the server can't set permissions or dates (S3, WebDAV), so callers skip asking.
    fn supports_attrs(&self) -> bool { true }

    /// True once the connection is known to be gone, without asking the server.
    fn is_closed(&self) -> bool { false }

    async fn close(&self) {}
}

fn no_copies() -> HopError {
    HopError::remote("This server doesn't copy files itself.")
}

/// How far an interrupted copy of one file got.
#[derive(Default)]
pub struct Resume {
    /// Identifies the exact version of the source that was being copied.
    pub stamp: Option<String>,
    /// Bytes known to be across, counted from the start of the file.
    pub done: u64,
    /// The source's size as listed, when the caller knows it.
    pub size: u64,
    /// Size of the file an FTP upload was replacing (see `ftp.rs`).
    pub before: Option<u64>,
    /// An unfinished S3 multipart upload.
    pub multipart: Option<Multipart>,
    /// Who may open the file once it is across. S3 takes this along with the upload.
    pub access: Option<Access>,
    /// The local file an unfinished download is written to.
    pub partial: Option<PathBuf>,
    /// Told how many bytes didn't need copying again.
    pub on_skip: Option<Arc<dyn Fn(u64) + Send + Sync>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Multipart {
    pub bucket: String,
    pub key: String,
    pub upload_id: String,
    pub part_size: u64,
    /// What the server called each part, in order; None for parts still to send.
    pub etags: Vec<Option<String>>,
}

impl Resume {
    /// Where to carry on, or 0 to start over because the source changed (or can't be told apart).
    pub fn offset(&self, stamp: &Option<String>) -> u64 {
        if stamp.is_some() && *stamp == self.stamp { self.done } else { 0 }
    }

    pub fn save(&mut self, stamp: Option<String>, done: u64) {
        self.done = if stamp.is_some() { done } else { 0 };
        self.stamp = stamp;
    }

    /// Notes that everything up to `done` is across, as it happens: a try can end at any
    /// moment without a word. Does nothing when the source can't be told apart later.
    pub fn reached(&mut self, done: u64) {
        if self.stamp.is_some() {
            self.done = done;
        }
    }

    pub fn clear(&mut self) {
        self.stamp = None;
        self.done = 0;
        self.before = None;
        self.multipart = None;
        self.partial = None;
    }

    pub fn skipped(&self, bytes: u64) {
        if let (Some(f), true) = (&self.on_skip, bytes > 0) {
            f(bytes);
        }
    }
}

/// Deeper than any real folder: a server that goes on for ever is refused.
pub(crate) const DEEPEST: usize = 200;

/// A folder found by `walk`.
#[derive(Debug, Clone)]
pub struct Folder {
    /// Below the root, with `/` between parts; empty for the root itself.
    pub rel: String,
    pub depth: usize,
    pub path: String,
    pub entries: Vec<FileEntry>,
}

/// Lists a folder and everything in it, several folders at once. `keep` picks what
/// to include and go into. Names that aren't plain file names are always left out, so
/// nothing in the result can point outside the root. Parents come before their children.
pub async fn walk<F: FileSystem + ?Sized>(fs: &F, root: &str, keep: &(dyn Fn(&FileEntry) -> bool + Sync)) -> Result<Vec<Folder>> {
    let entries = fs.list(root).await?;
    walk_from(fs, root, entries, keep).await
}

/// `walk`, for a root that has been listed already.
pub async fn walk_from<F: FileSystem + ?Sized>(
    fs: &F,
    root: &str,
    entries: Vec<FileEntry>,
    keep: &(dyn Fn(&FileEntry) -> bool + Sync),
) -> Result<Vec<Folder>> {
    let mut out: Vec<Folder> = Vec::new();
    let mut waiting: Vec<Folder> = Vec::new();
    let mut listing = FuturesUnordered::new();
    let mut found = Some(Folder { rel: String::new(), depth: 0, path: root.to_string(), entries });
    loop {
        if let Some(mut folder) = found.take() {
            folder.entries.retain(|e| path::validate_name(&e.name).is_ok() && keep(e));
            for e in folder.entries.iter().filter(|e| e.is_dir && !e.is_symlink) {
                let rel = if folder.rel.is_empty() { e.name.clone() } else { format!("{}/{}", folder.rel, e.name) };
                if folder.depth >= DEEPEST {
                    return Err(HopError::remote(format!("{} has too many folders inside each other.", e.path)));
                }
                waiting.push(Folder { rel, depth: folder.depth + 1, path: e.path.clone(), entries: vec![] });
            }
            out.push(folder);
        }
        while listing.len() < fs.parallel() {
            let Some(f) = waiting.pop() else { break };
            listing.push(async move {
                let entries = fs.list(&f.path).await?;
                Ok::<_, HopError>(Folder { entries, ..f })
            });
        }
        match listing.next().await {
            Some(f) => found = Some(f?),
            None => break,
        }
    }
    drop(listing);
    out.sort_by(|a, b| (a.depth, &a.rel).cmp(&(b.depth, &b.rel)));
    Ok(out)
}

/// Deletes a folder by walking it: the files first, then the folders from the deepest up.
pub async fn remove_tree<F: FileSystem + ?Sized>(fs: &F, entry: &FileEntry) -> Result<()> {
    let folders = walk(fs, &entry.path, &|_| true).await?;
    let files: Vec<&str> =
        folders.iter().flat_map(|f| &f.entries).filter(|e| !e.is_dir || e.is_symlink).map(|e| e.path.as_str()).collect();
    at_once(fs.parallel(), files.into_iter().map(|p| fs.remove_file(p)).collect()).await?;
    for level in folders.chunk_by(|a, b| a.depth == b.depth).rev() {
        at_once(fs.parallel(), level.iter().map(|f| fs.remove_dir(&f.path)).collect()).await?;
    }
    Ok(())
}

/// Runs jobs, up to `n` under way at a time, until one fails.
pub async fn at_once<T, Fut>(n: usize, jobs: Vec<Fut>) -> Result<Vec<T>>
where
    Fut: std::future::Future<Output = Result<T>> + Send,
    T: Send,
{
    stream::iter(jobs).buffered(n.max(1)).try_collect().await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_changed_source_starts_over() {
        let mut r = Resume::default();
        r.save(Some("10@1".into()), 4);
        assert_eq!(r.offset(&Some("10@1".into())), 4);
        assert_eq!(r.offset(&Some("10@2".into())), 0);
        assert_eq!(r.offset(&None), 0);
    }
}
