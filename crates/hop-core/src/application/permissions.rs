//! Sets the permissions of a folder and of everything in it.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use futures::future::BoxFuture;

use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, DEEPEST};
use crate::domain::path;

/// The bits that are set. Setuid, setgid and sticky stay as they are.
const BITS: u32 = 0o777;

/// How it went. Everything that could be changed was.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct PermissionReport {
    /// Files and folders that have the permissions now.
    pub done: u64,
    /// Those that couldn't be changed, and folders that couldn't be looked into.
    pub failed: u64,
    /// Links, which were left alone along with what they lead to.
    pub links: u64,
    /// Why the first one failed.
    pub reason: Option<String>,
}

#[derive(Default)]
struct Count {
    done: AtomicU64,
    failed: AtomicU64,
    reason: Mutex<Option<String>>,
}

impl Count {
    fn fail(&self, e: HopError) {
        self.failed.fetch_add(1, Ordering::Relaxed);
        self.reason.lock().unwrap().get_or_insert(e.to_string());
    }
}

/// Everything is listed first, so a folder that Hop may no longer open afterwards is no problem.
/// Only a lost connection ends this early, and the error then says how far it got.
pub async fn set_inside(fs: &dyn FileSystem, folder: &FileEntry, folders: u32, files: u32) -> Result<PermissionReport> {
    if !fs.supports_attrs() {
        return Err(HopError::remote("This server has no permissions to change."));
    }
    let count = Count::default();
    let mut links = 0;
    let mut found: Vec<FileEntry> = Vec::new();
    // Each level of folders, and whether each could be opened.
    let mut levels: Vec<Vec<(FileEntry, bool)>> = Vec::new();
    let mut level = vec![folder.clone()];
    while !level.is_empty() {
        if levels.len() > DEEPEST {
            return Err(HopError::remote(format!("{} has too many folders inside each other. Nothing was changed.", folder.path)));
        }
        let listing: Vec<BoxFuture<'_, Result<Result<Vec<FileEntry>>>>> = level.iter().map(|f| Box::pin(look_into(fs, f, folders)) as BoxFuture<'_, _>).collect();
        let lists = at_once(fs.parallel(), listing).await?;
        let mut next = Vec::new();
        let mut opened = Vec::new();
        for (f, list) in level.into_iter().zip(lists) {
            opened.push((f, list.is_ok()));
            for e in list.unwrap_or_else(|e| { count.fail(e); vec![] }) {
                if path::validate_name(&e.name).is_err() {
                    continue;
                }
                match (e.is_symlink, e.is_dir) {
                    (true, _) => links += 1,
                    (_, true) => next.push(e),
                    _ => found.push(e),
                }
            }
        }
        levels.push(opened);
        level = next;
    }

    let total = found.len() + levels.iter().map(Vec::len).sum::<usize>();
    let changes: Vec<BoxFuture<'_, Result<()>>> = found.iter().map(|f| Box::pin(set(fs, f, files, &count, true)) as BoxFuture<'_, _>).collect();
    let mut result = at_once(fs.parallel(), changes).await;
    // From the deepest up: a folder may no longer let Hop reach what is in it.
    for level in levels.iter().rev() {
        if result.is_ok() {
            let changes: Vec<BoxFuture<'_, Result<()>>> = level.iter().map(|(f, opened)| Box::pin(set(fs, f, folders, &count, *opened)) as BoxFuture<'_, _>).collect();
            result = at_once(fs.parallel(), changes).await;
        }
    }
    let done = count.done.load(Ordering::Relaxed);
    if let Err(e) = result {
        return Err(HopError::connection(format!("Only {done} of {total} items were changed. {e}")));
    }
    Ok(PermissionReport { done, failed: count.failed.load(Ordering::Relaxed), links, reason: count.reason.into_inner().unwrap() })
}

/// What its owner needs to see what is in a folder and to reach it.
const OPEN: u32 = 0o500;

/// Lists a folder. One that can't be opened may open with its new permissions.
/// The outer error is a lost connection.
async fn look_into(fs: &dyn FileSystem, folder: &FileEntry, mode: u32) -> Result<Result<Vec<FileEntry>>> {
    // One that can be read but not entered looks empty, or as if it had less in it.
    let closed = folder.permissions.is_some_and(|p| p & OPEN != OPEN);
    let refused = if closed {
        HopError::remote(format!("Cannot open {}: permission denied.", folder.path))
    } else {
        match fs.list(&folder.path).await {
            Err(e) if e.is_connection_lost() => return Err(e),
            Err(e) => e,
            list => return Ok(list),
        }
    };
    let opened = mode & OPEN == OPEN
        && match fs.set_attrs(&folder.path, Some(with_own_bits(folder, mode)), None).await {
            Err(e) if e.is_connection_lost() => return Err(e),
            r => r.is_ok(),
        };
    match fs.list(&folder.path).await {
        Err(e) if e.is_connection_lost() => Err(e),
        // Others than the owner may still get in.
        Ok(list) if opened || !list.is_empty() => Ok(Ok(list)),
        _ => Ok(Err(refused)),
    }
}

/// `counts` is false for what is counted as failed already.
async fn set(fs: &dyn FileSystem, e: &FileEntry, mode: u32, count: &Count, counts: bool) -> Result<()> {
    match fs.set_attrs(&e.path, Some(with_own_bits(e, mode)), None).await {
        Err(e) if e.is_connection_lost() => return Err(e),
        Err(e) if counts => count.fail(e),
        Ok(()) if counts => drop(count.done.fetch_add(1, Ordering::Relaxed)),
        _ => {}
    }
    Ok(())
}

fn with_own_bits(e: &FileEntry, mode: u32) -> u32 {
    e.permissions.unwrap_or(0) & 0o7000 | mode & BITS
}
