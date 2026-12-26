//! One running transfer: its counters, its answers to clashes, and the user's stop and pause.

use std::path::{Path, PathBuf};
use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use tokio::sync::watch;

use super::job::{Job, JobState, Place};
use super::limiter::Limiter;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, FileSystem, FileVersion, Meter, Resume, Stored};
use crate::domain::local_disk::LocalDisk;
use crate::domain::naming::keep_both_name;
use crate::domain::transfer::{
    ConflictAction, ConflictReply, TransferConflict, TransferDirection, TransferObserver, TransferOptions, TransferState, TransferUpdate,
};

/// What the user last asked for.
#[derive(Clone, Copy, Default)]
struct Wish {
    paused: bool,
    cancelled: bool,
}

/// The files of a transfer, and which of them are moving now.
#[derive(Default)]
struct Files {
    names: Vec<String>,
    moving: BTreeSet<usize>,
}

/// Live counters for one job, shared with the progress callback.
pub struct Tracker {
    id: u64,
    name: String,
    destination: String,
    host: String,
    direction: TransferDirection,
    observer: Arc<dyn TransferObserver>,
    wish: watch::Sender<Wish>,
    bytes_done: AtomicU64,
    bytes_total: AtomicU64,
    files_done: AtomicU64,
    files_total: AtomicU64,
    started: AtomicBool,
    last_emit: Mutex<Instant>,
    /// Recent speed: when and at how many bytes it was last sampled, and the smoothed rate.
    rate: Mutex<(Instant, u64, f64)>,
    files: Mutex<Files>,
    pub options: TransferOptions,
    /// A standing answer for this transfer's clashes, once "do this for all" was ticked.
    standing: Mutex<Option<ConflictAction>>,
    /// Something was left out or got another name.
    partly: AtomicBool,
    conflicts: AtomicU64,
    asking: AtomicBool,
    /// The user would rather not move than lose an access list.
    kept_access: AtomicBool,
    /// Held while deciding where a file goes, so the user gets one question at a time.
    deciding: tokio::sync::Mutex<()>,
    limiter: Arc<Limiter>,
    pub disk: Arc<dyn LocalDisk>,
    state: Arc<Mutex<JobState>>,
}

impl Tracker {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: u64,
        host: String,
        job: &Job,
        options: TransferOptions,
        observer: Arc<dyn TransferObserver>,
        limiter: Arc<Limiter>,
        disk: Arc<dyn LocalDisk>,
        state: Arc<Mutex<JobState>>,
    ) -> Arc<Self> {
        Arc::new(Tracker {
            id,
            name: job.name(),
            destination: job.destination(),
            host,
            direction: job.direction(),
            observer,
            wish: watch::Sender::default(),
            bytes_done: AtomicU64::new(0),
            bytes_total: AtomicU64::new(0),
            files_done: AtomicU64::new(0),
            files_total: AtomicU64::new(0),
            started: AtomicBool::new(false),
            last_emit: Mutex::new(Instant::now()),
            rate: Mutex::new((Instant::now(), 0, 0.0)),
            files: Mutex::default(),
            options,
            standing: Mutex::new(None),
            partly: AtomicBool::new(false),
            conflicts: AtomicU64::new(0),
            asking: AtomicBool::new(false),
            kept_access: AtomicBool::new(false),
            deciding: tokio::sync::Mutex::default(),
            limiter,
            disk,
            state,
        })
    }

    // Commands from the user.

    pub fn cancel(&self) {
        self.wish.send_modify(|w| w.cancelled = true);
    }

    pub fn pause(&self) {
        if self.wish.send_if_modified(|w| !std::mem::replace(&mut w.paused, true)) {
            self.emit(TransferState::Paused);
        }
    }

    pub fn resume(&self) {
        if self.wish.send_if_modified(|w| std::mem::replace(&mut w.paused, false)) {
            self.emit(if self.started.load(Ordering::Relaxed) { TransferState::Running } else { TransferState::Queued });
        }
    }

    // The transfer's life.

    pub fn start(&self) {
        self.started.store(true, Ordering::Relaxed);
        self.emit(TransferState::Running);
    }

    /// Starts counting again for another try.
    pub fn start_over(&self) {
        self.bytes_done.store(0, Ordering::Relaxed);
        self.files_done.store(0, Ordering::Relaxed);
        *self.rate.lock().unwrap() = (Instant::now(), 0, 0.0);
        self.files.lock().unwrap().moving.clear();
        self.emit(self.live_state());
    }

    /// Says the transfer is held up, and why.
    pub fn waiting(&self, message: String) {
        if !self.wish.borrow().paused {
            self.emit(TransferState::Waiting { message });
        }
    }

    pub fn set_totals(&self, bytes: u64, files: usize) {
        self.bytes_total.store(bytes, Ordering::Relaxed);
        self.files_total.store(files as u64, Ordering::Relaxed);
    }

    /// How much is safely across, for telling whether a try got anywhere.
    pub fn saved(&self) -> (usize, u64) {
        self.state.lock().unwrap().saved()
    }

    /// Deletes the hidden files of downloads that won't be continued.
    pub fn remove_local_partials(&self) {
        for p in self.state.lock().unwrap().drop_local_partials() {
            let _ = self.disk.remove_file(&p);
        }
    }

    pub fn emit(&self, state: TransferState) {
        let done = self.bytes_done.load(Ordering::Relaxed);
        self.sample_speed(done, matches!(state, TransferState::Running));
        let (current_file, next_files) = {
            let f = self.files.lock().unwrap();
            match f.moving.first() {
                Some(&i) => (f.names[i].clone(), f.names.iter().skip(i + 1).take(3).cloned().collect()),
                None => Default::default(),
            }
        };
        self.observer.on_update(TransferUpdate {
            id: self.id,
            name: self.name.clone(),
            destination: self.destination.clone(),
            host: self.host.clone(),
            direction: self.direction,
            state,
            bytes_done: done,
            bytes_total: self.bytes_total.load(Ordering::Relaxed),
            files_done: self.files_done.load(Ordering::Relaxed),
            files_total: self.files_total.load(Ordering::Relaxed),
            bytes_per_second: self.speed(),
            current_file,
            next_files,
            whole: !self.partly.load(Ordering::Relaxed),
        });
    }

    /// Takes a speed sample: the last moments, smoothed, rather than the average since the
    /// start, so a pause or a slow stretch shows straight away.
    fn sample_speed(&self, done: u64, running: bool) {
        let mut r = self.rate.lock().unwrap();
        if !running {
            *r = (Instant::now(), done, 0.0);
            return;
        }
        let dt = r.0.elapsed().as_secs_f64();
        if dt >= 0.3 {
            let now = done.saturating_sub(r.1) as f64 / dt;
            let smoothed = if r.2 == 0.0 { now } else { 0.6 * r.2 + 0.4 * now };
            *r = (Instant::now(), done, smoothed);
        }
    }

    fn speed(&self) -> f64 {
        self.rate.lock().unwrap().2
    }

    pub fn live_state(&self) -> TransferState {
        if self.wish.borrow().paused { TransferState::Paused } else { TransferState::Running }
    }

    /// Waits here while the transfer is paused. Holds no thread.
    pub async fn held(&self) {
        let _ = self.wish.subscribe().wait_for(|w| !w.paused || w.cancelled).await;
    }

    /// Returns once the user stops the transfer.
    pub async fn stopped(&self) {
        let _ = self.wish.subscribe().wait_for(|w| w.cancelled).await;
    }

    /// The names shown while files move, in the order `moving` counts them.
    pub fn set_names(&self, names: Vec<String>) {
        *self.files.lock().unwrap() = Files { names, moving: BTreeSet::new() };
    }

    /// Records that a file is moving, until the guard goes.
    pub fn moving(&self, index: usize) -> impl Drop + Send + '_ {
        struct Moving<'a>(&'a Tracker, usize);
        impl Drop for Moving<'_> {
            fn drop(&mut self) {
                self.0.files.lock().unwrap().moving.remove(&self.1);
            }
        }
        self.files.lock().unwrap().moving.insert(index);
        // Thousands of small files a second would swamp the UI.
        self.emit_now_and_then();
        Moving(self, index)
    }

    fn emit_now_and_then(&self) {
        let mut last = self.last_emit.lock().unwrap();
        if last.elapsed() >= Duration::from_millis(150) {
            *last = Instant::now();
            drop(last);
            self.emit(self.live_state());
        }
    }

    /// Settles where a file goes, or None to leave it out. `there` is what is in its
    /// place now, `free` tells whether a name in the same folder can be used, and
    /// `with_name` is the file's path under another name.
    pub async fn place(
        &self,
        key: &str,
        name: &str,
        source: FileVersion,
        there: impl FnOnce() -> Option<FileVersion> + Send,
        free: &(dyn Fn(&str) -> bool + Send + Sync),
        with_name: &(dyn Fn(&str) -> String + Send + Sync),
    ) -> Option<String> {
        let _turn = self.deciding.lock().await;
        // Folders on this computer usually don't tell "A.txt" from "a.txt", though servers do.
        let fold = |p: &str| if self.direction == TransferDirection::Download { p.to_lowercase() } else { p.to_string() };
        let claimed = |p: &str| self.state.lock().unwrap().claimed.contains(&fold(p));
        let action = if claimed(key) {
            ConflictAction::KeepBoth
        } else {
            match there() {
                Some(there) => self.resolve(name, source, there).await,
                None => ConflictAction::Replace,
            }
        };
        let target = match action {
            ConflictAction::Skip => None,
            ConflictAction::Replace => Some(key.to_string()),
            ConflictAction::KeepBoth => {
                self.not_whole();
                Some(with_name(&keep_both_name(name, &|c| !free(c) || claimed(&with_name(c)))))
            }
        };
        let mut state = self.state.lock().unwrap();
        if let Some(t) = &target {
            state.claimed.insert(fold(t));
        }
        state.settled.insert(key.to_string(), target.clone());
        target
    }

    /// Decides what to do about an existing file at the destination.
    async fn resolve(&self, name: &str, source: FileVersion, target: FileVersion) -> ConflictAction {
        let count = self.conflicts.fetch_add(1, Ordering::Relaxed) + 1;
        if let Some(a) = *self.standing.lock().unwrap() {
            return a;
        }
        if let Some(a) = self.options.conflict.action() {
            return a;
        }
        let reply = self.ask(name, source, target, count, false).await;
        if reply.apply_to_all {
            *self.standing.lock().unwrap() = Some(reply.action);
        }
        reply.action
    }

    /// Whether an edited copy may replace its original, which changed since it was opened.
    /// Always asks: the setting for clashes is about files that happen to share a name.
    pub async fn may_replace_changed(&self, name: &str, source: FileVersion, target: FileVersion) -> bool {
        self.ask(name, source, target, 1, true).await.action == ConflictAction::Replace
    }

    async fn ask(&self, name: &str, source: FileVersion, target: FileVersion, count: u64, changed_since_opened: bool) -> ConflictReply {
        let observer = self.observer.clone();
        let conflict = TransferConflict {
            transfer_id: self.id,
            name: name.to_string(),
            direction: self.direction,
            source_size: source.size,
            source_modified: source.modified,
            target_size: target.size,
            target_modified: target.modified,
            count,
            changed_since_opened,
        };
        self.asking.store(true, Ordering::Relaxed);
        let reply = tokio::task::spawn_blocking(move || observer.on_conflict(conflict)).await;
        self.asking.store(false, Ordering::Relaxed);
        reply.unwrap_or(ConflictReply { action: ConflictAction::Skip, apply_to_all: false })
    }

    /// Takes the answer of a request about an access list. When the list can't be carried over,
    /// the user decides, once for the whole transfer: None to go on without it, or an end.
    pub async fn or_without_access<T>(&self, path: &str, result: Result<T>) -> Result<Option<T>> {
        let message = match result {
            Err(HopError::Access { message }) => message,
            other => return other.map(Some),
        };
        let _turn = self.deciding.lock().await;
        if self.state.lock().unwrap().without_access {
            return Ok(None);
        }
        // Another file's question was answered with no.
        if self.kept_access.load(Ordering::Relaxed) || self.cancelled() {
            return Err(HopError::Cancelled);
        }
        let (observer, id, file) = (self.observer.clone(), self.id, path.to_string());
        self.asking.store(true, Ordering::Relaxed);
        let go_on = tokio::task::spawn_blocking(move || observer.on_access_lost(id, file, message)).await;
        self.asking.store(false, Ordering::Relaxed);
        if go_on.unwrap_or(false) {
            self.state.lock().unwrap().without_access = true;
            return Ok(None);
        }
        self.kept_access.store(true, Ordering::Relaxed);
        Err(HopError::Cancelled)
    }

    /// Notes that a file goes to its planned place, so another try doesn't ask again.
    pub fn settle(&self, key: &str) {
        self.state.lock().unwrap().settled.insert(key.to_string(), Some(key.to_string()));
    }

    /// Reports what an edited file looks like on the server now.
    pub fn saved_as(&self, file: FileEntry) {
        self.observer.on_saved(self.id, file);
    }

    /// Bytes and files so far, to tell a moving transfer from a stuck one.
    pub fn moved_so_far(&self) -> (u64, u64) {
        (self.bytes_done.load(Ordering::Relaxed), self.files_done.load(Ordering::Relaxed))
    }

    /// Nothing moves because the user paused the transfer or is being asked something.
    pub fn on_hold(&self) -> bool {
        self.is_paused() || self.asking.load(Ordering::Relaxed)
    }

    pub fn is_paused(&self) -> bool {
        self.wish.borrow().paused
    }

    pub fn cancelled(&self) -> bool {
        self.wish.borrow().cancelled
    }

    /// Counts bytes that didn't need copying again, without them showing up as speed.
    pub fn skip_bytes(&self, n: u64) {
        self.rate.lock().unwrap().1 += n;
        self.bytes_done.fetch_add(n, Ordering::Relaxed);
    }

    /// True when an earlier try already copied this version of the file.
    pub fn has_done(&self, key: &str, version: FileVersion) -> bool {
        self.state.lock().unwrap().finished.get(key) == Some(&version)
    }

    /// Counts a file an earlier try already copied.
    pub fn count_done(&self, version: FileVersion) {
        self.files_done.fetch_add(1, Ordering::Relaxed);
        self.skip_bytes(version.size);
    }

    pub fn file_done(&self, key: &str, version: FileVersion) {
        self.state.lock().unwrap().finished.insert(key.to_string(), version);
        self.files_done.fetch_add(1, Ordering::Relaxed);
    }

    /// What an earlier try decided about a clash: outer None if it wasn't reached.
    pub fn settled(&self, key: &str) -> Option<Option<String>> {
        let settled = self.state.lock().unwrap().settled.get(key).cloned();
        if settled.as_ref().is_some_and(|to| to.as_deref() != Some(key)) {
            self.not_whole();
        }
        settled
    }

    /// Something of the original isn't in its place at the destination.
    pub fn not_whole(&self) {
        self.partly.store(true, Ordering::Relaxed);
    }

    /// Whether a rule leaves this out. What macOS keeps in .DS_Store is nothing to miss.
    pub fn skips(&self, name: &str, is_dir: bool) -> bool {
        let skips = self.options.skips(name, is_dir);
        if skips && name != ".DS_Store" {
            self.not_whole();
        }
        skips
    }

    pub fn leave_out(&self, size: u64) {
        self.not_whole();
        self.bytes_total.fetch_sub(size, Ordering::Relaxed);
        self.files_done.fetch_add(1, Ordering::Relaxed);
    }

    // Copies made on the server.

    /// Notes that whatever is at this path from now on was put there by this transfer.
    pub fn claim(&self, path: &str) {
        self.state.lock().unwrap().claimed.insert(path.to_string());
    }

    pub fn is_claimed(&self, path: &str) -> bool {
        self.state.lock().unwrap().claimed.contains(path)
    }

    pub fn copied(&self, path: &str, original: &Stored) {
        self.state.lock().unwrap().copied.insert(path.to_string(), original.clone());
        if !original.is_folder() {
            self.files_done.fetch_add(1, Ordering::Relaxed);
        }
    }

    /// True when `path` was copied from exactly this version of the original.
    pub fn has_copy(&self, path: &str, original: &Stored) -> bool {
        self.state.lock().unwrap().copied.get(path) == Some(original)
    }

    pub fn has_copies(&self) -> bool {
        !self.state.lock().unwrap().copied.is_empty()
    }

    // Duplicates.

    pub fn duplicate_place(&self) -> Option<Place> {
        self.state.lock().unwrap().place.clone()
    }

    pub fn set_duplicate_place(&self, place: Place) {
        self.state.lock().unwrap().place = Some(place);
    }

    /// The short-lived file on this computer that a file goes through; the same one on every try.
    pub fn through(&self, key: &str) -> PathBuf {
        self.state.lock().unwrap().through.entry(key.to_string()).or_insert_with(|| self.disk.temp_path()).clone()
    }

    pub fn has_fetched(&self, key: &str) -> bool {
        self.state.lock().unwrap().fetched.contains(key)
    }

    pub fn fetched(&self, key: &str) {
        self.state.lock().unwrap().fetched.insert(key.to_string());
    }

    pub fn all_through(&self) -> Vec<PathBuf> {
        self.state.lock().unwrap().through.values().cloned().collect()
    }

    pub fn all_claimed(&self) -> Vec<String> {
        self.state.lock().unwrap().claimed.iter().cloned().collect()
    }

    pub fn unfinished_uploads(&self) -> Vec<Resume> {
        self.state.lock().unwrap().drop_remote_partials()
    }

    /// Forgets all that was done, so another try starts afresh.
    pub fn forget_progress(&self) {
        *self.state.lock().unwrap() = JobState::default();
    }

    pub async fn copy(self: &Arc<Self>, fs: &dyn FileSystem, item: &Stored, to: &str) -> Result<()> {
        fs.copy_stored(item, to, &mut self.begin(to, item.size).resume, self.as_ref()).await
    }

    /// Takes up where an earlier try at this file was cut off, if it was.
    fn begin<'a>(self: &'a Arc<Self>, key: &'a str, size: u64) -> Attempt<'a> {
        let mut r = self.state.lock().unwrap().partial.remove(key).unwrap_or_default();
        let t = self.clone();
        r.on_skip = Some(Arc::new(move |n| t.skip_bytes(n)));
        r.size = size;
        Attempt { t: self, key, resume: r }
    }

    pub async fn send(self: &Arc<Self>, fs: &dyn FileSystem, key: &str, src: &Path, size: u64, dest: &str) -> Result<()> {
        fs.upload(src, dest, &mut self.begin(key, size).resume, self.as_ref()).await
    }

    /// Uploads over a file that is there, which the same people can open afterwards.
    pub async fn send_over(self: &Arc<Self>, fs: &dyn FileSystem, key: &str, src: &Path, size: u64, dest: &str) -> Result<()> {
        // After a cut the new version may be there already, without its list.
        let known = self.state.lock().unwrap().access.get(key).cloned();
        let access = match known {
            Some(access) => access,
            None => {
                let access = self.or_without_access(dest, fs.keepable_access(dest).await).await?.flatten();
                self.state.lock().unwrap().access.insert(key.to_string(), access.clone());
                access
            }
        };
        {
            let mut attempt = self.begin(key, size);
            attempt.resume.access = access.clone();
            fs.upload(src, dest, &mut attempt.resume, self.as_ref()).await?;
        }
        if let Some(access) = access {
            // Mostly a look: the upload took the list along, unless the service ignores that.
            fs.set_access(dest, &access).await.map_err(|e| match e {
                HopError::Access { .. } => HopError::remote(format!("{dest} was uploaded, but the server didn't keep its access list. Not everyone who could open it before still can.")),
                e => e,
            })?;
        }
        self.state.lock().unwrap().access.remove(key);
        Ok(())
    }

    pub async fn fetch(self: &Arc<Self>, fs: &dyn FileSystem, key: &str, src: &str, size: u64, dest: &Path) -> Result<()> {
        fs.download(src, dest, &mut self.begin(key, size).resume, self.as_ref()).await
    }
}

/// One try at one file. However it ends, even dropped halfway, what it got done is kept.
struct Attempt<'a> {
    t: &'a Tracker,
    key: &'a str,
    resume: Resume,
}

impl Drop for Attempt<'_> {
    fn drop(&mut self) {
        let mut r = std::mem::take(&mut self.resume);
        r.on_skip = None;
        if r.done > 0 || r.multipart.is_some() || r.partial.is_some() {
            self.t.state.lock().unwrap().partial.insert(self.key.to_string(), r);
        }
    }
}

/// Counts bytes, tells the UI now and then, and keeps to the speed limit.
#[async_trait]
impl Meter for Tracker {
    async fn moved(&self, n: u64) -> bool {
        self.bytes_done.fetch_add(n, Ordering::Relaxed);
        self.emit_now_and_then();
        if let Some(wait) = self.limiter.take(n) {
            tokio::time::sleep(wait).await;
        }
        // Paused mid-file: the connection stays open, so a short pause costs
        // nothing; after a long one the next try carries on from here.
        self.held().await;
        !self.cancelled()
    }
}
