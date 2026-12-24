//! Secrets in the OS credential vault: the Keychain on macOS, Credential Manager on Windows.

use std::sync::Arc;

use crate::domain::drift::SecretItems;
use crate::domain::error::{HopError, Result};
use crate::domain::passcode::{Passcode, PasscodeVault};
use crate::domain::site::SecretVault;

const SERVERS: &str = "app.hop.credentials";
const PASSCODE: &str = "app.hop.passcode";

/// The same two, from when the app was called Drift.
const DRIFT_SERVERS: &str = "app.drift.credentials";
const DRIFT_PASSCODE: &str = "app.drift.passcode";

/// Hop's items in the vault. Another `HOP_HOME` has items of its own, so trying
/// something out in a throwaway folder never touches the real ones.
#[derive(Default)]
pub struct Keychain {
    home: Option<String>,
}

impl Keychain {
    pub fn for_this_home() -> Self {
        Keychain { home: std::env::var_os("HOP_HOME").map(|h| h.to_string_lossy().into_owned()) }
    }

    fn service(&self, name: &str) -> String {
        self.home.as_ref().map_or(name.to_string(), |home| format!("{name} ({home})"))
    }

    fn entry(&self, service: &str, account: &str) -> Result<keyring::Entry> {
        keyring::Entry::new(&self.service(service), account).map_err(|e| HopError::local(format!("Keychain unavailable: {e}")))
    }

    fn read(&self, service: &str, account: &str) -> Result<Option<String>> {
        match self.entry(service, account)?.get_password() {
            Ok(s) => Ok(Some(s)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(HopError::local(format!("Could not read the Keychain: {e}"))),
        }
    }

    fn write(&self, service: &str, account: &str, secret: &str) -> Result<()> {
        self.entry(service, account)?.set_password(secret).map_err(|e| HopError::local(format!("Could not save to the Keychain: {e}")))
    }

    fn delete(&self, service: &str, account: &str) -> Result<()> {
        match self.entry(service, account)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(HopError::local(format!("Could not remove from the Keychain: {e}"))),
        }
    }
}

impl SecretVault for Keychain {
    fn get(&self, site_id: &str) -> Result<Option<String>> {
        self.read(SERVERS, site_id)
    }

    fn put(&self, site_id: &str, secret: &str) -> Result<()> {
        self.write(SERVERS, site_id, secret)
    }

    fn remove(&self, site_id: &str) -> Result<()> {
        self.delete(SERVERS, site_id)
    }

    fn remove_all(&self) -> Result<()> {
        for account in accounts(&self.service(SERVERS))? {
            self.delete(SERVERS, &account)?;
        }
        // Deleting doesn't report a refusal, so look again.
        match accounts(&self.service(SERVERS))?.len() {
            0 => Ok(()),
            n => Err(HopError::local(format!("The Keychain kept {n} of Hop's passwords."))),
        }
    }
}

/// The accounts with an item under exactly this service name. Reads names only, no secrets.
#[cfg(target_os = "macos")]
fn accounts(service: &str) -> Result<Vec<String>> {
    use security_framework::item::{ItemClass, ItemSearchOptions, Limit};
    const NOT_FOUND: i32 = -25300;
    let found = ItemSearchOptions::new()
        .class(ItemClass::generic_password())
        .service(service)
        .load_attributes(true)
        .limit(Limit::All)
        .search();
    match found {
        Ok(items) => Ok(items.iter().filter_map(|i| i.simplify_dict()?.remove("acct")).collect()),
        Err(e) if e.code() == NOT_FOUND => Ok(Vec::new()),
        Err(e) => Err(HopError::local(format!("Could not read the Keychain: {e}"))),
    }
}

/// Other vaults can't be searched by service; there the server list says what to remove.
#[cfg(not(target_os = "macos"))]
fn accounts(_service: &str) -> Result<Vec<String>> {
    Ok(Vec::new())
}

impl PasscodeVault for Keychain {
    /// A damaged item is an error, never "no passcode".
    fn get(&self) -> Result<Option<Passcode>> {
        self.read(PASSCODE, "passcode")?
            .map(|text| serde_json::from_str(&text).map_err(|_| HopError::local("The passcode in the Keychain is damaged.")))
            .transpose()
    }

    fn put(&self, passcode: &Passcode) -> Result<()> {
        self.write(PASSCODE, "passcode", &serde_json::to_string(passcode).map_err(HopError::local)?)
    }

    fn remove(&self) -> Result<()> {
        self.delete(PASSCODE, "passcode")
    }
}

/// Every item under one service name, on the usual data.
struct Items(&'static str);

impl SecretItems for Items {
    fn names(&self) -> Result<Vec<String>> {
        accounts(self.0)
    }

    fn get(&self, name: &str) -> Result<Option<String>> {
        Keychain::default().read(self.0, name)
    }

    fn put(&self, name: &str, secret: &str) -> Result<()> {
        Keychain::default().write(self.0, name, secret)
    }

    fn remove(&self, name: &str) -> Result<()> {
        Keychain::default().delete(self.0, name)
    }
}

/// Drift's items, and where they go in Hop. The passcode comes first.
pub fn drifts_and_hops() -> Vec<(Arc<dyn SecretItems>, Arc<dyn SecretItems>)> {
    vec![(Arc::new(Items(DRIFT_PASSCODE)), Arc::new(Items(PASSCODE))), (Arc::new(Items(DRIFT_SERVERS)), Arc::new(Items(SERVERS)))]
}
