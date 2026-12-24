//! Downloads a file or folder.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::lanes::Lanes;
use super::tracker::Tracker;
use crate::domain::error::Result;
use crate::domain::file::{walk, FileEntry, FileSystem, FileVersion};
use crate::domain::path;

pub async fn run(lanes: &Lanes<'_>, entry: &FileEntry, local_dir: &Path, t: &Arc<Tracker>) -> Result<()> {
    path::validate_name(&entry.name)?;
    let mut files: Vec<(FileEntry, PathBuf)> = Vec::new();
    let mut dirs: Vec<PathBuf> = Vec::new();
    if !entry.is_dir {
        files.push((entry.clone(), local_dir.join(&entry.name)));
    } else {
        // List the whole folder first so progress has a real total.
        for folder in walk(lanes.fs.as_ref(), &entry.path, &|e| !t.options.skips(&e.name, e.is_dir)).await? {
            let local = folder.rel.split('/').filter(|p| !p.is_empty()).fold(local_dir.join(&entry.name), |dir, p| dir.join(p));
            files.extend(folder.entries.into_iter().filter(|e| !e.is_dir).map(|e| {
                let target = local.join(&e.name);
                (e, target)
            }));
            dirs.push(local);
        }
    }
    t.set_totals(files.iter().map(|f| f.0.size).sum(), files.len());
    for d in &dirs {
        t.disk.create_dirs(d)?;
    }
    t.set_names(files.iter().map(|(_, l)| l.strip_prefix(local_dir).unwrap_or(l).to_string_lossy().into_owned()).collect());
    lanes.each(files.len(), t, &|fs, i| {
        let (remote, local) = &files[i];
        Box::pin(async move { one(fs.as_ref(), remote, local, i, t).await })
    })
    .await
}

async fn one(fs: &dyn FileSystem, remote: &FileEntry, local: &Path, index: usize, t: &Arc<Tracker>) -> Result<()> {
    let key = local.to_string_lossy().into_owned();
    let version = FileVersion::from(remote);
    let target = match t.settled(&key) {
        Some(target) => target,
        None => {
            let dir = local.parent().unwrap_or(local);
            let with_name = |n: &str| dir.join(n).to_string_lossy().into_owned();
            t.place(&key, &remote.name, version, || t.disk.version(local), &|n| !t.disk.exists(&dir.join(n)), &with_name).await
        }
    };
    let Some(target) = target else {
        t.leave_out(remote.size);
        return Ok(());
    };
    let target = Path::new(&target);
    if t.has_done(&key, version) && t.disk.exists(target) {
        t.count_done(version);
        return Ok(());
    }
    let _moving = t.moving(index);
    t.fetch(fs, &key, &remote.path, remote.size, target).await?;
    if let Some(m) = remote.modified.filter(|_| t.options.keep_dates) {
        let _ = t.disk.set_modified(target, m);
    }
    t.file_done(&key, version);
    Ok(())
}
