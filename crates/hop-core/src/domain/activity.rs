//! What Hop asked each server and what came back.

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LogLevel {
    /// Connecting, signing in, closing.
    Info,
    /// A request Hop sent.
    Command,
    /// The server's answer.
    Reply,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LogLine {
    /// Milliseconds since the Unix epoch.
    pub time_ms: i64,
    pub host: String,
    pub level: LogLevel,
    pub message: String,
}

/// Keeps the connection log. Never given passwords, keys or file contents.
pub trait ActivityLog: Send + Sync {
    fn record(&self, host: &str, level: LogLevel, message: String);
    fn clear(&self);
    /// Oldest first; only lines for `host` when one is given.
    fn lines(&self, host: Option<&str>) -> Vec<LogLine>;
}
