//! The queue's commands, and the loop that sees each transfer through.

use std::collections::{HashMap, HashSet};
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures::FutureExt;
use tokio::runtime::Handle;
use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};

use super::job::{Job, JobState};
use super::lanes::Lanes;
use super::limiter::Limiter;
use super::pool::Pool;
use super::tracker::Tracker;
use super::{download, duplicate, edited, moving, sync, upload};
use crate::domain::connection::Connector;
use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, Resume};
use crate::domain::local_disk::LocalDisk;
use crate::domain::path;
use crate::domain::site::{Site, TransferProtocol};
use crate::domain::sync::SyncPlan;
use crate::domain::transfer::{retry_wait, TransferDirection, TransferObserver, TransferOptions, TransferState};

pub struct TransferService {
    observer: Arc<dyn TransferObserver>,
    disk: Arc<dyn LocalDisk>,
    runtime: Handle,
    slots: Arc<Semaphore>,
    pool: Arc<Pool>,
    next_id: AtomicU64,
    /// Transfers that haven't finished yet.
    live: Arc<Mutex<HashMap<u64, Arc<Tracker>>>>,
    /// What each unfinished, failed or cancelled transfer was, so it can be retried.
    requests: Arc<Mutex<HashMap<u64, Request>>>,
    options: Mutex<TransferOptions>,
    site_options: Mutex<HashMap<String, TransferOptions>>,
    limit: Mutex<u32>,
    up: Arc<Limiter>,
    down: Arc<Limiter>,
    /// Where things are being moved to right now, so that two never end up in one place.
    places: Arc<Mutex<HashSet<String>>>,
    /// Whether this computer is on a network. Every change wakes the transfers that wait.
    network: Arc<watch::Sender<Network>>,
}

/// Everything needed to run a transfer, or to run it again.
#[derive(Clone)]
struct Request {
    site: Site,
    secret: Option<String>,
    job: Arc<Job>,
    state: Arc<Mutex<JobState>>,
}

impl TransferService {
    /// `max_concurrent` transfers run at once, each on its own connection.
    pub fn new(
        connector: Arc<dyn Connector>,
        disk: Arc<dyn LocalDisk>,
        runtime: Handle,
        observer: Arc<dyn TransferObserver>,
        max_concurrent: u32,
    ) -> Self {
        let limit = max_concurrent.clamp(1, 16);
        TransferService {
            observer,
            disk,
            runtime,
            slots: Arc::new(Semaphore::new(limit as usize)),
            pool: Arc::new(Pool::new(connector)),
            next_id: AtomicU64::new(1),
            live: Arc::default(),
            requests: Arc::default(),
            options: Mutex::default(),
            site_options: Mutex::default(),
            limit: Mutex::new(limit),
            up: Arc::default(),
            down: Arc::default(),
            places: Arc::default(),
            network: Arc::new(watch::Sender::new(Network { online: true, changed: None })),
        }
    }

    /// Applies to transfers added from now on; the speed limits apply at once.
    pub fn set_options(&self, options: TransferOptions) {
        self.up.set_rate(options.upload_limit);
        self.down.set_rate(options.download_limit);
        *self.options.lock().unwrap() = options;
    }

    /// Options for one server's transfers (its rules), used instead of the general ones.
    pub fn set_site_options(&self, site_id: String, options: TransferOptions) {
        self.site_options.lock().unwrap().insert(site_id, options);
    }

    /// Changes how many transfers run at once (1 to 16).
    pub fn set_max_concurrent(&self, n: u32) {
        let n = n.clamp(1, 16);
        let mut limit = self.limit.lock().unwrap();
        if n > *limit {
            self.slots.add_permits((n - *limit) as usize);
        } else if n < *limit {
            // Take the extra slots away as they free up.
            let slots = self.slots.clone();
            let take = *limit - n;
            self.runtime.spawn(async move {
                if let Ok(p) = slots.acquire_many_owned(take).await {
                    p.forget();
                }
            });
        }
        *limit = n;
    }

    /// The computer went online or offline, changed networks, or woke up. Connections kept
    /// for later can't be trusted after that, and transfers waiting for the network go on.
    pub fn network_changed(&self, online: bool) {
        self.pool.drop_all_idle();
        self.network.send_replace(Network { online, changed: Some(Instant::now()) });
    }

    /// Uploads local files or folders into `remote_dir` on `site`. Returns one id per item.
    pub fn upload(&self, site: Site, secret: Option<String>, local_paths: Vec<String>, remote_dir: String) -> Vec<u64> {
        local_paths
            .into_iter()
            .map(|p| self.add(site.clone(), secret.clone(), Job::Upload { local: PathBuf::from(p), remote_dir: remote_dir.clone() }))
            .collect()
    }

    /// Downloads remote files or folders into the local folder `local_dir`. Returns one id per item.
    pub fn download(&self, site: Site, secret: Option<String>, entries: Vec<FileEntry>, local_dir: String) -> Vec<u64> {
        entries
            .into_iter()
            .map(|e| self.add(site.clone(), secret.clone(), Job::Download { entry: e, local_dir: PathBuf::from(&local_dir) }))
            .collect()
    }

    /// Carries out a sync plan as one transfer. `name` is shown in the list.
    pub fn sync(&self, site: Site, secret: Option<String>, plan: SyncPlan, name: String) -> u64 {
        self.add(site, secret, Job::Sync { plan, name })
    }

    /// Puts an edited copy back in the place of the server file `opened`, as it was when it was
    /// opened or last uploaded. Asks first when the server's file has changed since.
    pub fn upload_edited(&self, site: Site, secret: Option<String>, local: String, opened: FileEntry) -> u64 {
        self.add(site, secret, Job::Edited { local: PathBuf::from(local), opened })
    }

    /// Moves or renames `entry` to the path `to` by copying it there, checking the copies and
    /// then deleting the originals. Never replaces anything.
    pub fn move_item(&self, site: Site, secret: Option<String>, entry: FileEntry, to: String) -> u64 {
        self.add(site, secret, Job::Move { entry, to })
    }

    /// Makes a copy of a file or folder next to it. A copy that fails or is stopped is deleted
    /// again; until it is finished its name says that it isn't.
    pub fn duplicate(&self, site: Site, secret: Option<String>, entry: FileEntry) -> u64 {
        self.add(site, secret, Job::Duplicate { entry, folder: None })
    }

    /// The same into another folder of the server. The copy keeps its name if that is free there.
    pub fn copy_into(&self, site: Site, secret: Option<String>, entry: FileEntry, folder: String) -> u64 {
        self.add(site, secret, Job::Duplicate { entry, folder: Some(folder) })
    }

    pub fn cancel(&self, id: u64) {
        if let Some(t) = self.live(id) {
            t.cancel();
        }
    }

    pub fn cancel_all(&self) {
        self.all_live().iter().for_each(|t| t.cancel());
    }

    /// Stops a transfer where it is, keeping its place and connection.
    pub fn pause(&self, id: u64) {
        if let Some(t) = self.live(id) {
            t.pause();
        }
    }

    pub fn resume(&self, id: u64) {
        if let Some(t) = self.live(id) {
            t.resume();
        }
    }

    pub fn pause_all(&self) {
        self.all_live().iter().for_each(|t| t.pause());
    }

    pub fn resume_all(&self) {
        self.all_live().iter().for_each(|t| t.resume());
    }

    /// Starts a failed or cancelled transfer again, as a new transfer. Returns its id,
    /// or None when Hop no longer has it (it finished, or was cleared).
    pub fn retry(&self, id: u64) -> Option<u64> {
        if self.live(id).is_some() {
            return None;
        }
        let request = self.requests.lock().unwrap().remove(&id)?;
        Some(self.start(request))
    }

    /// Lets go of a finished transfer's details (for "Clear finished"), and of what it left behind.
    pub fn forget(&self, id: u64) {
        if self.live(id).is_some() {
            return;
        }
        let Some(r) = self.requests.lock().unwrap().remove(&id) else { return };
        let (files, uploads) = {
            let mut state = r.state.lock().unwrap();
            (state.drop_local_partials(), state.drop_remote_partials())
        };
        for f in files {
            let _ = self.disk.remove_file(&f);
        }
        if !uploads.is_empty() {
            self.runtime.spawn(discard(self.pool.clone(), r, uploads));
        }
    }

    /// Ends everything before Hop quits, and removes what unfinished transfers left on this
    /// computer and on servers: nobody could carry on with it later. Takes `within` at most,
    /// plus a moment. Call it from a thread that may wait.
    pub fn shut_down(&self, within: Duration) {
        let end = Instant::now() + within;
        self.cancel_all();
        while !self.live.lock().unwrap().is_empty() && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(10));
        }
        let left: Vec<Request> = self.requests.lock().unwrap().drain().map(|(_, r)| r).collect();
        let mut on_servers = Vec::new();
        for r in left {
            let (files, uploads) = {
                let mut state = r.state.lock().unwrap();
                (state.drop_local_partials(), state.drop_remote_partials())
            };
            for f in files {
                let _ = self.disk.remove_file(&f);
            }
            if !uploads.is_empty() {
                on_servers.push(discard(self.pool.clone(), r, uploads));
            }
        }
        if !on_servers.is_empty() {
            let time = end.saturating_duration_since(Instant::now()).max(Duration::from_millis(500));
            // On a runtime thread, as the timer needs one.
            let all = async move { tokio::time::timeout(time, futures::future::join_all(on_servers)).await };
            let _ = futures::executor::block_on(self.runtime.spawn(all));
        }
        self.disk.remove_temp();
    }

    fn live(&self, id: u64) -> Option<Arc<Tracker>> {
        self.live.lock().unwrap().get(&id).cloned()
    }

    fn all_live(&self) -> Vec<Arc<Tracker>> {
        self.live.lock().unwrap().values().cloned().collect()
    }

    fn options_for(&self, site: &Site) -> TransferOptions {
        let own = self.site_options.lock().unwrap().get(&site.id).cloned();
        own.unwrap_or_else(|| self.options.lock().unwrap().clone())
    }

    fn add(&self, site: Site, secret: Option<String>, job: Job) -> u64 {
        self.start(Request { site, secret, job: Arc::new(job), state: Arc::default() })
    }

    fn start(&self, request: Request) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let limiter = match request.job.direction() {
            TransferDirection::Upload => self.up.clone(),
            TransferDirection::Download => self.down.clone(),
            // Stays on the server, so it takes nothing of the user's line.
            TransferDirection::Move => Arc::default(),
            // Mostly on this computer or on the server; else it goes down and up again.
            TransferDirection::Duplicate if request.site.protocol == TransferProtocol::Local || request.site.protocol == TransferProtocol::S3 => Arc::default(),
            TransferDirection::Duplicate => self.up.clone(),
        };
        let tracker = Tracker::new(
            id,
            request.site.host.clone(),
            &request.job,
            self.options_for(&request.site),
            self.observer.clone(),
            limiter,
            self.disk.clone(),
            request.state.clone(),
        );
        self.requests.lock().unwrap().insert(id, request.clone());
        tracker.emit(TransferState::Queued);
        self.live.lock().unwrap().insert(id, tracker.clone());

        let (live, requests) = (self.live.clone(), self.requests.clone());
        let left = request.clone();
        let pool = self.pool.clone();
        let run = Run { request, slots: self.slots.clone(), pool: self.pool.clone(), places: self.places.clone(), kept: Mutex::default(), network: self.network.subscribe(), t: tracker.clone() };
        self.runtime.spawn(async move {
            // A bug must end this transfer with a message, not leave it "running" for ever.
            let mut result = AssertUnwindSafe(run.finish()).catch_unwind().await
                .unwrap_or_else(|_| Err(HopError::local("Something went wrong inside Hop.")));
            if result == Err(HopError::Cancelled) {
                tracker.remove_local_partials();
            }
            if let (Err(e), Job::Duplicate { entry, .. }) = (&result, left.job.as_ref()) {
                if let Err(message) = take_back(&pool, &left, entry, &tracker, e).await {
                    result = Err(HopError::remote(message));
                }
            }
            live.lock().unwrap().remove(&id);
            if result.is_ok() {
                requests.lock().unwrap().remove(&id);
            }
            tracker.emit(match result {
                Ok(()) => TransferState::Done,
                Err(HopError::Cancelled) => TransferState::Cancelled,
                Err(e) => TransferState::Failed { message: e.to_string() },
            });
        });
        id
    }
}

/// Has a server forget the parts of uploads that won't be finished.
async fn discard(pool: Arc<Pool>, r: Request, uploads: Vec<Resume>) {
    if let Ok(fs) = pool.take(&r.site, r.secret).await {
        for u in &uploads {
            fs.discard(u).await;
        }
        pool.put(&r.site, fs);
    }
}

/// How long deleting an unfinished duplicate may take to get going again.
const TAKE_BACK: Duration = Duration::from_secs(120);

/// Deletes an unfinished duplicate. The error says what is still there, and why it wasn't finished.
async fn take_back(pool: &Arc<Pool>, r: &Request, entry: &FileEntry, t: &Tracker, why: &HopError) -> std::result::Result<(), String> {
    let result = tokio::time::timeout(TAKE_BACK, async {
        let fs = pool.take(&r.site, r.secret.clone()).await?;
        let result = duplicate::clean_up(fs.as_ref(), entry, t).await;
        if !matches!(&result, Err(e) if e.is_connection_lost()) {
            pool.put(&r.site, fs);
        }
        result
    })
    .await
    .unwrap_or_else(|_| Err(HopError::connection("The server took too long.")));
    let place = t.duplicate_place();
    t.forget_progress();
    match (result, place) {
        (Err(e), Some(place)) => {
            let name = path::file_name(&place.unfinished);
            let first = if *why == HopError::Cancelled { "Stopped.".to_string() } else { why.to_string() };
            Err(format!("{first} “{name}” isn't complete and couldn't be deleted. {e}"))
        }
        _ => Ok(()),
    }
}

/// One transfer on its way.
struct Run {
    request: Request,
    slots: Arc<Semaphore>,
    pool: Arc<Pool>,
    places: Arc<Mutex<HashSet<String>>>,
    /// Places this transfer has taken along the way, until it ends.
    kept: Mutex<Vec<Place>>,
    network: watch::Receiver<Network>,
    t: Arc<Tracker>,
}

struct Place(Arc<Mutex<HashSet<String>>>, String);

impl Drop for Place {
    fn drop(&mut self) {
        self.0.lock().unwrap().remove(&self.1);
    }
}

/// What the system last said about the network, and when.
#[derive(Clone, Copy)]
struct Network {
    online: bool,
    changed: Option<Instant>,
}

/// For this long after a change of network, failing to connect is no reason to give up soon.
const SETTLING: Duration = Duration::from_secs(120);
/// After a change of network, how long nothing may move before the connection counts as dead.
const SILENCE: Duration = Duration::from_secs(8);
/// While offline, how often to try anyway: the server may be on this computer or a local network.
const OFFLINE_TRY: Duration = Duration::from_secs(30);

impl Run {
    /// Runs a transfer to its end. The network may drop, or a pooled connection may have gone
    /// stale: then it tries again on a fresh one, carrying on from what already made it.
    /// Each bit of progress starts the count of tries again.
    async fn finish(mut self) -> Result<()> {
        let mut slot = self.slot().await?;
        let _place = self.place()?;
        self.t.start();
        let mut tries = 0;
        let mut saved = self.t.saved();
        loop {
            let error = tokio::select! {
                result = self.attempt() => match result {
                    Err(e) if e.may_pass() => e,
                    result => return result,
                },
                _ = self.stranded() => HopError::connection("The network changed."),
                // Gives the connection a moment to stop tidily, but never waits for a stuck one.
                _ = async { self.t.stopped().await; tokio::time::sleep(Duration::from_secs(1)).await } => return Err(HopError::Cancelled),
            };
            if error.is_connection_lost() {
                self.pool.drop_idle(&self.request.site);
            }
            let now = self.t.saved();
            if now > saved {
                tries = 0;
                saved = now;
            }
            let Network { online, changed } = *self.network.borrow_and_update();
            // A network that just came back can take a while to reach anything.
            let settling = changed.is_some_and(|t| t.elapsed() < SETTLING);
            let wait = if online {
                let Some(wait) = retry_wait(tries, settling || saved > (0, 0)) else { return Err(error) };
                tries += 1;
                wait
            } else {
                OFFLINE_TRY
            };
            if !wait.is_zero() {
                self.t.waiting(if online {
                    format!("{error} Trying again in {} s.", wait.as_secs())
                } else {
                    "No network. Carries on when it's back.".to_string()
                });
                // Others can use the slot meanwhile.
                drop(slot);
                tokio::select! {
                    _ = tokio::time::sleep(wait) => {}
                    _ = self.t.stopped() => {}
                    Ok(()) = self.network.changed() => {
                        // The new network needs a moment before names resolve.
                        tokio::time::sleep(Duration::from_secs(1)).await;
                        tries = 0;
                    }
                }
                slot = self.slot().await?;
            }
            self.t.held().await;
            if self.t.cancelled() {
                return Err(HopError::Cancelled);
            }
            self.t.start_over();
        }
    }

    /// Keeps the place something is moved to, until the guard goes.
    fn place(&self) -> Result<Option<Place>> {
        let Job::Move { to, .. } = self.request.job.as_ref() else { return Ok(None) };
        self.take_place(to).map(Some).ok_or_else(|| path::taken(to))
    }

    fn take_place(&self, to: &str) -> Option<Place> {
        let Site { host, port, username, .. } = &self.request.site;
        let place = format!("{username}@{host}:{port}{to}");
        self.places.lock().unwrap().insert(place.clone()).then(|| Place(self.places.clone(), place))
    }

    /// Returns when the network changed and nothing has moved since: connections made over
    /// the old network, or before the computer slept, can stay silent for minutes.
    async fn stranded(&self) {
        let mut network = self.network.clone();
        loop {
            if network.changed().await.is_err() {
                std::future::pending::<()>().await;
            }
            // Counted from the last byte that moved: an upload can look alive for a moment while
            // it only fills this computer's buffers, or while some of its connections are new.
            let watch_until = Instant::now() + SILENCE * 5;
            let (mut moved, mut since) = (self.t.moved_so_far(), Instant::now());
            while Instant::now() < watch_until {
                tokio::time::sleep(Duration::from_millis(500)).await;
                let now = self.t.moved_so_far();
                // Nothing is supposed to move while the user is asked, or has paused.
                if now != moved || self.t.on_hold() {
                    (moved, since) = (now, Instant::now());
                } else if since.elapsed() >= SILENCE {
                    return;
                }
            }
        }
    }

    /// Waits for a turn. A paused transfer waits without taking one.
    async fn slot(&self) -> Result<OwnedSemaphorePermit> {
        let turn = async {
            loop {
                self.t.held().await;
                let slot = self.slots.clone().acquire_owned().await.map_err(HopError::local)?;
                if !self.t.is_paused() {
                    return Ok(slot);
                }
            }
        };
        tokio::select! {
            biased;
            _ = self.t.stopped() => Err(HopError::Cancelled),
            slot = turn => slot,
        }
    }

    async fn attempt(&self) -> Result<()> {
        let Request { site, secret, job, .. } = &self.request;
        let fs = self.pool.take(site, secret.clone()).await?;
        let lanes = Lanes { fs: fs.clone(), site, secret, pool: &self.pool, slots: &self.slots };
        let result = match job.as_ref() {
            Job::Upload { local, remote_dir } => upload::run(&lanes, local, remote_dir, &self.t).await,
            Job::Download { entry, local_dir } => download::run(&lanes, entry, local_dir, &self.t).await,
            Job::Sync { plan, .. } => sync::run(&lanes, plan, &self.t).await,
            Job::Move { entry, to } => moving::run(&lanes, entry, to, &self.t).await,
            Job::Duplicate { entry, folder } => {
                let reserve = |to: &str| self.take_place(to).map(|p| self.kept.lock().unwrap().push(p)).is_some();
                duplicate::run(&lanes, entry, folder.as_deref(), &self.t, &reserve).await
            }
            Job::Edited { local, opened } => edited::run(fs.as_ref(), local, opened, &self.t).await,
        };
        if matches!(&result, Err(e) if e.is_connection_lost()) {
            // Saying goodbye to a server that's gone could wait forever.
            let _ = tokio::time::timeout(Duration::from_secs(3), fs.close()).await;
        } else {
            self.pool.put(site, fs);
        }
        result
    }
}
