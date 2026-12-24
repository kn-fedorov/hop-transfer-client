//! SSH keys on disk.
//!
//! Keys Hop generates or imports live in Hop's own folder (owner-only).
//! Keys in ~/.ssh are listed so they can be picked, but never changed.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use russh::keys::ssh_key::{Algorithm, EcdsaCurve, HashAlg, LineEnding, PrivateKey};

use super::container;
use super::support_dir::ensure_private;
use crate::domain::error::{HopError, Result};
use crate::domain::ssh_key::{KeyKind, SshKeyInfo, SshKeyStore};

pub struct SshKeyFolder {
    folder: PathBuf,
}

fn label(alg: &Algorithm) -> String {
    match alg {
        Algorithm::Ed25519 => "Ed25519".into(),
        Algorithm::Rsa { .. } => "RSA".into(),
        Algorithm::Ecdsa { .. } => "ECDSA".into(),
        other => other.as_str().to_string(),
    }
}

fn info(path: &Path, managed: bool) -> Option<SshKeyInfo> {
    let text = String::from_utf8(container::read(path).ok()?).ok()?;
    let key = PrivateKey::from_openssh(&text).ok()?;
    let public = key.public_key();
    let file = path.file_name()?.to_string_lossy().into_owned();
    let comment = public.comment().to_string();
    Some(SshKeyInfo {
        name: if comment.is_empty() { file } else { comment },
        path: path.to_string_lossy().into_owned(),
        algorithm: label(&key.algorithm()),
        fingerprint: public.fingerprint(HashAlg::Sha256).to_string(),
        public_key: public.to_openssh().unwrap_or_default(),
        encrypted: key.is_encrypted(),
        managed,
    })
}

impl SshKeyFolder {
    pub fn new(folder: PathBuf) -> Self {
        SshKeyFolder { folder }
    }

    fn file_name_for(&self, name: &str) -> String {
        let slug: String = name.chars().map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' }).collect();
        let slug = slug.trim_matches('-').to_string();
        let base = if slug.is_empty() { "key".to_string() } else { slug };
        (1..).map(|n| if n == 1 { base.clone() } else { format!("{base}-{n}") }).find(|c| !self.folder.join(c).exists()).unwrap()
    }

    fn write(&self, key: &PrivateKey, name: &str) -> Result<SshKeyInfo> {
        // One at a time, so two keys never get the same free name.
        static WRITING: Mutex<()> = Mutex::new(());
        let _one = WRITING.lock().unwrap_or_else(|e| e.into_inner());
        ensure_private(self.folder.parent().unwrap_or(&self.folder));
        let path = self.folder.join(self.file_name_for(name));
        let text = key.to_openssh(LineEnding::LF).map_err(|e| HopError::local(format!("Couldn't save the key: {e}")))?;
        container::write(&path, text.as_bytes())?;
        let public = key.public_key().to_openssh().unwrap_or_default();
        container::write(&path.with_extension("pub"), format!("{public}\n").as_bytes())?;
        info(&path, true).ok_or_else(|| HopError::local("The new key couldn't be read back."))
    }
}

impl SshKeyStore for SshKeyFolder {
    fn all(&self) -> Vec<SshKeyInfo> {
        let mut out = Vec::new();
        let mut scan = |dir: PathBuf, managed: bool| {
            let Ok(rd) = std::fs::read_dir(&dir) else { return };
            let mut paths: Vec<PathBuf> = rd.filter_map(|e| e.ok()).map(|e| e.path())
                .filter(|p| p.is_file() && p.extension().is_none_or(|e| e != "pub"))
                .collect();
            paths.sort();
            out.extend(paths.iter().filter_map(|p| info(p, managed)));
        };
        scan(self.folder.clone(), true);
        if let Some(home) = dirs::home_dir() {
            scan(home.join(".ssh"), false);
        }
        out
    }

    fn generate(&self, name: &str, kind: KeyKind, passphrase: Option<String>) -> Result<SshKeyInfo> {
        let mut rng = rand::rng();
        let alg = match kind {
            KeyKind::Ed25519 => Algorithm::Ed25519,
            KeyKind::Rsa => Algorithm::Rsa { hash: Some(HashAlg::Sha512) },
            KeyKind::Ecdsa => Algorithm::Ecdsa { curve: EcdsaCurve::NistP256 },
        };
        let mut key = PrivateKey::random(&mut rng, alg).map_err(|e| HopError::local(format!("Couldn't make the key: {e}")))?;
        key.set_comment(name.trim());
        if let Some(p) = passphrase.filter(|p| !p.is_empty()) {
            key = key.encrypt(&mut rng, p.as_bytes()).map_err(|e| HopError::local(format!("Couldn't protect the key: {e}")))?;
        }
        self.write(&key, name)
    }

    fn import(&self, path: &str) -> Result<SshKeyInfo> {
        let text = std::fs::read_to_string(path)?;
        let key = PrivateKey::from_openssh(&text).map_err(|_| HopError::local("That file isn't an OpenSSH private key."))?;
        let name = Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "key".into());
        let comment = key.public_key().comment().to_string();
        self.write(&key, if comment.is_empty() { &name } else { &comment })
    }

    fn remove(&self, path: &str) -> Result<()> {
        let p = PathBuf::from(path);
        let dir = self.folder.canonicalize()?;
        if p.canonicalize()?.parent() != Some(dir.as_path()) {
            return Err(HopError::local("Only keys Hop made or imported can be removed here."));
        }
        std::fs::remove_file(&p)?;
        let _ = std::fs::remove_file(p.with_extension("pub"));
        Ok(())
    }

    fn remove_all(&self) -> Result<()> {
        // For a link this takes the link away, never the key it points to.
        for key in self.all().into_iter().filter(|k| k.managed) {
            std::fs::remove_file(&key.path)?;
            let _ = std::fs::remove_file(Path::new(&key.path).with_extension("pub"));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_lists_and_removes_keys() {
        let home = tempfile::tempdir().unwrap();
        let store = SshKeyFolder::new(home.path().join("keys"));
        let managed = || store.all().iter().filter(|k| k.managed).count();
        let k = store.generate("Studio deploy", KeyKind::Ed25519, Some("pw".into())).unwrap();
        assert!(k.encrypted && k.algorithm == "Ed25519" && k.public_key.starts_with("ssh-ed25519 "));
        assert!(k.path.ends_with("studio-deploy"));
        let again = store.generate("Studio deploy", KeyKind::Ecdsa, None).unwrap();
        assert!(again.path.ends_with("studio-deploy-2") && !again.encrypted);
        assert_eq!(managed(), 2);
        store.remove(&k.path).unwrap();
        assert_eq!(managed(), 1);
        let outside = home.path().join("other");
        std::fs::write(&outside, "x").unwrap();
        assert!(store.remove(&outside.to_string_lossy()).is_err(), "only keys in Hop's folder can go");
    }
}
