//! What it takes to move the data of Drift, as this app was called before, to Hop.

use super::error::{HopError, Result};

/// What came of moving it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MoveOutcome {
    /// There was nothing to move, or Hop has data of its own, which always wins.
    Nothing,
    Moved,
    /// Drift is open and could still change its data, so nothing was moved.
    DriftIsRunning,
}

/// How far a move got, as the folders tell it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MoveStage {
    /// No move has begun. Says whose folder holds something.
    NotBegun { drift: bool, hop: bool },
    /// Stopped while copying. All of Drift's data is still in place, and is what counts.
    Copying,
    /// The folder is Hop's, and so is everything else. Only the tidying up may be left.
    Moved,
}

/// The folders with the app's files, under the old name and the new one.
pub trait DataFolders: Send + Sync {
    fn stage(&self) -> Result<MoveStage>;

    /// Leaves a mark in Drift's folder. It goes along when the folder is renamed.
    fn begin(&self) -> Result<()>;
    /// Writes copies of the lists that name files in Drift's folder, with their new places.
    fn prepare_paths(&self) -> Result<()>;
    /// The one step that turns Drift's data into Hop's.
    fn rename(&self) -> Result<()>;
    /// Puts the prepared lists in place, and makes sure that all of it is on the disk.
    fn settle(&self) -> Result<()>;
    /// Brings along the copies of opened files.
    fn move_opened_files(&self) -> Result<()>;
    /// Takes the mark away.
    fn finish(&self) -> Result<()>;
}

/// The items one app keeps in the vault for one purpose, as they are.
pub trait SecretItems: Send + Sync {
    /// Reads no secrets.
    fn names(&self) -> Result<Vec<String>>;
    fn get(&self, name: &str) -> Result<Option<String>>;
    fn put(&self, name: &str, secret: &str) -> Result<()>;
    fn remove(&self, name: &str) -> Result<()>;

    /// Looks again afterwards, as deleting doesn't report a refusal.
    fn remove_all(&self) -> Result<()> {
        for name in self.names()? {
            self.remove(&name)?;
        }
        if self.names()?.is_empty() { Ok(()) } else { Err(HopError::local("The Keychain kept some of Drift's items.")) }
    }
}

/// Drift itself and its settings, which only the system's own functions can reach.
#[uniffi::export(with_foreign)]
pub trait DriftSettings: Send + Sync {
    fn drift_is_running(&self) -> bool;
    fn drift_has_any(&self) -> bool;
    fn hop_has_any(&self) -> bool;

    /// Writes Drift's settings under Hop's name and reads them back. False when that failed.
    fn copy(&self) -> bool;
    /// False when some are still there.
    fn remove_drifts(&self) -> bool;
}

/// Drift data that was never moved, because Hop had its own.
pub trait DriftLeftovers: Send + Sync {
    /// Removes what Drift saved, by the same rules as a reset. Fine when there is none.
    fn remove(&self) -> Result<()>;
}
