//! Wires the application to its adapters.

use std::sync::{Arc, LazyLock};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::application::commands::Commands;
use crate::application::move_from_drift::MoveFromDrift;
use crate::application::passcode::PasscodeService;
use crate::application::queries::Queries;
use crate::application::reset::Reset;
use crate::application::transfers::TransferService;
use crate::domain::connection::Connector;
use crate::domain::drift::{DataFolders, DriftSettings, MoveOutcome, MoveStage};
use crate::domain::error::Result;
use crate::domain::local_disk::LocalDisk;
use crate::domain::passcode;
use crate::domain::transfer::TransferObserver;
use crate::infrastructure::activity_log::MemoryLog;
use crate::infrastructure::connector::ProtocolConnector;
use crate::infrastructure::container::AppDataFiles;
use crate::infrastructure::drift_data::{DriftFolders, Leftovers};
use crate::infrastructure::keychain::{self, Keychain};
use crate::infrastructure::known_hosts::KnownHosts;
use crate::infrastructure::local_disk::Disk;
use crate::infrastructure::passcode_hash::Pbkdf2;
use crate::infrastructure::runtime;
use crate::infrastructure::sites_file::{ExportedSites, SitesFile};
use crate::infrastructure::ssh_keys::SshKeyFolder;
use crate::infrastructure::support_dir::support_dir;

pub struct App {
    pub commands: Commands,
    pub queries: Queries,
    pub passcode: Arc<PasscodeService>,
    pub reset: Reset,
    pub disk: Arc<dyn LocalDisk>,
    connector: Arc<dyn Connector>,
}

static APP: LazyLock<App> = LazyLock::new(|| {
    let home = support_dir();
    let sites = Arc::new(SitesFile::new(home.join("sites.json")));
    let app_data = Arc::new(AppDataFiles { folder: home.clone() });
    let secrets = Arc::new(Keychain::for_this_home());
    let keys = Arc::new(SshKeyFolder::new(home.join("keys")));
    let log = Arc::new(MemoryLog::default());
    let connector: Arc<dyn Connector> = Arc::new(ProtocolConnector::new(KnownHosts::default(), log.clone()));
    let now = || SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let passcode = Arc::new(PasscodeService::new(passcode::RULES, secrets.clone(), Arc::new(Pbkdf2::default()), now));
    App {
        reset: Reset {
            sites: sites.clone(),
            app_data: app_data.clone(),
            secrets: secrets.clone(),
            keys: keys.clone(),
            hosts: Arc::new(KnownHosts::default()),
            drift: Arc::new(Leftovers::of_this_user()),
            log: log.clone(),
            passcode: passcode.clone(),
        },
        passcode,
        commands: Commands {
            sites: sites.clone(),
            app_data: app_data.clone(),
            exchange: Arc::new(ExportedSites),
            secrets: secrets.clone(),
            keys: keys.clone(),
            log: log.clone(),
            connector: connector.clone(),
        },
        queries: Queries { sites, app_data, exchange: Arc::new(ExportedSites), secrets, keys, log },
        disk: Arc::new(Disk),
        connector,
    }
});

pub fn app() -> &'static App {
    &APP
}

impl App {
    pub fn transfers(&self, observer: Arc<dyn TransferObserver>, max_concurrent: u32) -> TransferService {
        TransferService::new(self.connector.clone(), self.disk.clone(), runtime::handle(), observer, max_concurrent)
    }
}

/// Not part of `App`, as it has to be over before anything reads the data.
pub fn move_from_drift(settings: Arc<dyn DriftSettings>) -> Result<MoveOutcome> {
    let Some(folders) = DriftFolders::of_this_user() else { return Ok(MoveOutcome::Nothing) };
    MoveFromDrift { folders: Arc::new(folders), settings, secrets: keychain::drifts_and_hops() }.run()
}

pub fn drifts_files_wait() -> bool {
    let stage = DriftFolders::of_this_user().map(|f| f.stage());
    matches!(stage, Some(Ok(MoveStage::Copying | MoveStage::NotBegun { drift: true, hop: false })))
}
