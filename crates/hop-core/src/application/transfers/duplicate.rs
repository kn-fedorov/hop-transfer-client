//! Makes a copy of a file or folder next to it or in another folder, all or nothing.
//!
//! The copy is made as "site 2 (unfinished)" and gets its real name once all of it is there.
//! Storage such as S3 can't rename, so there the objects get their real names at once. Either way
//! a copy that isn't finished is deleted again, with `clean_up`.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::job::Place;
use super::lanes::Lanes;
use super::tracker::Tracker;
use crate::application::copies::{copy_attrs, share_too};
use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, walk, FileEntry, FileSystem, FileVersion, Stored};
use crate::domain::{naming, path};

/// Keeps a path for this transfer. False when another one has it.
pub type Reserve<'a> = &'a (dyn Fn(&str) -> bool + Send + Sync);

pub async fn run(lanes: &Lanes<'_>, entry: &FileEntry, folder: Option<&str>, t: &Arc<Tracker>, reserve: Reserve<'_>) -> Result<()> {
    let fs = lanes.fs.as_ref();
    if folder.is_some_and(|f| entry.is_dir && !entry.is_symlink && path::check_move(&entry.path, &path::join(f, &entry.name)).is_err() && f != path::parent(&entry.path)) {
        return Err(HopError::remote("A folder can't be copied into itself."));
    }
    let place = match t.duplicate_place() {
        Some(place) => place,
        None => {
            let place = free_place(fs, entry, folder, reserve).await?;
            t.set_duplicate_place(place.clone());
            place
        }
    };
    if fs.stores_objects() {
        objects(lanes, entry, &place.to, t).await?;
        return announce(fs, &place.to, t).await;
    }
    // The line may have gone just as the copy got its name.
    if place.renaming && fs.stat(&place.unfinished).await.is_err_and(|e| !e.may_pass()) && fs.stat(&place.to).await.is_ok() {
        return announce(fs, &place.to, t).await;
    }
    tree(lanes, entry, &place.unfinished, t).await?;
    // Something may have taken the name while this was being copied.
    let to = match fs.stat(&place.to).await {
        Ok(_) => free_place(fs, entry, folder, reserve).await?.to,
        Err(e) if e.may_pass() => return Err(e),
        Err(_) => place.to,
    };
    if t.cancelled() {
        return Err(HopError::Cancelled);
    }
    t.set_duplicate_place(Place { to: to.clone(), unfinished: place.unfinished.clone(), renaming: true });
    fs.rename(&place.unfinished, &to).await?;
    announce(fs, &to, t).await
}

/// A name in the folder, or next to the original, that nothing has, and neither has its unfinished form.
async fn free_place(fs: &dyn FileSystem, entry: &FileEntry, folder: Option<&str>, reserve: Reserve<'_>) -> Result<Place> {
    path::validate_name(&entry.name)?;
    let dir = folder.map_or_else(|| path::parent(&entry.path), str::to_string);
    // Some disks don't tell "A" from "a".
    let names: HashSet<String> = fs.list(&dir).await?.into_iter().map(|e| e.name.to_lowercase()).collect();
    let taken = |c: &str| {
        let c = c.to_lowercase();
        names.contains(&c) || names.contains(&naming::unfinished(&c)) || !reserve(&path::join(&dir, &c))
    };
    let name = if folder.is_some() && !taken(&entry.name) { entry.name.clone() } else if entry.is_dir { naming::another_folder(&entry.name, &taken) } else { naming::keep_both_name(&entry.name, &taken) };
    let to = path::join(&dir, &name);
    let unfinished = if fs.stores_objects() { to.clone() } else { path::join(&dir, &naming::unfinished(&name)) };
    Ok(Place { to, unfinished, renaming: false })
}

async fn announce(fs: &dyn FileSystem, to: &str, t: &Tracker) -> Result<()> {
    // It is there, whether or not the server tells more about it.
    if let Ok(copy) = fs.stat(to).await {
        t.saved_as(copy);
    }
    Ok(())
}

/// Copies every object on the server itself.
async fn objects(lanes: &Lanes<'_>, entry: &FileEntry, to: &str, t: &Arc<Tracker>) -> Result<()> {
    let from = entry.path.as_str();
    let items = lanes.fs.stored(from, entry.is_dir).await?;
    if items.is_empty() {
        return Err(HopError::remote(format!("{from}: no such file or folder.")));
    }
    let target = |s: &Stored| format!("{to}{}", &s.path[from.len()..]);
    t.set_totals(items.iter().map(|s| s.size).sum(), items.iter().filter(|s| !s.is_folder()).count());
    t.set_names(items.iter().map(|s| s.path[path::parent(from).trim_end_matches('/').len() + 1..].to_string()).collect());
    lanes.each(items.len(), t, &|fs, i| {
        let (item, target) = (&items[i], target(&items[i]));
        Box::pin(async move {
            if t.has_copy(&target, item) {
                t.skip_bytes(item.size);
            } else {
                let _moving = t.moving(i);
                t.claim(&target);
                t.copy(fs.as_ref(), item, &target).await?;
                share_too(fs.as_ref(), &item.path, &target).await?;
            }
            t.copied(&target, item);
            Ok(())
        })
    })
    .await
}

async fn tree(lanes: &Lanes<'_>, entry: &FileEntry, base: &str, t: &Arc<Tracker>) -> Result<()> {
    let fs = lanes.fs.as_ref();
    let mut files: Vec<(FileEntry, String)> = Vec::new();
    // Each folder's place, depth and permissions.
    let mut folders: Vec<(String, usize, Option<u32>)> = Vec::new();
    if entry.is_dir && !entry.is_symlink {
        let found = walk(fs, &entry.path, &|_| true).await?;
        let modes: HashMap<String, Option<u32>> = found.iter().flat_map(|f| &f.entries).filter(|e| e.is_dir).map(|e| (e.path.clone(), e.permissions)).collect();
        for f in found {
            let to = f.rel.split('/').filter(|p| !p.is_empty()).fold(base.to_string(), |dir, p| path::join(&dir, p));
            let mode = if f.depth == 0 { entry.permissions } else { modes.get(&f.path).copied().flatten() };
            files.extend(f.entries.into_iter().filter(|e| !e.is_dir || e.is_symlink).map(|e| {
                let target = path::join(&to, &e.name);
                (e, target)
            }));
            folders.push((to, f.depth, mode));
        }
    } else {
        files.push((entry.clone(), base.to_string()));
    }
    // Known before anything is copied: following such a link could go round in circles.
    if let Some((link, _)) = files.iter().find(|(e, _)| e.is_symlink && e.is_dir && !fs.copies_links()) {
        return Err(HopError::remote(format!("“{}” is a link to a folder, and Hop can't copy those on this server.", link.name)));
    }
    // Files that go through this computer travel twice.
    let trips = if fs.copies_files() { 1 } else { 2 };
    t.set_totals(files.iter().map(|(e, _)| size(e) * trips).sum(), files.len());
    let shown = path::parent(&entry.path).trim_end_matches('/').len() + 1;
    t.set_names(files.iter().map(|(e, _)| e.path.get(shown..).unwrap_or(&e.name).to_string()).collect());

    for level in folders.chunk_by(|a, b| a.1 == b.1) {
        at_once(fs.parallel(), level.iter().map(|(to, ..)| make_folder(fs, to, t)).collect()).await?;
    }
    lanes.each(files.len(), t, &|fs, i| {
        let (file, to) = &files[i];
        Box::pin(async move { one(fs.as_ref(), file, to, i, t).await })
    })
    .await?;
    if fs.supports_attrs() {
        // Last, and from the deepest up: a folder may not allow changes to what is in it.
        for (to, _, mode) in folders.iter().rev() {
            if let Some(mode) = mode {
                let _ = fs.set_attrs(to, Some(*mode), None).await;
            }
        }
    }
    Ok(())
}

fn size(e: &FileEntry) -> u64 {
    if e.is_symlink && e.is_dir { 0 } else { e.size }
}

async fn make_folder(fs: &dyn FileSystem, to: &str, t: &Tracker) -> Result<()> {
    let again = t.is_claimed(to);
    if !again && fs.stat(to).await.is_ok() {
        return Err(path::taken(to));
    }
    t.claim(to);
    match fs.mkdir(to).await {
        // An earlier try made it.
        Err(e) if again && !e.may_pass() && fs.stat(to).await.is_ok_and(|e| e.is_dir) => Ok(()),
        r => r,
    }
}

async fn one(fs: &dyn FileSystem, file: &FileEntry, to: &str, index: usize, t: &Arc<Tracker>) -> Result<()> {
    let version = FileVersion::from(file);
    let whole = FileVersion { size: size(file) * if fs.copies_files() { 1 } else { 2 }, ..version };
    if t.has_done(to, whole) {
        t.count_done(whole);
        return Ok(());
    }
    let _moving = t.moving(index);
    let again = t.is_claimed(to);
    t.claim(to);
    if file.is_symlink && fs.copies_links() {
        if again {
            let _ = fs.remove_file(to).await;
        }
        fs.copy_link(&file.path, to).await?;
        t.skip_bytes(whole.size);
        t.file_done(to, whole);
        return Ok(());
    }
    if fs.copies_files() {
        fs.copy_file(&file.path, to, t.as_ref()).await?;
    } else {
        let here = t.through(to);
        let down = format!("{to}\n");
        if t.has_fetched(&down) && t.disk.exists(&here) {
            t.skip_bytes(file.size);
        } else {
            t.fetch(fs, &down, &file.path, file.size, &here).await?;
            t.fetched(&down);
        }
        t.send(fs, to, &here, file.size, to).await?;
        let _ = t.disk.remove_file(&here);
    }
    copy_attrs(fs, file, to).await;
    t.file_done(to, whole);
    Ok(())
}

/// Deletes what a copy that won't be finished has left. The error says what is still there.
pub async fn clean_up(fs: &dyn FileSystem, entry: &FileEntry, t: &Tracker) -> Result<()> {
    for here in t.all_through() {
        let _ = t.disk.remove_file(&here);
    }
    let Some(place) = t.duplicate_place() else { return Ok(()) };
    for upload in t.unfinished_uploads() {
        fs.discard(&upload).await;
    }
    if fs.stores_objects() {
        let made = t.all_claimed();
        return at_once(fs.parallel(), made.iter().map(|p| fs.remove_stored(p)).collect()).await.map(drop);
    }
    if !t.is_claimed(&place.unfinished) {
        return Ok(());
    }
    let mut left = Ok(());
    // A file that was on its way can still turn up while its folder is being deleted.
    for _ in 0..3 {
        match fs.stat(&place.unfinished).await {
            Err(e) if e.may_pass() => return Err(e),
            Err(_) => return Ok(()),
            Ok(there) => left = fs.remove_recursive(&FileEntry { is_dir: entry.is_dir && !entry.is_symlink, is_symlink: false, ..there }).await,
        }
        if left.is_ok() {
            return Ok(());
        }
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    }
    left
}
