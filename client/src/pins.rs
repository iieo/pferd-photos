//! The identities of other people as this device knows them. The server can only add someone
//! new or claim a change, which is noted but not trusted. What was decided about a person is
//! a private record, so that it survives a new sign-in.

use photo_core::PublicIdentity;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Value, json};

use crate::{
    ClientError, Result, Session,
    encoding::{Id, from_base64, now_ms, to_base64},
    model::clean,
    sync::PRIVATE,
};

/// Anything that has to be confirmed before something is shared with this person again.
pub(crate) const CHANGED: &str =
    "(p.changed_to IS NOT NULL OR p.changed_email IS NOT NULL OR p.moved)";

/// How sure this device is about an identity.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Accepted {
    FirstSeen = 0,
    SharedWith = 1,
    OnPurpose = 2,
}

impl Accepted {
    const fn from_number(number: i64) -> Self {
        match number {
            2.. => Self::OnPurpose,
            1 => Self::SharedWith,
            _ => Self::FirstSeen,
        }
    }
}

pub(crate) struct Pinned {
    pub identity: PublicIdentity,
    /// The server names another key now.
    pub has_other_key: bool,
    /// The address belongs to someone else now.
    pub is_moved: bool,
    /// One of them, or a new address.
    pub is_changed: bool,
    pub is_verified: bool,
    pub accepted: Accepted,
}

/// What the server says about a person.
pub(crate) fn pin(t: &Connection, account: Id, email: Option<&str>, identity: &[u8]) -> Result<()> {
    PublicIdentity::from_bytes(identity).map_err(|_| ClientError::invalid("public_identity"))?;
    let email = email
        .map(|email| clean(email, 254).to_lowercase())
        .unwrap_or_default();
    let known: Option<(String, Vec<u8>)> = t
        .prepare_cached("SELECT email, identity FROM people WHERE account_id = ?")?
        .query_row([account], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    let Some((known_email, known_identity)) = known else {
        t.prepare_cached("INSERT INTO people (account_id, email, identity) VALUES (?, ?, ?)")?
            .execute(params![account, email, identity])?;
        return note_moved(t, &email);
    };
    let changed_to = (known_identity != identity).then_some(identity);
    t.prepare_cached("UPDATE people SET changed_to = ? WHERE account_id = ?")?
        .execute(params![changed_to, account])?;
    if email.is_empty() || email == known_email {
        return Ok(());
    }
    if known_email.is_empty() {
        t.prepare_cached("UPDATE people SET email = ?, is_saved = 0 WHERE account_id = ?")?
            .execute(params![email, account])?;
        return note_moved(t, &email);
    }
    t.prepare_cached(
        "UPDATE people SET changed_email = ?1, verified = 0, pinned_at = ?2, is_saved = 0
         WHERE account_id = ?3 AND changed_email IS NOT ?1",
    )?
    .execute(params![email, now_ms(), account])?;
    Ok(())
}

/// One address cannot belong to two accounts. Nobody here can tell which of them is right.
fn note_moved(t: &Connection, email: &str) -> Result<()> {
    if email.is_empty() {
        return Ok(());
    }
    t.prepare_cached(
        "UPDATE people SET moved = 1, verified = 0, pinned_at = max(pinned_at + 1, ?2),
             is_saved = 0
         WHERE email = ?1 AND NOT moved
               AND (SELECT count(*) FROM people WHERE email = ?1) > 1",
    )?
    .execute(params![email, now_ms()])?;
    Ok(())
}

pub(crate) fn pinned(c: &Connection, account: Id) -> Result<(PublicIdentity, bool)> {
    let (identity, changed): (Vec<u8>, bool) = c
        .prepare_cached("SELECT identity, changed_to IS NOT NULL FROM people WHERE account_id = ?")?
        .query_row([account], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?
        .ok_or(ClientError::NotFound)?;
    Ok((PublicIdentity::from_bytes(&identity)?, changed))
}

pub(crate) fn load(c: &Connection, account: Id) -> Result<Pinned> {
    let (identity, has_other_key, is_changed, is_verified, accepted, is_moved) = c
        .prepare_cached(&format!(
            "SELECT identity, changed_to IS NOT NULL, {CHANGED}, verified, accepted, moved
             FROM people p WHERE account_id = ?"
        ))?
        .query_row([account], |row| {
            Ok((
                row.get::<_, Vec<u8>>(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
            ))
        })
        .optional()?
        .ok_or(ClientError::NotFound)?;
    Ok(Pinned {
        identity: PublicIdentity::from_bytes(&identity)?,
        has_other_key,
        is_moved,
        is_changed,
        is_verified,
        accepted: Accepted::from_number(accepted),
    })
}

/// The person uses this identity from now on. The caller has checked that it is not changed.
pub(crate) fn note_shared(t: &Connection, account: Id) -> Result<()> {
    t.prepare_cached(
        "UPDATE people SET accepted = 1, pinned_at = ?, is_saved = 0
         WHERE account_id = ? AND accepted = 0",
    )?
    .execute(params![now_ms(), account])?;
    Ok(())
}

pub(crate) fn accept(t: &Connection, account: Id, is_verified: bool) -> Result<()> {
    t.prepare_cached(
        "UPDATE people SET identity = coalesce(changed_to, identity), changed_to = NULL,
             email = coalesce(changed_email, email), changed_email = NULL, moved = 0,
             verified = ?2, accepted = 2, pinned_at = max(pinned_at + 1, ?3), is_saved = 0
         WHERE account_id = ?1",
    )?
    .execute(params![account, is_verified, now_ms()])?;
    // The address belongs to this account now, so whoever had it before has none.
    t.prepare_cached(
        "UPDATE people SET email = '', moved = 1, verified = 0,
             pinned_at = max(pinned_at + 1, ?2), is_saved = 0
         WHERE account_id <> ?1 AND email <> ''
               AND email = (SELECT email FROM people WHERE account_id = ?1)",
    )?
    .execute(params![account, now_ms()])?;
    Ok(())
}

/// The own server state contradicts what the server says about this person now.
pub(crate) fn distrust(t: &Connection, account: Id) -> Result<()> {
    t.prepare_cached(
        "UPDATE people SET moved = 1, verified = 0, pinned_at = max(pinned_at + 1, ?2),
             is_saved = 0 WHERE account_id = ?1 AND NOT moved",
    )?
    .execute(params![account, now_ms()])?;
    Ok(())
}

/// Takes over a decision made on another device or before the last sign-in.
pub(crate) fn adopt(t: &Connection, record: &Value) -> Result<()> {
    let text = |value: &Value, field: &str| Some(value.get(field)?.as_str()?.to_owned());
    let parsed = (|| {
        let account: Id = text(record, "account_id")?.parse().ok()?;
        let pin = record.get("pin")?;
        let value = pin.get("value")?;
        let identity = from_base64(&text(value, "identity")?)?;
        PublicIdentity::from_bytes(&identity).ok()?;
        let email = clean(&text(value, "email")?, 254);
        let accepted = value.get("accepted")?.as_i64()?;
        let verified = value.get("verified")?.as_bool()?;
        Some((
            account,
            pin.get("at")?.as_i64()?,
            identity,
            email,
            accepted,
            verified,
        ))
    })();
    // Not readable by this version. The pin of this device stays.
    let Some((account, at, identity, email, accepted, verified)) = parsed else {
        return Ok(());
    };
    let known: Option<(String, Vec<u8>, i64, i64)> = t
        .prepare_cached(
            "SELECT coalesce(changed_email, email), coalesce(changed_to, identity), accepted,
                    pinned_at FROM people WHERE account_id = ?",
        )?
        .query_row([account], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
        })
        .optional()?;
    let is_same = t
        .prepare_cached("SELECT 1 FROM people WHERE account_id = ? AND email = ? AND identity = ?")?
        .exists(params![account, email, identity])?;
    // What the server said on this device stays a claim next to the decision.
    let (changed_email, changed_to) = match known {
        Some((.., known, pinned_at))
            if at < pinned_at || (at == pinned_at && (known > 0 || is_same)) =>
        {
            return Ok(());
        }
        Some((claimed_email, claimed, ..)) => (
            Some(claimed_email).filter(|claimed| !claimed.is_empty() && *claimed != email),
            Some(claimed).filter(|claimed| *claimed != identity),
        ),
        None => (None, None),
    };
    t.prepare_cached(
        "INSERT INTO people (account_id, email, identity, verified, changed_to, accepted,
             pinned_at, changed_email, is_saved) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)
         ON CONFLICT (account_id) DO UPDATE SET email = excluded.email,
             identity = excluded.identity, verified = excluded.verified,
             changed_to = excluded.changed_to, accepted = excluded.accepted,
             pinned_at = excluded.pinned_at, changed_email = excluded.changed_email,
             moved = 0, is_saved = 1",
    )?
    .execute(params![
        account,
        email,
        identity,
        verified && changed_email.is_none(),
        changed_to,
        accepted,
        at,
        changed_email
    ])?;
    note_moved(t, &email)
}

impl Session {
    /// Not while changes are still arriving: the record with the real decision may be among
    /// them.
    pub(crate) fn save_contacts(&self, t: &Transaction<'_>) -> Result<()> {
        type Row = (Id, String, Vec<u8>, i64, bool, i64);
        let rows = t
            .prepare_cached(
                "SELECT account_id, email, identity, accepted, verified, pinned_at FROM people
                 WHERE NOT is_saved",
            )?
            .query_map([], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<Row>>>()?;
        for (account, email, identity, accepted, verified, at) in rows {
            let id = self.derived_id("contact", &[account.bytes()])?;
            let saved = self.edit_record(t, PRIVATE, id, "contact", |map| {
                map.insert("account_id".to_owned(), account.to_string().into());
                let value = json!({
                    "identity": to_base64(&identity), "email": email,
                    "accepted": accepted, "verified": verified,
                });
                map.insert("pin".to_owned(), json!({"value": value, "at": at}));
                Ok(())
            });
            match saved {
                // Damaged by the server or from a newer version. Everything else must go on.
                Err(ClientError::Decrypt | ClientError::NewerVersion) => continue,
                other => other?,
            }
            t.prepare_cached("UPDATE people SET is_saved = 1 WHERE account_id = ?")?
                .execute([account])?;
        }
        Ok(())
    }
}
