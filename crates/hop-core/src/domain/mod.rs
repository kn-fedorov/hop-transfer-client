//! The domain: what Hop knows about servers, files, transfers and trust.
//!
//! Pure rules and values, plus the *ports* (traits) the outside world has to
//! provide. Nothing here touches the disk, the network or the Keychain, and
//! nothing here depends on another layer.

pub mod activity;
pub mod app_data;
pub mod connection;
pub mod drift;
pub mod error;
pub mod file;
pub mod host_key;
pub mod local_disk;
pub mod naming;
pub mod passcode;
pub mod path;
pub mod site;
pub mod ssh_key;
pub mod sync;
pub mod transfer;
