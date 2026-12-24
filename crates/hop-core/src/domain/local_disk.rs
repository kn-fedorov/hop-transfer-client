//! What transfers need from this computer's own disk.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use super::error::Result;
use super::file::FileVersion;

/// Files below a root, by relative path with `/` between parts.
pub type Listing = BTreeMap<String, FileVersion>;

/// Everything an upload has to create and send.
#[derive(Debug, Default)]
pub struct LocalTree {
    /// Parents come before their children.
    pub dirs: Vec<PathBuf>,
    /// Each file with its size.
    pub files: Vec<(PathBuf, u64)>,
}

pub trait LocalDisk: Send + Sync {
    /// The file or folder at `root` and all it contains. Links to folders are left out.
    fn tree(&self, root: &Path) -> Result<LocalTree>;
    /// The files below `root`, leaving out names that match `skip`.
    fn listing(&self, root: &Path, skip: &[String]) -> Result<Listing>;
    /// The size and date of whatever is at `path`, or None when nothing is.
    fn version(&self, path: &Path) -> Option<FileVersion>;
    fn modified(&self, path: &Path) -> Option<i64>;
    fn exists(&self, path: &Path) -> bool;
    /// A new name for a short-lived file.
    fn temp_path(&self) -> PathBuf;

    /// Removes the short-lived files, and the folder they were in.
    fn remove_temp(&self);
    fn create_dirs(&self, path: &Path) -> Result<()>;
    fn remove_file(&self, path: &Path) -> Result<()>;
    fn set_modified(&self, path: &Path, secs: i64) -> Result<()>;
}
