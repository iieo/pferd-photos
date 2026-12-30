//! End-to-end encryption shared by the iOS, Android and web clients.
//!
//! The byte formats are specified in `docs/krypto-format.md` and pinned by
//! `tests/vectors/v1.json`. Changing them makes existing libraries unreadable.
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
mod content;
mod error;
mod identity;
mod kdf;
mod link;
pub mod location;
mod password;
mod recovery;
mod sealed;
mod secret;
mod stream;

#[cfg(test)]
mod vectors;
#[cfg(test)]
mod vectors_v1_extra;
#[cfg(test)]
mod vectors_v1_state;

pub use account::{AccountId, AccountRecord, NewAccount, PasswordSlot, StorageRecord, Unlocked};
pub use content::{ContentHasher, ContentId};
pub use error::Error;
pub use identity::{
    ENCAPSULATION_KEY_LEN, Identity, PublicIdentity, SIGNATURE_LEN, SharedKey, VERIFYING_KEY_LEN,
    album_key_digest,
};
pub use link::{LinkKeys, LinkSecret};
pub use password::{KdfParams, PasswordKeys, SALT_LEN};
pub use recovery::RecoveryKey;
pub use sealed::{Context, Purpose, open, open_key, seal, seal_key};
pub use secret::Key;
pub use stream::{
    App, ChunkSize, HEADER_LEN, Kind, Length, StreamReader, StreamWriter, TAG_LEN, decrypt,
    decrypt_from, encrypt, encrypt_from, stored_len,
};

pub type Result<T> = std::result::Result<T, Error>;
