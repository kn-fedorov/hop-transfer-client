//! Setting, trying and removing the app's passcode.

use std::sync::{Arc, Mutex};

use crate::domain::error::{HopError, Result};
use crate::domain::passcode::{Passcode, PasscodeAnswer, PasscodeHasher, PasscodeRules, PasscodeVault};

pub struct PasscodeService {
    pub rules: PasscodeRules,
    vault: Arc<dyn PasscodeVault>,
    hasher: Arc<dyn PasscodeHasher>,
    /// Seconds since 1970.
    clock: fn() -> u64,
    /// One try at a time, or two at once would count as one.
    turn: Mutex<()>,
}

impl PasscodeService {
    pub fn new(rules: PasscodeRules, vault: Arc<dyn PasscodeVault>, hasher: Arc<dyn PasscodeHasher>, clock: fn() -> u64) -> Self {
        PasscodeService { rules, vault, hasher, clock, turn: Mutex::new(()) }
    }

    // Queries

    pub fn is_set(&self) -> Result<bool> {
        Ok(self.vault.get()?.is_some())
    }

    /// Seconds until a passcode can be tried again; 0 for now.
    pub fn wait(&self) -> Result<u64> {
        Ok(self.vault.get()?.map_or(0, |p| p.wait(&self.rules, (self.clock)())))
    }

    // Commands

    pub fn set(&self, code: &str) -> Result<()> {
        let _turn = self.turn.lock().unwrap();
        if code.chars().count() < self.rules.min_length as usize {
            return Err(HopError::local(format!("Use at least {} characters.", self.rules.min_length)));
        }
        self.vault.put(&Passcode::new(self.hasher.hash(code)?))
    }

    /// Checks a passcode, and counts it when it is wrong.
    pub fn try_code(&self, code: &str) -> Result<PasscodeAnswer> {
        let _turn = self.turn.lock().unwrap();
        let Some(mut kept) = self.vault.get()? else { return Err(HopError::local("No passcode is set.")) };
        let may_try = kept.begin_try(&self.rules, (self.clock)());
        self.vault.put(&kept)?;
        if may_try && self.hasher.matches(code, &kept.hashed) {
            kept.forgive();
            self.vault.put(&kept)?;
            return Ok(PasscodeAnswer::Right);
        }
        Ok(match kept.wait(&self.rules, (self.clock)()) {
            0 => PasscodeAnswer::Wrong,
            secs => PasscodeAnswer::Wait { secs },
        })
    }

    pub fn remove(&self) -> Result<()> {
        let _turn = self.turn.lock().unwrap();
        self.vault.remove()
    }
}
