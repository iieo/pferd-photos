use hkdf::Hkdf;
use sha2::Sha256;

use crate::{Error, Key, Result};

/// Every label starts with this. It is part of the format, so it carries no product name.
const PREFIX: &[u8] = b"e2ee-photos/v1/";

/// HKDF-SHA256 with a labelled `info`. The zero byte keeps label and context apart.
pub(crate) fn derive(ikm: &[u8], salt: &[u8], label: &str, context: &[u8]) -> Result<Key> {
    let mut out = Key::from_bytes([0; 32]);
    Hkdf::<Sha256>::new(Some(salt), ikm)
        .expand_multi_info(&[PREFIX, label.as_bytes(), &[0], context], out.expose_mut())
        .map_err(|_| Error::State)?;
    Ok(out)
}

/// An encryption key and a public commitment to it. XChaCha20-Poly1305 alone would allow
/// one ciphertext to open under two different keys.
pub(crate) fn derive_committed(
    ikm: &Key,
    salt: &[u8],
    label: &str,
    context: &[u8],
) -> Result<(Key, [u8; 32])> {
    let key = derive(ikm.expose(), salt, &format!("{label}/key"), context)?;
    let commitment = derive(ikm.expose(), salt, &format!("{label}/commit"), context)?;
    Ok((key, *commitment.expose()))
}
