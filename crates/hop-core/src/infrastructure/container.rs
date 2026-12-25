//! Hop's container: the one folder with everything it keeps for its user.
//!
//! Every file in there is read by [`read`] and written by [`write`], and by nothing else.
//! That makes this the place to encrypt it later: `write` would seal the bytes with a key
//! from the Keychain and put a mark in front, and `read` would open what has the mark and
//! pass on what hasn't. Nobody else would notice, and older files would still open.
//!
//! Not in the container: passwords and the passcode, which are in the Keychain, and copies
//! of files opened in other programs, which those programs have to be able to read.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use super::support_dir::{ensure_private, write_private};
use crate::domain::app_data::{AppData, DataKind};
use crate::domain::error::Result;

pub fn read(path: &Path) -> std::io::Result<Vec<u8>> {
    std::fs::read(path)
}

/// Like [`read`], with None when there is no such file.
pub fn find(path: &Path) -> std::io::Result<Option<Vec<u8>>> {
    match read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// Replaces the whole file in one step; only its owner can read it. Makes the folder too.
pub fn write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(folder) = path.parent() {
        ensure_private(folder);
    }
    write_private(path, bytes)
}

/// Fine with a file that isn't there.
pub fn remove(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// What the app itself keeps, one file for each kind.
pub struct AppDataFiles {
    pub folder: PathBuf,
}

impl AppDataFiles {
    fn path(&self, kind: DataKind) -> PathBuf {
        self.folder.join(match kind {
            DataKind::Tags => "tags.json",
            DataKind::Rules => "rules.json",
            DataKind::Folders => "folders.json",
            DataKind::Opened => "opened.json",
        })
    }
}

impl AppData for AppDataFiles {
    fn get(&self, kind: DataKind) -> Result<Option<Vec<u8>>> {
        Ok(find(&self.path(kind))?)
    }

    fn put(&self, kind: DataKind, data: &[u8]) -> Result<()> {
        Ok(write(&self.path(kind), data)?)
    }

    fn remove_all(&self) -> Result<()> {
        for kind in DataKind::ALL {
            remove(&self.path(kind))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_each_kind_apart() {
        let dir = tempfile::tempdir().unwrap();
        let data = AppDataFiles { folder: dir.path().join("Hop") };
        assert_eq!(data.get(DataKind::Tags).unwrap(), None);
        for (i, kind) in DataKind::ALL.into_iter().enumerate() {
            data.put(kind, &[i as u8]).unwrap();
        }
        for (i, kind) in DataKind::ALL.into_iter().enumerate() {
            assert_eq!(data.get(kind).unwrap(), Some(vec![i as u8]));
        }
        data.remove_all().unwrap();
        data.remove_all().unwrap();
        assert_eq!(std::fs::read_dir(&data.folder).unwrap().count(), 0);
    }
}
