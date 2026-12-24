//! Saved servers, and the ports that keep them and their secrets.

use serde::{Deserialize, Serialize};

use super::error::Result;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum TransferProtocol {
    Sftp,
    Ftp,
    /// FTP upgraded with AUTH TLS on port 21.
    FtpsExplicit,
    /// TLS from the first byte, usually port 990.
    FtpsImplicit,
    /// This machine's file system. Lets the UI treat both panes the same way.
    Local,
    /// WebDAV over plain HTTP.
    WebDav,
    /// WebDAV over HTTPS.
    WebDavs,
    /// Amazon S3 or a compatible service. The user name is the access key ID,
    /// the secret is the secret access key, and `host` the endpoint (empty for AWS).
    S3,
}

impl TransferProtocol {
    pub fn default_port(self) -> u16 {
        match self {
            TransferProtocol::Sftp => 22,
            TransferProtocol::Ftp | TransferProtocol::FtpsExplicit => 21,
            TransferProtocol::FtpsImplicit => 990,
            TransferProtocol::Local => 0,
            TransferProtocol::WebDav => 80,
            TransferProtocol::WebDavs | TransferProtocol::S3 => 443,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum AuthMethod {
    Password,
    /// Private key file; its passphrase (if any) is the site's secret.
    PrivateKey { path: String },
    /// Keys held by ssh-agent (or the macOS agent via SSH_AUTH_SOCK).
    Agent,
}

/// A saved connection. Secrets are never part of it: see `SecretVault`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct Site {
    pub id: String,
    pub name: String,
    pub protocol: TransferProtocol,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth: AuthMethod,
    #[serde(default)]
    pub remote_path: String,
    #[serde(default)]
    pub local_path: String,
    /// The folder the site is grouped under in the server list; empty for none.
    #[serde(default)]
    #[uniffi(default = "")]
    pub folder: String,
    /// The storage region, for S3 ("eu-central-1"); empty for us-east-1 or other protocols.
    #[serde(default)]
    #[uniffi(default = "")]
    pub region: String,
}

impl Site {
    pub fn local() -> Self {
        Site {
            id: "local".into(),
            name: "This Mac".into(),
            protocol: TransferProtocol::Local,
            host: String::new(),
            port: 0,
            username: String::new(),
            auth: AuthMethod::Password,
            remote_path: String::new(),
            local_path: String::new(),
            folder: String::new(),
            region: String::new(),
        }
    }

    /// How the connection log names this server.
    pub fn log_name(&self) -> String {
        if self.host.is_empty() && self.protocol == TransferProtocol::S3 {
            return "Amazon S3".to_string();
        }
        // Two services on one machine (a test S3 and SFTP, say) stay apart.
        if self.port != 0 && self.port != self.protocol.default_port() { format!("{}:{}", self.host, self.port) } else { self.host.clone() }
    }
}

/// Where saved sites live. Never holds secrets.
pub trait SiteRepository: Send + Sync {
    fn all(&self) -> Result<Vec<Site>>;
    fn replace_all(&self, sites: &[Site]) -> Result<()>;
}

/// Server lists the user moves between computers.
pub trait SiteExchange: Send + Sync {
    fn read(&self, path: &str) -> Result<Vec<Site>>;
    fn write(&self, path: &str, sites: &[Site]) -> Result<()>;
}

/// Where passwords and key passphrases live: the OS credential vault.
pub trait SecretVault: Send + Sync {
    fn get(&self, site_id: &str) -> Result<Option<String>>;
    fn put(&self, site_id: &str, secret: &str) -> Result<()>;
    fn remove(&self, site_id: &str) -> Result<()>;
    /// Removes every secret Hop keeps, also of servers no list knows any more.
    fn remove_all(&self) -> Result<()>;
}
