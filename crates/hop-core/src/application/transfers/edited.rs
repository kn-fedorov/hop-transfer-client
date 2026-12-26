//! Puts an edited copy back in the place of the server file it came from.

use std::path::Path;
use std::sync::Arc;

use super::tracker::Tracker;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, FileSystem, FileVersion};
use crate::domain::path;

/// `opened` is the server's file as it was when it was opened, or last uploaded.
pub async fn run(fs: &dyn FileSystem, local: &Path, opened: &FileEntry, t: &Arc<Tracker>) -> Result<()> {
    let remote = opened.path.as_str();
    let gone = || HopError::local("The edited copy is no longer on this computer.");
    let version = t.disk.version(local).ok_or_else(gone)?;
    t.set_totals(version.size, 1);
    t.set_names(vec![opened.name.clone()]);
    let there = find(fs, remote).await?;
    if there.as_ref().is_some_and(|e| e.is_dir) {
        return Err(HopError::remote(format!("{remote} is a folder now.")));
    }
    // Settled on an earlier try: then what is there may be the part that made it across.
    if t.settled(remote).is_none() {
        if let Some(now) = &there {
            let now = FileVersion::from(now);
            if now != FileVersion::from(opened) && !t.may_replace_changed(&opened.name, version, now).await {
                t.leave_out(version.size);
                return Ok(());
            }
        }
        t.settle(remote);
    }
    if t.has_done(remote, version) {
        t.count_done(version);
    } else {
        let _moving = t.moving(0);
        if there.is_some() {
            t.send_over(fs, remote, local, version.size, remote).await?;
        } else {
            t.send(fs, remote, local, version.size, remote).await?;
        }
        if fs.supports_attrs() {
            let mode = there.as_ref().and_then(|e| e.permissions).or(opened.permissions);
            let date = version.modified.filter(|_| t.options.keep_dates);
            // Not every server allows this; the copy itself has succeeded.
            if (mode.is_some() || date.is_some()) && fs.set_attrs(remote, mode, date).await.is_err() && mode.is_some() && date.is_some() {
                let _ = fs.set_attrs(remote, mode, None).await;
            }
        }
        t.file_done(remote, version);
    }
    t.saved_as(as_saved(fs, local, opened, version, t).await?);
    Ok(())
}

/// The file on the server, or None when there is no such file. Any doubt is an error, so that
/// nothing is replaced unseen.
async fn find(fs: &dyn FileSystem, remote: &str) -> Result<Option<FileEntry>> {
    let error = match fs.stat(remote).await {
        Ok(e) => return Ok(Some(e)),
        Err(e) if e.may_pass() => return Err(e),
        Err(e) => e,
    };
    let name = path::file_name(remote);
    if fs.list(&path::parent(remote)).await?.iter().any(|e| e.name == name) { Err(error) } else { Ok(None) }
}

async fn as_saved(fs: &dyn FileSystem, local: &Path, opened: &FileEntry, sent: FileVersion, t: &Tracker) -> Result<FileEntry> {
    let now = match fs.stat(&opened.path).await {
        Ok(e) => e,
        Err(e) if e.may_pass() => return Err(e),
        // Unknown, so the next upload asks.
        Err(_) => FileEntry { modified: None, ..opened.clone() },
    };
    // Another size than was sent: someone else got in between, and the next upload has to ask.
    let size = if t.disk.version(local) == Some(sent) { sent.size } else { now.size };
    Ok(FileEntry { size, modified: now.modified, permissions: now.permissions.or(opened.permissions), ..opened.clone() })
}
