//! Commands on the files of one open connection.

use std::collections::HashSet;
use std::sync::Arc;

use super::copies::{copy_attrs, share_too};
use super::permissions::{self, PermissionReport, PermissionWatcher, PermissionsInside};
use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, PutBack, Resume, DEEPEST};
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
        self.must_be_free(&to).await?;
        self.fs.rename(&entry.path, &to).await?;
        Ok(to)
    }

    async fn must_be_free(&self, to: &str) -> Result<()> {
        // Not every server minds replacing a file, and not every one lists all it has: ask both ways.
        let name = path::file_name(to);
        if self.fs.list(&path::parent(to)).await?.iter().any(|e| e.name == name) {
            return Err(path::taken(to));
        }
        match self.fs.stat(to).await {
            Ok(_) => Err(path::taken(to)),
            Err(e) if e.may_pass() => Err(e),
            Err(_) => Ok(()),
        }
    }

    /// Undoes moves and renames, in this order: the latest one first. Looks at all of them before
    /// it touches any: each must be as Hop left it, and its old place free, or become free on the
    /// way. Of a folder only that it is there: what is in it comes along.
    pub async fn put_back(&self, items: &[PutBack]) -> Result<()> {
        for i in items {
            path::validate_name(&path::file_name(&i.to))?;
            self.as_left(&i.left).await?;
            if !items.iter().any(|other| other.left.path == i.to) {
                self.must_be_free(&i.to).await?;
            }
        }
        for (done, i) in items.iter().enumerate() {
            let result = match self.must_be_free(&i.to).await {
                Ok(()) => self.fs.rename(&i.left.path, &i.to).await,
                Err(e) => Err(e),
            };
            match result {
                // The rest stays where it is, which has to be said.
                Err(e) if done > 0 && !e.is_connection_lost() => {
                    return Err(HopError::remote(format!("Only {done} of {} went back. {e}", items.len())));
                }
                result => result?,
            }
        }
        Ok(())
    }

    /// Deletes a file or folder Hop has just made, but only while it is still empty and as Hop
    /// left it. Never deletes what is in a folder.
    pub async fn remove_untouched(&self, made: &FileEntry) -> Result<()> {
        let now = self.as_left(made).await?;
        if now.permissions != made.permissions {
            return Err(changed(made));
        }
        if !now.is_dir {
            return if now.size == 0 { self.fs.remove_file(&now.path).await } else { Err(changed(made)) };
        }
        if !self.fs.list(&made.path).await?.is_empty() {
            return Err(HopError::remote(format!("“{}” isn’t empty any more.", made.name)));
        }
        self.fs.remove_dir(&made.path).await
    }

    async fn as_left(&self, left: &FileEntry) -> Result<FileEntry> {
        let now = match self.fs.stat(&left.path).await {
            Ok(now) => now,
            Err(e) if e.may_pass() => return Err(e),
            Err(_) => return Err(HopError::remote(format!("“{}” isn’t there any more.", left.name))),
        };
        let same = now.is_dir == left.is_dir && (now.is_dir || (now.size, now.modified) == (left.size, left.modified));
        if same { Ok(now) } else { Err(changed(left)) }
    }

    /// The item and everything in it, to compare a copy with its original before that is
    /// deleted. Fails rather than leave something out.
    pub async fn contents(&self, entry: &FileEntry) -> Result<Vec<FileEntry>> {
        let mut all = vec![if entry.is_symlink { entry.clone() } else { self.fs.stat(&entry.path).await? }];
        let mut level: Vec<String> = all.iter().filter(|e| e.is_dir && !e.is_symlink).map(|e| e.path.clone()).collect();
        for _ in 0..=DEEPEST {
            if level.is_empty() {
                all.sort_by(|a, b| a.path.cmp(&b.path));
                return Ok(all);
            }
            let lists = at_once(self.fs.parallel(), level.iter().map(|f| self.fs.list(f)).collect()).await?;
            level.clear();
            for e in lists.into_iter().flatten() {
                path::validate_name(&e.name)?;
                if e.is_dir && !e.is_symlink {
                    level.push(e.path.clone());
                }
                all.push(e);
            }
        }
        Err(HopError::remote(format!("{} has too many folders inside each other.", entry.path)))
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

fn changed(e: &FileEntry) -> HopError {
    HopError::remote(format!("“{}” was changed since.", e.name))
}
