//! Sets the permissions of a folder and of everything in it.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;

use futures::future::BoxFuture;

use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, DEEPEST};
use crate::domain::path;

/// The bits that are set. Setuid, setgid and sticky stay as they are.
const BITS: u32 = 0o777;

/// What everything inside a folder gets.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct PermissionsInside {
    pub folders: u32,
    pub files: u32,
    /// Bits every file keeps as it has them, whatever `files` says.
    pub kept_in_files: u32,
}

/// How far it is.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct PermissionProgress {
    pub done: u64,
    pub failed: u64,
    /// Files and folders found, and whether those are all.
    pub found: u64,
    pub found_all: bool,
}

/// Is told before every step.
#[uniffi::export(with_foreign)]
pub trait PermissionWatcher: Send + Sync {
    /// False stops it. What is under way at that moment is still finished.
    fn goes_on(&self, progress: PermissionProgress) -> bool;
}

/// How it went. Everything that could be changed was, unless it was stopped.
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
    /// It was stopped before the end.
    pub stopped: bool,
    /// Files and folders there are. Nil when it was stopped before that was known.
    pub total: Option<u64>,
}

struct Count<'a> {
    watcher: &'a dyn PermissionWatcher,
    done: AtomicU64,
    failed: AtomicU64,
    found: AtomicU64,
    found_all: AtomicBool,
    stopped: AtomicBool,
    reason: Mutex<Option<String>>,
}

impl Count<'_> {
    fn fail(&self, e: HopError) {
        self.failed.fetch_add(1, Ordering::Relaxed);
        self.reason.lock().unwrap().get_or_insert(e.to_string());
    }

    fn goes_on(&self) -> bool {
        if self.stopped.load(Ordering::Relaxed) {
            return false;
        }
        let get = |n: &AtomicU64| n.load(Ordering::Relaxed);
        let on = self.watcher.goes_on(PermissionProgress {
            done: get(&self.done),
            failed: get(&self.failed),
            found: get(&self.found),
            found_all: self.found_all.load(Ordering::Relaxed),
        });
        if !on {
            self.stopped.store(true, Ordering::Relaxed);
        }
        on
    }

    fn report(self, links: u64) -> PermissionReport {
        let (done, failed) = (self.done.into_inner(), self.failed.into_inner());
        let total = self.found_all.into_inner().then_some(self.found.into_inner());
        PermissionReport {
            done,
            failed,
            links,
            reason: self.reason.into_inner().unwrap(),
            // Stopped when everything had been changed already is just done.
            stopped: self.stopped.into_inner() && total.is_none_or(|t| done + failed < t),
            total,
        }
    }
}

/// How a folder came out of being looked into.
#[derive(Clone, Copy, PartialEq)]
enum Looked {
    Fine,
    /// It had to get its new permissions to be opened.
    Changed,
    /// Counted as failed.
    Failed,
}

/// Everything is listed first, so a folder that Hop may no longer open afterwards is no problem.
/// Only the watcher or a lost connection ends this early, and both then say how far it got.
pub async fn set_inside(fs: &dyn FileSystem, folder: &FileEntry, to: PermissionsInside, watcher: &dyn PermissionWatcher) -> Result<PermissionReport> {
    if !fs.supports_attrs() {
        return Err(HopError::remote("This server has no permissions to change."));
    }
    let count = Count {
        watcher,
        done: AtomicU64::new(0),
        failed: AtomicU64::new(0),
        found: AtomicU64::new(1),
        found_all: AtomicBool::new(false),
        stopped: AtomicBool::new(false),
        reason: Mutex::new(None),
    };
    let mut links = 0;
    let mut found: Vec<FileEntry> = Vec::new();
    let mut levels: Vec<Vec<(FileEntry, Looked)>> = Vec::new();
    let mut level = vec![folder.clone()];
    while !level.is_empty() {
        if levels.len() > DEEPEST {
            return Err(HopError::remote(format!("{} has too many folders inside each other. Nothing was changed.", folder.path)));
        }
        let listing: Vec<BoxFuture<'_, Result<(Looked, Vec<FileEntry>)>>> = level.iter().map(|f| Box::pin(look_into(fs, f, to.folders, &count)) as BoxFuture<'_, _>).collect();
        let lists = at_once(fs.parallel(), listing).await?;
        if count.stopped.load(Ordering::Relaxed) {
            return Ok(count.report(links));
        }
        let mut next = Vec::new();
        let mut looked = Vec::new();
        for (f, (how, list)) in level.into_iter().zip(lists) {
            looked.push((f, how));
            for e in list {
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
        levels.push(looked);
        level = next;
        count.found.store((found.len() + level.len() + levels.iter().map(Vec::len).sum::<usize>()) as u64, Ordering::Relaxed);
    }
    count.found_all.store(true, Ordering::Relaxed);

    let kept = to.kept_in_files & BITS;
    let changes: Vec<BoxFuture<'_, Result<()>>> = found.iter().map(|f| Box::pin(set(fs, f, to.files, kept, &count, true)) as BoxFuture<'_, _>).collect();
    let mut result = at_once(fs.parallel(), changes).await;
    // From the deepest up: a folder may no longer let Hop reach what is in it.
    for level in levels.iter().rev() {
        if result.is_ok() {
            let changes: Vec<BoxFuture<'_, Result<()>>> = level.iter().filter(|(_, how)| *how != Looked::Changed)
                .map(|(f, how)| Box::pin(set(fs, f, to.folders, 0, &count, *how == Looked::Fine)) as BoxFuture<'_, _>).collect();
            result = at_once(fs.parallel(), changes).await;
        }
    }
    if let Err(e) = result {
        let (done, total) = (count.done.into_inner(), count.found.into_inner());
        return Err(HopError::connection(format!("Only {done} of {total} items were changed. {e}")));
    }
    Ok(count.report(links))
}

/// What its owner needs to see what is in a folder and to reach it.
const OPEN: u32 = 0o500;

/// Lists a folder. One that can't be opened may open with its new permissions.
/// The error is a lost connection.
async fn look_into(fs: &dyn FileSystem, folder: &FileEntry, mode: u32, count: &Count<'_>) -> Result<(Looked, Vec<FileEntry>)> {
    if !count.goes_on() {
        return Ok((Looked::Fine, vec![]));
    }
    // One that can be read but not entered looks empty, or as if it had less in it.
    let closed = folder.permissions.is_some_and(|p| p & OPEN != OPEN);
    let refused = if closed {
        HopError::remote(format!("Cannot open {}: permission denied.", folder.path))
    } else {
        match fs.list(&folder.path).await {
            Err(e) if e.is_connection_lost() => return Err(e),
            Err(e) => e,
            Ok(list) => return Ok((Looked::Fine, list)),
        }
    };
    let opened = mode & OPEN == OPEN
        && match fs.set_attrs(&folder.path, Some(with_own_bits(folder, mode, 0)), None).await {
            Err(e) if e.is_connection_lost() => return Err(e),
            r => r.is_ok(),
        };
    match fs.list(&folder.path).await {
        Err(e) if e.is_connection_lost() => Err(e),
        Ok(list) if opened => {
            count.done.fetch_add(1, Ordering::Relaxed);
            Ok((Looked::Changed, list))
        }
        // Others than the owner may still get in.
        Ok(list) if !list.is_empty() => Ok((Looked::Fine, list)),
        _ => {
            count.fail(refused);
            Ok((Looked::Failed, vec![]))
        }
    }
}

/// `counts` is false for what is counted as failed already.
async fn set(fs: &dyn FileSystem, e: &FileEntry, mode: u32, kept: u32, count: &Count<'_>, counts: bool) -> Result<()> {
    if !count.goes_on() {
        return Ok(());
    }
    if kept != 0 && e.permissions.is_none() {
        count.fail(HopError::remote(format!("The server doesn’t say who can run {}, so Hop can’t leave that as it is.", e.path)));
        return Ok(());
    }
    match fs.set_attrs(&e.path, Some(with_own_bits(e, mode, kept)), None).await {
        Err(e) if e.is_connection_lost() => return Err(e),
        Err(e) if counts => count.fail(e),
        Ok(()) if counts => drop(count.done.fetch_add(1, Ordering::Relaxed)),
        _ => {}
    }
    Ok(())
}

/// `mode`, with the special bits and those in `kept` as the item has them.
fn with_own_bits(e: &FileEntry, mode: u32, kept: u32) -> u32 {
    let own = 0o7000 | kept;
    e.permissions.unwrap_or(0) & own | mode & BITS & !kept
}
