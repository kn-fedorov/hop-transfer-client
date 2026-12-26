//! Use cases. Commands change something; queries only answer.
//!
//! A command returns nothing, or the identity of what it made (a path, a
//! transfer's id). A query never changes anything. Both reach the outside
//! world only through the domain's ports.

pub mod commands;
mod copies;
pub mod file_commands;
pub mod file_queries;
pub mod move_from_drift;
pub mod passcode;
pub mod permissions;
pub mod queries;
pub mod reset;
pub mod search;
pub mod transfers;
