//! Transfers: what they report, what the user can decide, and the rules they follow.

use std::time::Duration;

use super::file::FileEntry;
use super::naming::skip_matches;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TransferDirection {
    Upload,
    Download,
    /// From one place on the server to another.
    Move,
    /// A copy on the same server, next to the original or in another folder.
    Duplicate,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TransferState {
    Queued,
    Running,
    /// Stopped by the user; picks up where it was on resume.
    Paused,
    /// The network or the server is away; carries on by itself. `message` says why, for display.
    Waiting { message: String },
    Done,
    Failed { message: String },
    Cancelled,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TransferUpdate {
    pub id: u64,
    pub name: String,
    /// The folder the item is going to: a local one for downloads, else one on the server.
    pub destination: String,
    /// The server's host name, for display.
    pub host: String,
    pub direction: TransferDirection,
    pub state: TransferState,
    pub bytes_done: u64,
    pub bytes_total: u64,
    pub files_done: u64,
    pub files_total: u64,
    pub bytes_per_second: f64,
    /// The file being copied right now, relative to the item; empty before the first one.
    pub current_file: String,
    /// The next few files after it, for the per-file list in the UI.
    pub next_files: Vec<String>,
    /// False once something was left out or got another name, because of a clash or a rule.
    pub whole: bool,
}

/// What to do when the destination already has a file with the same name.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictPolicy {
    Ask,
    Replace,
    Skip,
    KeepBoth,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictAction {
    Replace,
    Skip,
    KeepBoth,
}

/// One clash between a file being copied and one already at the destination.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TransferConflict {
    pub transfer_id: u64,
    pub name: String,
    pub direction: TransferDirection,
    pub source_size: u64,
    pub source_modified: Option<i64>,
    pub target_size: u64,
    pub target_modified: Option<i64>,
    /// How many clashes this transfer has found so far, this one included.
    pub count: u64,
    /// The source is an edited copy of the target, which changed since it was opened. The
    /// answers are then `Replace` and `Skip`; anything but `Replace` leaves the target alone.
    pub changed_since_opened: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ConflictReply {
    pub action: ConflictAction,
    /// Use the same answer for the rest of this transfer's clashes.
    pub apply_to_all: bool,
}

/// Settings every transfer follows.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TransferOptions {
    pub conflict: ConflictPolicy,
    /// Names never copied, as glob patterns: `*.log`, `.DS_Store`, `node_modules/` (folders end in `/`).
    pub skip: Vec<String>,
    /// Copies keep the original file's modification date.
    pub keep_dates: bool,
    /// Bytes per second for all uploads together; 0 for no limit.
    pub upload_limit: u64,
    /// Bytes per second for all downloads together; 0 for no limit.
    pub download_limit: u64,
    /// Permissions for uploaded files and created folders, unless a rule below matches.
    pub file_mode: Option<u32>,
    pub dir_mode: Option<u32>,
    /// The first rule whose pattern matches an uploaded file's name sets its permissions.
    pub mode_rules: Vec<ModeRule>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModeRule {
    pub patterns: Vec<String>,
    pub mode: u32,
}

impl Default for TransferOptions {
    fn default() -> Self {
        TransferOptions {
            conflict: ConflictPolicy::Ask,
            skip: vec![],
            keep_dates: true,
            upload_limit: 0,
            download_limit: 0,
            file_mode: None,
            dir_mode: None,
            mode_rules: vec![],
        }
    }
}

impl TransferOptions {
    /// Permissions for an uploaded file: the first matching rule, else the general setting.
    pub fn mode_for(&self, name: &str) -> Option<u32> {
        self.mode_rules.iter().find(|r| skip_matches(&r.patterns, name, false)).map(|r| r.mode).or(self.file_mode)
    }

    pub fn skips(&self, name: &str, is_dir: bool) -> bool {
        skip_matches(&self.skip, name, is_dir)
    }
}

impl ConflictPolicy {
    /// The answer this policy gives by itself, or None when the user has to be asked.
    pub fn action(self) -> Option<ConflictAction> {
        match self {
            ConflictPolicy::Ask => None,
            ConflictPolicy::Replace => Some(ConflictAction::Replace),
            ConflictPolicy::Skip => Some(ConflictAction::Skip),
            ConflictPolicy::KeepBoth => Some(ConflictAction::KeepBoth),
        }
    }
}

/// How long to wait before the next try after losing the connection, or None to give up.
/// Transfers that got somewhere get more patience.
pub fn retry_wait(tries: usize, got_somewhere: bool) -> Option<Duration> {
    let waits: &[u64] = if got_somewhere { &[0, 2, 5, 10, 20, 30, 30, 60, 60] } else { &[0, 2, 5] };
    waits.get(tries).map(|s| Duration::from_secs(*s))
}

/// Told how transfers are going, and asked about clashes.
#[uniffi::export(with_foreign)]
pub trait TransferObserver: Send + Sync {
    fn on_update(&self, update: TransferUpdate);
    /// An edited file is on the server, and this is what it looks like there now. Comes before
    /// the transfer's last update; an edited file that was left out never gets one. The same
    /// for a finished duplicate.
    fn on_saved(&self, transfer_id: u64, file: FileEntry);
    /// Called from a worker thread when `ConflictPolicy::Ask` meets a clash; may block until answered.
    fn on_conflict(&self, conflict: TransferConflict) -> ConflictReply;
    /// Asks whether to go on with a move although `file`'s access list gets lost, for the reason
    /// in `message`. The answer holds for the whole transfer. Called and may block as above.
    fn on_access_lost(&self, transfer_id: u64, file: String, message: String) -> bool;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rules_set_permissions_before_the_general_setting() {
        let o = TransferOptions {
            file_mode: Some(0o644),
            mode_rules: vec![ModeRule { patterns: vec!["*.sh".into()], mode: 0o755 }],
            ..Default::default()
        };
        assert_eq!(o.mode_for("run.sh"), Some(0o755));
        assert_eq!(o.mode_for("a.txt"), Some(0o644));
    }

    #[test]
    fn keeps_trying_longer_once_something_is_across() {
        let total = |got| (0..).map_while(|n| retry_wait(n, got)).map(|d| d.as_secs()).sum::<u64>();
        assert_eq!((total(false), total(true)), (7, 217));
    }
}
