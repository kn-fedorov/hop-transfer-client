//! Saved servers under pressure, and host keys as OpenSSH writes them.

use std::path::Path;
use std::process::Command;

use hop_core::domain::error::HopError;
use hop_core::domain::host_key::Verdict;
use hop_core::domain::site::{Site, SiteExchange, SiteRepository};
use hop_core::infrastructure::known_hosts::KnownHosts;
use hop_core::infrastructure::sites_file::{ExportedSites, SitesFile};
use russh::keys::{parse_public_key_base64, PublicKey};

fn sites(n: usize, name: &str) -> Vec<Site> {
    (0..n).map(|i| Site { id: i.to_string(), name: name.into(), ..Site::local() }).collect()
}

fn mode(p: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(p).unwrap().permissions().mode() & 0o777
}

/// Two windows saving, and one reading, never see or leave half a list.
#[test]
fn saving_at_once_never_mixes_lists() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("in/sites.json");
    SitesFile::new(path.clone()).replace_all(&sites(1, "0")).unwrap();
    std::thread::scope(|s| {
        for t in 0..6usize {
            let path = path.clone();
            s.spawn(move || {
                let file = SitesFile::new(path);
                for i in 0..60 {
                    if t < 3 {
                        file.replace_all(&sites(1 + (t * 97 + i) % 200, &t.to_string())).unwrap();
                    } else {
                        let all = file.all().unwrap();
                        assert!(!all.is_empty() && all.iter().all(|s| s.name == all[0].name), "a mixed list");
                    }
                }
            });
        }
    });
    assert_eq!((mode(&path), mode(path.parent().unwrap())), (0o600, 0o700));
    let left: Vec<_> = std::fs::read_dir(path.parent().unwrap()).unwrap().flatten().map(|e| e.file_name()).collect();
    assert_eq!(left, ["sites.json"], "nothing is left lying around");
}

/// A damaged list is reported, and stays there to be rescued.
#[test]
fn a_damaged_list_is_an_error_not_an_empty_one() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("sites.json");
    let file = SitesFile::new(path.clone());
    file.replace_all(&sites(3, "x")).unwrap();
    let good = std::fs::read(&path).unwrap();
    for cut in [0, 1, good.len() / 2, good.len() - 1] {
        std::fs::write(&path, &good[..cut]).unwrap();
        assert!(matches!(file.all(), Err(HopError::Local { .. })), "{cut} bytes");
        assert_eq!(std::fs::read(&path).unwrap(), &good[..cut]);
    }
    std::fs::write(&path, [&good[..], b"\0\0\0"].concat()).unwrap();
    assert!(file.all().is_err());
    assert!(ExportedSites.read(&dir.path().join("none").to_string_lossy()).is_err(), "a chosen file has to be there");
}

/// A key made by OpenSSH: the words of its `.pub` file.
fn key(dir: &Path, name: &str) -> (PublicKey, String) {
    let p = dir.join(name);
    assert!(Command::new("ssh-keygen").args(["-q", "-t", "ed25519", "-N", "", "-f"]).arg(&p).status().unwrap().success());
    let line = std::fs::read_to_string(p.with_extension("pub")).unwrap();
    let words: Vec<&str> = line.split_whitespace().collect();
    (parse_public_key_base64(words[1]).unwrap(), format!("{} {}", words[0], words[1]))
}

/// Lists written by OpenSSH are understood, hashed names included.
#[test]
fn reads_known_hosts_as_openssh_writes_them() {
    let dir = tempfile::tempdir().unwrap();
    let ((a, a_text), (b, b_text)) = (key(dir.path(), "a"), key(dir.path(), "b"));
    let hosts = KnownHosts { primary: dir.path().join("own"), extra: vec![dir.path().join("ssh")] };
    let ssh = &hosts.extra[0];
    std::fs::write(ssh, format!("# mine\n\nweb.example,10.0.0.7 {a_text} me@mac\n[web.example]:2222 {b_text}\n")).unwrap();
    for hashed in [false, true] {
        if hashed {
            assert!(Command::new("ssh-keygen").args(["-q", "-H", "-f"]).arg(ssh).status().unwrap().success());
            assert!(!std::fs::read_to_string(ssh).unwrap().contains("web.example"));
        }
        let check = |host: &str, port, k| hosts.check(host, port, k).unwrap();
        assert_eq!(check("web.example", 22, &a), Verdict::Known, "hashed {hashed}");
        assert_eq!(check("10.0.0.7", 22, &a), Verdict::Known, "hashed {hashed}");
        assert!(matches!(check("web.example", 22, &b), Verdict::Changed { .. }), "hashed {hashed}");
        assert_eq!(check("web.example", 2222, &b), Verdict::Known, "hashed {hashed}");
        assert!(matches!(check("web.example", 2222, &a), Verdict::Changed { .. }), "each port has its own key");
        assert_eq!(check("other.example", 22, &a), Verdict::Unknown);
    }
    // Hop reads its own list itself; it has to come to the same answers.
    let own = KnownHosts { primary: ssh.clone(), extra: vec![] };
    let mut list = std::fs::read_to_string(ssh).unwrap();
    for hashed in [true, false] {
        if !hashed {
            list = format!("# mine\n\nweb.example,10.0.0.7 {a_text} me@mac\n[web.example]:2222\t{b_text}");
            std::fs::write(ssh, &list).unwrap();
        }
        let check = |host: &str, port, k| own.check(host, port, k).unwrap();
        assert_eq!((check("web.example", 22, &a), check("10.0.0.7", 22, &a), check("web.example", 2222, &b)), (Verdict::Known, Verdict::Known, Verdict::Known));
        assert!(matches!(check("web.example", 22, &b), Verdict::Changed { .. }), "hashed {hashed}");
        assert!(matches!(check("web.example", 2222, &a), Verdict::Changed { .. }), "hashed {hashed}");
        assert_eq!((check("other.example", 22, &a), check("web.example.evil", 22, &a)), (Verdict::Unknown, Verdict::Unknown));
    }
    // Adding to a list that doesn't end in a new line keeps the last entry whole.
    own.learn("new.example", 2022, &a).unwrap();
    assert_eq!(own.check("new.example", 2022, &a).unwrap(), Verdict::Known);
    assert_eq!(own.check("web.example", 2222, &b).unwrap(), Verdict::Known);
    assert!(std::fs::read_to_string(ssh).unwrap().starts_with(&list));
    // And OpenSSH's own tool finds what Hop wrote.
    assert!(Command::new("ssh-keygen").args(["-F", "[new.example]:2022", "-f"]).arg(ssh).output().unwrap().status.success());

    // Hop's own list agrees with one key; OpenSSH's says another. Someone is lying: refuse.
    hosts.learn("web.example", 22, &b).unwrap();
    assert!(matches!(hosts.check("web.example", 22, &b), Ok(Verdict::Changed { .. })));
    assert_eq!(mode(&hosts.primary), 0o600);
}

/// A key its owner has called back is never trusted, or put to the user.
#[test]
fn a_revoked_key_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let (a, text) = key(dir.path(), "a");
    let hosts = KnownHosts { primary: dir.path().join("own"), extra: vec![dir.path().join("ssh")] };
    std::fs::write(&hosts.extra[0], format!("web.example {text}\n@revoked * {text}\n")).unwrap();
    let r = hosts.check("web.example", 22, &a);
    assert!(!matches!(r, Ok(Verdict::Known | Verdict::Unknown)), "{r:?}");
}
