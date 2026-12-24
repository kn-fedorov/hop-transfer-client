//! Copies a transfer's files several at a time.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use futures::future::BoxFuture;
use futures::stream::{FuturesUnordered, StreamExt};
use tokio::sync::Semaphore;

use super::pool::Pool;
use super::tracker::Tracker;
use crate::domain::error::{HopError, Result};
use crate::domain::file::FileSystem;
use crate::domain::site::Site;

/// Most extra connections one transfer opens to a server that does one thing at a time (FTP).
const EXTRA_CONNECTIONS: usize = 3;

/// The connection a transfer has, and where to get more.
pub struct Lanes<'a> {
    pub fs: Arc<dyn FileSystem>,
    pub site: &'a Site,
    pub secret: &'a Option<String>,
    pub pool: &'a Arc<Pool>,
    /// The user's limit on connections. Extra ones only take slots nobody is waiting for.
    pub slots: &'a Arc<Semaphore>,
}

/// What went wrong along the way.
#[derive(Default)]
struct Trouble {
    /// Ended the run: the connection went, the disk is full, the user stopped it...
    stop: Option<HopError>,
    /// The server was too busy for some files.
    busy: Option<HopError>,
    /// Files that can't be copied, and the first reason.
    failed: usize,
    first: Option<HopError>,
}

impl Lanes<'_> {
    /// Runs `work` for items 0 to `count`. One file's failure doesn't stop the others:
    /// they are reported together at the end.
    pub async fn each<'w>(
        &'w self,
        count: usize,
        t: &'w Tracker,
        work: &'w (dyn Fn(Arc<dyn FileSystem>, usize) -> BoxFuture<'w, Result<()>> + Send + Sync),
    ) -> Result<()> {
        let next = AtomicUsize::new(0);
        let halt = AtomicBool::new(false);
        let trouble = Mutex::new(Trouble::default());
        let at_once = self.fs.parallel().max(1);
        let lane = |own: Option<Arc<dyn FileSystem>>| {
            let (next, halt, trouble) = (&next, &halt, &trouble);
            async move {
                loop {
                    t.held().await;
                    if halt.load(Ordering::Relaxed) || next.load(Ordering::Relaxed) >= count {
                        return;
                    }
                    let (fs, slot) = match &own {
                        Some(fs) => (fs.clone(), None),
                        None => {
                            let Ok(slot) = self.slots.clone().try_acquire_owned() else { return };
                            // Refused: go on with the connections there are.
                            let Ok(fs) = self.pool.take(self.site, self.secret.clone()).await else { return };
                            (fs, Some(slot))
                        }
                    };
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    let result = if i < count { work(fs.clone(), i).await } else { Ok(()) };
                    if slot.is_some() && !matches!(&result, Err(e) if e.is_connection_lost()) {
                        self.pool.put(self.site, fs);
                    }
                    drop(slot);
                    let Err(e) = result else { continue };
                    let mut tr = trouble.lock().unwrap();
                    if e.is_about_one_file() {
                        tr.failed += 1;
                        tr.first.get_or_insert(e);
                    } else if matches!(e, HopError::Busy { .. }) && tr.busy.is_none() {
                        tr.busy = Some(e); // the others may still get through
                    } else {
                        tr.stop.get_or_insert(e);
                        halt.store(true, Ordering::Relaxed);
                    }
                }
            }
        };
        let mut lanes = FuturesUnordered::new();
        for _ in 0..at_once.min(count) {
            lanes.push(lane(Some(self.fs.clone())));
        }
        if at_once == 1 {
            for _ in 0..EXTRA_CONNECTIONS.min(count.saturating_sub(1)) {
                lanes.push(lane(None));
            }
        }
        while lanes.next().await.is_some() {}
        drop(lanes);

        let tr = trouble.into_inner().unwrap();
        if let Some(e) = tr.stop.or(tr.busy) {
            return Err(e);
        }
        match (tr.failed, tr.first) {
            (0, _) | (_, None) => Ok(()),
            (1, Some(e)) if count == 1 => Err(e),
            (n, Some(e)) => Err(HopError::remote(format!("{n} of {count} files couldn't be copied. {e}"))),
        }
    }
}
