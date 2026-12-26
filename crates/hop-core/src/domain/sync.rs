//! Folder sync: which files differ between a local and a server folder, and what to do about them.

use super::local_disk::Listing;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyncDirection {
    /// Copy what's newer or missing on the server.
    Upload,
    /// Copy what's newer or missing on this Mac.
    Download,
    /// Make the server match this Mac, deleting what this Mac doesn't have.
    Mirror,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyncCompare {
    DateAndSize,
    Size,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncOptions {
    pub direction: SyncDirection,
    pub compare: SyncCompare,
    /// Also delete files on the target that the source doesn't have.
    pub delete_missing: bool,
    pub skip: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyncAction {
    Upload,
    Download,
    DeleteRemote,
    DeleteLocal,
}

/// The reason for copying a file that the other side doesn't have.
pub const NEW: &str = "New";

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncItem {
    /// Relative to the two roots, with `/` between parts.
    pub path: String,
    pub action: SyncAction,
    pub size: u64,
    /// Why: "New", "Newer", "Different size", "Not in source".
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncPlan {
    pub local_root: String,
    pub remote_root: String,
    pub items: Vec<SyncItem>,
    /// Files that are the same on both sides.
    pub unchanged: u64,
}

impl SyncAction {
    pub fn copies(self) -> bool {
        matches!(self, SyncAction::Upload | SyncAction::Download)
    }
}

impl SyncPlan {
    /// Bytes the plan will copy.
    pub fn bytes(&self) -> u64 {
        self.items.iter().filter(|i| i.action.copies()).map(|i| i.size).sum()
    }

    /// True when nothing on the server changes.
    pub fn only_changes_this_mac(&self) -> bool {
        self.items.iter().all(|i| matches!(i.action, SyncAction::Download | SyncAction::DeleteLocal))
    }
}

/// Differences between two listings. `source` is the side being copied from.
fn diff(source: &Listing, target: &Listing, compare: SyncCompare) -> (Vec<(String, u64, &'static str)>, u64) {
    let mut copy = Vec::new();
    let mut same = 0;
    for (p, s) in source {
        match target.get(p) {
            None => copy.push((p.clone(), s.size, NEW)),
            Some(t) if s.size != t.size => copy.push((p.clone(), s.size, "Different size")),
            // Two seconds of slack: FAT and some FTP servers round times.
            Some(t) if compare == SyncCompare::DateAndSize && matches!((s.modified, t.modified), (Some(a), Some(b)) if a > b + 2) => {
                copy.push((p.clone(), s.size, "Newer"))
            }
            _ => same += 1,
        }
    }
    (copy, same)
}

/// Works out what a sync would do, from the two listings.
pub fn plan(local_root: &str, local: &Listing, remote_root: &str, remote: &Listing, o: &SyncOptions) -> SyncPlan {
    let mut items = Vec::new();
    let unchanged;
    match o.direction {
        SyncDirection::Upload | SyncDirection::Mirror => {
            let (copy, same) = diff(local, remote, o.compare);
            unchanged = same;
            items.extend(copy.into_iter().map(|(path, size, why)| SyncItem { path, action: SyncAction::Upload, size, reason: why.into() }));
            if o.delete_missing || o.direction == SyncDirection::Mirror {
                for (p, m) in remote {
                    if !local.contains_key(p) {
                        items.push(SyncItem { path: p.clone(), action: SyncAction::DeleteRemote, size: m.size, reason: "Not on this Mac".into() });
                    }
                }
            }
        }
        SyncDirection::Download => {
            let (copy, same) = diff(remote, local, o.compare);
            unchanged = same;
            items.extend(copy.into_iter().map(|(path, size, why)| SyncItem { path, action: SyncAction::Download, size, reason: why.into() }));
            if o.delete_missing {
                for (p, m) in local {
                    if !remote.contains_key(p) {
                        items.push(SyncItem { path: p.clone(), action: SyncAction::DeleteLocal, size: m.size, reason: "Not on the server".into() });
                    }
                }
            }
        }
    }
    SyncPlan { local_root: local_root.into(), remote_root: remote_root.into(), items, unchanged }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::file::FileVersion;

    fn m(size: u64, t: i64) -> FileVersion {
        FileVersion { size, modified: Some(t) }
    }

    #[test]
    fn finds_new_newer_and_resized_files() {
        let src: Listing = [("a", m(1, 100)), ("b", m(2, 200)), ("c", m(3, 100)), ("d", m(4, 101))]
            .into_iter().map(|(k, v)| (k.to_string(), v)).collect();
        let dst: Listing = [("b", m(2, 100)), ("c", m(9, 100)), ("d", m(4, 100))]
            .into_iter().map(|(k, v)| (k.to_string(), v)).collect();
        let (copy, same) = diff(&src, &dst, SyncCompare::DateAndSize);
        let names: Vec<_> = copy.iter().map(|c| (c.0.as_str(), c.2)).collect();
        assert_eq!(names, vec![("a", "New"), ("b", "Newer"), ("c", "Different size")]);
        assert_eq!(same, 1);
        let (copy, _) = diff(&src, &dst, SyncCompare::Size);
        assert_eq!(copy.len(), 2);
    }
}
