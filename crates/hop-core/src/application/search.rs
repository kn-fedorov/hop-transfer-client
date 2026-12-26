//! Looks for names in a folder and in every folder inside it.

use std::collections::VecDeque;

use futures::stream::{FuturesUnordered, StreamExt};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, FileSystem, DEEPEST};
use crate::domain::path;

/// How far a search goes.
#[derive(Debug, Clone, Copy)]
pub struct SearchLimits {
    /// Folders listed at the same time.
    pub at_once: usize,
    pub folders: u64,
    pub results: u64,
}

impl SearchLimits {
    /// A server has others to serve, and the panes use the same connection.
    pub fn of(fs: &dyn FileSystem) -> Self {
        if fs.is_local() {
            Self { at_once: fs.parallel(), folders: 200_000, results: 5_000 }
        } else {
            Self { at_once: fs.parallel().min(3), folders: 10_000, results: 5_000 }
        }
    }
}

/// Is asked about every folder as soon as it has been listed.
#[uniffi::export(with_foreign)]
pub trait SearchWatcher: Send + Sync {
    /// Which of these names are looked for, by their place in the list. The app decides, so that
    /// a search finds what its filter finds.
    fn matching(&self, names: Vec<String>) -> Vec<u32>;
    /// What was found in one more folder, and how many have been looked into. False stops the
    /// search. What is under way at that moment is still finished.
    fn found(&self, items: Vec<FileEntry>, folders: u64) -> bool;
}

/// Why a search ended with folders left.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum SearchEnd {
    Stopped,
    TooManyFolders,
    TooManyResults,
}

#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct SearchReport {
    /// Folders looked into.
    pub folders: u64,
    /// Folders that couldn't be read, and why the first one couldn't.
    pub unread: u64,
    pub reason: Option<String>,
    /// Nil when it got to every folder.
    pub end: Option<SearchEnd>,
}

/// The nearest folders come first. Links can be found but are never followed. Fails when the
/// folder itself can't be read or the connection is lost; what was found until then still counts.
pub async fn inside(fs: &dyn FileSystem, folder: &str, hidden: bool, limits: SearchLimits, watcher: &dyn SearchWatcher) -> Result<SearchReport> {
    let mut report = SearchReport::default();
    let mut waiting = VecDeque::from([(folder.to_string(), 0)]);
    let mut listing = FuturesUnordered::new();
    let (mut asked, mut results) = (0, 0);
    loop {
        while report.end.is_none() && listing.len() < limits.at_once.max(1) {
            let Some((path, depth)) = waiting.pop_front() else { break };
            if asked == limits.folders {
                report.end = Some(SearchEnd::TooManyFolders);
                break;
            }
            asked += 1;
            listing.push(async move { (fs.list(&path).await, depth) });
        }
        let Some((list, depth)) = listing.next().await else { return Ok(report) };
        let mut list = match list {
            Ok(list) => list,
            Err(e) if e.is_connection_lost() || depth == 0 => return Err(e),
            Err(e) => {
                miss(&mut report, e);
                continue;
            }
        };
        report.folders += 1;
        list.retain(|e| path::validate_name(&e.name).is_ok() && (hidden || !e.name.starts_with('.')));
        for e in list.iter().filter(|e| e.is_dir && !e.is_symlink) {
            if depth == DEEPEST {
                miss(&mut report, HopError::remote(format!("{} has too many folders inside each other.", e.path)));
            } else if (waiting.len() as u64) <= limits.folders {
                waiting.push_back((e.path.clone(), depth + 1));
            }
        }
        let names = list.iter().map(|e| e.name.clone()).collect();
        let mut found: Vec<FileEntry> = watcher.matching(names).into_iter().filter_map(|i| list.get(i as usize).cloned()).collect();
        let room = (limits.results - results) as usize;
        if found.len() > room {
            found.truncate(room);
            report.end.get_or_insert(SearchEnd::TooManyResults);
        }
        results += found.len() as u64;
        // Stopped after the last folder is just done.
        if !watcher.found(found, report.folders) && !(waiting.is_empty() && listing.is_empty()) {
            report.end.get_or_insert(SearchEnd::Stopped);
        }
    }
}

fn miss(report: &mut SearchReport, e: HopError) {
    report.unread += 1;
    report.reason.get_or_insert(e.to_string());
}
