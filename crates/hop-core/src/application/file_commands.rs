//! Commands on the files of one open connection.

use std::collections::HashSet;
use std::sync::Arc;

use super::copies::{copy_attrs, share_too};
use super::permissions::{self, PermissionReport, PermissionWatcher, PermissionsInside};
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

    /// Makes an empty file, never in the place of something else. Returns its path.
    pub async fn create_file(&self, parent: &str, name: &str) -> Result<String> {
        path::validate_name(name)?;
        let p = path::join(parent, name);
        // Servers refuse too, but not all of them say why.
        match self.fs.stat(&p).await {
            Ok(_) => return Err(path::taken(&p)),
            Err(e) if e.may_pass() => return Err(e),
            Err(_) => self.fs.create_file(&p).await?,
        }
        Ok(p)
    }

    pub async fn rename(&self, entry: &FileEntry, new_name: &str) -> Result<()> {
        path::validate_name(new_name)?;
        let to = path::join(&path::parent(&entry.path), new_name);
        self.fs.rename(&entry.path, &to).await
    }

    /// Moves something into another folder on the same server, never over something else.
    /// Returns its new path. Not for what `moves_slowly`.
    pub async fn move_to(&self, entry: &FileEntry, folder: &str) -> Result<String> {
        let name = path::file_name(&entry.path);
        path::validate_name(&name)?;
        let to = path::join(folder, &name);
        path::check_move(&entry.path, &to)?;
        // Not every server minds replacing a file, and not every one lists all it has: ask both ways.
        if self.fs.list(folder).await?.iter().any(|e| e.name == name) {
            return Err(path::taken(&to));
        }
        match self.fs.stat(&to).await {
            Ok(_) => return Err(path::taken(&to)),
            Err(e) if e.may_pass() => return Err(e),
            Err(_) => self.fs.rename(&entry.path, &to).await?,
        }
        Ok(to)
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

    /// Sets the permissions of a folder and everything in it, files apart from folders. Links
    /// aren't followed.
    pub async fn set_permissions_inside(&self, folder: &FileEntry, to: PermissionsInside, watcher: &dyn PermissionWatcher) -> Result<PermissionReport> {
        permissions::set_inside(self.fs.as_ref(), folder, to, watcher).await
    }

    /// Makes a copy next to the original, named like "index 2.html". Returns its path.
    /// For small files: folders, and files worth a progress bar, are for the transfer queue.
    pub async fn duplicate(&self, entry: &FileEntry) -> Result<String> {
        let is_link = entry.is_symlink && self.fs.copies_links();
        if entry.is_dir && !is_link {
            return Err(HopError::local("A folder is duplicated by a transfer."));
        }
        let dir = path::parent(&entry.path);
        let names: HashSet<String> = self.fs.list(&dir).await?.into_iter().map(|e| e.name).collect();
        let to = path::join(&dir, &naming::keep_both_name(&entry.name, &|c| names.contains(c)));
        if is_link {
            self.fs.copy_link(&entry.path, &to).await?;
            return Ok(to);
        }
        if self.fs.stores_objects() {
            let Some(item) = self.fs.stored(&entry.path, false).await?.pop() else {
                return Err(HopError::remote(format!("{}: no such file.", entry.path)));
            };
            self.fs.copy_stored(&item, &to, &mut Resume::default(), &|_: u64| true).await?;
            share_too(self.fs.as_ref(), &entry.path, &to).await?;
            return Ok(to);
        }
        if self.fs.copies_files() {
            self.fs.copy_file(&entry.path, &to, &|_: u64| true).await?;
        } else {
            let tmp = self.disk.temp_path();
            self.fs.download(&entry.path, &tmp, &mut Resume::default(), &|_: u64| true).await?;
            let result = self.fs.upload(&tmp, &to, &mut Resume::default(), &|_: u64| true).await;
            let _ = self.disk.remove_file(&tmp);
            result?;
        }
        copy_attrs(self.fs.as_ref(), entry, &to).await;
        Ok(to)
    }

    pub async fn close(&self) {
        self.fs.close().await;
    }
}
