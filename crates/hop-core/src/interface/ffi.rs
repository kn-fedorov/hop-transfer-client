//! The surface exported to Swift (and later C#/Kotlin) through UniFFI.
//!
//! Only translation: every function hands over to one command or one query.
//! All work runs on the library's own runtime, so callers only need an
//! async/await-capable host.

use std::sync::Arc;

use super::composition::{self, app};
use crate::application::permissions::{PermissionReport, PermissionWatcher, PermissionsInside};
use crate::application::file_commands::FileCommands;
use crate::application::file_queries::FileQueries;
use crate::application::search::{SearchReport, SearchWatcher};
use crate::application::transfers::TransferService;
use crate::domain::activity::LogLine;
use crate::domain::app_data::DataKind;
use crate::domain::connection::ConnectionSettings;
use crate::domain::drift::{DriftSettings, MoveOutcome};
use crate::domain::error::{HopError, Result};
use crate::domain::file::{FileEntry, PutBack};
use crate::domain::host_key::HostKeyVerifier;
use crate::domain::passcode::{PasscodeAnswer, PasscodeRules};
use crate::domain::site::{Site, TransferProtocol};
use crate::domain::ssh_key::{KeyKind, SshKeyInfo};
use crate::domain::sync::{SyncOptions, SyncPlan};
use crate::domain::transfer::{TransferObserver, TransferOptions};
use crate::infrastructure::runtime::on_runtime;

// ---- Queries ----

#[uniffi::export]
pub fn load_sites() -> Result<Vec<Site>> {
    app().queries.sites()
}

/// What the app kept with `save_app_data`, or None before that.
#[uniffi::export]
pub fn load_app_data(kind: DataKind) -> Result<Option<Vec<u8>>> {
    app().queries.app_data(kind)
}

/// The servers in a file `export_sites` wrote.
#[uniffi::export]
pub fn exported_sites(path: String) -> Result<Vec<Site>> {
    app().queries.exported_sites(&path)
}

#[uniffi::export]
pub fn load_secret(site_id: String) -> Result<Option<String>> {
    app().queries.secret(&site_id)
}

/// Hop's keys first, then the ones in ~/.ssh.
#[uniffi::export]
pub fn list_keys() -> Vec<SshKeyInfo> {
    app().queries.keys()
}

/// The log, oldest first; only lines for `host` when one is given.
#[uniffi::export]
pub fn connection_log(host: Option<String>) -> Vec<LogLine> {
    app().queries.log(host.as_deref())
}

#[uniffi::export]
pub fn passcode_rules() -> PasscodeRules {
    app().passcode.rules
}

/// An error means it isn't known: treat the app as locked.
#[uniffi::export]
pub fn passcode_is_set() -> Result<bool> {
    app().passcode.is_set()
}

/// Seconds until a passcode can be tried again after too many wrong ones; 0 for now.
#[uniffi::export]
pub fn passcode_wait() -> Result<u64> {
    app().passcode.wait()
}

/// Default port for a protocol, for the site editor.
#[uniffi::export]
pub fn default_port(protocol: TransferProtocol) -> u16 {
    protocol.default_port()
}

#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Human-readable text for an error, for display in the UI.
#[uniffi::export]
pub fn error_message(error: HopError) -> String {
    error.to_string()
}

/// Whether the app still has to move Drift's files. A file of Hop's own would keep it from that.
pub fn drifts_files_wait() -> bool {
    composition::drifts_files_wait()
}

// ---- Commands ----

/// Moves what Drift saved, as this app was called before. Call it before anything else.
/// After an error the app mustn't open: its data may be there, but not in place yet.
#[uniffi::export]
pub fn move_from_drift(settings: Arc<dyn DriftSettings>) -> Result<MoveOutcome> {
    composition::move_from_drift(settings)
}

#[uniffi::export]
pub fn save_sites(sites: Vec<Site>) -> Result<()> {
    app().commands.save_sites(&sites)
}

/// Keeps something of the app's own in Hop's container.
#[uniffi::export]
pub fn save_app_data(kind: DataKind, data: Vec<u8>) -> Result<()> {
    app().commands.save_app_data(kind, &data)
}

/// Writes a server list, without secrets, to a file for another computer.
#[uniffi::export]
pub fn export_sites(path: String, sites: Vec<Site>) -> Result<()> {
    app().commands.export_sites(&path, &sites)
}

/// Stores a password or key passphrase in the Keychain (Credential Manager on Windows).
#[uniffi::export]
pub fn save_secret(site_id: String, secret: String) -> Result<()> {
    app().commands.save_secret(&site_id, &secret)
}

#[uniffi::export]
pub fn delete_secret(site_id: String) -> Result<()> {
    app().commands.delete_secret(&site_id)
}

/// Sets the passcode, or replaces it. Keeps a slow hash of it, so this takes a moment.
#[uniffi::export]
pub fn set_passcode(code: String) -> Result<()> {
    app().passcode.set(&code)
}

/// Checks a passcode and counts wrong tries. Takes a moment.
#[uniffi::export]
pub fn try_passcode(code: String) -> Result<PasscodeAnswer> {
    app().passcode.try_code(&code)
}

#[uniffi::export]
pub fn remove_passcode() -> Result<()> {
    app().passcode.remove()
}

/// Removes everything Hop saved: servers, passwords, its own keys, trusted servers and
/// the passcode. Files and keys elsewhere on this computer stay as they are.
#[uniffi::export]
pub fn reset_hop() -> Result<()> {
    app().reset.run()
}

/// Makes a new key pair, optionally protected by a passphrase.
#[uniffi::export]
pub fn generate_key(name: String, kind: KeyKind, passphrase: Option<String>) -> Result<SshKeyInfo> {
    app().commands.generate_key(&name, kind, passphrase)
}

/// Copies an OpenSSH private key into Hop's keys folder.
#[uniffi::export]
pub fn import_key(path: String) -> Result<SshKeyInfo> {
    app().commands.import_key(&path)
}

/// Deletes a key Hop made or imported. Keys in ~/.ssh are never touched.
#[uniffi::export]
pub fn remove_key(path: String) -> Result<()> {
    app().commands.remove_key(&path)
}

#[uniffi::export]
pub fn clear_connection_log() {
    app().commands.clear_log();
}

/// How long to wait for a server before giving up, and whether to keep idle SSH connections alive.
#[uniffi::export]
pub fn set_connection_settings(timeout_secs: u64, keep_alive: bool) {
    app().commands.configure_connections(ConnectionSettings::new(timeout_secs, keep_alive));
}

/// Connects to a site. `verifier` is asked about SSH host keys seen for the first time.
#[uniffi::export]
pub async fn connect(site: Site, secret: Option<String>, verifier: Arc<dyn HostKeyVerifier>) -> Result<Arc<Connection>> {
    on_runtime(async move {
        let fs = app().commands.connect(&site, secret, verifier).await?;
        let disk = app().disk.clone();
        Ok(Arc::new(Connection {
            site,
            queries: FileQueries { fs: fs.clone(), disk: disk.clone() },
            commands: FileCommands { fs, disk },
        }))
    })
    .await
}

// ---- One open connection ----

/// An open connection used for browsing one pane.
#[derive(uniffi::Object)]
pub struct Connection {
    site: Site,
    commands: FileCommands,
    queries: FileQueries,
}

/// Queries.
#[uniffi::export]
impl Connection {
    pub fn site(&self) -> Site {
        self.site.clone()
    }

    pub fn home_path(&self) -> String {
        self.queries.home()
    }

    pub fn is_local(&self) -> bool {
        self.queries.is_local()
    }

    /// False once the server has dropped the connection (SFTP knows this without a round trip).
    pub fn is_alive(&self) -> bool {
        self.queries.is_alive()
    }

    pub async fn list(&self, path: String) -> Result<Vec<FileEntry>> {
        let q = self.queries.clone();
        on_runtime(async move { q.list(&path).await }).await
    }

    /// What one file or folder looks like on the server now.
    pub async fn stat(&self, path: String) -> Result<FileEntry> {
        let q = self.queries.clone();
        on_runtime(async move { q.stat(&path).await }).await
    }

    /// Looks for names in a folder and in the folders inside it, a few folders at a time. Leaves out
    /// what starts with a dot unless `hidden`. The watcher is called from a worker thread.
    pub async fn search_inside(&self, folder: String, hidden: bool, watcher: Arc<dyn SearchWatcher>) -> Result<SearchReport> {
        let q = self.queries.clone();
        on_runtime(async move { q.search_inside(&folder, hidden, watcher.as_ref()).await }).await
    }

    /// True when moving or renaming this takes copying it on the server, which can take long:
    /// then use `TransferQueue::move_item`.
    pub fn moves_slowly(&self, entry: FileEntry) -> bool {
        self.queries.moves_slowly(&entry)
    }

    /// Compares `local_root` on this Mac with `remote_root` here and lists what a sync would do.
    pub async fn plan_sync(&self, local_root: String, remote_root: String, options: SyncOptions) -> Result<SyncPlan> {
        let q = self.queries.clone();
        on_runtime(async move { q.plan_sync(&local_root, &remote_root, &options).await }).await
    }
}

/// Commands.
#[uniffi::export]
impl Connection {
    /// Returns the new folder's path.
    pub async fn create_folder(&self, parent: String, name: String) -> Result<String> {
        let c = self.commands.clone();
        on_runtime(async move { c.create_folder(&parent, &name).await }).await
    }

    /// Makes an empty file, never in the place of something else. Returns its path.
    pub async fn create_file(&self, parent: String, name: String) -> Result<String> {
        let c = self.commands.clone();
        on_runtime(async move { c.create_file(&parent, &name).await }).await
    }

    pub async fn rename(&self, entry: FileEntry, new_name: String) -> Result<()> {
        let c = self.commands.clone();
        on_runtime(async move { c.rename(&entry, &new_name).await }).await
    }

    /// Moves something into another folder on this server, never over something else.
    /// Returns its new path.
    pub async fn move_to(&self, entry: FileEntry, folder: String) -> Result<String> {
        let c = self.commands.clone();
        on_runtime(async move { c.move_to(&entry, &folder).await }).await
    }

    /// Permanently deletes files and folders (folders with their contents).
    pub async fn delete(&self, entries: Vec<FileEntry>) -> Result<()> {
        let c = self.commands.clone();
        on_runtime(async move { c.delete(&entries).await }).await
    }

    /// Changes a file's or folder's permission bits (0o7777).
    pub async fn set_permissions(&self, entry: FileEntry, mode: u32) -> Result<()> {
        let c = self.commands.clone();
        on_runtime(async move { c.set_permissions(&entry, mode).await }).await
    }

    /// Sets the permission bits (0o777) of a folder and of everything in it. Links are left alone.
    /// The report says how many items failed. The watcher is called from a worker thread.
    pub async fn set_permissions_inside(&self, folder: FileEntry, to: PermissionsInside, watcher: Arc<dyn PermissionWatcher>) -> Result<PermissionReport> {
        let c = self.commands.clone();
        on_runtime(async move { c.set_permissions_inside(&folder, to, watcher.as_ref()).await }).await
    }

    /// Undoes moves and renames, the latest one first, if nothing has changed since.
    pub async fn put_back(&self, items: Vec<PutBack>) -> Result<()> {
        let c = self.commands.clone();
        on_runtime(async move { c.put_back(&items).await }).await
    }

    /// Deletes a file or folder Hop has just made, only while it is still empty and unchanged.
    pub async fn remove_untouched(&self, made: FileEntry) -> Result<()> {
        let c = self.commands.clone();
        on_runtime(async move { c.remove_untouched(&made).await }).await
    }

    /// The item and everything in it. Fails rather than leave something out.
    pub async fn contents(&self, entry: FileEntry) -> Result<Vec<FileEntry>> {
        let c = self.commands.clone();
        on_runtime(async move { c.contents(&entry).await }).await
    }

    /// Makes a copy next to the original, named like "index 2.html". Returns its path.
    /// For small files; `TransferQueue.duplicate` does folders and anything large.
    pub async fn duplicate(&self, entry: FileEntry) -> Result<String> {
        let c = self.commands.clone();
        on_runtime(async move { c.duplicate(&entry).await }).await
    }

    pub async fn close(&self) {
        let c = self.commands.clone();
        let _ = on_runtime(async move {
            c.close().await;
            Ok(())
        })
        .await;
    }
}

// ---- Transfers ----

/// The transfer queue. Commands only: progress arrives through the observer.
#[derive(uniffi::Object)]
pub struct TransferQueue {
    service: TransferService,
}

#[uniffi::export]
impl TransferQueue {
    /// `max_concurrent` transfers run at once, each on its own connection.
    #[uniffi::constructor]
    pub fn new(observer: Arc<dyn TransferObserver>, max_concurrent: u32) -> Arc<Self> {
        Arc::new(TransferQueue { service: app().transfers(observer, max_concurrent) })
    }

    /// Applies to transfers added from now on; the speed limits apply at once.
    pub fn set_options(&self, options: TransferOptions) {
        self.service.set_options(options);
    }

    /// Options for one server's transfers (its rules), used instead of the general ones.
    pub fn set_site_options(&self, site_id: String, options: TransferOptions) {
        self.service.set_site_options(site_id, options);
    }

    /// Changes how many transfers run at once (1 to 16).
    pub fn set_max_concurrent(&self, n: u32) {
        self.service.set_max_concurrent(n);
    }

    /// Call it before quitting: ends everything and removes what unfinished transfers left
    /// behind. Waits a few seconds at most.
    pub fn shut_down(&self) {
        self.service.shut_down(std::time::Duration::from_secs(4));
    }

    /// Tell it when the computer goes online or offline, changes networks, or wakes up:
    /// transfers waiting for the network then go on at once.
    pub fn network_changed(&self, online: bool) {
        self.service.network_changed(online);
    }

    /// Uploads local files or folders into `remote_dir` on `site`. Returns one id per item.
    pub fn upload(&self, site: Site, secret: Option<String>, local_paths: Vec<String>, remote_dir: String) -> Vec<u64> {
        self.service.upload(site, secret, local_paths, remote_dir)
    }

    /// Downloads remote files or folders into the local folder `local_dir`. Returns one id per item.
    pub fn download(&self, site: Site, secret: Option<String>, entries: Vec<FileEntry>, local_dir: String) -> Vec<u64> {
        self.service.download(site, secret, entries, local_dir)
    }

    /// Puts an edited copy back in the place of the server file `opened`, as it was when it was
    /// opened or last uploaded, keeping its permissions. Asks first when it has changed since.
    pub fn upload_edited(&self, site: Site, secret: Option<String>, local_path: String, opened: FileEntry) -> u64 {
        self.service.upload_edited(site, secret, local_path, opened)
    }

    /// Makes a copy of a file or folder next to it, all or nothing: one that fails or is stopped
    /// is deleted again. `TransferObserver.on_saved` tells what it is called.
    pub fn duplicate(&self, site: Site, secret: Option<String>, entry: FileEntry) -> u64 {
        self.service.duplicate(site, secret, entry)
    }

    /// The same into another folder of the server. Never replaces anything.
    pub fn copy_into(&self, site: Site, secret: Option<String>, entry: FileEntry, folder: String) -> u64 {
        self.service.copy_into(site, secret, entry, folder)
    }

    /// Moves or renames `entry` to the path `to` on its server by copying it there, checking the
    /// copies and only then deleting the originals. Never replaces anything.
    pub fn move_item(&self, site: Site, secret: Option<String>, entry: FileEntry, to: String) -> u64 {
        self.service.move_item(site, secret, entry, to)
    }

    /// Runs a sync plan from `Connection::plan_sync` as one transfer. `name` is shown in the list.
    pub fn sync(&self, site: Site, secret: Option<String>, plan: SyncPlan, name: String) -> u64 {
        self.service.sync(site, secret, plan, name)
    }

    pub fn cancel(&self, id: u64) {
        self.service.cancel(id);
    }

    pub fn cancel_all(&self) {
        self.service.cancel_all();
    }

    /// Stops a transfer where it is, keeping its place and connection.
    pub fn pause(&self, id: u64) {
        self.service.pause(id);
    }

    pub fn resume(&self, id: u64) {
        self.service.resume(id);
    }

    pub fn pause_all(&self) {
        self.service.pause_all();
    }

    pub fn resume_all(&self) {
        self.service.resume_all();
    }

    /// Starts a failed or cancelled transfer again, as a new transfer. Returns its id,
    /// or None when Hop no longer has it (it finished, or was cleared).
    pub fn retry(&self, id: u64) -> Option<u64> {
        self.service.retry(id)
    }

    /// Lets go of a finished transfer's details (for "Clear finished").
    pub fn forget(&self, id: u64) {
        self.service.forget(id);
    }
}
