//! Reaching servers.

use std::sync::Arc;

use async_trait::async_trait;

use super::error::Result;
use super::file::FileSystem;
use super::host_key::HostKeyVerifier;
use super::site::Site;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConnectionSettings {
    /// How long to wait for a server before giving up.
    pub timeout_secs: u64,
    /// Whether idle SSH connections are kept alive.
    pub keep_alive: bool,
}

impl ConnectionSettings {
    pub fn new(timeout_secs: u64, keep_alive: bool) -> Self {
        ConnectionSettings { timeout_secs: timeout_secs.clamp(5, 300), keep_alive }
    }
}

impl Default for ConnectionSettings {
    fn default() -> Self {
        ConnectionSettings::new(20, true)
    }
}

/// Opens a connection to any kind of site.
#[async_trait]
pub trait Connector: Send + Sync {
    async fn open(&self, site: &Site, secret: Option<String>, verifier: Arc<dyn HostKeyVerifier>) -> Result<Arc<dyn FileSystem>>;
    /// Applies to connections opened from now on.
    fn configure(&self, settings: ConnectionSettings);
}
