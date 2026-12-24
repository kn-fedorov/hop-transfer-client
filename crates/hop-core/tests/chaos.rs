//! Random folders, random faults, random clicks: every transfer still ends, and ends right.
//! A failure prints its seed; put it in `SEEDS` to see it again.

mod support;

use std::path::Path;
use std::sync::atomic::Ordering::SeqCst;
use std::sync::Arc;
use std::time::Duration;

use hop_core::domain::error::HopError;
use hop_core::domain::file::FileEntry;
use hop_core::domain::transfer::*;
use support::*;

const SEEDS: std::ops::Range<u64> = 1..49;

struct Dice(u64);
impl Dice {
    fn roll(&mut self, below: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 11) % below
    }
}

/// A folder of up to 40 files, up to three folders deep.
fn plant(root: &Path, d: &mut Dice) -> u64 {
    let n = 5 + d.roll(36);
    for i in 0..n {
        let dir = (0..d.roll(4)).fold(root.to_path_buf(), |p, _| p.join(format!("d{}", d.roll(3))));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(format!("f{i}")), noise(d.roll(9000) as usize, i)).unwrap();
    }
    n
}

fn each_seed(f: impl Fn(u64, Dice) + Sync) {
    let failed: Vec<u64> = std::thread::scope(|s| {
        let runs: Vec<_> = SEEDS.map(|seed| (seed, s.spawn({ let f = &f; move || f(seed, Dice(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15))) }))).collect();
        runs.into_iter().filter_map(|(seed, r)| r.join().is_err().then_some(seed)).collect()
    });
    assert!(failed.is_empty(), "seeds {failed:?} failed");
}

fn whole(name: &str) -> FileEntry {
    FileEntry { is_dir: true, ..FileEntry::new("/", name) }
}

#[test]
fn cuts_pauses_and_outages_change_nothing_in_the_end() {
    each_seed(|seed, mut d| {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        let files = plant(&src, &mut d);
        let want = tree(&src);
        let server = Server::new();
        server.lanes.store(1 + d.roll(8) as usize, SeqCst);
        *server.pace.lock().unwrap() = Duration::from_millis(d.roll(4));
        let w = Watcher::new(ConflictAction::Replace, true);
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), 1 + d.roll(4) as u32);
        for up in [true, false] {
            *server.cuts.lock().unwrap() = (0..d.roll(4)).map(|_| 9500 + d.roll(20_000)).collect();
            if d.roll(3) == 0 {
                server.refusals.lock().unwrap().push(HopError::busy("later"));
            }
            let back = dir.path().join("back");
            std::fs::create_dir_all(&back).unwrap();
            let id = if up { q.upload(site(), None, vec![text(&src)], "/".into())[0] } else { q.download(site(), None, vec![whole("src")], text(&back))[0] };
            for _ in 0..d.roll(8) {
                std::thread::sleep(Duration::from_millis(d.roll(60)));
                match d.roll(5) {
                    0 | 1 => q.pause(id),
                    2 => q.resume(id),
                    3 => q.network_changed(false),
                    _ => q.set_max_concurrent(1 + d.roll(5) as u32),
                }
            }
            q.network_changed(true);
            q.resume_all();
            let end = w.end(id);
            assert_eq!(end.state, TransferState::Done, "seed {seed} up {up}");
            let bytes: u64 = want.values().map(|v| v.len() as u64).sum();
            assert_eq!((end.files_done, end.bytes_done, end.bytes_total), (files, bytes, bytes), "seed {seed} up {up}: the count adds up");
        }
        assert!(tree(&dir.path().join("back/src")) == want, "seed {seed}: came back different");
        assert_eq!(server.busy.load(SeqCst), 0, "seed {seed}: nothing is left running");
    });
}

/// Stopped anywhere, a download leaves only whole files; tried again, it finishes.
#[test]
fn stopping_anywhere_leaves_whole_files_only() {
    each_seed(|seed, mut d| {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        plant(&src, &mut d);
        let want = tree(&src);
        let server = Server::new();
        server.lanes.store(1 + d.roll(8) as usize, SeqCst);
        let w = Watcher::new(ConflictAction::Replace, true);
        let q = queue(Arc::new(Dial(server.clone())), w.clone(), 2);
        w.done(q.upload(site(), None, vec![text(&src)], "/".into())[0]);
        *server.pace.lock().unwrap() = Duration::from_millis(1 + d.roll(3));
        let back = dir.path().join("back");
        std::fs::create_dir(&back).unwrap();
        let id = q.download(site(), None, vec![whole("src")], text(&back))[0];
        std::thread::sleep(Duration::from_millis(d.roll(80)));
        q.cancel(id);
        let end = w.end(id).state;
        assert!(matches!(end, TransferState::Cancelled | TransferState::Done), "seed {seed}: {end:?}");
        for (name, data) in tree(&back) {
            let name = name.strip_prefix("src/").unwrap();
            assert!(want.get(name) == Some(&data), "seed {seed}: {name} is not a whole file");
        }
        if end == TransferState::Cancelled {
            w.done(q.retry(id).unwrap_or_else(|| panic!("seed {seed}: can't be tried again")));
        }
        assert!(tree(&back.join("src")) == want, "seed {seed}");
    });
}
