//! Starting over, for someone who forgot their passcode.

use std::sync::Arc;

use super::passcode::PasscodeService;
use crate::domain::activity::ActivityLog;
use crate::domain::app_data::AppData;
use crate::domain::drift::DriftLeftovers;
use crate::domain::error::Result;
use crate::domain::host_key::TrustedHosts;
use crate::domain::site::{SecretVault, SiteRepository};
use crate::domain::ssh_key::SshKeyStore;

pub struct Reset {
    pub sites: Arc<dyn SiteRepository>,
    pub app_data: Arc<dyn AppData>,
    pub secrets: Arc<dyn SecretVault>,
    pub keys: Arc<dyn SshKeyStore>,
    pub hosts: Arc<dyn TrustedHosts>,
    pub drift: Arc<dyn DriftLeftovers>,
    pub log: Arc<dyn ActivityLog>,
    pub passcode: Arc<PasscodeService>,
}

impl Reset {
    /// Removes what Hop itself saved: servers, their passwords, the keys it made or
    /// imported, the servers it trusts, rules, tags and folders. Never anything else on this computer.
    ///
    /// The passcode goes last. If anything before it can't be removed, Hop stays
    /// locked, so a failed reset is never a way in; it can be run again.
    pub fn run(&self) -> Result<()> {
        // A damaged list can't say whose passwords there are, and mustn't stop the reset.
        for site in self.sites.all().unwrap_or_default() {
            self.secrets.remove(&site.id)?;
        }
        self.secrets.remove_all()?;
        self.keys.remove_all()?;
        self.hosts.forget_all()?;
        self.app_data.remove_all()?;
        // Or it could move in after all, once Hop has nothing of its own.
        self.drift.remove()?;
        self.sites.replace_all(&[])?;
        self.log.clear();
        self.passcode.remove()
    }
}
