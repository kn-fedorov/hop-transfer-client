//! Host keys in OpenSSH known_hosts files. What to do about them is decided in `domain::host_key`.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use aws_lc_rs::hmac;
use russh::keys::ssh_key::known_hosts::HostPatterns;
use russh::keys::{HashAlg, PublicKey};

use super::container;
use super::support_dir::support_dir;
use crate::domain::error::{HopError, Result};
use crate::domain::host_key::{self, HostKeyInfo, HostKeyVerifier, Trust, TrustedHosts, Verdict};

#[derive(Debug, Clone)]
pub struct KnownHosts {
    /// Hop's own file. New keys are written here.
    pub primary: PathBuf,
    /// Read-only extras, normally ~/.ssh/known_hosts.
    pub extra: Vec<PathBuf>,
}

impl Default for KnownHosts {
    fn default() -> Self {
        let mut extra = Vec::new();
        if let Some(home) = dirs::home_dir() {
            extra.push(home.join(".ssh/known_hosts"));
        }
        KnownHosts { primary: support_dir().join("known_hosts"), extra }
    }
}

impl TrustedHosts for KnownHosts {
    fn forget_all(&self) -> Result<()> {
        Ok(container::remove(&self.primary)?)
    }
}

pub fn key_info(host: &str, port: u16, key: &PublicKey) -> HostKeyInfo {
    HostKeyInfo {
        host: host.to_string(),
        port,
        key_type: key.algorithm().to_string(),
        fingerprint: key.fingerprint(HashAlg::Sha256).to_string(),
    }
}

/// The line that calls this key back, if any. Whatever server it names: a key that leaked
/// for one is good for none.
fn revoked(known_hosts: &str, key: &PublicKey) -> Option<usize> {
    let calls_back = |line: &str| {
        let mut words = line.split_whitespace();
        words.next() == Some("@revoked")
            && words.nth(2).is_some_and(|k| russh::keys::parse_public_key_base64(k).is_ok_and(|k| k.key_data() == key.key_data()))
    };
    known_hosts.lines().position(calls_back).map(|i| i + 1)
}

fn name_in_list(host: &str, port: u16) -> String {
    if port == 22 { host.to_string() } else { format!("[{host}]:{port}") }
}

/// Whether the first word of a line names this server.
fn names(word: &str, name: &str) -> std::result::Result<bool, russh::keys::Error> {
    Ok(match word.parse::<HostPatterns>()? {
        HostPatterns::Patterns(all) => all.iter().any(|p| p == name),
        HostPatterns::HashedName { salt, hash } => {
            let salt = hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, &salt);
            hmac::verify(&salt, name.as_bytes(), &hash).is_ok()
        }
    })
}

/// What russh's `check_known_hosts_path` does, for a list that is already in memory: Hop's
/// own comes out of its container. A key that doesn't match wins over one that does.
fn check_text(list: &str, host: &str, port: u16, key: &PublicKey) -> std::result::Result<bool, russh::keys::Error> {
    let name = name_in_list(host, port);
    let mut known = false;
    for (i, line) in list.lines().enumerate() {
        let mut words = line.split_whitespace();
        let Some(first) = words.next().filter(|w| !w.starts_with(['#', '@'])) else { continue };
        if !names(first, &name)? {
            continue;
        }
        let recorded = russh::keys::parse_public_key_base64(words.nth(1).unwrap_or_default())?;
        if recorded.key_data() == key.key_data() {
            known = true;
        } else if recorded.algorithm() == key.algorithm() {
            return Err(russh::keys::Error::KeyChanged { line: i + 1 });
        }
    }
    Ok(known)
}

impl KnownHosts {
    /// An error when Hop's own list can't be read: asking again then would hide a changed key.
    pub fn check(&self, host: &str, port: u16, key: &PublicKey) -> Result<Verdict> {
        let mut known = false;
        for file in std::iter::once(&self.primary).chain(self.extra.iter()) {
            let own = file == &self.primary;
            let damaged = |why: String| {
                HopError::local(format!("Hop can't read its list of trusted servers ({}: {why}), so it can't tell whether this one is genuine.", file.display()))
            };
            let text = match if own { container::find(file) } else { std::fs::read(file).map(Some) } {
                Err(e) if own => return Err(damaged(e.to_string())),
                Err(_) | Ok(None) => continue,
                Ok(Some(bytes)) => String::from_utf8_lossy(&bytes).into_owned(),
            };
            if let Some(line) = revoked(&text, key) {
                return Err(HopError::local(format!(
                    "{host} uses a key that was revoked ({}, line {line}), so Hop won't connect to it.",
                    file.display()
                )));
            }
            match if own { check_text(&text, host, port, key) } else { russh::keys::check_known_hosts_path(host, port, key, file) } {
                Ok(true) => known = true,
                Ok(false) => {}
                // Any conflicting entry wins over a match elsewhere.
                Err(russh::keys::Error::KeyChanged { line }) => {
                    return Ok(Verdict::Changed { file: file.to_string_lossy().into_owned(), line: line as u64 });
                }
                Err(e) if own => return Err(damaged(e.to_string())),
                Err(_) => {} // other programs' files may hold what Hop doesn't know
            }
        }
        Ok(if known { Verdict::Known } else { Verdict::Unknown })
    }

    pub fn learn(&self, host: &str, port: u16, key: &PublicKey) -> Result<()> {
        // The file is replaced whole, so two connections must not do it at once.
        static LEARNING: Mutex<()> = Mutex::new(());
        let _one = LEARNING.lock().unwrap_or_else(|e| e.into_inner());
        let failed = |why: String| HopError::local(format!("Could not save the host key: {why}"));
        let mut text = container::find(&self.primary).map_err(|e| failed(e.to_string()))?.unwrap_or_default();
        if !text.is_empty() && !text.ends_with(b"\n") {
            text.push(b'\n');
        }
        let key = key.to_openssh().map_err(|e| failed(e.to_string()))?;
        text.extend_from_slice(format!("{} {key}\n", name_in_list(host, port)).as_bytes());
        container::write(&self.primary, &text).map_err(|e| failed(e.to_string()))
    }

    /// Returns Ok if the connection may proceed, remembering a key the user just accepted.
    pub async fn verify(&self, host: &str, port: u16, key: &PublicKey, verifier: &Arc<dyn HostKeyVerifier>) -> Result<()> {
        match host_key::decide(&key_info(host, port, key), self.check(host, port, key)?, verifier).await? {
            Trust::Known => Ok(()),
            Trust::Remember => self.learn(host, port, key),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: &str = "AAAAC3NzaC1lZDI1NTE5AAAAIJdD7y3aLq454yWBdwLWbieU1ebz9/cu7/QEXn9OIeZJ";

    /// A damaged list must not turn "this key changed" into "never seen it".
    #[test]
    fn a_damaged_list_stops_the_connection() {
        let dir = tempfile::tempdir().unwrap();
        let key = russh::keys::parse_public_key_base64(KEY).unwrap();
        let hosts = KnownHosts { primary: dir.path().join("own"), extra: vec![dir.path().join("other")] };
        assert!(matches!(hosts.check("h", 22, &key), Ok(Verdict::Unknown)));
        std::fs::write(&hosts.extra[0], "h ssh-ed25519 junk\n").unwrap();
        assert!(matches!(hosts.check("h", 22, &key), Ok(Verdict::Unknown)));
        hosts.learn("h", 22, &key).unwrap();
        assert!(matches!(hosts.check("h", 22, &key), Ok(Verdict::Known)));
        std::fs::write(&hosts.primary, "h ssh-ed25519 AAAAjunk\n").unwrap();
        assert!(matches!(hosts.check("h", 22, &key), Err(HopError::Local { .. })));
        std::fs::remove_file(&hosts.primary).unwrap();
        std::fs::create_dir(&hosts.primary).unwrap();
        assert!(matches!(hosts.check("h", 22, &key), Err(HopError::Local { .. })));
    }
}
