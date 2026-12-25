//! Moves or renames something on a server that has no way to do that, such as a folder on S3.
//!
//! Everything is copied first, then the copies are checked, and only then are the originals
//! deleted. So it can stop at any moment and nothing is lost. Where the server keeps a list of
//! who may open each object, copies get the same one, or the user is asked.

use std::collections::HashMap;
use std::sync::Arc;

use super::lanes::Lanes;
use super::tracker::Tracker;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileEntry, FileSystem, Stored};
use crate::domain::path;

pub async fn run(lanes: &Lanes<'_>, entry: &FileEntry, to: &str, t: &Arc<Tracker>) -> Result<()> {
    let fs = lanes.fs.as_ref();
    let from = entry.path.as_str();
    path::check_move(from, to)?;
    let target = |s: &Stored| format!("{to}{}", &s.path[from.len()..]);

    let items = fs.stored(from, entry.is_dir).await?;
    let there = at(fs, to).await?;
    // What an earlier try put there is no clash.
    if there.keys().any(|p| !t.is_claimed(p)) {
        return Err(path::taken(to));
    }
    if items.is_empty() {
        // An earlier try got as far as deleting the last original.
        return if t.has_copies() { Ok(()) } else { Err(HopError::remote(format!("{from}: no such file or folder."))) };
    }
    t.set_totals(items.iter().map(|s| s.size).sum(), items.iter().filter(|s| !s.is_folder()).count());
    t.set_names(items.iter().map(|s| s.path[path::parent(from).trim_end_matches('/').len() + 1..].to_string()).collect());
    let arrived = |s: &Stored, there: &HashMap<String, u64>| {
        let target = target(s);
        t.has_copy(&target, s) && there.get(&target) == Some(&s.size)
    };

    lanes.each(items.len(), t, &|fs, i| {
        let item = &items[i];
        let (target, done) = (target(item), arrived(item, &there));
        Box::pin(async move {
            if done {
                t.skip_bytes(item.size);
            } else {
                let _moving = t.moving(i);
                let access = t.or_without_access(&item.path, fs.access(&item.path).await).await?.flatten();
                t.claim(&target);
                t.copy(fs.as_ref(), item, &target).await?;
                if let Some(access) = access {
                    t.or_without_access(&item.path, fs.set_access(&target, &access).await).await?;
                }
            }
            t.copied(&target, item);
            Ok(())
        })
    })
    .await?;

    // Asked again, as copying can take hours: every original as it is now has to have its copy.
    let (now, there) = (fs.stored(from, entry.is_dir).await?, at(fs, to).await?);
    if !now.iter().all(|s| arrived(s, &there)) {
        return Err(HopError::busy(format!("“{}” changed while it was being moved, so nothing was deleted.", entry.name)));
    }
    let delete = |s: Stored| async move {
        t.held().await;
        if t.cancelled() { Err(HopError::Cancelled) } else { fs.remove_stored(&s.path).await }
    };
    at_once(fs.parallel(), now.into_iter().map(delete).collect()).await.map(drop).map_err(|e| match e {
        HopError::Remote { message } => HopError::remote(format!("Everything was copied, but not all originals could be deleted. {message}")),
        e => e,
    })
}

/// Sizes of all there is at a path, whether it is a file, a folder or both.
async fn at(fs: &dyn FileSystem, p: &str) -> Result<HashMap<String, u64>> {
    let (file, inside) = futures::try_join!(fs.stored(p, false), fs.stored(p, true))?;
    Ok(file.into_iter().chain(inside).map(|s| (s.path, s.size)).collect())
}
