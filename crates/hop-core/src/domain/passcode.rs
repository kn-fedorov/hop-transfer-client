//! The passcode that locks the app.
//!
//! The rules: only a salted, slow hash of it is kept; every try is counted before
//! it is checked, so stopping the app halfway doesn't make it free; and after too
//! many wrong ones the passcode is refused for a while, also in a new process.

use super::error::Result;

/// Everything about the passcode that may still change, in one place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct PasscodeRules {
    pub min_length: u32,
    /// Wrong tries in a row before entry stops.
    pub max_tries: u32,
    /// How long it stops, in seconds.
    pub wait_secs: u64,
}

pub const RULES: PasscodeRules = PasscodeRules { min_length: 4, max_tries: 5, wait_secs: 60 };

/// What came of trying a passcode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PasscodeAnswer {
    Right,
    Wrong,
    /// Too many wrong tries: nothing is checked for this many seconds.
    Wait { secs: u64 },
}

/// What is kept instead of the passcode.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Hashed {
    pub salt: Vec<u8>,
    pub hash: Vec<u8>,
    /// How much work one hash takes, so it can grow later without breaking old ones.
    pub rounds: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Passcode {
    pub hashed: Hashed,
    pub wrong_tries: u32,
    /// Seconds since 1970; 0 when entry isn't stopped.
    pub stopped_until: u64,
}

impl Passcode {
    pub fn new(hashed: Hashed) -> Self {
        Passcode { hashed, wrong_tries: 0, stopped_until: 0 }
    }

    /// Seconds until a passcode can be tried again. Never more than the rules say,
    /// whatever happened to the clock.
    pub fn wait(&self, rules: &PasscodeRules, now: u64) -> u64 {
        self.stopped_until.saturating_sub(now).min(rules.wait_secs)
    }

    /// Counts a try as wrong, before it is checked. Returns false while entry is stopped.
    pub fn begin_try(&mut self, rules: &PasscodeRules, now: u64) -> bool {
        let wait = self.wait(rules, now);
        if wait > 0 {
            // The clock may have been set back; wait from what it says now.
            self.stopped_until = now + wait;
            return false;
        }
        self.wrong_tries += 1;
        self.stopped_until = 0;
        if self.wrong_tries >= rules.max_tries {
            self.wrong_tries = 0;
            self.stopped_until = now + rules.wait_secs;
        }
        true
    }

    /// The try was right after all.
    pub fn forgive(&mut self) {
        self.wrong_tries = 0;
        self.stopped_until = 0;
    }
}

/// Where the one passcode lives: the OS credential vault.
pub trait PasscodeVault: Send + Sync {
    fn get(&self) -> Result<Option<Passcode>>;
    fn put(&self, passcode: &Passcode) -> Result<()>;
    fn remove(&self) -> Result<()>;
}

/// Turns a passcode into something that can't be turned back.
pub trait PasscodeHasher: Send + Sync {
    fn hash(&self, code: &str) -> Result<Hashed>;
    fn matches(&self, code: &str, hashed: &Hashed) -> bool;
}
