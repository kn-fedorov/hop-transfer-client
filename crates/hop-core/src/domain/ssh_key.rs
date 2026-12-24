//! SSH keys the user can sign in with.

use super::error::Result;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum KeyKind {
    Ed25519,
    Rsa,
    Ecdsa,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SshKeyInfo {
    /// The key's comment, or its file name when it has none.
    pub name: String,
    pub path: String,
    pub algorithm: String,
    pub fingerprint: String,
    /// "ssh-ed25519 AAAA… comment", ready to paste into authorized_keys.
    pub public_key: String,
    pub encrypted: bool,
    /// Hop made or imported it, so it can be removed from Hop.
    pub managed: bool,
}

/// Where SSH keys live. Keys Hop made or imported are `managed`; others are only listed.
pub trait SshKeyStore: Send + Sync {
    /// Hop's keys first, then the ones in ~/.ssh.
    fn all(&self) -> Vec<SshKeyInfo>;
    fn generate(&self, name: &str, kind: KeyKind, passphrase: Option<String>) -> Result<SshKeyInfo>;
    fn import(&self, path: &str) -> Result<SshKeyInfo>;
    fn remove(&self, path: &str) -> Result<()>;
    /// Removes every managed key, and no other.
    fn remove_all(&self) -> Result<()>;
}
