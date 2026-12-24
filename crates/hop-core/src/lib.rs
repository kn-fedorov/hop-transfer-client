//! Hop core: a fast, secure file transfer engine.
//!
//! Platform-neutral Rust in four layers, each allowed to use only the ones
//! before it (`tests/layers.rs` checks this):
//!
//! * `domain`: rules, values and the ports the outside world must provide
//! * `application`: use cases, split into commands and queries
//! * `infrastructure`: the ports, implemented (servers, files, Keychain)
//! * `interface`: what front ends call, through UniFFI

uniffi::setup_scaffolding!();

pub mod application;
pub mod domain;
pub mod infrastructure;
pub mod interface;
