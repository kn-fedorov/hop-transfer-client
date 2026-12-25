//! What every copy on a server gets besides its contents.

use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, FileSystem};

/// Lets the same people open a copy. A duplicate that only its owner can open takes nothing from
/// anyone, so that isn't worth a question.
pub async fn share_too(fs: &dyn FileSystem, from: &str, to: &str) -> Result<()> {
    let shared = async {
        match fs.access(from).await? {
            Some(access) => fs.set_access(to, &access).await,
            None => Ok(()),
        }
    };
    match shared.await {
        Err(HopError::Access { .. }) => Ok(()),
        r => r,
    }
}

/// Gives a copy its original's permissions and date, where the server allows it.
pub async fn copy_attrs(fs: &dyn FileSystem, from: &FileEntry, to: &str) {
    if !fs.supports_attrs() || (from.permissions.is_none() && from.modified.is_none()) {
        return;
    }
    if fs.set_attrs(to, from.permissions, from.modified).await.is_err() && from.permissions.is_some() && from.modified.is_some() {
        let _ = fs.set_attrs(to, from.permissions, None).await;
    }
}
