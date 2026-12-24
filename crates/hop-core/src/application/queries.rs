//! Questions about saved sites, secrets, SSH keys and the log.

use std::sync::Arc;

use crate::domain::activity::{ActivityLog, LogLine};
use crate::domain::app_data::{AppData, DataKind};
use crate::domain::error::Result;
use crate::domain::site::{SecretVault, Site, SiteExchange, SiteRepository};
use crate::domain::ssh_key::{SshKeyInfo, SshKeyStore};

pub struct Queries {
    pub sites: Arc<dyn SiteRepository>,
    pub app_data: Arc<dyn AppData>,
    pub exchange: Arc<dyn SiteExchange>,
    pub secrets: Arc<dyn SecretVault>,
    pub keys: Arc<dyn SshKeyStore>,
    pub log: Arc<dyn ActivityLog>,
}

impl Queries {
    pub fn sites(&self) -> Result<Vec<Site>> {
        self.sites.all()
    }

    /// The servers in a file `export_sites` wrote.
    pub fn exported_sites(&self, path: &str) -> Result<Vec<Site>> {
        self.exchange.read(path)
    }

    pub fn app_data(&self, kind: DataKind) -> Result<Option<Vec<u8>>> {
        self.app_data.get(kind)
    }

    pub fn secret(&self, site_id: &str) -> Result<Option<String>> {
        self.secrets.get(site_id)
    }

    pub fn keys(&self) -> Vec<SshKeyInfo> {
        self.keys.all()
    }

    pub fn log(&self, host: Option<&str>) -> Vec<LogLine> {
        self.log.lines(host)
    }
}
