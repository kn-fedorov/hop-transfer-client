//! The transfer queue: runs uploads, downloads and syncs in parallel, each on
//! its own pooled connections, and reports progress to an observer.
//!
//! All commands: progress comes back through `TransferObserver`, never from a call.

mod download;
mod duplicate;
mod edited;
mod job;
mod lanes;
mod limiter;
mod moving;
mod pool;
mod service;
mod sync;
mod tracker;
mod upload;

pub use service::TransferService;
