//! Adapters: the domain's ports, implemented with real servers, files and the Keychain.

pub mod activity_log;
pub mod connector;
pub mod container;
pub mod drift_data;
pub mod keychain;
pub mod known_hosts;
pub mod local_disk;
mod logged_fs;
mod partial;
pub mod passcode_hash;
pub mod protocols;
pub mod runtime;
pub mod sites_file;
pub mod ssh_keys;
pub mod support_dir;
