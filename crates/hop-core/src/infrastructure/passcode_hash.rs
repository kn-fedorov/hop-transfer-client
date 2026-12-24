//! PBKDF2-HMAC-SHA256, from the same crypto library TLS uses.

use std::num::NonZeroU32;

use aws_lc_rs::{digest, pbkdf2, rand};

use crate::domain::error::{HopError, Result};
use crate::domain::passcode::{Hashed, PasscodeHasher};

/// OWASP's advice for this hash; about a tenth of a second on a recent Mac.
const ROUNDS: u32 = 600_000;

pub struct Pbkdf2 {
    pub rounds: u32,
}

impl Default for Pbkdf2 {
    fn default() -> Self {
        Pbkdf2 { rounds: ROUNDS }
    }
}

impl PasscodeHasher for Pbkdf2 {
    fn hash(&self, code: &str) -> Result<Hashed> {
        let rounds = NonZeroU32::new(self.rounds).unwrap_or(NonZeroU32::MIN);
        let (mut salt, mut hash) = (vec![0; 16], vec![0; digest::SHA256_OUTPUT_LEN]);
        rand::fill(&mut salt).map_err(|_| HopError::local("No random numbers for the passcode."))?;
        pbkdf2::derive(pbkdf2::PBKDF2_HMAC_SHA256, rounds, &salt, code.as_bytes(), &mut hash);
        Ok(Hashed { salt, hash, rounds: rounds.get() })
    }

    /// Compares in constant time.
    fn matches(&self, code: &str, hashed: &Hashed) -> bool {
        // A cut-off hash would be easier to match.
        let Some(rounds) = NonZeroU32::new(hashed.rounds).filter(|_| hashed.hash.len() == digest::SHA256_OUTPUT_LEN) else { return false };
        pbkdf2::verify(pbkdf2::PBKDF2_HMAC_SHA256, rounds, &hashed.salt, code.as_bytes(), &hashed.hash).is_ok()
    }
}
