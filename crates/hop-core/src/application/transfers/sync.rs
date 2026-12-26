//! Carries out a sync plan.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::lanes::Lanes;
use super::tracker::Tracker;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{at_once, FileSystem, FileVersion};
use crate::domain::path;
use crate::domain::sync::{NEW, SyncAction, SyncItem, SyncPlan};

/// Copies one plan's files. Folders are created as needed; deletions run last, and
/// only once every copy has made it.
pub async fn run(lanes: &Lanes<'_>, plan: &SyncPlan, t: &Arc<Tracker>) -> Result<()> {
    t.set_totals(plan.bytes(), plan.items.len());
    t.set_names(plan.items.iter().map(|i| i.path.clone()).collect());
    make_folders(lanes.fs.as_ref(), plan, t).await?;
    let (copies, deletions): (Vec<usize>, Vec<usize>) = (0..plan.items.len()).partition(|&i| plan.items[i].action.copies());
    for part in [&copies, &deletions] {
        let result = lanes
            .each(part.len(), t, &|fs, n| {
                let i = part[n];
                Box::pin(async move { one(fs.as_ref(), plan, &plan.items[i], i, t).await })
            })
            .await;
        match result {
            Err(e) if e.is_about_one_file() && std::ptr::eq(part, &copies) && !deletions.is_empty() => {
                return Err(HopError::remote(format!("{e} Nothing was deleted, to be safe.")));
            }
            r => r?,
        }
    }
    Ok(())
}

fn remote_path(plan: &SyncPlan, rel: &str) -> String {
    rel.split('/').fold(plan.remote_root.clone(), |acc, part| path::join(&acc, part))
}

fn local_path(plan: &SyncPlan, rel: &str) -> PathBuf {
    Path::new(&plan.local_root).join(rel)
}

/// Creates the folders the copies go into, parents first.
async fn make_folders(fs: &dyn FileSystem, plan: &SyncPlan, t: &Tracker) -> Result<()> {
    let mut remote: BTreeMap<usize, BTreeSet<&str>> = BTreeMap::new();
    for item in &plan.items {
        match item.action {
            SyncAction::Upload => {
                for (depth, (at, _)) in item.path.match_indices('/').enumerate() {
                    remote.entry(depth).or_default().insert(&item.path[..at]);
                }
            }
            SyncAction::Download => {
                if let Some(parent) = local_path(plan, &item.path).parent() {
                    t.disk.create_dirs(parent)?;
                }
            }
            _ => {}
        }
    }
    for level in remote.into_values() {
        let made = level.into_iter().map(|rel| async move {
            match fs.mkdir(&remote_path(plan, rel)).await {
                Err(e) if e.may_pass() => Err(e),
                // Most are there already; if not, the files going in will say so.
                _ => Ok(()),
            }
        });
        at_once(fs.parallel(), made.collect()).await?;
    }
    Ok(())
}

async fn one(fs: &dyn FileSystem, plan: &SyncPlan, item: &SyncItem, index: usize, t: &Arc<Tracker>) -> Result<()> {
    let (remote, local) = (remote_path(plan, &item.path), local_path(plan, &item.path));
    // Already handled before a lost connection; a local file edited since goes again.
    let version = FileVersion {
        size: if item.action.copies() { item.size } else { 0 },
        modified: if item.action == SyncAction::Upload { t.disk.modified(&local) } else { None },
    };
    if t.has_done(&item.path, version) {
        t.count_done(version);
        return Ok(());
    }
    let _moving = t.moving(index);
    match item.action {
        // New ones have nobody's access to lose.
        SyncAction::Upload if item.reason != NEW => t.send_over(fs, &item.path, &local, item.size, &remote).await?,
        SyncAction::Upload => t.send(fs, &item.path, &local, item.size, &remote).await?,
        SyncAction::Download => t.fetch(fs, &item.path, &remote, item.size, &local).await?,
        SyncAction::DeleteRemote => fs.remove_file(&remote).await?,
        SyncAction::DeleteLocal => t.disk.remove_file(&local)?,
    }
    t.file_done(&item.path, version);
    Ok(())
}
