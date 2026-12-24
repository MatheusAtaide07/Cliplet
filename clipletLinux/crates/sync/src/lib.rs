//! Cloud sync for Cliplet: keeps the local SQLite history and a Supabase project in step.
//!
//! - [`config`]: the project URL (in local settings) and the API key (from the app's keyring).
//! - [`remote`]: what the engine needs from the cloud; [`supabase`] does it over HTTP.
//! - [`engine`]: one sync pass (push, pull, download).
//! - [`worker`]: the background thread that runs passes.
//!
//! The Supabase side is created by [`SETUP_SQL`], which the user runs once in their project.

pub mod config;
pub mod engine;
pub mod remote;
pub mod supabase;
pub mod worker;

#[cfg(test)]
mod fake;
#[cfg(test)]
mod tests;

/// Creates the tables, triggers and bucket Cliplet syncs with. Safe to run more than once.
pub const SETUP_SQL: &str = include_str!("../setup.sql");
