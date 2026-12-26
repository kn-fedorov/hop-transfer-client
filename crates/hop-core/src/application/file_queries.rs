//! Questions about the files of one open connection.

use std::path::PathBuf;
use std::sync::Arc;

use super::search::{self, SearchLimits, SearchReport, SearchWatcher};
use crate::domain::error::{HopError, Result};
use crate::domain::file::{walk_from, FileEntry, FileSystem};
use crate::domain::local_disk::{Listing, LocalDisk};
use crate::domain::sync::{self, SyncDirection, SyncOptions, SyncPlan};
use crate::domain::naming;

#[derive(Clone)]
pub struct FileQueries {
    pub fs: Arc<dyn FileSystem>,
    pub disk: Arc<dyn LocalDisk>,
}

impl FileQueries {
    pub fn home(&self) -> String {
        self.fs.home()
    }

    pub fn is_local(&self) -> bool {
        self.fs.is_local()
    }

    pub fn is_alive(&self) -> bool {
        !self.fs.is_closed()
    }

    pub async fn list(&self, path: &str) -> Result<Vec<FileEntry>> {
        self.fs.list(path).await
    }

    pub async fn stat(&self, path: &str) -> Result<FileEntry> {
        self.fs.stat(path).await
    }

    /// Looks for names in a folder and in the folders inside it.
    pub async fn search_inside(&self, folder: &str, hidden: bool, watcher: &dyn SearchWatcher) -> Result<SearchReport> {
        search::inside(self.fs.as_ref(), folder, hidden, SearchLimits::of(self.fs.as_ref()), watcher).await
    }

    pub fn moves_slowly(&self, entry: &FileEntry) -> bool {
        self.fs.moves_slowly(entry)
    }

    /// Compares a local folder with one on this connection and lists what a sync would do.
    pub async fn plan_sync(&self, local_root: &str, remote_root: &str, options: &SyncOptions) -> Result<SyncPlan> {
        let (disk, root, skip) = (self.disk.clone(), PathBuf::from(local_root), options.skip.clone());
        let local = async { tokio::task::spawn_blocking(move || disk.listing(&root, &skip)).await.map_err(HopError::local)? };
        let (local, remote) = tokio::try_join!(local, self.remote_listing(remote_root, options))?;
        Ok(sync::plan(local_root, &local, remote_root, &remote, options))
    }

    async fn remote_listing(&self, root: &str, options: &SyncOptions) -> Result<Listing> {
        let first = match self.fs.list(root).await {
            Ok(l) => l,
            // Nothing there yet to upload to: everything is new. But when copying from
            // the server, or when it couldn't be asked, an unreadable folder must not
            // pass for an empty one, or the sync could delete files over it.
            Err(e) if options.direction != SyncDirection::Download && !e.may_pass() => return Ok(Listing::new()),
            Err(e) => return Err(e),
        };
        let keep = |e: &FileEntry| !naming::skip_matches(&options.skip, &e.name, e.is_dir);
        let mut out = Listing::new();
        for folder in walk_from(self.fs.as_ref(), root, first, &keep).await? {
            for e in folder.entries.iter().filter(|e| !e.is_dir) {
                let rel = if folder.rel.is_empty() { e.name.clone() } else { format!("{}/{}", folder.rel, e.name) };
                out.insert(rel, e.into());
            }
        }
        Ok(out)
    }
}
