//! Everything both apps share: access to the server, encryption, the local database, sync,
//! uploads and downloads. The wire format is in `docs/schnittstelle.md`, the encrypted
//! content in `docs/datenmodell.md`.
#![cfg_attr(
    test,
    allow(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::indexing_slicing
    )
)]

mod account;
mod albums;
mod contacts;
mod db;
mod encoding;
mod error;
mod faces;
mod files;
mod http;
mod links;
mod media;
mod merge;
mod model;
mod paths;
mod pins;
mod recheck;
mod records;
mod recovery;
mod retry;
mod roster;
mod saved_edit;
mod session;
mod sync;
mod timeline;
mod types;
mod upload;
mod wire;

pub use account::{Connection, LoginOutcome, PasskeyStep, Registered, SsoOutcome, SsoStep};
pub use error::{ClientError, Result};
pub use media::MediaReader;
pub use session::Session;
pub use timeline::Timeline;
pub use types::*;
