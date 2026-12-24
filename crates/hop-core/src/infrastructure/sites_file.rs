//! Saved sites as a JSON file. Secrets are never in it.

use std::path::{Path, PathBuf};

use super::container;
use super::support_dir::write_private;
use crate::domain::error::{HopError, Result};
use crate::domain::site::{Site, SiteExchange, SiteRepository};

pub struct SitesFile {
    path: PathBuf,
}

impl SitesFile {
    pub fn new(path: PathBuf) -> Self {
        SitesFile { path }
    }
}

impl SiteRepository for SitesFile {
    fn all(&self) -> Result<Vec<Site>> {
        container::find(&self.path)?.map_or(Ok(Vec::new()), |bytes| parse(&bytes))
    }

    fn replace_all(&self, sites: &[Site]) -> Result<()> {
        Ok(container::write(&self.path, &text(sites)?)?)
    }
}

/// The same format, in a file of the user's choosing.
pub struct ExportedSites;

impl SiteExchange for ExportedSites {
    fn read(&self, path: &str) -> Result<Vec<Site>> {
        parse(&std::fs::read(path)?)
    }

    fn write(&self, path: &str, sites: &[Site]) -> Result<()> {
        Ok(write_private(Path::new(path), &text(sites)?)?)
    }
}

fn parse(bytes: &[u8]) -> Result<Vec<Site>> {
    serde_json::from_slice(bytes).map_err(|e| HopError::local(format!("sites.json is damaged: {e}")))
}

fn text(sites: &[Site]) -> Result<Vec<u8>> {
    serde_json::to_vec_pretty(sites).map_err(HopError::local)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::site::{AuthMethod, TransferProtocol};

    #[test]
    fn sites_round_trip_without_secrets() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("sites.json");
        let file = SitesFile::new(path.clone());
        let sites = vec![Site {
            id: "1".into(),
            name: "Prod".into(),
            protocol: TransferProtocol::Sftp,
            host: "example.com".into(),
            port: 22,
            username: "deploy".into(),
            auth: AuthMethod::PrivateKey { path: "~/.ssh/id_ed25519".into() },
            remote_path: "/var/www".into(),
            local_path: String::new(),
            folder: String::new(),
            region: String::new(),
        }];
        file.replace_all(&sites).unwrap();
        assert_eq!(file.all().unwrap(), sites);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.to_lowercase().contains("password\":"));
        assert!(SitesFile::new(dir.path().join("missing.json")).all().unwrap().is_empty());
    }
}
