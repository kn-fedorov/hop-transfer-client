//! Moves what Drift saved to Hop, the first time Hop opens. Runs before anything else reads data.
//!
//! Everything is copied and checked first. Then one step, renaming the folder, makes it
//! Hop's, and only after that is anything of Drift's removed. So wherever this stops, either
//! Drift's data is whole and the next run starts over, or Hop's is and the next run tidies up.

use std::sync::Arc;

use crate::domain::drift::{DataFolders, DriftSettings, MoveOutcome, MoveStage, SecretItems};
use crate::domain::error::{HopError, Result};

pub struct MoveFromDrift {
    pub folders: Arc<dyn DataFolders>,
    pub settings: Arc<dyn DriftSettings>,
    /// Drift's items, and where they go.
    pub secrets: Vec<(Arc<dyn SecretItems>, Arc<dyn SecretItems>)>,
}

impl MoveFromDrift {
    /// After an error the app must not open: it would look new, and have no passcode.
    pub fn run(&self) -> Result<MoveOutcome> {
        match self.folders.stage()? {
            MoveStage::Moved => return self.settle(),
            MoveStage::NotBegun { hop: true, .. } => return Ok(MoveOutcome::Nothing),
            MoveStage::NotBegun { drift, .. } => {
                let mut old = drift || self.settings.drift_has_any();
                let mut new = self.settings.hop_has_any();
                for (from, to) in &self.secrets {
                    old |= !from.names()?.is_empty();
                    new |= !to.names()?.is_empty();
                }
                if new || !old {
                    return Ok(MoveOutcome::Nothing);
                }
            }
            MoveStage::Copying => {}
        }
        if self.settings.drift_is_running() {
            return Ok(MoveOutcome::DriftIsRunning);
        }
        self.folders.begin()?;
        for (from, to) in &self.secrets {
            copy(&**from, &**to)?;
        }
        if !self.settings.copy() {
            return Err(HopError::local("The settings couldn't be copied."));
        }
        self.folders.prepare_paths()?;
        // Copying can wait for an answer about the Keychain, long enough to open Drift.
        if self.settings.drift_is_running() {
            return Ok(MoveOutcome::DriftIsRunning);
        }
        self.folders.rename()?;
        self.settle()
    }

    fn settle(&self) -> Result<MoveOutcome> {
        self.folders.settle()?;
        // All of it is Hop's now. What can't be tidied up is no reason to stay closed:
        // the mark stays too, so the next launch tries again.
        let _ = self.tidy_up();
        Ok(MoveOutcome::Moved)
    }

    fn tidy_up(&self) -> Result<()> {
        self.folders.move_opened_files()?;
        for (from, _) in &self.secrets {
            from.remove_all()?;
        }
        if !self.settings.remove_drifts() {
            return Err(HopError::local("Drift's settings couldn't be removed."));
        }
        self.folders.finish()
    }
}

/// Makes `to` the same as `from`. What `to` has already is from a copy that was stopped.
fn copy(from: &dyn SecretItems, to: &dyn SecretItems) -> Result<()> {
    let names = from.names()?;
    for old in to.names()?.iter().filter(|n| !names.contains(n)) {
        to.remove(old)?;
    }
    for name in &names {
        let secret = from.get(name)?.ok_or_else(|| HopError::local("The Keychain didn't hand over an item."))?;
        to.put(name, &secret)?;
        if to.get(name)?.as_ref() != Some(&secret) {
            return Err(HopError::local("The Keychain didn't keep an item."));
        }
    }
    Ok(())
}
