//! This computer's own disk, as transfers and sync see it.

use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use std::time::{Duration, UNIX_EPOCH};

use crate::domain::error::Result;
use crate::domain::file::FileVersion;
use crate::domain::local_disk::{Listing, LocalDisk, LocalTree};
use crate::domain::naming::skip_matches;

pub struct Disk;

/// For short-lived files: a folder only this user can open, under a name nobody can guess.
static TEMP: LazyLock<PathBuf> = LazyLock::new(|| std::env::temp_dir().join(format!("hop-{:032x}", rand::random::<u128>())));

impl LocalDisk for Disk {
    fn tree(&self, root: &Path) -> Result<LocalTree> {
        let meta = std::fs::metadata(root)?;
        if !meta.is_dir() {
            return Ok(LocalTree { dirs: vec![], files: vec![(root.to_path_buf(), meta.len())] });
        }
        let mut dirs = vec![root.to_path_buf()];
        let mut files = Vec::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(&dir)? {
                let entry = entry?;
                let ft = entry.file_type()?;
                let p = entry.path();
                if ft.is_dir() {
                    dirs.push(p.clone());
                    stack.push(p);
                } else if ft.is_file() {
                    files.push((p, entry.metadata()?.len()));
                } else if ft.is_symlink() {
                    // Follow links to files; skip links to folders (avoids cycles).
                    if let Ok(m) = std::fs::metadata(&p) {
                        if m.is_file() {
                            files.push((p, m.len()));
                        }
                    }
                }
            }
        }
        Ok(LocalTree { dirs, files })
    }

    fn listing(&self, root: &Path, skip: &[String]) -> Result<Listing> {
        let mut out = Listing::new();
        let mut stack = vec![(root.to_path_buf(), String::new())];
        while let Some((dir, rel)) = stack.pop() {
            for entry in std::fs::read_dir(&dir)? {
                let entry = entry?;
                let name = entry.file_name().to_string_lossy().into_owned();
                let ft = entry.file_type()?;
                let child = if rel.is_empty() { name.clone() } else { format!("{rel}/{name}") };
                if skip_matches(skip, &name, ft.is_dir()) {
                    continue;
                }
                if ft.is_dir() {
                    stack.push((entry.path(), child));
                } else if ft.is_file() {
                    let m = entry.metadata()?;
                    let modified = m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs() as i64);
                    out.insert(child, FileVersion { size: m.len(), modified });
                }
            }
        }
        Ok(out)
    }

    fn version(&self, path: &Path) -> Option<FileVersion> {
        let size = std::fs::symlink_metadata(path).ok()?.len();
        Some(FileVersion { size, modified: self.modified(path) })
    }

    fn modified(&self, path: &Path) -> Option<i64> {
        std::fs::metadata(path).ok()?.modified().ok()?.duration_since(UNIX_EPOCH).ok().map(|d| d.as_secs() as i64)
    }

    fn exists(&self, path: &Path) -> bool {
        path.exists()
    }

    fn temp_path(&self) -> PathBuf {
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        // Fails when it is there already, which is fine.
        let _ = builder.create(&*TEMP);
        TEMP.join(format!("{:032x}", rand::random::<u128>()))
    }

    fn remove_temp(&self) {
        let _ = std::fs::remove_dir_all(&*TEMP);
    }

    fn create_dirs(&self, path: &Path) -> Result<()> {
        Ok(std::fs::create_dir_all(path)?)
    }

    fn remove_file(&self, path: &Path) -> Result<()> {
        Ok(std::fs::remove_file(path)?)
    }

    fn set_modified(&self, path: &Path, secs: i64) -> Result<()> {
        let when = UNIX_EPOCH + Duration::from_secs(secs.max(0) as u64);
        Ok(std::fs::File::options().write(true).open(path)?.set_modified(when)?)
    }
}
