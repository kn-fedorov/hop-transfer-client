//! The connection log, kept in memory only: the last few thousand lines.

use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::domain::activity::{ActivityLog, LogLevel, LogLine};

const KEEP: usize = 5000;

#[derive(Default)]
pub struct MemoryLog {
    lines: Mutex<VecDeque<LogLine>>,
}

impl ActivityLog for MemoryLog {
    fn record(&self, host: &str, level: LogLevel, message: String) {
        let time_ms = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
        let mut lines = self.lines.lock().unwrap();
        if lines.len() >= KEEP {
            lines.pop_front();
        }
        lines.push_back(LogLine { time_ms, host: host.to_string(), level, message });
    }

    fn clear(&self) {
        self.lines.lock().unwrap().clear();
    }

    fn lines(&self, host: Option<&str>) -> Vec<LogLine> {
        self.lines.lock().unwrap().iter().filter(|l| host.is_none_or(|h| l.host == h)).cloned().collect()
    }
}
