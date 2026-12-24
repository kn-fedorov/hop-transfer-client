//! Bandwidth limits.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Shares a bandwidth cap between all transfers going one way.
#[derive(Default)]
pub struct Limiter {
    rate: AtomicU64,
    state: Mutex<(f64, Option<Instant>)>,
}

impl Limiter {
    /// Bytes per second; 0 for no limit.
    pub fn set_rate(&self, rate: u64) {
        self.rate.store(rate, Ordering::Relaxed);
        // Whatever was owed at the old speed no longer counts.
        *self.state.lock().unwrap() = (0.0, None);
    }

    /// Accounts for `n` bytes, and says how long to wait when ahead of the allowed rate.
    pub fn take(&self, n: u64) -> Option<Duration> {
        let rate = self.rate.load(Ordering::Relaxed);
        if rate == 0 {
            return None;
        }
        let mut st = self.state.lock().unwrap();
        let now = Instant::now();
        let last = st.1.replace(now).unwrap_or(now);
        // Allow up to a quarter second of burst.
        st.0 = (st.0 + now.duration_since(last).as_secs_f64() * rate as f64).min(rate as f64 / 4.0);
        st.0 -= n as f64;
        (st.0 < 0.0).then(|| Duration::from_secs_f64(-st.0 / rate as f64))
    }
}
