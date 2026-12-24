//! What Hop keeps on disk: private, whole, and free of secrets.

use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use hop_core::domain::activity::{ActivityLog, LogLevel};
use hop_core::domain::site::{Site, SiteExchange, SiteRepository};
use hop_core::domain::ssh_key::{KeyKind, SshKeyStore};
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::sites_file::{ExportedSites, SitesFile};
use hop_core::infrastructure::ssh_keys::SshKeyFolder;

fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).unwrap().permissions().mode() & 0o777
}

#[test]
fn files_are_for_their_owner_only() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("Hop");
    SitesFile::new(home.join("sites.json")).replace_all(&[Site::local()]).unwrap();
    assert_eq!((mode(&home), mode(&home.join("sites.json"))), (0o700, 0o600));
    let key = SshKeyFolder::new(home.join("keys")).generate("k", KeyKind::Ed25519, None).unwrap();
    assert_eq!((mode(&home.join("keys")), mode(Path::new(&key.path))), (0o700, 0o600));
}

#[test]
fn a_damaged_list_is_reported_and_left_alone() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("sites.json");
    let file = SitesFile::new(path.clone());
    assert_eq!(file.all().unwrap(), [], "no list yet is an empty one");
    std::fs::write(&path, "{ half a").unwrap();
    assert!(file.all().is_err());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ half a");
}

#[test]
fn exported_servers_come_back() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("My Servers.json").to_string_lossy().into_owned();
    let sites = [Site { name: "Größe".into(), ..Site::local() }];
    ExportedSites.write(&path, &sites).unwrap();
    assert_eq!(ExportedSites.read(&path).unwrap(), sites);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1, "no temporary file left");
    std::fs::write(&path, "[]x").unwrap();
    assert!(ExportedSites.read(&path).is_err());
    assert!(ExportedSites.read("/no/such/file.json").is_err(), "a missing file is not an empty list");
}

#[test]
fn keys_can_be_imported_but_only_keys() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = (SshKeyFolder::new(dir.path().join("a")), SshKeyFolder::new(dir.path().join("b")));
    let made = a.generate("../../sneaky name", KeyKind::Ed25519, Some("pw".into())).unwrap();
    assert_eq!(Path::new(&made.path).parent().unwrap(), dir.path().join("a"));
    let copy = b.import(&made.path).unwrap();
    assert_eq!((copy.fingerprint, copy.encrypted), (made.fingerprint.clone(), true));
    let public = format!("{}.pub", made.path);
    assert!(b.import(&public).is_err(), "a public key is not a key to sign in with");
    assert!(b.remove(&made.path).is_err(), "not this folder's");
    std::os::unix::fs::symlink(&made.path, dir.path().join("b/link")).unwrap();
    assert!(b.remove(&dir.path().join("b/link").to_string_lossy()).is_err(), "not through a link either");
    assert!(Path::new(&made.path).exists());
}

#[test]
fn the_log_keeps_the_latest_lines_only() {
    let log = MemoryLog::default();
    (0..6000).for_each(|i| log.record(if i % 2 == 0 { "a" } else { "b" }, LogLevel::Info, i.to_string()));
    let all = log.lines(None);
    assert_eq!((all.len(), all[0].message.as_str(), all[4999].message.as_str()), (5000, "1000", "5999"));
    assert_eq!(log.lines(Some("a")).len(), 2500);
    log.clear();
    assert!(log.lines(None).is_empty());
}
