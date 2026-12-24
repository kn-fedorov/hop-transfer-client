//! Opens the right kind of connection for a site, and logs how it went.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;

use super::known_hosts::KnownHosts;
use super::logged_fs::LoggedFs;
use super::protocols::{ftp::FtpFs, local::LocalFs, s3::S3Fs, sftp::SftpFs, webdav::WebDavFs};
use crate::domain::activity::{ActivityLog, LogLevel};
use crate::domain::connection::{ConnectionSettings, Connector};
use crate::domain::error::Result;
use crate::domain::file::FileSystem;
use crate::domain::host_key::HostKeyVerifier;
use crate::domain::site::{Site, TransferProtocol};

pub struct ProtocolConnector {
    known_hosts: KnownHosts,
    log: Arc<dyn ActivityLog>,
    settings: Mutex<ConnectionSettings>,
}

impl ProtocolConnector {
    pub fn new(known_hosts: KnownHosts, log: Arc<dyn ActivityLog>) -> Self {
        ProtocolConnector { known_hosts, log, settings: Mutex::default() }
    }

    async fn dial(&self, site: &Site, secret: Option<String>, verifier: Arc<dyn HostKeyVerifier>) -> Result<Arc<dyn FileSystem>> {
        let settings = *self.settings.lock().unwrap();
        let timeout = Duration::from_secs(settings.timeout_secs);
        Ok(match site.protocol {
            TransferProtocol::Local => Arc::new(LocalFs::new(Some(site.local_path.clone()))),
            TransferProtocol::Sftp => {
                Arc::new(SftpFs::connect(site, secret, self.known_hosts.clone(), verifier, timeout, settings.keep_alive).await?)
            }
            TransferProtocol::Ftp | TransferProtocol::FtpsExplicit | TransferProtocol::FtpsImplicit => {
                Arc::new(FtpFs::connect(site, secret, timeout).await?)
            }
            TransferProtocol::WebDav | TransferProtocol::WebDavs => Arc::new(WebDavFs::connect(site, secret, timeout).await?),
            TransferProtocol::S3 => Arc::new(S3Fs::connect(site, secret, timeout).await?),
        })
    }
}

#[async_trait]
impl Connector for ProtocolConnector {
    fn configure(&self, settings: ConnectionSettings) {
        *self.settings.lock().unwrap() = settings;
    }

    async fn open(&self, site: &Site, secret: Option<String>, verifier: Arc<dyn HostKeyVerifier>) -> Result<Arc<dyn FileSystem>> {
        if site.protocol == TransferProtocol::Local {
            return self.dial(site, secret, verifier).await;
        }
        let host = site.log_name();
        let kind = match site.protocol {
            TransferProtocol::Sftp => "SFTP",
            TransferProtocol::Ftp => "FTP (unencrypted)",
            TransferProtocol::FtpsExplicit => "FTPS (explicit TLS)",
            TransferProtocol::FtpsImplicit => "FTPS (implicit TLS)",
            TransferProtocol::WebDav => "WebDAV (unencrypted)",
            TransferProtocol::WebDavs => "WebDAV over HTTPS",
            TransferProtocol::S3 => "S3",
            TransferProtocol::Local => "",
        };
        let who = if site.username.is_empty() { String::new() } else { format!(" as {}", site.username) };
        self.log.record(&host, LogLevel::Info, format!("Connecting to {host} over {kind}{who}"));
        match self.dial(site, secret, verifier).await {
            Ok(fs) => {
                self.log.record(&host, LogLevel::Info, format!("Connected. Starting folder: {}", fs.home()));
                Ok(LoggedFs::wrap(fs, &host, self.log.clone()))
            }
            Err(e) => {
                self.log.record(&host, LogLevel::Error, e.to_string());
                Err(e)
            }
        }
    }
}
