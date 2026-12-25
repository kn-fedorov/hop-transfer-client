//! What a transfer is, and what it has already got done.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use crate::domain::file::{FileEntry, FileVersion, Resume, Stored};
use crate::domain::path;
use crate::domain::sync::SyncPlan;
use crate::domain::transfer::TransferDirection;

pub enum Job {
    Upload { local: PathBuf, remote_dir: String },
    Download { entry: FileEntry, local_dir: PathBuf },
    Sync { plan: SyncPlan, name: String },
    /// Puts an edited copy back in the place of the server file it came from.
    Edited { local: PathBuf, opened: FileEntry },
    /// Moves or renames by copying, on servers that can't do it otherwise. `to` is the new path.
    Move { entry: FileEntry, to: String },
}

impl Job {
    pub fn name(&self) -> String {
        match self {
            Job::Upload { local, .. } => local.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            Job::Download { entry, .. } => entry.name.clone(),
            Job::Sync { name, .. } => name.clone(),
            Job::Edited { opened, .. } => opened.name.clone(),
            Job::Move { entry, .. } => entry.name.clone(),
        }
    }
    pub fn destination(&self) -> String {
        match self {
            Job::Upload { remote_dir, .. } => remote_dir.clone(),
            Job::Download { local_dir, .. } => local_dir.to_string_lossy().into_owned(),
            Job::Sync { plan, .. } => plan.remote_root.clone(),
            Job::Edited { opened, .. } => path::parent(&opened.path),
            Job::Move { to, .. } => path::parent(to),
        }
    }
    pub fn direction(&self) -> TransferDirection {
        match self {
            Job::Upload { .. } | Job::Edited { .. } => TransferDirection::Upload,
            Job::Download { .. } => TransferDirection::Download,
            Job::Move { .. } => TransferDirection::Move,
            Job::Sync { plan, .. } => {
                if plan.only_changes_this_mac() {
                    TransferDirection::Download
                } else {
                    TransferDirection::Upload
                }
            }
        }
    }
}

/// What a transfer has already got done and decided. Kept when it fails or is
/// stopped, so trying again (by itself or with Retry) carries on from there.
#[derive(Default)]
pub struct JobState {
    /// Finished files, by planned destination.
    pub finished: HashMap<String, FileVersion>,
    /// Where each started file goes once clashes were settled; None to leave it out.
    pub settled: HashMap<String, Option<String>>,
    /// Every place a file has been given, so no two get the same one.
    pub claimed: HashSet<String>,
    /// Copies made on the server, by their path, and what each is a copy of.
    pub copied: HashMap<String, Stored>,
    /// The user agreed to lose access lists.
    pub without_access: bool,
    /// Files cut off partway.
    pub partial: HashMap<String, Resume>,
}

impl JobState {
    /// Grows whenever something more is safely across.
    pub fn saved(&self) -> (usize, u64) {
        (self.finished.len() + self.copied.len(), self.partial.values().map(|r| r.done).sum())
    }

    /// Lets go of downloads that won't be continued. Returns the hidden files to delete.
    pub fn drop_local_partials(&mut self) -> Vec<PathBuf> {
        let mut files = Vec::new();
        self.partial.retain(|_, r| match r.partial.take() {
            Some(p) => {
                files.push(p);
                false
            }
            None => true,
        });
        files
    }

    /// Lets go of uploads whose unfinished parts are still on the server, and returns them.
    pub fn drop_remote_partials(&mut self) -> Vec<Resume> {
        std::mem::take(&mut self.partial).into_values().filter(|r| r.multipart.is_some()).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gives_up_partial_downloads() {
        let mut state = JobState::default();
        let r = Resume { partial: Some("/tmp/.a.hoppart".into()), ..Default::default() };
        state.partial.insert("a".into(), r);
        assert_eq!(state.drop_local_partials(), [PathBuf::from("/tmp/.a.hoppart")]);
        assert!(state.partial.is_empty());
    }
}
