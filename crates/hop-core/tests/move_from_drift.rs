//! Moving what Drift saved to Hop. Only temporary folders and pretend vaults.

use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex};

use hop_core::application::move_from_drift::MoveFromDrift;
use hop_core::application::passcode::PasscodeService;
use hop_core::domain::drift::{DataFolders, DriftLeftovers, DriftSettings, MoveOutcome, MoveStage, SecretItems};
use hop_core::domain::error::{HopError, Result};
use hop_core::domain::passcode::{Passcode, PasscodeAnswer, PasscodeHasher, PasscodeVault, RULES};
use hop_core::domain::site::{AuthMethod, Site, SiteExchange, SiteRepository};
use hop_core::domain::ssh_key::{KeyKind, SshKeyStore};
use hop_core::infrastructure::drift_data::{DriftFolders, Leftovers};
use hop_core::infrastructure::passcode_hash::Pbkdf2;
use hop_core::infrastructure::sites_file::{ExportedSites, SitesFile};
use hop_core::infrastructure::ssh_keys::SshKeyFolder;

/// Lets so many steps pass; the next one fails, or stops the app on the spot.
#[derive(Default)]
struct Fuse(Mutex<Option<(usize, bool)>>);

impl Fuse {
    fn set(&self, steps: usize, stops: bool) {
        *self.0.lock().unwrap() = Some((steps, stops));
    }
    /// Returns whether it went off.
    fn clear(&self) -> bool {
        matches!(self.0.lock().unwrap().take(), Some((0, _)))
    }
    fn step(&self) -> Result<()> {
        let stops = match &mut *self.0.lock().unwrap() {
            None => return Ok(()),
            Some((0, stops)) => *stops,
            Some((left, _)) => {
                *left -= 1;
                return Ok(());
            }
        };
        if stops { std::panic::panic_any("stopped") } else { Err(HopError::local("no")) }
    }
}

struct Items(Mutex<BTreeMap<String, String>>, Arc<Fuse>);

impl Items {
    fn all(&self) -> BTreeMap<String, String> {
        self.0.lock().unwrap().clone()
    }
}

impl SecretItems for Items {
    fn names(&self) -> Result<Vec<String>> {
        self.1.step()?;
        Ok(self.all().into_keys().collect())
    }
    fn get(&self, name: &str) -> Result<Option<String>> {
        self.1.step()?;
        Ok(self.all().get(name).cloned())
    }
    fn put(&self, name: &str, secret: &str) -> Result<()> {
        self.1.step()?;
        self.0.lock().unwrap().insert(name.into(), secret.into());
        Ok(())
    }
    fn remove(&self, name: &str) -> Result<()> {
        self.1.step()?;
        self.0.lock().unwrap().remove(name);
        Ok(())
    }
}

#[derive(Default)]
struct Settings {
    drift: Mutex<Option<&'static str>>,
    hop: Mutex<Option<&'static str>>,
    running: AtomicBool,
    fuse: Arc<Fuse>,
}

impl DriftSettings for Settings {
    fn drift_is_running(&self) -> bool { self.running.load(SeqCst) }
    fn drift_has_any(&self) -> bool { self.drift.lock().unwrap().is_some() }
    fn hop_has_any(&self) -> bool { self.hop.lock().unwrap().is_some() }
    fn copy(&self) -> bool {
        if self.fuse.step().is_err() {
            return false;
        }
        let old = *self.drift.lock().unwrap();
        *self.hop.lock().unwrap() = old;
        true
    }
    fn remove_drifts(&self) -> bool {
        let fine = self.fuse.step().is_ok();
        if fine {
            *self.drift.lock().unwrap() = None;
        }
        fine
    }
}

struct Folders(DriftFolders, Arc<Fuse>);

impl DataFolders for Folders {
    fn stage(&self) -> Result<MoveStage> { self.1.step()?; self.0.stage() }
    fn begin(&self) -> Result<()> { self.1.step()?; self.0.begin() }
    fn prepare_paths(&self) -> Result<()> { self.1.step()?; self.0.prepare_paths() }
    fn rename(&self) -> Result<()> { self.1.step()?; self.0.rename() }
    fn settle(&self) -> Result<()> { self.1.step()?; self.0.settle() }
    fn move_opened_files(&self) -> Result<()> { self.1.step()?; self.0.move_opened_files() }
    fn finish(&self) -> Result<()> { self.1.step()?; self.0.finish() }
}

struct Mac {
    dir: tempfile::TempDir,
    folders: DriftFolders,
    settings: Arc<Settings>,
    /// Drift's passcode, Hop's, Drift's passwords, Hop's.
    items: [Arc<Items>; 4],
    fuse: Arc<Fuse>,
}

const QUICK: Pbkdf2 = Pbkdf2 { rounds: 10 };

impl Mac {
    fn empty() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let at = |p: &str| dir.path().join(p);
        let folders = DriftFolders { drift: at("Support/Drift"), hop: at("Support/Hop"), drift_caches: at("Caches/Drift"), hop_caches: at("Caches/Hop") };
        std::fs::create_dir_all(at("Support")).unwrap();
        std::fs::create_dir_all(at("Caches")).unwrap();
        let fuse = Arc::new(Fuse::default());
        let items = [(); 4].map(|()| Arc::new(Items(Mutex::default(), fuse.clone())));
        Mac { dir, folders, settings: Arc::new(Settings { fuse: fuse.clone(), ..Default::default() }), items, fuse }
    }

    /// With servers, a key, passwords, settings, an opened file, and a passcode with 4 wrong tries.
    fn with_drift() -> Self {
        let mac = Mac::empty();
        let drift = &mac.folders.drift;
        let key = SshKeyFolder::new(drift.join("keys")).generate("mine", KeyKind::Ed25519, None).unwrap();
        let site = |id: &str, path: String| Site { id: id.into(), auth: AuthMethod::PrivateKey { path }, ..Site::local() };
        SitesFile::new(drift.join("sites.json")).replace_all(&[site("a", key.path), site("b", "/u/.ssh/id".into())]).unwrap();
        std::fs::write(drift.join("known_hosts"), "h ssh-ed25519 AAAA\n").unwrap();
        let tab = serde_json::json!({ "folders": ["Work"], "session": [{ "localPath": drift.join("keys"), "selected": true }] });
        std::fs::write(drift.join("folders.json"), tab.to_string()).unwrap();
        std::fs::create_dir_all(mac.folders.drift_caches.join("Opened/x")).unwrap();
        *mac.settings.drift.lock().unwrap() = Some("dark");
        let passcode = Passcode { wrong_tries: 4, ..Passcode::new(QUICK.hash("1234").unwrap()) };
        mac.items[0].0.lock().unwrap().insert("passcode".into(), serde_json::to_string(&passcode).unwrap());
        mac.items[2].0.lock().unwrap().extend([("a".into(), "pw a".into()), ("gone".into(), "pw of no server".into())]);
        mac
    }

    fn run(&self) -> Result<MoveOutcome> {
        let secrets: Vec<(Arc<dyn SecretItems>, Arc<dyn SecretItems>)> =
            vec![(self.items[0].clone(), self.items[1].clone()), (self.items[2].clone(), self.items[3].clone())];
        MoveFromDrift { folders: Arc::new(Folders(self.folders.clone(), self.fuse.clone())), settings: self.settings.clone(), secrets }.run()
    }

    /// Every file by its path, without the move's own.
    fn files(&self, folder: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
        fn walk(dir: &Path, top: &Path, out: &mut BTreeMap<PathBuf, Vec<u8>>) {
            for e in std::fs::read_dir(dir).into_iter().flatten() {
                let p = e.unwrap().path();
                if p.is_dir() {
                    walk(&p, top, out)
                } else if !p.file_name().unwrap().to_string_lossy().starts_with('.') {
                    out.insert(p.strip_prefix(top).unwrap().into(), std::fs::read(&p).unwrap());
                }
            }
        }
        let mut out = BTreeMap::new();
        walk(folder, folder, &mut out);
        out
    }

    fn drifts(&self) -> (BTreeMap<PathBuf, Vec<u8>>, [BTreeMap<String, String>; 2], Option<&'static str>) {
        (self.files(&self.folders.drift), [self.items[0].all(), self.items[2].all()], *self.settings.drift.lock().unwrap())
    }

    /// Everything Hop needs is there, whether or not Drift's is gone.
    fn hop_is_complete(&self, before: &Mac, why: &str) {
        assert_eq!([self.items[1].all(), self.items[3].all()], before.drifts().1, "{why}");
        assert_eq!(*self.settings.hop.lock().unwrap(), Some("dark"), "{why}");
        let hop = &self.folders.hop;
        let sites = SitesFile::new(hop.join("sites.json")).all().unwrap();
        let AuthMethod::PrivateKey { path } = &sites[0].auth else { panic!("{why}") };
        assert_eq!(Path::new(path), hop.join("keys/mine"), "{why}");
        assert!(Path::new(path).exists(), "{why}");
        assert_eq!(sites[1].auth, AuthMethod::PrivateKey { path: "/u/.ssh/id".into() }, "{why}");
        let tabs: serde_json::Value = serde_json::from_slice(&std::fs::read(hop.join("folders.json")).unwrap()).unwrap();
        assert_eq!(tabs["session"][0]["localPath"], *hop.join("keys").to_string_lossy(), "{why}");
        assert!(hop.join("known_hosts").exists() && !self.folders.drift.exists(), "{why}");
    }

    fn nothing_of_drift_is_left(&self, why: &str) {
        assert!(!self.folders.drift.exists() && !self.folders.drift_caches.exists(), "{why}");
        assert!(self.items[0].all().is_empty() && self.items[2].all().is_empty(), "{why}");
        assert!(!self.settings.drift_has_any(), "{why}");
        let hidden = std::fs::read_dir(&self.folders.hop).unwrap().filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().starts_with('.')).count();
        assert_eq!(hidden, 0, "{why}: no marks left");
    }
}

#[test]
fn everything_moves_once() {
    let mac = Mac::with_drift();
    let before = Mac { dir: tempfile::tempdir().unwrap(), folders: mac.folders.clone(), settings: Arc::new(Settings::default()), items: [(); 4].map(|()| Arc::new(Items(Mutex::default(), Arc::default()))), fuse: Arc::default() };
    before.items[0].0.lock().unwrap().extend(mac.items[0].all());
    before.items[2].0.lock().unwrap().extend(mac.items[2].all());
    assert_eq!(mac.run().unwrap(), MoveOutcome::Moved);
    mac.hop_is_complete(&before, "moved");
    mac.nothing_of_drift_is_left("moved");
    assert!(mac.folders.hop_caches.join("Opened/x").exists());
    let (files, items) = (mac.files(&mac.folders.hop), mac.items[1].all());
    assert_eq!(mac.run().unwrap(), MoveOutcome::Nothing);
    assert_eq!((mac.files(&mac.folders.hop), mac.items[1].all()), (files, items), "a second run changes nothing");
}

#[test]
fn a_new_user_has_nothing_to_move() {
    let mac = Mac::empty();
    assert_eq!(mac.run().unwrap(), MoveOutcome::Nothing);
    assert!(!mac.folders.drift.exists() && !mac.folders.hop.exists());
}

/// Each kind alone is enough to be Hop's own.
#[test]
fn hops_own_data_wins() {
    for kind in ["file", "passcode", "password", "settings"] {
        let mac = Mac::with_drift();
        match kind {
            "file" => SitesFile::new(mac.folders.hop.join("sites.json")).replace_all(&[]).unwrap(),
            "passcode" => drop(mac.items[1].0.lock().unwrap().insert("passcode".into(), "hop's".into())),
            "password" => drop(mac.items[3].0.lock().unwrap().insert("a".into(), "hop's".into())),
            _ => *mac.settings.hop.lock().unwrap() = Some("light"),
        }
        let look = || (mac.drifts(), mac.files(&mac.folders.hop), mac.items[1].all(), mac.items[3].all(), *mac.settings.hop.lock().unwrap());
        let before = look();
        assert_eq!(mac.run().unwrap(), MoveOutcome::Nothing, "{kind}");
        assert_eq!(look(), before, "{kind}");
    }
}

/// A passcode or settings can be all there is.
#[test]
fn a_passcode_without_any_files_moves_too() {
    let mac = Mac::with_drift();
    std::fs::remove_dir_all(&mac.folders.drift).unwrap();
    std::fs::create_dir(&mac.folders.hop).unwrap();
    std::fs::write(mac.folders.hop.join(".DS_Store"), "Finder").unwrap();
    let passcode = mac.items[0].all();
    assert_eq!(mac.run().unwrap(), MoveOutcome::Moved);
    assert_eq!(mac.items[1].all(), passcode);
    mac.nothing_of_drift_is_left("no files");
}

#[test]
fn nothing_moves_while_drift_is_open() {
    let mac = Mac::with_drift();
    let before = mac.drifts();
    mac.settings.running.store(true, SeqCst);
    assert_eq!(mac.run().unwrap(), MoveOutcome::DriftIsRunning);
    assert_eq!(mac.drifts(), before);
    assert!(!mac.folders.hop.exists() && mac.items[1].all().is_empty());
    mac.settings.running.store(false, SeqCst);
    assert_eq!(mac.run().unwrap(), MoveOutcome::Moved);
}

/// Fails at every step in turn, and stops dead at every step in turn, until none is left.
#[test]
fn any_step_can_fail_or_be_the_last() {
    std::panic::set_hook(Box::new(|info| {
        if info.payload().downcast_ref::<&str>() != Some(&"stopped") {
            eprintln!("{info}");
        }
    }));
    for stops in [false, true] {
        let mut steps = 0;
        loop {
            let mac = Mac::with_drift();
            let before = Mac::empty();
            before.items[0].0.lock().unwrap().extend(mac.items[0].all());
            before.items[2].0.lock().unwrap().extend(mac.items[2].all());
            let drifts = mac.drifts();
            let why = format!("step {steps}, stops: {stops}");

            mac.fuse.set(steps, stops);
            let result = catch_unwind(AssertUnwindSafe(|| mac.run()));
            if !mac.fuse.clear() {
                assert!(steps > 20, "{steps} steps");
                break;
            }
            match result {
                // Only tidying up may fail quietly, and then Hop has everything.
                Ok(Ok(outcome)) => {
                    assert_eq!(outcome, MoveOutcome::Moved, "{why}");
                    mac.hop_is_complete(&before, &why);
                }
                // Drift's data is as it was, unless it had already become Hop's.
                _ if mac.folders.drift.exists() => assert_eq!(mac.drifts(), drifts, "{why}"),
                _ => assert_eq!(mac.items[1].all(), before.items[0].all(), "{why}: the passcode is in place"),
            }
            // The next launch.
            let again = mac.run().unwrap();
            assert!(again == MoveOutcome::Moved || matches!(result, Ok(Ok(_)) | Err(_)), "{why}");
            mac.hop_is_complete(&before, &why);
            mac.nothing_of_drift_is_left(&why);
            steps += 1;
        }
    }
    let _ = std::panic::take_hook();
}

/// Drift may be used again after a failed try. What it holds then is what counts.
#[test]
fn a_later_try_takes_what_drift_has_by_then() {
    let mac = Mac::with_drift();
    mac.fuse.set(18, false);
    assert!(mac.run().is_err());
    assert!(mac.fuse.clear() && !mac.items[1].all().is_empty(), "the passcode was copied already");
    mac.items[0].0.lock().unwrap().insert("passcode".into(), "changed".into());
    mac.items[2].0.lock().unwrap().remove("a");
    assert_eq!(mac.run().unwrap(), MoveOutcome::Moved);
    assert_eq!(mac.items[1].all()["passcode"], "changed");
    assert_eq!(mac.items[3].all().into_keys().collect::<Vec<_>>(), ["gone"]);
}

struct OneItem(Arc<Items>);

impl PasscodeVault for OneItem {
    fn get(&self) -> Result<Option<Passcode>> {
        Ok(self.0.all().get("passcode").map(|t| serde_json::from_str(t).unwrap()))
    }
    fn put(&self, p: &Passcode) -> Result<()> {
        self.0.put("passcode", &serde_json::to_string(p).unwrap())
    }
    fn remove(&self) -> Result<()> {
        SecretItems::remove(&*self.0, "passcode")
    }
}

#[test]
fn the_passcode_and_its_wrong_tries_are_kept() {
    let open = |mac: &Mac| PasscodeService::new(RULES, Arc::new(OneItem(mac.items[1].clone())), Arc::new(QUICK), || 1_000);
    let mac = Mac::with_drift();
    mac.run().unwrap();
    assert!(open(&mac).is_set().unwrap());
    assert_eq!(open(&mac).try_code("1234").unwrap(), PasscodeAnswer::Right);
    let mac = Mac::with_drift();
    mac.run().unwrap();
    assert_eq!(open(&mac).try_code("0000").unwrap(), PasscodeAnswer::Wait { secs: 60 }, "the fifth wrong try, not the first");
}

#[test]
fn a_damaged_list_moves_as_it_is() {
    let mac = Mac::with_drift();
    std::fs::write(mac.folders.drift.join("sites.json"), "{ half").unwrap();
    mac.run().unwrap();
    assert_eq!(std::fs::read(mac.folders.hop.join("sites.json")).unwrap(), b"{ half");
}

/// Drift's own leftovers go. Files it didn't make stay, and so does what its links point to.
#[test]
fn a_reset_takes_leftovers_along() {
    let mac = Mac::with_drift();
    let own = mac.dir.path().join("own");
    std::fs::copy(mac.folders.drift.join("keys/mine"), &own).unwrap();
    std::os::unix::fs::symlink(&own, mac.folders.drift.join("keys/link")).unwrap();
    let left = Leftovers { folders: Some(mac.folders.clone()), secrets: vec![mac.items[0].clone(), mac.items[2].clone()] };
    left.remove().unwrap();
    assert!(!mac.folders.drift.exists() && !mac.folders.drift_caches.exists() && own.exists());
    assert!(mac.items[0].all().is_empty() && mac.items[2].all().is_empty());
    *mac.settings.drift.lock().unwrap() = None;
    assert_eq!(mac.run().unwrap(), MoveOutcome::Nothing, "nothing comes back");
    left.remove().expect("nothing left is fine too");

    let mac = Mac::with_drift();
    std::fs::write(mac.folders.drift.join("notes.txt"), "keep").unwrap();
    let left = Leftovers { folders: Some(mac.folders.clone()), secrets: vec![mac.items[0].clone()] };
    mac.fuse.set(0, false);
    assert!(left.remove().is_err(), "a stuck vault is reported");
    mac.fuse.clear();
    left.remove().unwrap();
    assert_eq!(mac.files(&mac.folders.drift).into_keys().collect::<Vec<_>>(), [PathBuf::from("notes.txt")]);
}

/// What Drift wrote with Export, letter for letter.
#[test]
fn reads_a_server_list_drift_exported() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("Drift Servers.json");
    std::fs::write(&path, r#"[{"id":"1","name":"Prod","protocol":"sftp","host":"example.com","port":22,"username":"deploy",
        "auth":{"kind":"privateKey","path":"/u/.ssh/id"},"remotePath":"/var/www","localPath":"","folder":"Work","region":""}]"#).unwrap();
    let sites = ExportedSites.read(&path.to_string_lossy()).unwrap();
    assert_eq!((sites.len(), sites[0].host.as_str(), sites[0].folder.as_str()), (1, "example.com", "Work"));
}
