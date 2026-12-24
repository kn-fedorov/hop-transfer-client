//! Connections transfers reuse.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::domain::connection::Connector;
use crate::domain::error::Result;
use crate::domain::file::FileSystem;
use crate::domain::host_key::RejectUnknown;
use crate::domain::site::Site;

/// Idle connections kept for reuse, keyed by where they point.
pub struct Pool {
    connector: Arc<dyn Connector>,
    idle: Mutex<HashMap<String, Vec<Idle>>>,
}

/// A connection, and since when it has had nothing to do.
type Idle = (Instant, Arc<dyn FileSystem>);

/// Idle connections are closed after this long: servers drop them, and count them against the user.
const KEEP: Duration = Duration::from_secs(60);

fn pool_key(site: &Site) -> String {
    format!("{:?}|{}|{}|{}|{:?}", site.protocol, site.host, site.port, site.username, site.auth)
}

impl Pool {
    pub fn new(connector: Arc<dyn Connector>) -> Self {
        Pool { connector, idle: Mutex::default() }
    }

    /// Takes an idle connection, or opens one.
    pub async fn take(&self, site: &Site, secret: Option<String>) -> Result<Arc<dyn FileSystem>> {
        if let Some(idle) = self.idle.lock().unwrap().get_mut(&pool_key(site)) {
            while let Some((since, fs)) = idle.pop() {
                if since.elapsed() < KEEP && !fs.is_closed() {
                    return Ok(fs);
                }
            }
        }
        // Background connections never prompt: the host must already be trusted
        // (the browser connection asked the user first).
        self.connector.open(site, secret, Arc::new(RejectUnknown)).await
    }

    /// Closes the idle connections to a server that just dropped one: they are likely gone too.
    pub fn drop_idle(&self, site: &Site) {
        self.idle.lock().unwrap().remove(&pool_key(site));
    }

    /// Every idle connection, after the computer slept or changed networks.
    pub fn drop_all_idle(&self) {
        self.idle.lock().unwrap().clear();
    }

    pub fn put(self: &Arc<Self>, site: &Site, fs: Arc<dyn FileSystem>) {
        if fs.is_closed() {
            return;
        }
        let mut idle = self.idle.lock().unwrap();
        let slot = idle.entry(pool_key(site)).or_default();
        if slot.len() < 8 {
            slot.push((Instant::now(), fs));
            let pool = Arc::downgrade(self);
            tokio::spawn(async move {
                tokio::time::sleep(KEEP).await;
                if let Some(pool) = pool.upgrade() {
                    pool.close_old().await;
                }
            });
        }
    }

    async fn close_old(&self) {
        let mut old = Vec::new();
        self.idle.lock().unwrap().retain(|_, v| {
            old.extend(v.extract_if(.., |(since, _)| since.elapsed() >= KEEP).map(|(_, fs)| fs));
            !v.is_empty()
        });
        for fs in old {
            let _ = tokio::time::timeout(Duration::from_secs(3), fs.close()).await;
        }
    }
}
