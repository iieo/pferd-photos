use argon2::{Algorithm, Argon2, Params, Version};
use unicode_normalization::UnicodeNormalization;
use zeroize::Zeroizing;

use crate::{Error, Key, Result, kdf, secret};

pub const SALT_LEN: usize = 16;

/// Argon2id cost. Both limits matter because the values come from the server: the lower one
/// stops it from asking for a hash that is easy to crack, the upper one from exhausting memory.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KdfParams {
    memory_kib: u32,
    iterations: u32,
}

impl KdfParams {
    const MEMORY_KIB: std::ops::RangeInclusive<u32> = 64 * 1024..=1024 * 1024;
    const ITERATIONS: std::ops::RangeInclusive<u32> = 3..=16;

    pub const ACCOUNT: Self = Self {
        memory_kib: 128 * 1024,
        iterations: 4,
    };
    /// Lower, because shared links are opened in browsers on older phones.
    pub const LINK: Self = Self {
        memory_kib: 64 * 1024,
        iterations: 3,
    };

    pub fn new(memory_kib: u32, iterations: u32) -> Result<Self> {
        if !Self::MEMORY_KIB.contains(&memory_kib) || !Self::ITERATIONS.contains(&iterations) {
            return Err(Error::KdfParams);
        }
        Ok(Self {
            memory_kib,
            iterations,
        })
    }

    pub const fn memory_kib(self) -> u32 {
        self.memory_kib
    }

    pub const fn iterations(self) -> u32 {
        self.iterations
    }
}

/// Two independent keys from one password: the server sees `login` and learns nothing
/// about `wrapping`.
#[derive(Debug)]
pub struct PasswordKeys {
    pub login: Key,
    pub(crate) wrapping: Key,
}

impl PasswordKeys {
    pub fn derive(password: &str, salt: &[u8; SALT_LEN], params: KdfParams) -> Result<Self> {
        let root = stretch(password, salt, params)?;
        Ok(Self {
            login: kdf::derive(root.expose(), &[], "password/login", &[])?,
            wrapping: kdf::derive(root.expose(), &[], "password/wrapping", &[])?,
        })
    }
}

pub(crate) fn new_salt() -> Result<[u8; SALT_LEN]> {
    secret::random()
}

pub(crate) fn stretch(password: &str, salt: &[u8; SALT_LEN], params: KdfParams) -> Result<Key> {
    if password.is_empty() {
        return Err(Error::EmptyPassword);
    }
    // iOS and Android keyboards encode letters such as "ü" differently.
    let normalized: Zeroizing<String> = Zeroizing::new(password.nfkc().collect());
    let argon_params = Params::new(params.memory_kib, params.iterations, 1, Some(32))
        .map_err(|_| Error::KdfParams)?;
    let mut out = Key::from_bytes([0; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, argon_params)
        .hash_password_into(normalized.as_bytes(), salt, out.expose_mut())
        .map_err(|_| Error::KdfParams)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_weak_and_absurd_parameters() {
        assert!(KdfParams::new(64 * 1024 - 1, 3).is_err());
        assert!(KdfParams::new(64 * 1024, 2).is_err());
        assert!(KdfParams::new(1024 * 1024 + 1, 3).is_err());
        assert!(KdfParams::new(64 * 1024, 17).is_err());
        for params in [KdfParams::ACCOUNT, KdfParams::LINK] {
            assert!(KdfParams::new(params.memory_kib, params.iterations).is_ok());
        }
    }

    #[test]
    fn same_password_from_different_keyboards() {
        let salt = [1; SALT_LEN];
        let composed = stretch("Gr\u{fc}n", &salt, KdfParams::LINK).unwrap();
        let decomposed = stretch("Gru\u{308}n", &salt, KdfParams::LINK).unwrap();
        assert!(composed == decomposed);
    }

    #[test]
    fn login_key_differs_from_wrapping_key() {
        let keys = PasswordKeys::derive("pw", &[1; SALT_LEN], KdfParams::LINK).unwrap();
        assert!(keys.login != keys.wrapping);
        assert!(PasswordKeys::derive("", &[1; SALT_LEN], KdfParams::LINK).is_err());
    }
}
