//! The passcode, and the reset for someone who forgot it. Only temporary files and pretend vaults.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use hop_core::application::passcode::PasscodeService;
use hop_core::application::reset::Reset;
use hop_core::domain::activity::{ActivityLog, LogLevel};
use hop_core::domain::app_data::{AppData, DataKind};
use hop_core::domain::error::{HopError, Result};
use hop_core::domain::passcode::{Hashed, Passcode, PasscodeAnswer::*, PasscodeHasher, PasscodeVault, RULES};
use hop_core::domain::site::{SecretVault, Site, SiteRepository};
use hop_core::domain::ssh_key::{KeyKind, SshKeyStore};
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::container::AppDataFiles;
use hop_core::infrastructure::drift_data::Leftovers;
use hop_core::infrastructure::known_hosts::KnownHosts;
use hop_core::infrastructure::passcode_hash::Pbkdf2;
use hop_core::infrastructure::sites_file::SitesFile;
use hop_core::infrastructure::ssh_keys::SshKeyFolder;

/// A vault in memory. `stuck` makes it refuse changes, as a locked Keychain does.
#[derive(Default)]
struct Vault {
    passcode: Mutex<Option<Passcode>>,
    secrets: Mutex<HashMap<String, String>>,
    stuck: Mutex<bool>,
}

impl Vault {
    fn change(&self) -> Result<()> {
        if *self.stuck.lock().unwrap() { Err(HopError::local("locked")) } else { Ok(()) }
    }
}

impl PasscodeVault for Vault {
    fn get(&self) -> Result<Option<Passcode>> {
        Ok(self.passcode.lock().unwrap().clone())
    }
    fn put(&self, p: &Passcode) -> Result<()> {
        self.change()?;
        *self.passcode.lock().unwrap() = Some(p.clone());
        Ok(())
    }
    fn remove(&self) -> Result<()> {
        self.change()?;
        *self.passcode.lock().unwrap() = None;
        Ok(())
    }
}

impl SecretVault for Vault {
    fn get(&self, id: &str) -> Result<Option<String>> {
        Ok(self.secrets.lock().unwrap().get(id).cloned())
    }
    fn put(&self, id: &str, secret: &str) -> Result<()> {
        self.secrets.lock().unwrap().insert(id.into(), secret.into());
        Ok(())
    }
    fn remove(&self, id: &str) -> Result<()> {
        self.change()?;
        self.secrets.lock().unwrap().remove(id);
        Ok(())
    }
    fn remove_all(&self) -> Result<()> {
        self.change()?;
        self.secrets.lock().unwrap().clear();
        Ok(())
    }
}

/// The real hash with little work, to keep the tests quick.
const QUICK: Pbkdf2 = Pbkdf2 { rounds: 10 };

fn service(vault: &Arc<Vault>, clock: fn() -> u64) -> PasscodeService {
    PasscodeService::new(RULES, vault.clone(), Arc::new(QUICK), clock)
}

#[test]
fn only_the_right_passcode_opens() {
    let vault = Arc::new(Vault::default());
    let s = service(&vault, || 1_000);
    assert!(!s.is_set().unwrap());
    assert!(s.try_code("1234").is_err(), "nothing to try against");
    assert!(s.set("123").is_err() && !s.is_set().unwrap(), "too short");
    s.set("pässword 1").unwrap();
    assert_eq!(s.try_code("pässword 1").unwrap(), Right);
    for wrong in ["", "pässword", "PÄSSWORD 1", "pässword 1 "] {
        assert_eq!(s.try_code(wrong).unwrap(), Wrong, "{wrong}");
    }
    s.set("4321").unwrap();
    assert_eq!(s.try_code("pässword 1").unwrap(), Wrong, "the old one is gone");
    assert_eq!(s.try_code("4321").unwrap(), Right);
    s.remove().unwrap();
    assert!(!s.is_set().unwrap());
}

#[test]
fn five_wrong_tries_mean_a_minute_even_in_a_new_process() {
    static NOW: AtomicU64 = AtomicU64::new(1_000);
    let clock: fn() -> u64 = || NOW.load(Ordering::SeqCst);
    let vault = Arc::new(Vault::default());
    let s = service(&vault, clock);
    s.set("1234").unwrap();
    // A right one in between starts the count again.
    (0..4).for_each(|_| assert_eq!(s.try_code("no").unwrap(), Wrong));
    assert_eq!(s.try_code("1234").unwrap(), Right);
    (0..4).for_each(|_| assert_eq!(s.try_code("no").unwrap(), Wrong));
    assert_eq!(s.try_code("no").unwrap(), Wait { secs: 60 });
    NOW.store(1_020, Ordering::SeqCst);
    let reopened = service(&vault, clock);
    assert_eq!(reopened.wait().unwrap(), 40);
    assert_eq!(reopened.try_code("1234").unwrap(), Wait { secs: 40 }, "not even the right one");
    // Setting the clock back doesn't stop entry for longer than a minute from then.
    NOW.store(500, Ordering::SeqCst);
    assert_eq!(reopened.try_code("1234").unwrap(), Wait { secs: 60 });
    NOW.store(560, Ordering::SeqCst);
    assert_eq!((reopened.wait().unwrap(), reopened.try_code("1234").unwrap()), (0, Right));
}

#[test]
fn a_try_counts_before_it_is_checked() {
    /// Looks at what the vault holds while a passcode is being checked.
    struct Spy(Arc<Vault>, Mutex<Vec<u32>>);
    impl PasscodeHasher for Spy {
        fn hash(&self, code: &str) -> Result<Hashed> { QUICK.hash(code) }
        fn matches(&self, _: &str, _: &Hashed) -> bool {
            self.1.lock().unwrap().push(self.0.passcode.lock().unwrap().as_ref().unwrap().wrong_tries);
            false
        }
    }
    let vault = Arc::new(Vault::default());
    let spy = Arc::new(Spy(vault.clone(), Mutex::default()));
    let s = PasscodeService::new(RULES, vault.clone(), spy.clone(), || 1);
    s.set("1234").unwrap();
    (0..2).for_each(|_| assert_eq!(s.try_code("x").unwrap(), Wrong));
    assert_eq!(*spy.1.lock().unwrap(), [1, 2]);
    *vault.stuck.lock().unwrap() = true;
    assert!(s.try_code("x").is_err());
    assert_eq!(spy.1.lock().unwrap().len(), 2, "a try that can't be counted isn't checked");
}

#[test]
fn the_passcode_itself_is_never_kept() {
    let (a, b) = (Pbkdf2::default().hash("correct horse").unwrap(), QUICK.hash("correct horse").unwrap());
    assert!(a.rounds >= 600_000);
    assert_ne!(a.salt, b.salt);
    assert!(Pbkdf2::default().matches("correct horse", &a) && QUICK.matches("correct horse", &a), "each hash knows its own rounds");
    assert!(!QUICK.matches("correct horse", &Hashed { hash: vec![], ..b.clone() }));
    let text = serde_json::to_string(&Passcode::new(b.clone())).unwrap();
    assert!(!text.contains("correct"));
    assert_eq!(serde_json::from_str::<Passcode>(&text).unwrap(), Passcode::new(b));
}

struct Home {
    dir: tempfile::TempDir,
    vault: Arc<Vault>,
    reset: Reset,
}

/// A Hop with a server, its password, a key, a trusted server and a passcode,
/// next to files that aren't Hop's.
fn home() -> Home {
    let dir = tempfile::tempdir().unwrap();
    let (hop, ssh) = (dir.path().join("Hop"), dir.path().join("ssh"));
    let vault = Arc::new(Vault::default());
    let passcode = Arc::new(service(&vault, || 1));
    passcode.set("1234").unwrap();
    let sites = Arc::new(SitesFile::new(hop.join("sites.json")));
    sites.replace_all(&[Site { id: "a".into(), ..Site::local() }]).unwrap();
    SecretVault::put(&*vault, "a", "pw").unwrap();
    SecretVault::put(&*vault, "of a server no list knows", "pw").unwrap();
    let keys = Arc::new(SshKeyFolder::new(hop.join("keys")));
    keys.generate("mine", KeyKind::Ed25519, None).unwrap();
    // The user's own files: a key, one Hop's folder links to, and a note.
    let own = SshKeyFolder::new(ssh.clone()).generate("own", KeyKind::Ed25519, None).unwrap();
    std::os::unix::fs::symlink(&own.path, hop.join("keys/link")).unwrap();
    std::fs::write(hop.join("keys/notes.txt"), "keep").unwrap();
    std::fs::write(hop.join("known_hosts"), "h ssh-ed25519 AAAA\n").unwrap();
    std::fs::write(ssh.join("known_hosts"), "h ssh-ed25519 AAAA\n").unwrap();
    let hosts = Arc::new(KnownHosts { primary: hop.join("known_hosts"), extra: vec![ssh.join("known_hosts")] });
    let app_data = Arc::new(AppDataFiles { folder: hop.clone() });
    DataKind::ALL.iter().for_each(|k| app_data.put(*k, b"[]").unwrap());
    let log = Arc::new(MemoryLog::default());
    log.record("h", LogLevel::Info, "hello".into());
    Home { dir, vault: vault.clone(), reset: Reset { sites, app_data, secrets: vault, keys, hosts, drift: Arc::new(Leftovers { folders: None, secrets: vec![] }), log, passcode } }
}

#[test]
fn a_reset_removes_what_hop_saved_and_nothing_else() {
    let h = home();
    let at = |p: &str| h.dir.path().join(p);
    let before = std::fs::read(at("ssh/own")).unwrap();
    h.reset.run().unwrap();
    assert!(h.reset.sites.all().unwrap().is_empty());
    assert!(h.vault.secrets.lock().unwrap().is_empty());
    assert!(!h.reset.passcode.is_set().unwrap());
    assert!(h.reset.log.lines(None).is_empty());
    for gone in ["Hop/keys/mine", "Hop/keys/mine.pub", "Hop/keys/link", "Hop/known_hosts", "Hop/tags.json", "Hop/rules.json", "Hop/folders.json", "Hop/opened.json"] {
        assert!(std::fs::symlink_metadata(at(gone)).is_err(), "{gone} is still there");
    }
    assert_eq!(std::fs::read(at("ssh/own")).unwrap(), before);
    for kept in ["ssh/own.pub", "ssh/known_hosts", "Hop/keys/notes.txt"] {
        assert!(at(kept).exists(), "{kept} is gone");
    }
    h.reset.run().expect("nothing left is fine too");
}

#[test]
fn a_reset_that_fails_keeps_the_passcode() {
    let h = home();
    *h.vault.stuck.lock().unwrap() = true;
    assert!(h.reset.run().is_err());
    assert!(h.reset.passcode.is_set().unwrap());
    assert_eq!(h.reset.sites.all().unwrap().len(), 1, "the list still says whose passwords are left");
    *h.vault.stuck.lock().unwrap() = false;
    h.reset.run().unwrap();
    assert!(!h.reset.passcode.is_set().unwrap());
}

#[test]
fn a_damaged_server_list_does_not_stop_a_reset() {
    let h = home();
    std::fs::write(Path::new(h.dir.path()).join("Hop/sites.json"), "{ half").unwrap();
    h.reset.run().unwrap();
    assert!(h.reset.sites.all().unwrap().is_empty() && !h.reset.passcode.is_set().unwrap());
    assert!(h.vault.secrets.lock().unwrap().is_empty(), "passwords go too");
}
