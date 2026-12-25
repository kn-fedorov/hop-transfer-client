//! Uploads a file or folder.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::lanes::Lanes;
use super::tracker::Tracker;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, FileVersion};
use crate::domain::local_disk::LocalTree;
use crate::domain::path;

fn remote_path_for(root: &Path, item: &Path, remote_dir: &str) -> String {
    let base = root.parent().unwrap_or(root);
    let rel = item.strip_prefix(base).unwrap_or(item);
    rel.components().fold(remote_dir.to_string(), |acc, c| path::join(&acc, &c.as_os_str().to_string_lossy()))
}

fn rel_name(root: &Path, item: &Path) -> String {
    let base = root.parent().unwrap_or(root);
    item.strip_prefix(base).unwrap_or(item).to_string_lossy().into_owned()
}

pub async fn run(lanes: &Lanes<'_>, local: &Path, remote_dir: &str, t: &Arc<Tracker>) -> Result<()> {
    let (disk, root) = (t.disk.clone(), local.to_path_buf());
    let LocalTree { dirs, files } = tokio::task::spawn_blocking(move || disk.tree(&root)).await.map_err(HopError::local)??;
    // Leave out skipped names, and everything inside a skipped folder.
    let skipped_dir = |p: &Path| {
        p.strip_prefix(local.parent().unwrap_or(local)).map(|rel| {
            let parts: Vec<_> = rel.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
            parts.iter().enumerate().any(|(i, part)| t.options.skips(part, i + 1 < parts.len()))
        }).unwrap_or(false)
    };
    let dirs: Vec<PathBuf> = dirs.into_iter().filter(|d| {
        let rel = d.strip_prefix(local.parent().unwrap_or(local)).unwrap_or(d);
        !rel.components().any(|c| t.options.skips(&c.as_os_str().to_string_lossy(), true))
    }).collect();
    let files: Vec<(PathBuf, u64)> = files.into_iter().filter(|(f, _)| !skipped_dir(f)).collect();
    t.set_totals(files.iter().map(|f| f.1).sum(), files.len());

    // Create the folders, parents first. In those that already existed, files can clash.
    let fs = lanes.fs.as_ref();
    let mut existing: HashMap<String, HashMap<String, FileEntry>> = HashMap::new();
    let mut by_depth: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    for d in &dirs {
        by_depth.entry(d.components().count()).or_default().push(remote_path_for(local, d, remote_dir));
    }
    for level in by_depth.into_values() {
        let made = level.into_iter().map(|remote| async move { make_folder(fs, t, &remote).await.map(|old| old.then_some(remote)) });
        existing.extend(at_once(fs.parallel(), made.collect()).await?.into_iter().flatten().map(|dir| (dir, HashMap::new())));
    }
    if dirs.is_empty() {
        existing.insert(remote_dir.to_string(), HashMap::new());
    }
    let lists = existing.into_keys().map(|dir| async move {
        let list = match fs.list(&dir).await {
            Ok(list) => list,
            // Try again rather than overwrite something unasked.
            Err(e) if e.may_pass() => return Err(e),
            // Not there, or write-only: the uploads themselves say so if it matters.
            Err(_) => vec![],
        };
        Ok((dir, list.into_iter().map(|e| (e.name.clone(), e)).collect()))
    });
    let existing: HashMap<String, HashMap<String, FileEntry>> = at_once(fs.parallel(), lists.collect()).await?.into_iter().collect();

    t.set_names(files.iter().map(|(f, _)| rel_name(local, f)).collect());
    let keys: Vec<String> = files.iter().map(|(f, _)| remote_path_for(local, f, remote_dir)).collect();
    let planned: HashSet<&str> = keys.iter().map(String::as_str).collect();
    let (existing, planned) = (&existing, &planned);
    lanes.each(files.len(), t, &|fs, i| {
        let ((file, size), key) = (&files[i], &keys[i]);
        Box::pin(async move { one(fs.as_ref(), file, *size, key, existing, planned, i, t).await })
    })
    .await
}

/// Creates a folder. True if it was there already.
async fn make_folder(fs: &dyn FileSystem, t: &Tracker, remote: &str) -> Result<bool> {
    let Err(refused) = fs.mkdir(remote).await else {
        if let Some(m) = t.options.dir_mode.filter(|_| fs.supports_attrs()) {
            let _ = fs.set_attrs(remote, Some(m), None).await;
        }
        return Ok(false);
    };
    if refused.may_pass() {
        return Err(refused);
    }
    match fs.stat(remote).await {
        Ok(e) if e.is_dir => Ok(true),
        Ok(_) => Err(HopError::remote(format!("{remote} exists and is not a folder."))),
        Err(e) if e.may_pass() => Err(e),
        // Not there either: the first answer says why it couldn't be made.
        Err(_) => Err(refused),
    }
}

#[allow(clippy::too_many_arguments)]
async fn one(
    fs: &dyn FileSystem,
    file: &Path,
    size: u64,
    key: &str,
    existing: &HashMap<String, HashMap<String, FileEntry>>,
    planned: &HashSet<&str>,
    index: usize,
    t: &Arc<Tracker>,
) -> Result<()> {
    let (parent, name) = (path::parent(key), path::file_name(key));
    let there = existing.get(&parent);
    let version = FileVersion { size, modified: t.disk.modified(file) };
    let target = match t.settled(key) {
        Some(target) => target,
        None => {
            let with_name = |n: &str| path::join(&parent, n);
            let free = |n: &str| !there.is_some_and(|m| m.contains_key(n)) && !planned.contains(with_name(n).as_str());
            t.place(key, &name, version, || there.and_then(|m| m.get(&name)).map(Into::into), &free, &with_name).await
        }
    };
    let Some(remote) = target else {
        t.leave_out(size);
        return Ok(());
    };
    // Finished on an earlier try, and still there.
    if t.has_done(key, version) && there.is_some_and(|m| m.contains_key(&path::file_name(&remote))) {
        t.count_done(version);
        return Ok(());
    }
    let _moving = t.moving(index);
    if there.is_some_and(|m| m.contains_key(&path::file_name(&remote))) {
        t.send_over(fs, key, file, size, &remote).await?;
    } else {
        t.send(fs, key, file, size, &remote).await?;
    }
    let attrs = fs.supports_attrs();
    let mode = t.options.mode_for(&name).filter(|_| attrs);
    let date = if t.options.keep_dates && attrs { version.modified } else { None };
    if mode.is_some() || date.is_some() {
        // Not every server allows this; the copy itself has succeeded.
        if fs.set_attrs(&remote, mode, date).await.is_err() && mode.is_some() && date.is_some() {
            let _ = fs.set_attrs(&remote, mode, None).await;
        }
    }
    t.file_done(key, version);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_local_tree_to_remote_paths() {
        let root = Path::new("/Users/me/site");
        assert_eq!(remote_path_for(root, root, "/var/www"), "/var/www/site");
        assert_eq!(remote_path_for(root, Path::new("/Users/me/site/css/a.css"), "/var/www"), "/var/www/site/css/a.css");
        let file = Path::new("/Users/me/notes.txt");
        assert_eq!(remote_path_for(file, file, "/"), "/notes.txt");
    }
}
