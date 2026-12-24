//! Drift's files on this Mac. Hop is the same app under a new name: see
//! `application::move_from_drift`.

use std::io::{ErrorKind, Result as IoResult};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::Value;

use super::container::{self, AppDataFiles};
use super::keychain;
use super::known_hosts::KnownHosts;
use super::ssh_keys::SshKeyFolder;
use super::support_dir::{ensure_private, support_dir};
use crate::domain::app_data::AppData;
use crate::domain::drift::{DataFolders, DriftLeftovers, MoveStage, SecretItems};
use crate::domain::error::{HopError, Result};
use crate::domain::host_key::TrustedHosts;
use crate::domain::ssh_key::SshKeyStore;

/// In Drift's folder it says that a move has begun, in Hop's that one isn't tidied up yet.
const MARK: &str = ".moving-to-hop";
/// The lists that can name files in the folder itself, such as a key Drift made.
const WITH_PATHS: [&str; 2] = ["sites.json", "folders.json"];

#[derive(Clone)]
pub struct DriftFolders {
    pub drift: PathBuf,
    pub hop: PathBuf,
    pub drift_caches: PathBuf,
    pub hop_caches: PathBuf,
}

impl DriftFolders {
    /// None when Hop runs on another folder: then Drift's data isn't its to touch.
    pub fn of_this_user() -> Option<Self> {
        if std::env::var_os("HOP_HOME").is_some() {
            return None;
        }
        let (hop, caches) = (support_dir(), dirs::cache_dir()?);
        Some(DriftFolders { drift: hop.with_file_name("Drift"), hop, drift_caches: caches.join("Drift"), hop_caches: caches.join("Hop") })
    }

    /// The same list with new places for the files in Drift's folder. None when it names
    /// none, or is damaged: then it goes along as it is.
    fn with_new_paths(&self, list: &[u8]) -> Option<Vec<u8>> {
        let mut places = vec![(self.drift.clone(), self.hop.clone())];
        if let Some(home) = dirs::home_dir() {
            if let (Ok(old), Ok(new)) = (self.drift.strip_prefix(&home), self.hop.strip_prefix(&home)) {
                places.push((Path::new("~").join(old), Path::new("~").join(new)));
            }
        }
        let places: Vec<(String, String)> =
            places.iter().map(|(a, b)| (a.to_string_lossy().into_owned(), b.to_string_lossy().into_owned())).collect();
        let mut value = serde_json::from_slice(list).ok()?;
        update(&mut value, &places).then(|| serde_json::to_vec_pretty(&value).ok()).flatten()
    }
}

/// Returns whether anything changed.
fn update(value: &mut Value, places: &[(String, String)]) -> bool {
    match value {
        Value::String(text) => {
            let new = places.iter().find_map(|(old, new)| {
                let rest = text.strip_prefix(old.as_str())?;
                (rest.is_empty() || rest.starts_with('/')).then(|| format!("{new}{rest}"))
            });
            let found = new.is_some();
            if let Some(new) = new {
                *text = new;
            }
            found
        }
        Value::Array(all) => all.iter_mut().fold(false, |any, v| update(v, places) | any),
        Value::Object(all) => all.values_mut().fold(false, |any, v| update(v, places) | any),
        _ => false,
    }
}

fn prepared(name: &str) -> String {
    format!(".{name}.for-hop")
}

/// Whether something is there, be it a link that leads nowhere.
fn there(path: &Path) -> IoResult<bool> {
    match std::fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// Whether a folder holds anything but Finder's own notes.
fn holds_something(folder: &Path) -> IoResult<bool> {
    let entries = match std::fs::read_dir(folder) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(false),
        entries => entries?,
    };
    for entry in entries {
        if entry?.file_name() != ".DS_Store" {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Removes a folder with nothing of anyone's in it; leaves any other alone.
fn remove_if_empty(folder: &Path) -> IoResult<()> {
    if there(folder)? && !holds_something(folder)? {
        container::remove(&folder.join(".DS_Store"))?;
        std::fs::remove_dir(folder)?;
    }
    Ok(())
}

impl DataFolders for DriftFolders {
    fn stage(&self) -> Result<MoveStage> {
        if there(&self.hop.join(MARK))? {
            return Ok(MoveStage::Moved);
        }
        let hop = holds_something(&self.hop)?;
        if !hop && there(&self.drift.join(MARK))? {
            return Ok(MoveStage::Copying);
        }
        Ok(MoveStage::NotBegun { drift: holds_something(&self.drift)?, hop })
    }

    fn begin(&self) -> Result<()> {
        // Without a folder there may still be settings or a passcode, so it is made.
        ensure_private(&self.drift);
        Ok(container::write(&self.drift.join(MARK), b"")?)
    }

    fn prepare_paths(&self) -> Result<()> {
        for name in WITH_PATHS {
            let copy = self.drift.join(prepared(name));
            container::remove(&copy)?;
            if let Some(list) = container::find(&self.drift.join(name))?.and_then(|list| self.with_new_paths(&list)) {
                container::write(&copy, &list)?;
            }
        }
        Ok(())
    }

    fn rename(&self) -> Result<()> {
        remove_if_empty(&self.hop)?;
        if there(&self.hop)? {
            return Err(HopError::local("Hop's folder already has something in it."));
        }
        Ok(std::fs::rename(&self.drift, &self.hop)?)
    }

    fn settle(&self) -> Result<()> {
        for name in WITH_PATHS {
            let copy = self.hop.join(prepared(name));
            if there(&copy)? {
                std::fs::rename(&copy, self.hop.join(name))?;
            }
        }
        // Only when the new names are safely on the disk may Drift's items go.
        for folder in [Some(self.hop.as_path()), self.hop.parent()].into_iter().flatten() {
            std::fs::File::open(folder)?.sync_all()?;
        }
        Ok(())
    }

    fn move_opened_files(&self) -> Result<()> {
        if there(&self.drift_caches)? && !there(&self.hop_caches)? {
            std::fs::rename(&self.drift_caches, &self.hop_caches)?;
        }
        Ok(())
    }

    fn finish(&self) -> Result<()> {
        Ok(container::remove(&self.hop.join(MARK))?)
    }
}

/// What a reset takes along besides Hop's own data.
pub struct Leftovers {
    pub folders: Option<DriftFolders>,
    pub secrets: Vec<Arc<dyn SecretItems>>,
}

impl Leftovers {
    pub fn of_this_user() -> Self {
        let folders = DriftFolders::of_this_user();
        let secrets = if folders.is_some() { keychain::drifts_and_hops().into_iter().map(|(old, _)| old).collect() } else { Vec::new() };
        Leftovers { folders, secrets }
    }
}

impl DriftLeftovers for Leftovers {
    fn remove(&self) -> Result<()> {
        for items in &self.secrets {
            items.remove_all()?;
        }
        let Some(folders) = &self.folders else { return Ok(()) };
        let at = |name: &str| folders.drift.join(name);
        SshKeyFolder::new(at("keys")).remove_all()?;
        KnownHosts { primary: at("known_hosts"), extra: Vec::new() }.forget_all()?;
        AppDataFiles { folder: folders.drift.clone() }.remove_all()?;
        for name in WITH_PATHS {
            container::remove(&at(name))?;
            container::remove(&at(&prepared(name)))?;
        }
        container::remove(&at(MARK))?;
        remove_if_empty(&at("keys"))?;
        remove_if_empty(&folders.drift)?;
        match std::fs::symlink_metadata(&folders.drift_caches) {
            Ok(found) if found.is_dir() => std::fs::remove_dir_all(&folders.drift_caches)?,
            // A link is removed, never what it points to.
            _ => container::remove(&folders.drift_caches)?,
        }
        Ok(())
    }
}
