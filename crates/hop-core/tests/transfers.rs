//! The transfer queue end to end, on local files.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use hop_core::domain::file::FileEntry;
use hop_core::domain::site::Site;
use hop_core::domain::transfer::*;
use hop_core::interface::ffi::TransferQueue;

struct Collect(Mutex<Vec<(u64, TransferState)>>);
impl TransferObserver for Collect {
    fn on_update(&self, u: TransferUpdate) {
        self.0.lock().unwrap().push((u.id, u.state));
    }
    fn on_saved(&self, _: u64, _: FileEntry) {}
    fn on_access_lost(&self, _: u64, _: String, _: String) -> bool { false }
    fn on_conflict(&self, _: TransferConflict) -> ConflictReply {
        ConflictReply { action: ConflictAction::Replace, apply_to_all: false }
    }
}

fn last_state(c: &Collect, id: u64) -> Option<TransferState> {
    c.0.lock().unwrap().iter().rev().find(|(i, _)| *i == id).map(|(_, s)| s.clone())
}

fn wait_for(c: &Collect, id: u64, want: fn(&TransferState) -> bool) -> bool {
    for _ in 0..200 {
        if last_state(c, id).as_ref().is_some_and(want) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    false
}

#[test]
fn pauses_resumes_and_retries() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("in");
    let dst = dir.path().join("out");
    std::fs::create_dir_all(&dst).unwrap();
    let obs = Arc::new(Collect(Mutex::new(vec![])));
    let q = TransferQueue::new(obs.clone(), 2);
    let site = Site::local();

    // A missing file fails; once it exists, retry succeeds as a new transfer.
    let id = q.upload(site.clone(), None, vec![src.to_string_lossy().into()], dst.to_string_lossy().into())[0];
    assert!(wait_for(&obs, id, |s| matches!(s, TransferState::Failed { .. })));
    std::fs::write(&src, vec![7u8; 1 << 20]).unwrap();
    let again = q.retry(id).expect("retryable");
    assert!(wait_for(&obs, again, |s| *s == TransferState::Done));
    assert_eq!(std::fs::read(dst.join("in")).unwrap().len(), 1 << 20);
    assert!(q.retry(again).is_none(), "finished transfers are not kept");

    // Paused before it starts, it waits; resumed, it finishes.
    q.set_max_concurrent(1);
    let blocker = q.upload(site.clone(), None, vec![src.to_string_lossy().into()], dir.path().join("x").to_string_lossy().into())[0];
    let id = q.upload(site, None, vec![src.to_string_lossy().into()], dst.to_string_lossy().into())[0];
    q.pause(id);
    assert!(wait_for(&obs, blocker, |s| !matches!(s, TransferState::Queued | TransferState::Running)));
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(last_state(&obs, id), Some(TransferState::Paused));
    q.resume(id);
    assert!(wait_for(&obs, id, |s| *s == TransferState::Done));
}

/// Keeps both when asked, and counts how often it was asked and what moved.
struct KeepsBoth {
    asked: AtomicU64,
    updates: Mutex<Vec<TransferUpdate>>,
}
impl TransferObserver for KeepsBoth {
    fn on_update(&self, u: TransferUpdate) {
        self.updates.lock().unwrap().push(u);
    }
    fn on_saved(&self, _: u64, _: FileEntry) {}
    fn on_access_lost(&self, _: u64, _: String, _: String) -> bool { false }
    fn on_conflict(&self, _: TransferConflict) -> ConflictReply {
        self.asked.fetch_add(1, Ordering::Relaxed);
        ConflictReply { action: ConflictAction::KeepBoth, apply_to_all: false }
    }
}

#[test]
fn retry_after_stop_keeps_finished_files_and_answers() {
    let dir = tempfile::tempdir().unwrap();
    let (src, dst) = (dir.path().join("tree"), dir.path().join("out"));
    std::fs::create_dir_all(&src).unwrap();
    std::fs::create_dir_all(dst.join("tree")).unwrap();
    for i in 0..24 {
        std::fs::write(src.join(format!("f{i}")), vec![i as u8; 256 << 10]).unwrap();
        std::fs::write(dst.join("tree").join(format!("f{i}")), b"old").unwrap();
    }
    let obs = Arc::new(KeepsBoth { asked: AtomicU64::new(0), updates: Mutex::new(vec![]) });
    let q = TransferQueue::new(obs.clone(), 1);
    let wait = |f: &dyn Fn(&TransferUpdate) -> bool| {
        for _ in 0..400 {
            if obs.updates.lock().unwrap().iter().any(f) {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        panic!("timed out");
    };
    // About two seconds in all, eight files at a time, so there is time to stop halfway.
    q.set_options(TransferOptions { upload_limit: 3 << 20, ..Default::default() });
    let id = q.upload(Site::local(), None, vec![src.to_string_lossy().into()], dst.to_string_lossy().into())[0];
    wait(&|u| u.id == id && u.files_done >= 2);
    q.cancel(id);
    wait(&|u| u.id == id && u.state == TransferState::Cancelled);
    let first = obs.asked.load(Ordering::Relaxed);
    assert!((2..24).contains(&first), "stopped halfway, after {first} questions");

    q.set_options(TransferOptions::default());
    let again = q.retry(id).expect("retryable");
    wait(&|u| u.id == again && u.state == TransferState::Done);
    assert_eq!(obs.asked.load(Ordering::Relaxed), 24, "each clash is asked about once");
    let names = std::fs::read_dir(dst.join("tree")).unwrap().count();
    assert_eq!(names, 48, "one copy next to each original, and no leftovers");
    for i in 0..24 {
        assert_eq!(std::fs::read(dst.join("tree").join(format!("f{i}"))).unwrap(), b"old");
        assert_eq!(std::fs::read(dst.join("tree").join(format!("f{i} 2"))).unwrap(), vec![i as u8; 256 << 10]);
    }
}
