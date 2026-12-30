use zeroize::Zeroizing;

use crate::{
    Context, Error, Identity, KdfParams, Key, PasswordKeys, PublicIdentity, Purpose, RecoveryKey,
    Result, SALT_LEN, kdf, password, sealed, secret,
};

/// Random and chosen by the client, so it survives the loss of the database.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct AccountId(pub [u8; 16]);

impl AccountId {
    fn context(&self) -> Context {
        Context::new([&self.0])
    }
}

/// The only part that depends on the password. It must never reach the file storage:
/// whoever can read that could then guess the password offline.
#[derive(Clone, Debug)]
pub struct PasswordSlot {
    pub salt: [u8; SALT_LEN],
    pub params: KdfParams,
    pub master_key: Vec<u8>,
}

/// Safe to keep next to the files. Together with the recovery key it is enough to rebuild
/// the account.
#[derive(Clone, Debug)]
pub struct StorageRecord {
    pub account_id: AccountId,
    pub master_key_by_recovery: Vec<u8>,
    pub recovery_key_by_master: Vec<u8>,
    pub identity_by_master: Vec<u8>,
    pub public_identity: PublicIdentity,
}

#[derive(Clone, Debug)]
pub struct AccountRecord {
    pub password: PasswordSlot,
    pub storage: StorageRecord,
}

pub struct NewAccount {
    pub record: AccountRecord,
    /// Sent to the server instead of the password.
    pub login_key: Key,
    pub recovery_key: RecoveryKey,
    pub unlocked: Unlocked,
}

/// An account whose keys are in memory.
pub struct Unlocked {
    account_id: AccountId,
    master: Key,
    identity: Identity,
}

impl NewAccount {
    pub fn create(password: &str, params: KdfParams) -> Result<Self> {
        let account_id = AccountId(secret::random()?);
        let context = account_id.context();
        let master = Key::generate()?;
        let recovery_key = RecoveryKey::generate()?;
        let identity_seed = Key::generate()?;
        let identity = Identity::from_seed(&identity_seed)?;
        let storage = StorageRecord {
            account_id,
            master_key_by_recovery: sealed::seal_key(
                &recovery_key.wrapping()?,
                Purpose::MasterKeyByRecovery,
                &context,
                &master,
            )?,
            recovery_key_by_master: sealed::seal_key(
                &master,
                Purpose::RecoveryKeyByMaster,
                &context,
                recovery_key.key(),
            )?,
            identity_by_master: sealed::seal_key(
                &master,
                Purpose::IdentityByMaster,
                &context,
                &identity_seed,
            )?,
            public_identity: identity.public(),
        };
        let unlocked = Unlocked {
            account_id,
            master,
            identity,
        };
        let (password, login_key) = unlocked.set_password(password, params)?;
        Ok(Self {
            record: AccountRecord { password, storage },
            login_key,
            recovery_key,
            unlocked,
        })
    }
}

impl Unlocked {
    pub fn with_password(record: &AccountRecord, keys: &PasswordKeys) -> Result<Self> {
        let master = sealed::open_key(
            &keys.wrapping,
            Purpose::MasterKeyByPassword,
            &record.storage.account_id.context(),
            &record.password.master_key,
        )?;
        Self::with_master_key(&record.storage, master)
    }

    /// Works without the database, from what is stored next to the files.
    pub fn with_recovery_key(record: &StorageRecord, recovery: &RecoveryKey) -> Result<Self> {
        let master = sealed::open_key(
            &recovery.wrapping()?,
            Purpose::MasterKeyByRecovery,
            &record.account_id.context(),
            &record.master_key_by_recovery,
        )?;
        Self::with_master_key(record, master)
    }

    /// For a master key kept in the platform keychain.
    pub fn with_master_key(record: &StorageRecord, master: Key) -> Result<Self> {
        let seed = sealed::open_key(
            &master,
            Purpose::IdentityByMaster,
            &record.account_id.context(),
            &record.identity_by_master,
        )?;
        let identity = Identity::from_seed(&seed)?;
        // Otherwise a server could make others encrypt for a key it knows.
        if identity.public() != record.public_identity {
            return Err(Error::Decrypt);
        }
        Ok(Self {
            account_id: record.account_id,
            master,
            identity,
        })
    }

    /// Returns the new slot and the new login key. The master key stays the same, so no
    /// file has to be encrypted again.
    pub fn set_password(&self, password: &str, params: KdfParams) -> Result<(PasswordSlot, Key)> {
        let salt = password::new_salt()?;
        let keys = PasswordKeys::derive(password, &salt, params)?;
        let master_key = sealed::seal_key(
            &keys.wrapping,
            Purpose::MasterKeyByPassword,
            &self.account_id.context(),
            &self.master,
        )?;
        let slot = PasswordSlot {
            salt,
            params,
            master_key,
        };
        Ok((slot, keys.login))
    }

    /// Lets a signed-in user look at the recovery key again.
    pub fn recovery_key(&self, record: &StorageRecord) -> Result<RecoveryKey> {
        sealed::open_key(
            &self.master,
            Purpose::RecoveryKeyByMaster,
            &self.account_id.context(),
            &record.recovery_key_by_master,
        )
        .map(RecoveryKey::from_key)
    }

    /// A new recovery key and the record that belongs to it. The master key stays the same, so
    /// the old recovery key still opens old copies of the record.
    pub fn new_recovery_key(&self, record: &StorageRecord) -> Result<(RecoveryKey, StorageRecord)> {
        let recovery = RecoveryKey::generate()?;
        let context = self.account_id.context();
        let record = StorageRecord {
            master_key_by_recovery: sealed::seal_key(
                &recovery.wrapping()?,
                Purpose::MasterKeyByRecovery,
                &context,
                &self.master,
            )?,
            recovery_key_by_master: sealed::seal_key(
                &self.master,
                Purpose::RecoveryKeyByMaster,
                &context,
                recovery.key(),
            )?,
            ..record.clone()
        };
        Ok((recovery, record))
    }

    pub const fn account_id(&self) -> AccountId {
        self.account_id
    }

    pub const fn identity(&self) -> &Identity {
        &self.identity
    }

    /// For the platform keychain.
    pub const fn master_key(&self) -> &Key {
        &self.master
    }

    /// Wraps the album keys of this account.
    pub fn albums_key(&self) -> Result<Key> {
        self.subkey("master/albums")
    }

    /// Wraps the file keys and the journal stored next to the files.
    pub fn storage_key(&self) -> Result<Key> {
        self.subkey("master/storage")
    }

    /// Finds exact duplicates, see `ContentHasher`.
    pub fn content_id_key(&self) -> Result<Key> {
        self.subkey("master/content-id")
    }

    /// Encrypts the database on this device.
    pub fn local_database_key(&self) -> Result<Zeroizing<[u8; 32]>> {
        Ok(Zeroizing::new(
            *self.subkey("master/local-database")?.expose(),
        ))
    }

    /// Wraps private records such as favourites and people.
    pub fn records_key(&self) -> Result<Key> {
        self.subkey("master/records")
    }

    /// Wraps the secrets and labels of links this account has created.
    pub fn links_key(&self) -> Result<Key> {
        self.subkey("master/links")
    }

    /// The same on every device, so two devices that mark the same photo change one record.
    pub fn record_id(&self, context: &Context) -> Result<[u8; 16]> {
        truncated(&self.records_key()?, "record-id", context)
    }

    /// Notes in an album who received its current key, without naming them to other readers.
    pub fn album_member_tag(&self, album_id: &[u8], member: &AccountId) -> Result<[u8; 8]> {
        let context = Context::new([album_id, &member.0]);
        truncated(&self.albums_key()?, "album-member", &context)
    }

    /// For the person who may help after the waiting period. Encrypted for them and signed.
    pub fn share_recovery_key(
        &self,
        record: &StorageRecord,
        contact: &PublicIdentity,
    ) -> Result<Vec<u8>> {
        let recovery = self.recovery_key(record)?;
        self.identity
            .share_recovery_key(contact, &self.account_id.0, recovery.key())
    }

    fn subkey(&self, label: &str) -> Result<Key> {
        kdf::derive(self.master.expose(), &[], label, &self.account_id.0)
    }
}

fn truncated<const N: usize>(key: &Key, label: &str, context: &Context) -> Result<[u8; N]> {
    let derived = kdf::derive(key.expose(), &[], label, context.as_bytes())?;
    derived
        .expose()
        .first_chunk::<N>()
        .copied()
        .ok_or(Error::State)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account() -> NewAccount {
        NewAccount::create("correct horse", KdfParams::LINK).unwrap()
    }

    fn sign_in(record: &AccountRecord, password: &str) -> Result<(Unlocked, Key)> {
        let keys = PasswordKeys::derive(password, &record.password.salt, record.password.params)?;
        Ok((Unlocked::with_password(record, &keys)?, keys.login))
    }

    #[test]
    fn signs_in_on_a_second_device() {
        let new = account();
        let (unlocked, login) = sign_in(&new.record, "correct horse").unwrap();
        assert!(login == new.login_key);
        assert!(unlocked.master == new.unlocked.master);
        assert!(sign_in(&new.record, "wrong horse").is_err());
    }

    #[test]
    fn recovers_from_storage_alone() {
        let new = account();
        let words = new.recovery_key.to_words().unwrap();
        let recovery = RecoveryKey::from_words(&words).unwrap();
        let recovered = Unlocked::with_recovery_key(&new.record.storage, &recovery).unwrap();
        assert!(recovered.storage_key().unwrap() == new.unlocked.storage_key().unwrap());

        let (password, _) = recovered
            .set_password("new horse", KdfParams::LINK)
            .unwrap();
        let record = AccountRecord {
            password,
            storage: new.record.storage.clone(),
        };
        assert!(sign_in(&record, "new horse").is_ok());
        assert!(sign_in(&record, "correct horse").is_err());

        let other = RecoveryKey::generate().unwrap();
        assert!(Unlocked::with_recovery_key(&new.record.storage, &other).is_err());
    }

    #[test]
    fn a_new_recovery_key_replaces_the_old_one() {
        let new = account();
        let (recovery, record) = (new.unlocked)
            .new_recovery_key(&new.record.storage)
            .unwrap();
        let opened = Unlocked::with_recovery_key(&record, &recovery).unwrap();
        assert!(opened.storage_key().unwrap() == new.unlocked.storage_key().unwrap());
        assert!(new.unlocked.recovery_key(&record).unwrap() == recovery);
        assert!(Unlocked::with_recovery_key(&record, &new.recovery_key).is_err());
    }

    #[test]
    fn shows_the_recovery_key_again() {
        let new = account();
        let shown = new.unlocked.recovery_key(&new.record.storage).unwrap();
        assert!(shown == new.recovery_key);
    }

    #[test]
    fn rejects_records_mixed_by_the_server() {
        let (mine, theirs) = (account(), account());
        let mut record = mine.record.clone();
        record.storage.public_identity = theirs.record.storage.public_identity.clone();
        assert!(sign_in(&record, "correct horse").is_err());
        let mut record = mine.record.clone();
        record.storage.account_id = theirs.record.storage.account_id;
        assert!(sign_in(&record, "correct horse").is_err());
    }

    #[test]
    fn a_contact_can_open_the_recovery_key() {
        let (owner, contact, eve) = (account(), account(), account());
        let identity = |a: &NewAccount| a.record.storage.public_identity.clone();
        let shared = owner
            .unlocked
            .share_recovery_key(&owner.record.storage, &identity(&contact))
            .unwrap();
        let open = |who: &NewAccount, from: &NewAccount| {
            who.unlocked.identity().open_recovery_key(
                &identity(from),
                &from.record.storage.account_id,
                &shared,
            )
        };
        assert!(open(&contact, &owner).unwrap() == owner.recovery_key);
        assert!(open(&eve, &owner).is_err());
        assert!(open(&contact, &eve).is_err());
        // It cannot pass as an album key.
        assert!(
            contact
                .unlocked
                .identity()
                .open_album_key(
                    &identity(&owner),
                    &owner.record.storage.account_id.0,
                    &shared
                )
                .is_err()
        );
    }

    #[test]
    fn derived_ids_depend_on_the_account_and_target() {
        let (a, b) = (account().unlocked, account().unlocked);
        let context = |target: &[u8]| Context::new([b"favorite", target]);
        assert_eq!(
            a.record_id(&context(b"1")).unwrap(),
            a.record_id(&context(b"1")).unwrap()
        );
        assert_ne!(
            a.record_id(&context(b"1")).unwrap(),
            a.record_id(&context(b"2")).unwrap()
        );
        assert_ne!(
            a.record_id(&context(b"1")).unwrap(),
            b.record_id(&context(b"1")).unwrap()
        );
        let tag =
            |album: &[u8], member: u8| a.album_member_tag(album, &AccountId([member; 16])).unwrap();
        assert_ne!(tag(b"x", 1), tag(b"x", 2));
        assert_ne!(tag(b"x", 1), tag(b"y", 1));
    }

    #[test]
    fn subkeys_differ() {
        let unlocked = account().unlocked;
        let keys = [
            unlocked.albums_key().unwrap(),
            unlocked.storage_key().unwrap(),
            unlocked.content_id_key().unwrap(),
            Key::from_bytes(*unlocked.local_database_key().unwrap()),
            unlocked.records_key().unwrap(),
            unlocked.links_key().unwrap(),
        ];
        for (i, a) in keys.iter().enumerate() {
            assert!(keys.iter().skip(i + 1).all(|b| a != b));
        }
    }
}
