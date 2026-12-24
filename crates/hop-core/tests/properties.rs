//! Rules that must hold for any input, tried on thousands of random ones.

use hop_core::domain::file::FileVersion;
use hop_core::domain::local_disk::Listing;
use hop_core::domain::naming::{keep_both_name, skip_matches};
use hop_core::domain::path::*;
use hop_core::domain::site::{AuthMethod, Site, TransferProtocol};
use hop_core::domain::sync::*;
use hop_core::domain::transfer::retry_wait;
use proptest::collection::{btree_map, hash_set, vec};
use proptest::prelude::*;

fn listing() -> impl Strategy<Value = Listing> {
    btree_map("[ab]{1,2}(/[ab]{1,2})?", (0u64..4, proptest::option::of(0i64..20)), 0..10)
        .prop_map(|m| m.into_iter().map(|(k, (size, modified))| (k, FileVersion { size, modified })).collect())
}

fn options() -> impl Strategy<Value = SyncOptions> {
    (0..3, any::<bool>(), any::<bool>()).prop_map(|(d, size, delete_missing)| SyncOptions {
        direction: [SyncDirection::Upload, SyncDirection::Download, SyncDirection::Mirror][d as usize],
        compare: if size { SyncCompare::Size } else { SyncCompare::DateAndSize },
        delete_missing,
        skip: vec![],
    })
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 2000, failure_persistence: None, ..Default::default() })]

    /// A name that passes the check always lands directly inside the folder.
    #[test]
    fn valid_names_stay_in_their_folder(name in any::<String>(), dir in "(/[a-z .]{1,8}){1,4}") {
        if validate_name(&name).is_ok() {
            let p = join(&dir, &name);
            prop_assert_eq!(parent(&p), dir.clone());
            prop_assert_eq!(file_name(&p), name.clone());
            let on_disk = std::path::Path::new(&dir).join(&name);
            prop_assert_eq!(on_disk.parent().unwrap(), std::path::Path::new(&dir));
        }
    }

    #[test]
    fn names_built_to_escape_are_refused(a in "[a-z.]{0,4}", b in "[a-z.]{0,4}", c in "[/\\\\\r\n\0]") {
        let name = format!("{a}{c}{b}");
        prop_assert!(validate_name(&name).is_err());
        prop_assert_eq!(validate_ftp_path(&name).is_err(), c != "/" && c != "\\");
    }

    #[test]
    fn a_copys_name_is_new_and_keeps_its_extension(name in "[a-zé.]{1,8}", taken in hash_set("[a-z]{1,3} [2-5](\\.[a-z]{1,3})?", 0..20)) {
        let taken: std::collections::HashSet<String> = taken.into_iter().chain((2..5).map(|n| format!("{name} {n}"))).collect();
        let copy = keep_both_name(&name, &|c| taken.contains(c));
        prop_assert!(!taken.contains(&copy) && copy != name);
        if validate_name(&name).is_ok() { prop_assert!(validate_name(&copy).is_ok()); }
        if let Some(i) = name.rfind('.').filter(|i| *i > 0) { prop_assert!(copy.ends_with(&name[i..])); }
    }

    /// The matcher agrees with a slow one that is easy to see is right.
    #[test]
    fn patterns_match_like_the_textbook(pattern in "[ab*?]{1,7}", name in "[ab]{0,8}") {
        fn slow(p: &[u8], n: &[u8]) -> bool {
            match (p.first(), n.first()) {
                (None, None) => true,
                (Some(b'*'), _) => slow(&p[1..], n) || (!n.is_empty() && slow(p, &n[1..])),
                (Some(b'?'), Some(_)) => slow(&p[1..], &n[1..]),
                (Some(a), Some(b)) => a == b && slow(&p[1..], &n[1..]),
                _ => false,
            }
        }
        let want = slow(pattern.as_bytes(), name.as_bytes());
        prop_assert_eq!(skip_matches(std::slice::from_ref(&pattern), &name, false), want);
        prop_assert_eq!(skip_matches(&[format!("{pattern}/")], &name, true), want);
        prop_assert_eq!(skip_matches(&[format!("{pattern}/")], &name, false), false);
    }

    #[test]
    fn any_pattern_is_safe(patterns in vec(any::<String>(), 0..4), name in any::<String>(), dir in any::<bool>()) {
        skip_matches(&patterns, &name, dir);
    }

    /// A sync plan touches each file at most once, deletes only what the source
    /// lacks, and only when asked to.
    #[test]
    fn sync_plans_are_safe(local in listing(), remote in listing(), o in options()) {
        let p = plan("/l", &local, "/r", &remote, &o);
        let down = o.direction == SyncDirection::Download;
        let (source, target) = if down { (&remote, &local) } else { (&local, &remote) };
        let paths: std::collections::HashSet<_> = p.items.iter().map(|i| &i.path).collect();
        prop_assert_eq!(paths.len(), p.items.len());
        for i in &p.items {
            if i.action.copies() {
                prop_assert_eq!(i.action == SyncAction::Download, down);
                prop_assert_eq!(source[&i.path].size, i.size);
            } else {
                prop_assert_eq!(i.action == SyncAction::DeleteLocal, down);
                prop_assert!(o.delete_missing || o.direction == SyncDirection::Mirror);
                prop_assert!(!source.contains_key(&i.path) && target.contains_key(&i.path));
            }
        }
        let copies = p.items.iter().filter(|i| i.action.copies()).count();
        prop_assert_eq!(copies as u64 + p.unchanged, source.len() as u64);
        prop_assert!(!p.only_changes_this_mac() || down || p.items.is_empty());
    }

    /// Doing what the plan says leaves nothing to do.
    #[test]
    fn syncing_twice_does_nothing_more(local in listing(), remote in listing(), o in options()) {
        let (mut l, mut r) = (local, remote);
        for i in plan("/l", &l, "/r", &r, &o).items {
            match i.action {
                SyncAction::Upload => { r.insert(i.path.clone(), l[&i.path]); }
                SyncAction::Download => { l.insert(i.path.clone(), r[&i.path]); }
                SyncAction::DeleteRemote => { r.remove(&i.path); }
                SyncAction::DeleteLocal => { l.remove(&i.path); }
            }
        }
        prop_assert!(plan("/l", &l, "/r", &r, &o).items.is_empty());
        if o.direction == SyncDirection::Mirror { prop_assert!(l.keys().eq(r.keys())); }
    }

    #[test]
    fn saved_servers_read_back_the_same(name in any::<String>(), host in any::<String>(), port in any::<u16>(), key in proptest::option::of(any::<String>()), n in 0usize..8) {
        use TransferProtocol::*;
        let site = Site {
            name, host, port,
            protocol: [Sftp, Ftp, FtpsExplicit, FtpsImplicit, Local, WebDav, WebDavs, S3][n],
            auth: key.map_or(AuthMethod::Agent, |path| AuthMethod::PrivateKey { path }),
            ..Site::local()
        };
        let json = serde_json::to_string(&site).unwrap();
        prop_assert_eq!(serde_json::from_str::<Site>(&json).unwrap(), site);
    }

    #[test]
    fn retries_always_end(tries in 0usize..1000, got in any::<bool>()) {
        prop_assert_eq!(retry_wait(tries, got).is_none(), tries >= if got { 9 } else { 3 });
    }
}

/// Files saved by earlier versions, without the newer fields, still open.
#[test]
fn reads_older_server_lists() {
    let old = r#"{"id":"1","name":"Old","protocol":"ftpsExplicit","host":"h","port":21,"username":"u","auth":{"kind":"password"}}"#;
    let s: Site = serde_json::from_str(old).unwrap();
    assert_eq!((s.protocol, s.folder.as_str(), s.region.as_str()), (TransferProtocol::FtpsExplicit, "", ""));
}

/// Speed: comparing two folders of 200,000 files is a matter of moments.
#[test]
fn plans_huge_folders_quickly() {
    let side = |shift: u64| -> Listing {
        (0..200_000u64).map(|i| (format!("dir{}/file{i}", i % 500), FileVersion { size: (i + shift * (i % 10 / 9)) % 7919, modified: Some(1) })).collect()
    };
    let (l, r) = (side(0), side(1));
    let start = std::time::Instant::now();
    let p = plan("/l", &l, "/r", &r, &SyncOptions { direction: SyncDirection::Mirror, compare: SyncCompare::DateAndSize, delete_missing: true, skip: vec![] });
    assert_eq!(p.items.len(), 20_000);
    assert!(start.elapsed().as_secs() < 3, "{:?}", start.elapsed());
}
