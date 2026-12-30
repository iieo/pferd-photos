//! The recovery key and how it is replaced. Until the person has confirmed the new words and
//! the server has taken them, the old ones stay valid.

use photo_core::{RecoveryKey, StorageRecord, Unlocked};
use reqwest::Method;
use rusqlite::{Transaction, params};
use serde_json::json;
use zeroize::Zeroizing;

use crate::{
    ClientError, Result, Session, db,
    encoding::{Bytes, Id, SealedKey, now_ms},
    pins,
    sync::PRIVATE,
    types::{RecoveryKeyState, TrustedContactChange},
    wire,
};

pub(crate) const STORAGE: &str = "storage_record";
pub(crate) const SENT: &str = "recovery_key_sent";
/// The kind of the record that tells other devices, and this one after a new sign-in.
const OPEN: &str = "recovery_change";

/// Whether the server's record belongs to this account and its recovery key really works.
fn check(unlocked: &Unlocked, record: &StorageRecord) -> Result<()> {
    let recovery = unlocked.recovery_key(record)?;
    let opened = Unlocked::with_recovery_key(record, &recovery)?;
    let is_same = opened.account_id() == unlocked.account_id()
        && opened.identity().public() == unlocked.identity().public()
        && opened.storage_key()? == unlocked.storage_key()?;
    is_same.then_some(()).ok_or(ClientError::Decrypt)
}

fn check_wait(days: u32) -> Result<()> {
    (7..=60)
        .contains(&days)
        .then_some(())
        .ok_or_else(|| ClientError::input("wait_days"))
}

fn is_same(a: &StorageRecord, b: &StorageRecord) -> bool {
    a.master_key_by_recovery == b.master_key_by_recovery
        && a.recovery_key_by_master == b.recovery_key_by_master
}

fn read(text: &str) -> Option<StorageRecord> {
    let record: wire::StorageRecord = serde_json::from_str(text).ok()?;
    record.try_into().ok()
}

fn write(record: &StorageRecord) -> Result<String> {
    serde_json::to_string(&wire::StorageRecord::from(record))
        .map_err(|_| ClientError::input("storage_record"))
}

/// The newest record this device has seen. The one in the keychain can be older.
pub(crate) fn newest(
    database: &db::Database,
    unlocked: &Unlocked,
    saved: StorageRecord,
) -> Result<StorageRecord> {
    let newer = database.read(|c| db::meta(c, STORAGE))?;
    Ok(newer
        .and_then(|text| read(&text))
        .filter(|record| check(unlocked, record).is_ok())
        .unwrap_or(saved))
}

impl Session {
    pub(crate) fn storage(&self) -> StorageRecord {
        self.storage
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn adopt_storage(&self, record: StorageRecord) -> Result<()> {
        let text = write(&record)?;
        self.db.write(|t| db::set_meta(t, STORAGE, &text))?;
        *self
            .storage
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = record;
        Ok(())
    }

    /// Another device may have replaced the recovery key.
    async fn current_storage(&self) -> Result<(StorageRecord, Option<wire::TrustedContact>)> {
        let account: wire::Account = self.http.get("/v1/account").await?;
        let record: StorageRecord = account.storage_record.try_into()?;
        check(&self.unlocked, &record)?;
        self.adopt_storage(record.clone())?;
        Ok((record, account.trusted_contact))
    }

    /// The words that are valid right now. They come from the server, because another device
    /// can have replaced them. The app asks for the device lock before it shows them.
    pub async fn recovery_words(&self) -> Result<Zeroizing<String>> {
        let _running = self.new_recovery.lock().await;
        let (record, _) = self.current_storage().await?;
        Ok(self.unlocked.recovery_key(&record)?.to_words()?)
    }

    /// Makes new words and sends nothing. The old ones stay valid until
    /// `confirm_new_recovery_key` has succeeded. Calling it again makes other words.
    /// `Conflict` if it is still open whether earlier ones are valid, see
    /// `recovery_key_state`.
    pub fn prepare_new_recovery_key(&self) -> Result<Zeroizing<String>> {
        let mut prepared = self
            .new_recovery
            .try_lock()
            .map_err(|_| ClientError::Conflict)?;
        if self.db.read(|c| db::meta(c, SENT))?.is_some() {
            return Err(ClientError::Conflict);
        }
        let (recovery, record) = self.unlocked.new_recovery_key(&self.storage())?;
        *prepared = Some(record);
        Ok(recovery.to_words()?)
    }

    /// Call it when the person has confirmed that the words are written down, with these
    /// words. Needs a confirmed session. Then only the new words are valid.
    ///
    /// The trusted contact is kept, removed or replaced in the same step. Whoever gets the new
    /// key must have a compared safety code, otherwise `NotVerified`.
    ///
    /// After an error that is temporary it can be called again. If the connection broke off,
    /// `recovery_key_state` finds out which words are valid. After any other error the old
    /// ones are.
    pub async fn confirm_new_recovery_key(
        &self,
        words: String,
        trusted_contact: TrustedContactChange,
    ) -> Result<()> {
        let words = Zeroizing::new(words);
        let mut prepared = self.new_recovery.lock().await;
        let new = prepared.clone().ok_or(ClientError::NotFound)?;
        if RecoveryKey::from_words(&words)? != self.unlocked.recovery_key(&new)? {
            return Err(ClientError::WrongRecoveryKey);
        }
        let (current, existing) = self
            .current_storage()
            .await
            .map_err(ClientError::of_change)?;
        if !is_same(&current, &new) {
            let contact = match trusted_contact {
                // The key goes to the person the app has shown, not to whom the server names.
                TrustedContactChange::Keep { account_id } => {
                    let shown = Id::parse(&account_id)?;
                    let contact = existing
                        .filter(|contact| contact.account_id == shown)
                        .ok_or(ClientError::Conflict)?;
                    check_wait(contact.wait_days)?;
                    Some((shown, contact.wait_days))
                }
                TrustedContactChange::Remove => None,
                TrustedContactChange::Replace {
                    account_id,
                    wait_days,
                } => {
                    check_wait(wait_days)?;
                    Some((Id::parse(&account_id)?, wait_days))
                }
            };
            let contact = contact
                .map(|(id, wait_days)| {
                    Ok::<_, ClientError>(json!({
                        "account_id": id,
                        "wait_days": wait_days,
                        "shared_recovery_key": self.recovery_key_for(id, &new)?,
                    }))
                })
                .transpose()?;
            let body = json!({
                "master_key_by_recovery": Bytes::<4096>(new.master_key_by_recovery.clone()),
                "recovery_key_by_master": Bytes::<4096>(new.recovery_key_by_master.clone()),
                "previous_master_key_by_recovery":
                    Bytes::<4096>(current.master_key_by_recovery.clone()),
                "trusted_contact": contact,
            });
            let sent = write(&new)?;
            // First for all devices: with a new sign-in this one forgets what was open.
            {
                let _guard = self.sync_lock.lock().await;
                self.db.write(|t| self.note_open(t, true))?;
                if let Err(error) = self.push_records().await {
                    self.db.write(|t| self.note_open(t, false))?;
                    return Err(error.of_change());
                }
            }
            self.db.write(|t| db::set_meta(t, SENT, &sent))?;
            let result = self
                .http
                .send_only(Method::PUT, "/v1/account/recovery", &body)
                .await;
            if let Err(error) = result {
                let is_refused = !error.is_temporary()
                    || error.is_offline()
                    || matches!(error, ClientError::RateLimited { .. });
                if is_refused {
                    self.forget_sent()?;
                }
                return Err(error.of_change());
            }
            self.adopt_storage(new)?;
        }
        self.forget_sent()?;
        *prepared = None;
        Ok(())
    }

    /// Ask at every start, after the first sync of a new sign-in, and after `confirm_new_recovery_key` has failed with a temporary
    /// error that the person does not want to repeat. Needs a connection only if something is
    /// open. The answer is given once.
    pub async fn recovery_key_state(&self) -> Result<RecoveryKeyState> {
        let mut prepared = self.new_recovery.lock().await;
        let Some(sent) = self.db.read(|c| db::meta(c, SENT))? else {
            if !self.is_noted_open()? {
                return Ok(RecoveryKeyState::Settled);
            }
            self.db.write(|t| self.note_open(t, false))?;
            return Ok(RecoveryKeyState::CheckWords);
        };
        let before = self.storage();
        let (current, _) = self.current_storage().await?;
        let state = if read(&sent).is_some_and(|sent| is_same(&sent, &current)) {
            RecoveryKeyState::NewIsValid
        } else if is_same(&before, &current) {
            RecoveryKeyState::OldIsValid
        } else {
            RecoveryKeyState::ReplacedElsewhere
        };
        self.forget_sent()?;
        *prepared = None;
        Ok(state)
    }

    fn forget_sent(&self) -> Result<()> {
        self.db.write(|t| {
            t.execute("DELETE FROM meta WHERE name = ?", [SENT])?;
            self.note_open(t, false)
        })
    }

    fn note_open(&self, t: &Transaction<'_>, is_open: bool) -> Result<()> {
        let id = self.derived_id(OPEN, &[self.account.bytes()])?;
        self.edit_record(t, PRIVATE, id, OPEN, |map| {
            let stamped = json!({"value": is_open, "at": now_ms()});
            map.insert("open".to_owned(), stamped);
            Ok(())
        })
    }

    fn is_noted_open(&self) -> Result<bool> {
        self.db.read(|c| {
            Ok(c.prepare_cached(
                "SELECT 1 FROM records WHERE album_id = ? AND kind = ? AND NOT deleted
                     AND json_extract(json, '$.open.value')",
            )?
            .exists(params![PRIVATE, OPEN])?)
        })
    }

    /// Only for a person whose safety code was compared: the server could put itself in the
    /// place of anyone else.
    fn recovery_key_for(&self, id: Id, record: &StorageRecord) -> Result<SealedKey> {
        let pinned = self.db.read(|c| pins::load(c, id))?;
        let account_id = id.to_string();
        if pinned.is_changed {
            return Err(ClientError::IdentityChanged { account_id });
        }
        if !pinned.is_verified {
            return Err(ClientError::NotVerified { account_id });
        }
        Ok(Bytes(
            self.unlocked.share_recovery_key(record, &pinned.identity)?,
        ))
    }

    /// Needs a confirmed session and a person whose safety code was compared, otherwise
    /// `NotVerified`. The person can take over the account `wait_days` after asking for it,
    /// unless it is rejected before.
    ///
    /// `Conflict` if someone else is the trusted contact. They hold the recovery key, so to
    /// remove or replace them make a new one with `prepare_new_recovery_key`.
    pub async fn set_trusted_contact(&self, account_id: &str, wait_days: u32) -> Result<()> {
        let id = Id::parse(account_id)?;
        check_wait(wait_days)?;
        let _running = self.new_recovery.lock().await;
        let (record, _) = self
            .current_storage()
            .await
            .map_err(ClientError::of_change)?;
        let body = json!({
            "account_id": id,
            "wait_days": wait_days,
            "shared_recovery_key": self.recovery_key_for(id, &record)?,
            // Refused if another device has replaced the key in this moment.
            "master_key_by_recovery":
                Bytes::<4096>(record.master_key_by_recovery.clone()),
        });
        self.http
            .send_only(Method::PUT, "/v1/trusted-contact", &body)
            .await
            .map_err(ClientError::of_change)
    }
}
