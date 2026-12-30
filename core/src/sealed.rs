use chacha20poly1305::{
    Key as CipherKey, KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

use crate::{Error, Key, Result, kdf, secret};

const VERSION: u8 = 1;
const SALT_LEN: usize = 32;
const COMMITMENT_LEN: usize = 32;

/// What a sealed box holds. A box opened for another purpose fails to decrypt.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub enum Purpose {
    MasterKeyByPassword,
    MasterKeyByRecovery,
    RecoveryKeyByMaster,
    IdentityByMaster,
    AlbumKey,
    FileKeyInAlbum,
    /// The copy of the file key stored next to the file, used to rebuild a lost database.
    FileKeyInStorage,
    Metadata,
    Journal,
    AlbumKeyInLink,
    /// Private part of a file's metadata, such as the location. Only the owner can open it,
    /// people the file is shared with cannot.
    FilePrivate,
    Record,
    AlbumRecord,
    LinkSecret,
    LinkLabel,
    RecoveryKeyForContact,
    AlbumKeyForTv,
    /// What only the owner may decide about an album: its members and which key is current.
    AlbumState,
}

impl Purpose {
    const fn label(self) -> &'static str {
        match self {
            Self::MasterKeyByPassword => "seal/master-by-password",
            Self::MasterKeyByRecovery => "seal/master-by-recovery",
            Self::RecoveryKeyByMaster => "seal/recovery-by-master",
            Self::IdentityByMaster => "seal/identity-by-master",
            Self::AlbumKey => "seal/album-key",
            Self::FileKeyInAlbum => "seal/file-key-in-album",
            Self::FileKeyInStorage => "seal/file-key-in-storage",
            Self::Metadata => "seal/metadata",
            Self::Journal => "seal/journal",
            Self::AlbumKeyInLink => "seal/album-key-in-link",
            Self::FilePrivate => "seal/file-private",
            Self::Record => "seal/record",
            Self::AlbumRecord => "seal/album-record",
            Self::LinkSecret => "seal/link-secret",
            Self::LinkLabel => "seal/link-label",
            Self::RecoveryKeyForContact => "seal/recovery-key-for-contact",
            Self::AlbumKeyForTv => "seal/album-key-for-tv",
            Self::AlbumState => "seal/album-state",
        }
    }
}

/// Identifiers a box belongs to, such as account, album and file. The server cannot move
/// the box to another record. Each part is length-prefixed, so parts cannot run together.
#[derive(Clone, Debug, Default)]
pub struct Context(Vec<u8>);

impl Context {
    pub fn new<const N: usize>(parts: [&[u8]; N]) -> Self {
        let mut bytes = Vec::new();
        for part in parts {
            bytes.extend_from_slice(&(part.len() as u64).to_be_bytes());
            bytes.extend_from_slice(part);
        }
        Self(bytes)
    }

    pub(crate) fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

pub fn seal(key: &Key, purpose: Purpose, context: &Context, plaintext: &[u8]) -> Result<Vec<u8>> {
    seal_with_salt(key, purpose, context, plaintext, &secret::random()?)
}

pub(crate) fn seal_with_salt(
    key: &Key,
    purpose: Purpose,
    context: &Context,
    plaintext: &[u8],
    salt: &[u8; SALT_LEN],
) -> Result<Vec<u8>> {
    let (box_key, commitment) =
        kdf::derive_committed(key, salt, purpose.label(), context.as_bytes())?;
    // The key is unique per box because of the random salt, so a fixed nonce is safe.
    let ciphertext = XChaCha20Poly1305::new(&CipherKey::from(*box_key.expose()))
        .encrypt(
            &XNonce::default(),
            Payload {
                msg: plaintext,
                aad: &[VERSION],
            },
        )
        .map_err(|_| Error::State)?;
    Ok([&[VERSION], salt.as_slice(), &commitment, &ciphertext].concat())
}

pub fn open(
    key: &Key,
    purpose: Purpose,
    context: &Context,
    sealed: &[u8],
) -> Result<Zeroizing<Vec<u8>>> {
    let (&version, rest) = sealed.split_first().ok_or(Error::Malformed)?;
    if version != VERSION {
        return Err(Error::UnsupportedVersion);
    }
    let (salt, rest) = rest.split_at_checked(SALT_LEN).ok_or(Error::Malformed)?;
    let (stored, ciphertext) = rest
        .split_at_checked(COMMITMENT_LEN)
        .ok_or(Error::Malformed)?;
    let (box_key, commitment) =
        kdf::derive_committed(key, salt, purpose.label(), context.as_bytes())?;
    if !bool::from(commitment.as_slice().ct_eq(stored)) {
        return Err(Error::Decrypt);
    }
    XChaCha20Poly1305::new(&CipherKey::from(*box_key.expose()))
        .decrypt(
            &XNonce::default(),
            Payload {
                msg: ciphertext,
                aad: &[VERSION],
            },
        )
        .map(Zeroizing::new)
        .map_err(|_| Error::Decrypt)
}

pub fn seal_key(wrapping: &Key, purpose: Purpose, context: &Context, key: &Key) -> Result<Vec<u8>> {
    seal(wrapping, purpose, context, key.expose())
}

pub fn open_key(wrapping: &Key, purpose: Purpose, context: &Context, sealed: &[u8]) -> Result<Key> {
    Key::from_slice(&open(wrapping, purpose, context, sealed)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context() -> Context {
        Context::new([b"album", b"file"])
    }

    #[test]
    fn round_trip() {
        let key = Key::generate().unwrap();
        for plaintext in [b"".as_slice(), b"x", &[7; 5000]] {
            let sealed = seal(&key, Purpose::Metadata, &context(), plaintext).unwrap();
            let opened = open(&key, Purpose::Metadata, &context(), &sealed).unwrap();
            assert_eq!(opened.as_slice(), plaintext);
        }
    }

    #[test]
    fn rejects_other_key_purpose_and_context() {
        let key = Key::generate().unwrap();
        let sealed = seal(&key, Purpose::AlbumKey, &context(), b"secret").unwrap();
        let other = Key::generate().unwrap();
        assert!(open(&other, Purpose::AlbumKey, &context(), &sealed).is_err());
        assert!(open(&key, Purpose::Metadata, &context(), &sealed).is_err());
        // Same bytes, split differently.
        let shifted = Context::new([b"albumf", b"ile"]);
        assert!(open(&key, Purpose::AlbumKey, &shifted, &sealed).is_err());
    }

    #[test]
    fn rejects_every_flipped_bit_and_every_truncation() {
        let key = Key::generate().unwrap();
        let sealed = seal(&key, Purpose::AlbumKey, &context(), b"secret").unwrap();
        for i in 0..sealed.len() {
            for bit in 0..8 {
                let mut bad = sealed.clone();
                bad[i] ^= 1 << bit;
                assert!(open(&key, Purpose::AlbumKey, &context(), &bad).is_err());
            }
            assert!(open(&key, Purpose::AlbumKey, &context(), &sealed[..i]).is_err());
        }
    }

    #[test]
    fn same_input_gives_different_boxes() {
        let key = Key::generate().unwrap();
        let seal = || seal(&key, Purpose::Metadata, &context(), b"same").unwrap();
        assert_ne!(seal(), seal());
    }
}
