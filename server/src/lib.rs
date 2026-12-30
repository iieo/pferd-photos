//! The server for Pferd Photos. It stores encrypted data, checks who may see what and never
//! has a key to read any of it. The API is specified in `docs/schnittstelle.md`.
#![cfg_attr(
    test,
    allow(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::indexing_slicing
    )
)]

pub mod account;
pub mod auth;
pub mod challenge;
pub mod config;
pub mod error;
pub mod invite;
pub mod jobs;
pub mod limits;
pub mod mail;
pub mod mirror;
pub mod oidc;
pub mod orphans;
pub mod pace;
pub mod recover;
pub mod repair;
pub mod routes;
pub mod state;
pub mod store;
pub mod sync;
pub mod types;
