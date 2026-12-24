//! The hidden files unfinished downloads are written to.

use std::hash::{Hash, Hasher};
use std::io::{Seek, SeekFrom};
use std::path::{Path, PathBuf};

use crate::domain::error::{HopError, Result};
use crate::domain::file::Resume;

/// Hidden name a download is written to before being moved into place, so an
/// interrupted transfer never leaves a truncated file under the real name.
pub(crate) fn partial_path(dest: &Path) -> PathBuf {
    let name = dest.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    // File systems allow 255 bytes; the ending must not take a long name over that.
    let mut cut = name.len().min(200);
    while !name.is_char_boundary(cut) {
        cut -= 1;
    }
    // Names that only a server tells apart ("A" and "a") still get a file each.
    let mut hash = std::hash::DefaultHasher::new();
    dest.hash(&mut hash);
    dest.with_file_name(format!(".{}.{:08x}.hoppart", &name[..cut], hash.finish() as u32))
}

/// Identifies one version of a local file by size and modification time.
pub(crate) fn local_stamp(meta: &std::fs::Metadata) -> Option<String> {
    let t = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
    Some(format!("{}@{}", meta.len(), t.as_nanos()))
}

/// Bytes of an earlier attempt still on disk. Downloads write in order, so the
/// file is always a clean prefix.
pub(crate) async fn partial_len(dest: &Path) -> u64 {
    tokio::fs::metadata(partial_path(dest)).await.map(|m| m.len()).unwrap_or(0)
}

/// Opens the hidden partial file, keeping its first `offset` bytes. Held locked, so two
/// downloads of one file can't write over each other.
pub(crate) async fn open_partial(dest: &Path, offset: u64, resume: &mut Resume) -> Result<tokio::fs::File> {
    let partial = partial_path(dest);
    let path = partial.clone();
    let opened = tokio::task::spawn_blocking(move || {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(offset == 0).truncate(false);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::custom_flags(&mut options, libc::O_NOFOLLOW);
        let mut f = options.open(&path)?;
        if matches!(f.try_lock(), Err(std::fs::TryLockError::WouldBlock)) {
            return Err(HopError::local("This file is already being downloaded to the same place."));
        }
        f.set_len(offset)?;
        f.seek(SeekFrom::Start(offset))?;
        Ok(f)
    });
    let f = opened.await.map_err(HopError::local)??;
    // Known from here on, so stopping at any moment can clean it up.
    resume.partial = Some(partial);
    Ok(tokio::fs::File::from_std(f))
}

/// Marks a file as downloaded, so macOS checks programs and scripts before opening them.
#[cfg(target_os = "macos")]
fn quarantine(path: &Path) {
    use std::os::unix::ffi::OsStrExt;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let value = format!("0081;{now:08x};Hop;");
    let Ok(path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return };
    // SAFETY: both strings end in a zero byte, and `value` is valid for the length given.
    // Failing is fine: not every disk can store the mark.
    unsafe {
        libc::setxattr(path.as_ptr(), c"com.apple.quarantine".as_ptr(), value.as_ptr().cast(), value.len(), 0, 0);
    }
}

#[cfg(not(target_os = "macos"))]
fn quarantine(_: &Path) {}

/// Notes where a download is written, before its first byte, so it can be carried on
/// (or cleaned up) however it ends. Then `Resume::reached` says how far it is.
pub(crate) fn begin_partial(dest: &Path, start: u64, stamp: &Option<String>, resume: &mut Resume) {
    resume.skipped(start);
    resume.save(stamp.clone(), start);
    resume.partial = Some(partial_path(dest));
}

/// Moves a complete download into place. After a lost connection keeps what
/// arrived for the next try; after anything else removes it.
pub(crate) async fn finish_partial(
    mut result: Result<()>,
    mut out: tokio::fs::File,
    dest: &Path,
    stamp: Option<String>,
    resume: &mut Resume,
) -> Result<()> {
    use tokio::io::AsyncWriteExt;
    let partial = partial_path(dest);
    let flushed = out.flush().await;
    drop(out);
    if result.is_ok() {
        result = match flushed {
            Ok(()) => {
                quarantine(&partial);
                tokio::fs::rename(&partial, dest).await.map_err(Into::into)
            }
            Err(e) => Err(e.into()),
        };
    } else if flushed.is_ok() && stamp.is_some() && matches!(&result, Err(e) if e.may_pass()) {
        let have = partial_len(dest).await;
        resume.save(stamp, have);
        resume.partial = Some(partial);
        return result;
    }
    if result.is_err() {
        let _ = tokio::fs::remove_file(&partial).await;
    }
    resume.clear();
    result
}

#[cfg(all(test, target_os = "macos"))]
mod fault_tests {
    use super::*;

    #[tokio::test]
    async fn downloads_are_marked_and_never_written_through_a_link() {
        let dir = tempfile::tempdir().unwrap();
        let (dest, victim) = (dir.path().join("x".repeat(250)), dir.path().join("victim"));
        std::fs::write(&victim, "precious").unwrap();
        std::os::unix::fs::symlink(&victim, partial_path(&dest)).unwrap();
        let mut resume = Resume::default();
        assert!(open_partial(&dest, 0, &mut resume).await.is_err());
        assert_eq!(std::fs::read(&victim).unwrap(), b"precious");
        std::fs::remove_file(partial_path(&dest)).unwrap();

        let out = open_partial(&dest, 0, &mut resume).await.unwrap();
        let twice = open_partial(&dest, 0, &mut Resume::default()).await;
        assert!(twice.unwrap_err().to_string().contains("already being downloaded"));
        finish_partial(Ok(()), out, &dest, None, &mut resume).await.unwrap();
        let mark = std::process::Command::new("/usr/bin/xattr").arg("-p").arg("com.apple.quarantine").arg(&dest).output().unwrap();
        assert!(String::from_utf8_lossy(&mark.stdout).contains(";Hop;"), "{mark:?}");
    }
}
