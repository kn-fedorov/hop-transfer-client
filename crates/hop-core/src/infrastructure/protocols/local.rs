use std::path::Path;
use std::time::UNIX_EPOCH;

use async_trait::async_trait;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileSystem, Progress, Resume};
use crate::infrastructure::partial::partial_path;
use crate::domain::file::FileEntry;

/// This machine's disk, behind the same interface as remote servers.
pub struct LocalFs {
    home: String,
}

impl LocalFs {
    pub fn new(start: Option<String>) -> Self {
        let home = start
            .filter(|s| !s.is_empty())
            .or_else(|| dirs::home_dir().map(|p| p.to_string_lossy().into_owned()))
            .unwrap_or_else(|| "/".into());
        LocalFs { home }
    }

    fn entry(path: &Path) -> std::io::Result<FileEntry> {
        let link_meta = std::fs::symlink_metadata(path)?;
        let is_symlink = link_meta.file_type().is_symlink();
        // Follow links so links to folders browse like folders.
        let meta = if is_symlink { std::fs::metadata(path).unwrap_or(link_meta) } else { link_meta };
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "/".into());
        #[cfg(unix)]
        let permissions = {
            use std::os::unix::fs::PermissionsExt;
            Some(meta.permissions().mode() & 0o7777)
        };
        #[cfg(not(unix))]
        let permissions = None;
        Ok(FileEntry {
            name,
            path: path.to_string_lossy().into_owned(),
            is_dir: meta.is_dir(),
            is_symlink,
            size: if meta.is_dir() { 0 } else { meta.len() },
            modified: meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs() as i64),
            permissions,
        })
    }

    async fn copy(src: &Path, dest: &Path, progress: Progress<'_>) -> Result<()> {
        let partial = partial_path(dest);
        let result = async {
            let mut input = tokio::fs::File::open(src).await?;
            let mut output = tokio::fs::File::create(&partial).await?;
            let mut buf = vec![0u8; 1 << 20];
            loop {
                let n = input.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                output.write_all(&buf[..n]).await?;
                if !progress.moved(n as u64).await {
                    return Err(HopError::Cancelled);
                }
            }
            output.flush().await?;
            tokio::fs::rename(&partial, dest).await?;
            Ok(())
        }
        .await;
        if result.is_err() {
            let _ = tokio::fs::remove_file(&partial).await;
        }
        result
    }
}

fn io_err(context: &str, e: std::io::Error) -> HopError {
    HopError::local(format!("{context}: {e}"))
}

#[async_trait]
impl FileSystem for LocalFs {
    fn home(&self) -> String { self.home.clone() }
    fn is_local(&self) -> bool { true }
    fn parallel(&self) -> usize { 8 }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>> {
        let path = path.to_string();
        tokio::task::spawn_blocking(move || {
            let rd = std::fs::read_dir(&path).map_err(|e| io_err(&format!("Cannot open {path}"), e))?;
            Ok(rd.filter_map(|e| e.ok()).filter_map(|e| Self::entry(&e.path()).ok()).collect())
        })
        .await
        .map_err(HopError::local)?
    }

    async fn stat(&self, path: &str) -> Result<FileEntry> {
        Self::entry(Path::new(path)).map_err(|e| io_err(&format!("Cannot read {path}"), e))
    }

    async fn mkdir(&self, path: &str) -> Result<()> {
        tokio::fs::create_dir(path).await.map_err(|e| io_err(&format!("Cannot create {path}"), e))
    }

    async fn remove_file(&self, path: &str) -> Result<()> {
        tokio::fs::remove_file(path).await.map_err(|e| io_err(&format!("Cannot delete {path}"), e))
    }

    async fn remove_dir(&self, path: &str) -> Result<()> {
        tokio::fs::remove_dir(path).await.map_err(|e| io_err(&format!("Cannot delete {path}"), e))
    }

    async fn set_attrs(&self, path: &str, permissions: Option<u32>, modified: Option<i64>) -> Result<()> {
        use std::os::unix::fs::PermissionsExt;
        let p = path.to_string();
        tokio::task::spawn_blocking(move || {
            if let Some(mode) = permissions {
                std::fs::set_permissions(&p, std::fs::Permissions::from_mode(mode & 0o7777))?;
            }
            if let Some(m) = modified {
                let t = std::time::UNIX_EPOCH + std::time::Duration::from_secs(m.max(0) as u64);
                std::fs::File::options().write(true).open(&p)?.set_modified(t)?;
            }
            Ok::<_, std::io::Error>(())
        })
        .await
        .map_err(HopError::local)?
        .map_err(|e| io_err(&format!("Cannot change {path}"), e))
    }

    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        if tokio::fs::try_exists(to).await.unwrap_or(false) {
            return Err(HopError::local(format!("{to} already exists.")));
        }
        tokio::fs::rename(from, to).await.map_err(|e| io_err(&format!("Cannot rename {from}"), e))
    }

    async fn download(&self, path: &str, dest: &Path, _resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        Self::copy(Path::new(path), dest, progress).await
    }

    async fn upload(&self, src: &Path, path: &str, _resume: &mut Resume, progress: Progress<'_>) -> Result<()> {
        Self::copy(src, Path::new(path), progress).await
    }
}
