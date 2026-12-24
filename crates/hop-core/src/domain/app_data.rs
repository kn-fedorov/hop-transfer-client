//! What the app keeps for its user besides servers and keys. The engine doesn't look inside.

use super::error::Result;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DataKind {
    /// Colour tags on server files.
    Tags,
    /// Transfer rules.
    Rules,
    /// Names of server folders with nothing in them yet.
    Folders,
}

impl DataKind {
    pub const ALL: [DataKind; 3] = [DataKind::Tags, DataKind::Rules, DataKind::Folders];
}

pub trait AppData: Send + Sync {
    /// None when nothing was saved yet.
    fn get(&self, kind: DataKind) -> Result<Option<Vec<u8>>>;
    fn put(&self, kind: DataKind, data: &[u8]) -> Result<()>;
    fn remove_all(&self) -> Result<()>;
}
