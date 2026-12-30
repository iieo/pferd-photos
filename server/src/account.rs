//! The account material that apps send. The server checks its shape and never opens it.
use photo_core::{KdfParams, PublicIdentity};
use serde::{Deserialize, Serialize};

use crate::{
    error::{Error, Result},
    types::{Bin, Bytes32, Id, IdentityBytes, hmac, random},
};

/// Version, salt, commitment, 32-byte key and tag, see `docs/krypto-format.md`.
const SEALED_KEY_LEN: usize = 113;
pub type SealedFixed = Bin<SEALED_KEY_LEN, SEALED_KEY_LEN>;
pub type Salt = Bin<16, 16>;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PasswordSlot {
    pub salt: Salt,
    pub memory_kib: u32,
    pub iterations: u32,
    pub master_key: SealedFixed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StorageRecord {
    pub account_id: Id,
    pub master_key_by_recovery: SealedFixed,
    pub recovery_key_by_master: SealedFixed,
    pub identity_by_master: SealedFixed,
    pub public_identity: IdentityBytes,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PasswordParams {
    pub salt: Salt,
    pub memory_kib: u32,
    pub iterations: u32,
}

impl PasswordParams {
    pub fn check(&self) -> Result<()> {
        KdfParams::new(self.memory_kib, self.iterations)
            .map(|_| ())
            .map_err(Error::invalid_core)
    }
}

impl PasswordSlot {
    /// Everyone uses the same cost. Otherwise the answer for unknown addresses would stand out.
    pub fn check(&self) -> Result<()> {
        if self.memory_kib != KdfParams::ACCOUNT.memory_kib()
            || self.iterations != KdfParams::ACCOUNT.iterations()
        {
            return Err(Error::invalid(format!(
                "password_slot must use {} KiB and {} iterations",
                KdfParams::ACCOUNT.memory_kib(),
                KdfParams::ACCOUNT.iterations()
            )));
        }
        check_version(&self.master_key)
    }
}

impl StorageRecord {
    pub fn check(&self, account_id: Id) -> Result<()> {
        if self.account_id != account_id {
            return Err(Error::invalid("storage_record belongs to another account"));
        }
        self.check_recovery()?;
        check_version(&self.identity_by_master)?;
        check_identity(&self.public_identity)
    }

    pub fn check_recovery(&self) -> Result<()> {
        check_version(&self.master_key_by_recovery)?;
        check_version(&self.recovery_key_by_master)
    }

    /// Looks like a real record and is the same every time for the same address.
    pub fn decoy(secret: &[u8], email: &str) -> Result<Self> {
        let account_id = decoy_bytes(secret, email, "account")?;
        Ok(Self {
            account_id: Id(account_id),
            master_key_by_recovery: decoy_sealed(secret, email, "master")?,
            recovery_key_by_master: decoy_sealed(secret, email, "recovery")?,
            identity_by_master: decoy_sealed(secret, email, "identity")?,
            public_identity: decoy_identity(secret, email)?,
        })
    }
}

impl PasswordParams {
    pub fn decoy(secret: &[u8], email: &str) -> Result<Self> {
        Ok(Self {
            salt: Bin(decoy_bytes::<16>(secret, email, "salt")?.to_vec()),
            memory_kib: KdfParams::ACCOUNT.memory_kib(),
            iterations: KdfParams::ACCOUNT.iterations(),
        })
    }
}

pub fn check_identity(bytes: &IdentityBytes) -> Result<()> {
    PublicIdentity::from_bytes(&bytes.0)
        .map(|_| ())
        .map_err(Error::invalid_core)
}

fn check_version(sealed: &SealedFixed) -> Result<()> {
    if sealed.0.first() == Some(&1) {
        Ok(())
    } else {
        Err(Error::invalid("unsupported version of a sealed key"))
    }
}

fn decoy_bytes<const N: usize>(secret: &[u8], email: &str, label: &str) -> Result<[u8; N]> {
    let mut out = [0; N];
    for (n, chunk) in (0_u32..).zip(out.chunks_mut(32)) {
        let block = hmac(
            secret,
            &[
                b"decoy",
                label.as_bytes(),
                email.as_bytes(),
                &n.to_be_bytes(),
            ],
        )?;
        for (target, byte) in chunk.iter_mut().zip(block) {
            *target = byte;
        }
    }
    Ok(out)
}

fn decoy_sealed(secret: &[u8], email: &str, label: &str) -> Result<SealedFixed> {
    let mut bytes = decoy_bytes::<SEALED_KEY_LEN>(secret, email, label)?;
    if let Some(version) = bytes.first_mut() {
        *version = 1;
    }
    Ok(Bin(bytes.to_vec()))
}

fn decoy_identity(secret: &[u8], email: &str) -> Result<IdentityBytes> {
    use x_wing::{Decapsulator, KeyExport};
    let decapsulation = x_wing::DecapsulationKey::from(decoy_bytes(secret, email, "x-wing")?);
    let signing = ed25519_dalek::SigningKey::from_bytes(&decoy_bytes(secret, email, "ed25519")?);
    Ok(Bin([
        decapsulation.encapsulation_key().to_bytes().as_slice(),
        signing.verifying_key().as_bytes(),
    ]
    .concat()))
}

/// The server hashes the login key again, so a stolen database does not allow signing in.
/// The app has already spent the expensive hash on the password.
pub fn hash_login_key(login_key: &Bytes32) -> Result<Vec<u8>> {
    let salt: [u8; 16] = random()?;
    let mut out = salt.to_vec();
    out.extend(argon2(login_key, &salt)?);
    Ok(out)
}

pub fn verify_login_key(login_key: &Bytes32, stored: &[u8]) -> Result<bool> {
    use subtle::ConstantTimeEq;
    let (salt, hash) = stored
        .split_at_checked(16)
        .ok_or_else(|| Error::internal("a stored login hash is damaged"))?;
    Ok(argon2(login_key, salt)?.as_slice().ct_eq(hash).into())
}

fn argon2(login_key: &Bytes32, salt: &[u8]) -> Result<[u8; 32]> {
    let params = argon2::Params::new(19 * 1024, 2, 1, Some(32)).map_err(Error::internal)?;
    let mut out = [0; 32];
    argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
        .hash_password_into(&login_key.0, salt, &mut out)
        .map_err(Error::internal)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decoys_look_real_and_are_stable() {
        let decoy = |email| StorageRecord::decoy(&[7; 32], email).unwrap();
        let first = decoy("a@example.org");
        assert_eq!(first, decoy("a@example.org"));
        assert_ne!(first.account_id, decoy("b@example.org").account_id);
        assert_ne!(
            first.public_identity,
            decoy("b@example.org").public_identity
        );
        first.check(first.account_id).unwrap();
        assert_ne!(
            first,
            StorageRecord::decoy(&[8; 32], "a@example.org").unwrap()
        );
    }

    #[test]
    fn login_key_hash() {
        let key: Bytes32 = Bin(vec![1; 32]);
        let hash = hash_login_key(&key).unwrap();
        assert_ne!(hash, hash_login_key(&key).unwrap());
        assert!(verify_login_key(&key, &hash).unwrap());
        assert!(!verify_login_key(&Bin(vec![2; 32]), &hash).unwrap());
    }
}
