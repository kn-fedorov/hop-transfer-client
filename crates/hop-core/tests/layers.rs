//! Keeps the layers honest: each may only use the ones below it, and only
//! infrastructure may touch the disk, the network or the Keychain.

use std::path::{Path, PathBuf};

fn sources(dir: &Path, out: &mut Vec<PathBuf>) {
    for e in std::fs::read_dir(dir).unwrap() {
        let p = e.unwrap().path();
        if p.is_dir() {
            sources(&p, out)
        } else if p.extension().is_some_and(|x| x == "rs" || x == "swift") {
            out.push(p)
        }
    }
}

#[test]
fn layers_only_look_inwards() {
    let io = ["std::fs", "tokio::fs", "std::net", "tokio::net", "std::env::", "russh", "suppaftp", "reqwest", "keyring", "dirs::"];
    let rules: [(&str, &[&str]); 3] = [
        ("domain", &["crate::application", "crate::infrastructure", "crate::interface"]),
        ("application", &["crate::infrastructure", "crate::interface"]),
        ("infrastructure", &["crate::application", "crate::interface"]),
    ];
    let mut broken = Vec::new();
    for (layer, banned) in rules {
        let mut files = Vec::new();
        sources(&Path::new(env!("CARGO_MANIFEST_DIR")).join("src").join(layer), &mut files);
        assert!(!files.is_empty());
        for f in files {
            let text = std::fs::read_to_string(&f).unwrap();
            for (n, line) in text.lines().enumerate().filter(|(_, l)| !l.trim_start().starts_with("//")) {
                let io = if layer == "infrastructure" { &[][..] } else { &io[..] };
                for b in banned.iter().chain(io) {
                    if line.contains(b) {
                        broken.push(format!("{}:{}: {layer} uses {b}", f.display(), n + 1));
                    }
                }
            }
        }
    }
    assert!(broken.is_empty(), "\n{}", broken.join("\n"));
}

/// The Mac app follows the same rules. It is one Swift module, so the compiler can't check them.
#[test]
fn the_mac_app_does_too() {
    let engine = [
        "loadSites(", "loadAppData(", "saveAppData(", "saveSites(", "exportSites(", "exportedSites(", "loadSecret(", "saveSecret(", "deleteSecret(", "listKeys(",
        "generateKey(", "Hop.importKey(", "removeKey(", "connectionLog(", "clearConnectionLog(", "setConnectionSettings(", "Hop.connect(",
        "TransferQueue(", "passcodeIsSet(", "passcodeWait(", "tryPasscode(", "setPasscode(", "removePasscode(", "resetHop(", "moveFromDrift(",
    ];
    let system = ["UserDefaults.standard", "FileManager", "NSWorkspace", "NSPasteboard", "UNUserNotificationCenter"];
    let ui = ["import AppKit", "import SwiftUI"];
    let rules: [(&str, Vec<&str>); 3] = [
        ("Domain", [&engine[..], &system, &ui].concat()),
        ("Application", [&engine[..], &system, &ui].concat()),
        // Dragging files is a view's own business; the shared clipboard is not.
        ("Features", [&engine[..], &["UserDefaults.standard", "NSPasteboard.general", "NSWorkspace"]].concat()),
    ];
    let app = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../apple/Sources/Hop");
    let mut broken = Vec::new();
    for (layer, banned) in rules {
        let mut files = Vec::new();
        sources(&app.join(layer), &mut files);
        assert!(!files.is_empty());
        for f in &files {
            let text = std::fs::read_to_string(f).unwrap();
            for (n, line) in text.lines().enumerate().filter(|(_, l)| !l.trim_start().starts_with("//")) {
                broken.extend(banned.iter().filter(|b| line.contains(**b)).map(|b| format!("{}:{}: {layer} uses {b}", f.display(), n + 1)));
            }
        }
    }
    assert!(broken.is_empty(), "\n{}", broken.join("\n"));
}

/// Hop's own files go through its container only, so that one place can encrypt them all.
#[test]
fn only_the_container_opens_hops_files() {
    let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/infrastructure");
    // Each may open other files itself, as many times as listed: ~/.ssh and what the user picked.
    for (file, others) in [("sites_file.rs", 1), ("ssh_keys.rs", 1), ("known_hosts.rs", 1), ("protocols/sftp.rs", 0)] {
        let text = std::fs::read_to_string(src.join(file)).unwrap();
        let code = text.split("#[cfg(test)]\nmod tests").next().unwrap();
        let reads = ["fs::read(", "fs::read_to_string(", "fs::write(", "load_secret_key("].iter().map(|c| code.matches(c).count()).sum::<usize>();
        assert_eq!(reads, others, "{file}: use container::read and container::write for Hop's own files");
    }
}
