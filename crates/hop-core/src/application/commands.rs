//! Commands on saved sites, secrets, SSH keys, the log and connections.

use std::sync::Arc;

use crate::domain::activity::ActivityLog;
use crate::domain::app_data::{AppData, DataKind};
use crate::domain::connection::{ConnectionSettings, Connector};
use crate::domain::error::Result;
use crate::domain::file::FileSystem;
use crate::domain::host_key::HostKeyVerifier;
use crate::domain::site::{SecretVault, Site, SiteExchange, SiteRepository};
use crate::domain::ssh_key::{KeyKind, SshKeyInfo, SshKeyStore};

pub struct Commands {
    pub sites: Arc<dyn SiteRepository>,
    pub app_data: Arc<dyn AppData>,
    pub exchange: Arc<dyn SiteExchange>,
    pub secrets: Arc<dyn SecretVault>,
    pub keys: Arc<dyn SshKeyStore>,
    pub log: Arc<dyn ActivityLog>,
    pub connector: Arc<dyn Connector>,
}

impl Commands {
    pub fn save_sites(&self, sites: &[Site]) -> Result<()> {
        self.sites.replace_all(sites)
    }

    /// Writes a server list, without secrets, to a file for another computer.
    pub fn export_sites(&self, path: &str, sites: &[Site]) -> Result<()> {
        self.exchange.write(path, sites)
    }

    pub fn save_app_data(&self, kind: DataKind, data: &[u8]) -> Result<()> {
        self.app_data.put(kind, data)
    }

    pub fn save_secret(&self, site_id: &str, secret: &str) -> Result<()> {
        self.secrets.put(site_id, secret)
    }

    pub fn delete_secret(&self, site_id: &str) -> Result<()> {
        self.secrets.remove(site_id)
    }

    pub fn generate_key(&self, name: &str, kind: KeyKind, passphrase: Option<String>) -> Result<SshKeyInfo> {
        self.keys.generate(name, kind, passphrase)
    }

    pub fn import_key(&self, path: &str) -> Result<SshKeyInfo> {
        self.keys.import(path)
    }

    pub fn remove_key(&self, path: &str) -> Result<()> {
        self.keys.remove(path)
    }

    pub fn clear_log(&self) {
        self.log.clear();
    }

    pub fn configure_connections(&self, settings: ConnectionSettings) {
        self.connector.configure(settings);
    }

    /// Opens a connection for browsing. `verifier` is asked about unknown host keys.
    pub async fn connect(&self, site: &Site, secret: Option<String>, verifier: Arc<dyn HostKeyVerifier>) -> Result<Arc<dyn FileSystem>> {
        self.connector.open(site, secret, verifier).await
    }
}
