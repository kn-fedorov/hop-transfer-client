//! Commands on the files of one open connection.

use std::collections::HashSet;
use std::sync::Arc;

use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, Resume};
use crate::domain::local_disk::LocalDisk;
use crate::domain::{naming, path};

#[derive(Clone)]
pub struct FileCommands {
    pub fs: Arc<dyn FileSystem>,
    pub disk: Arc<dyn LocalDisk>,
}

impl FileCommands {
    /// Returns the new folder's path.
    pub async fn create_folder(&self, parent: &str, name: &str) -> Result<String> {
        path::validate_name(name)?;
        let p = path::join(parent, name);
        self.fs.mkdir(&p).await?;
        Ok(p)
    }

    pub async fn rename(&self, entry: &FileEntry, new_name: &str) -> Result<()> {
        path::validate_name(new_name)?;
        let to = path::join(&path::parent(&entry.path), new_name);
        self.fs.rename(&entry.path, &to).await
    }

    /// Permanently deletes files and folders (folders with their contents).
    pub async fn delete(&self, entries: &[FileEntry]) -> Result<()> {
        // Folders one after another: each is already deleted several files at a time.
        let (folders, files): (Vec<_>, Vec<_>) = entries.iter().partition(|e| e.is_dir && !e.is_symlink);
        at_once(self.fs.parallel(), files.into_iter().map(|e| self.fs.remove_recursive(e)).collect()).await?;
        for e in folders {
            self.fs.remove_recursive(e).await?;
        }
        Ok(())
    }

    pub async fn set_permissions(&self, entry: &FileEntry, mode: u32) -> Result<()> {
        self.fs.set_attrs(&entry.path, Some(mode), None).await
    }

    /// Makes a copy next to the original, named like "index 2.html". Files only. Returns its path.
    pub async fn duplicate(&self, entry: &FileEntry) -> Result<String> {
        if entry.is_dir {
            return Err(HopError::local("Folders can't be duplicated yet."));
        }
        let dir = path::parent(&entry.path);
        let names: HashSet<String> = self.fs.list(&dir).await?.into_iter().map(|e| e.name).collect();
        let to = path::join(&dir, &naming::keep_both_name(&entry.name, &|c| names.contains(c)));
        // Through a temporary local copy, so it works the same on every protocol.
        let tmp = self.disk.temp_path();
        self.fs.download(&entry.path, &tmp, &mut Resume::default(), &|_: u64| true).await?;
        let result = self.fs.upload(&tmp, &to, &mut Resume::default(), &|_: u64| true).await;
        let _ = self.disk.remove_file(&tmp);
        result?;
        if let Some(m) = entry.permissions {
            let _ = self.fs.set_attrs(&to, Some(m), None).await;
        }
        Ok(to)
    }

    pub async fn close(&self) {
        self.fs.close().await;
    }
}
