//! Trust in SSH servers.
//!
//! The rule: a key we know is accepted, a key that differs from the one we
//! know is refused outright with no prompt, and an unknown key is put to the
//! user, then remembered.

use std::sync::Arc;

use async_trait::async_trait;

use super::error::{HopError, Result};

/// A server's SSH host key as presented during key exchange.
#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct HostKeyInfo {
    pub host: String,
    pub port: u16,
    pub key_type: String,
    /// OpenSSH style, e.g. "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU".
    pub fingerprint: String,
}

/// Decides whether to trust a host key no known_hosts file knows yet.
#[uniffi::export(with_foreign)]
#[async_trait]
pub trait HostKeyVerifier: Send + Sync {
    async fn trust_new_host(&self, key: HostKeyInfo) -> bool;
}

/// Refuses all unknown keys: the safe default for background connections.
pub struct RejectUnknown;

#[async_trait]
impl HostKeyVerifier for RejectUnknown {
    async fn trust_new_host(&self, _key: HostKeyInfo) -> bool { false }
}

/// Hop's own list of servers it trusts.
pub trait TrustedHosts: Send + Sync {
    /// Forgets them all. Lists other programs keep, like ~/.ssh/known_hosts, stay as they are.
    fn forget_all(&self) -> Result<()>;
}

/// What the known_hosts files say about a presented key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    Known,
    Unknown,
    Changed { file: String, line: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trust {
    /// Already known: connect.
    Known,
    /// The user just accepted it: remember it, then connect.
    Remember,
}

/// Applies the trust rule. An error means the connection must not go ahead.
pub async fn decide(key: &HostKeyInfo, verdict: Verdict, verifier: &Arc<dyn HostKeyVerifier>) -> Result<Trust> {
    match verdict {
        Verdict::Known => Ok(Trust::Known),
        Verdict::Changed { file, line } => Err(HopError::HostKeyChanged {
            host: key.host.clone(),
            fingerprint: key.fingerprint.clone(),
            file,
            line,
        }),
        Verdict::Unknown if verifier.trust_new_host(key.clone()).await => Ok(Trust::Remember),
        Verdict::Unknown => Err(HopError::HostKeyRejected { host: key.host.clone(), fingerprint: key.fingerprint.clone() }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Always(bool);
    #[async_trait]
    impl HostKeyVerifier for Always {
        async fn trust_new_host(&self, _: HostKeyInfo) -> bool { self.0 }
    }

    #[tokio::test]
    async fn never_asks_about_a_changed_key() {
        let key = HostKeyInfo { host: "h".into(), port: 22, key_type: "ssh-ed25519".into(), fingerprint: "SHA256:x".into() };
        let yes: Arc<dyn HostKeyVerifier> = Arc::new(Always(true));
        let no: Arc<dyn HostKeyVerifier> = Arc::new(Always(false));
        assert_eq!(decide(&key, Verdict::Known, &no).await, Ok(Trust::Known));
        assert_eq!(decide(&key, Verdict::Unknown, &yes).await, Ok(Trust::Remember));
        assert!(matches!(decide(&key, Verdict::Unknown, &no).await, Err(HopError::HostKeyRejected { .. })));
        let changed = Verdict::Changed { file: "known_hosts".into(), line: 3 };
        assert!(matches!(decide(&key, changed, &yes).await, Err(HopError::HostKeyChanged { line: 3, .. })));
    }
}
