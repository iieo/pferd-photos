//! What only the owner decides about an album. It travels inside the album's metadata, sealed
//! with a key that neither the server nor the members have. Who gets an album key follows
//! from here and never from the server's list of members.

use std::collections::{BTreeMap, BTreeSet};

use photo_core::{Context, Key, Purpose};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::{
    ClientError, Result, Session,
    encoding::{Bytes, Id, from_base64, to_base64},
    model::Document,
    sync::PRIVATE,
    types::AlbumRole,
};

const FIELD: &str = "owner_state";
/// For comments whose author has not been online since. Together with the members and links
/// it has to fit into the metadata.
const MAX_OLD_KEYS: usize = 200;
/// For the same reason. Far more than anyone keeps an overview of.
const MAX_LINKS: usize = 100;
/// The length of the sealed text is rounded up, so that it does not tell the members' number.
const PADDING: usize = 1024;

pub(crate) type KeyDigest = [u8; 16];

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Approved {
    pub viewer: bool,
    /// Of the identity the key was encrypted for. Zeros for someone who has not got the
    /// current key, because it was not clear whose it would be.
    pub identity: Bytes<32>,
}

impl Approved {
    pub fn is_waiting(&self) -> bool {
        self.identity.0.iter().all(|byte| *byte == 0)
    }

    pub fn wait(&mut self) {
        self.identity = Bytes(vec![0; 32]);
    }

    pub const fn role(&self) -> AlbumRole {
        if self.viewer {
            AlbumRole::Viewer
        } else {
            AlbumRole::Contributor
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Roster {
    v: u32,
    /// Counts every change, so that an older state is recognised.
    pub version: u64,
    /// Counts the album keys, starting with 1.
    pub epoch: u64,
    key: Bytes<16>,
    /// The keys before this one, newest first. Nobody but the owner gets them: whoever joins
    /// later must not open what was in the album earlier.
    #[serde(default)]
    old_keys: Vec<Bytes<32>>,
    pub members: BTreeMap<Id, Approved>,
    /// Links that know the current key, and when they end.
    #[serde(default)]
    pub links: BTreeMap<Id, Option<i64>>,
    /// The same for televisions.
    #[serde(default)]
    pub televisions: BTreeMap<Id, i64>,
    /// Someone was removed, but still knows the current key.
    #[serde(default)]
    pub renew: bool,
    /// People who were removed and whose comments the server still has to delete.
    #[serde(default)]
    pub erase: BTreeSet<Id>,
}

impl Roster {
    pub fn new(album: Id, key: &Key) -> Result<Self> {
        Ok(Self {
            v: 1,
            version: 0,
            epoch: 1,
            key: Bytes(photo_core::album_key_digest(album.bytes(), key)?.to_vec()),
            old_keys: Vec::new(),
            members: BTreeMap::new(),
            links: BTreeMap::new(),
            televisions: BTreeMap::new(),
            renew: false,
            erase: BTreeSet::new(),
        })
    }

    pub fn replace_key(&mut self, album: Id, old: &Key, new: &Key) -> Result<()> {
        self.key = Bytes(photo_core::album_key_digest(album.bytes(), new)?.to_vec());
        self.old_keys.insert(0, Bytes(old.expose().to_vec()));
        self.old_keys.truncate(MAX_OLD_KEYS);
        self.epoch = self.epoch.checked_add(1).ok_or(ClientError::Conflict)?;
        self.renew = false;
        Ok(())
    }

    pub fn is_current(&self, album: Id, key: &Key) -> Result<bool> {
        Ok(self.key.0 == photo_core::album_key_digest(album.bytes(), key)?)
    }

    pub fn old_keys(&self) -> impl Iterator<Item = Key> {
        let keys = self.old_keys.iter();
        keys.filter_map(|key| Key::from_slice(&key.0).ok())
    }

    /// Someone besides the owner has the current key.
    pub fn is_shared(&self) -> bool {
        !(self.members.is_empty() && self.links.is_empty() && self.televisions.is_empty())
    }

    pub fn add_link(&mut self, link: Id, until: Option<i64>) -> Result<()> {
        if self.links.len() >= MAX_LINKS {
            return Err(ClientError::input("links"));
        }
        self.links.insert(link, until);
        Ok(())
    }

    /// Returns whether a link or a television was among them.
    pub fn drop_expired(&mut self, now: i64) -> bool {
        let before = self.links.len() + self.televisions.len();
        self.links
            .retain(|_, until| until.is_none_or(|until| until > now));
        self.televisions.retain(|_, until| *until > now);
        self.links.len() + self.televisions.len() < before
    }

    pub fn parse(text: &str) -> Result<Self> {
        let roster: Self = serde_json::from_str(text.trim_end())
            .map_err(|_| ClientError::invalid("owner_state"))?;
        if roster.v != 1 {
            return Err(ClientError::NewerVersion);
        }
        Ok(roster)
    }

    pub fn text(&self) -> Result<String> {
        serde_json::to_string(self).map_err(|_| ClientError::invalid("owner_state"))
    }
}

impl Session {
    pub(crate) fn seal_roster(
        &self,
        album: Id,
        document: &mut Document,
        roster: &Roster,
    ) -> Result<()> {
        let mut text = roster.text()?;
        let padded = text.len().next_multiple_of(PADDING);
        text.extend(std::iter::repeat_n(' ', padded - text.len()));
        let context = Context::new([self.account.bytes(), album.bytes()]);
        let key = &self.keys.albums;
        let sealed = photo_core::seal(key, Purpose::AlbumState, &context, text.as_bytes())?;
        document.set(FIELD, to_base64(&sealed));
        Ok(())
    }

    pub(crate) fn open_roster(&self, album: Id, document: &Document) -> Result<Roster> {
        let sealed = document
            .str(FIELD)
            .and_then(from_base64)
            .ok_or_else(|| ClientError::invalid(FIELD))?;
        let context = Context::new([self.account.bytes(), album.bytes()]);
        let key = &self.keys.albums;
        let plain = photo_core::open(key, Purpose::AlbumState, &context, &sealed)?;
        let text = std::str::from_utf8(&plain).map_err(|_| ClientError::invalid(FIELD))?;
        Roster::parse(text)
    }
}

/// The newest key of an album this device has seen. Unlike the album itself it is never
/// forgotten: people who were removed know the older keys.
pub(crate) struct Seen {
    /// An album never changes hands.
    pub owner: Option<Id>,
    pub epoch: u64,
    pub digest: KeyDigest,
    /// Of the owner's state, 0 for albums of others.
    pub version: u64,
}

pub(crate) fn owner(c: &Connection, album: Id) -> Result<Option<Id>> {
    let owner: Option<Option<Id>> = c
        .prepare_cached("SELECT owner FROM album_epochs WHERE album_id = ?")?
        .query_row([album], |row| row.get(0))
        .optional()?;
    Ok(owner.flatten())
}

/// `false` for a key or a state from before.
pub(crate) fn is_fresh(c: &Connection, album: Id, new: &Seen) -> Result<bool> {
    let known: Option<(i64, Vec<u8>, i64)> = c
        .prepare_cached("SELECT epoch, digest, version FROM album_epochs WHERE album_id = ?")?
        .query_row([album], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .optional()?;
    let Some((epoch, digest, version)) = known else {
        return Ok(true);
    };
    let (epoch, version) = (epoch.cast_unsigned(), version.cast_unsigned());
    let is_known_key = new.epoch == epoch && new.digest.as_slice() == digest;
    Ok((new.epoch > epoch || is_known_key) && new.version >= version)
}

pub(crate) fn remember(c: &Connection, album: Id, new: &Seen) -> Result<()> {
    c.prepare_cached(
        "INSERT INTO album_epochs (album_id, epoch, digest, version, owner)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT (album_id) DO UPDATE SET epoch = ?2, digest = ?3, version = ?4,
             is_saved = is_saved AND epoch = ?2 AND version = ?4 AND owner IS NOT NULL,
             owner = coalesce(owner, ?5), is_withheld = 0",
    )?
    .execute(params![
        album,
        new.epoch.cast_signed(),
        new.digest,
        new.version.cast_signed(),
        new.owner
    ])?;
    Ok(())
}

/// So that a member still reads what others have not encrypted again since. It never gets more
/// than it already had.
pub(crate) fn remember_key(c: &Connection, album: Id, epoch: u64, key: &Key) -> Result<()> {
    let epoch = epoch.cast_signed();
    let is_new = c
        .prepare_cached("INSERT OR IGNORE INTO album_keys (album_id, epoch, key) VALUES (?, ?, ?)")?
        .execute(params![album, epoch, key.expose().to_vec()])?
        > 0;
    if is_new {
        c.prepare_cached("UPDATE album_epochs SET is_saved = 0 WHERE album_id = ?")?
            .execute([album])?;
        c.prepare_cached(
            "DELETE FROM album_keys WHERE album_id = ?1 AND epoch NOT IN
                 (SELECT epoch FROM album_keys WHERE album_id = ?1 ORDER BY epoch DESC LIMIT ?2)",
        )?
        .execute(params![album, MAX_OLD_KEYS as i64])?;
    }
    Ok(())
}

/// The server has shown something older than what this account already knows.
pub(crate) fn note_withheld(c: &Connection, album: Id) -> Result<()> {
    c.prepare_cached("UPDATE album_epochs SET is_withheld = 1 WHERE album_id = ?")?
        .execute([album])?;
    Ok(())
}

/// Takes over what another device of this account has seen, or this one before a new sign-in.
pub(crate) fn adopt(t: &Connection, record: &Value) -> Result<()> {
    let parsed = (|| {
        let value = record.get("seen")?.get("value")?;
        let number = |field: &str| value.get(field)?.as_u64();
        let digest: KeyDigest = from_base64(value.get("digest")?.as_str()?)?
            .try_into()
            .ok()?;
        let album: Id = record.get("album_id")?.as_str()?.parse().ok()?;
        let (epoch, version) = (number("epoch")?, number("version")?);
        Some((
            album,
            Seen {
                owner: value
                    .get("owner")
                    .and_then(Value::as_str)
                    .and_then(|id| id.parse().ok()),
                epoch,
                digest,
                version,
            },
        ))
    })();
    let Some((album, seen)) = parsed else {
        return Ok(());
    };
    let keys = record.get("keys").and_then(Value::as_object);
    for (epoch, key) in keys.into_iter().flatten().take(2 * MAX_OLD_KEYS) {
        let key = key.as_str().and_then(from_base64);
        if let (Ok(epoch), Some(key)) = (epoch.parse::<i64>(), key.filter(|key| key.len() == 32)) {
            t.prepare_cached(
                "INSERT OR IGNORE INTO album_keys (album_id, epoch, key) VALUES (?, ?, ?)",
            )?
            .execute(params![album, epoch, key])?;
        }
    }
    if let (Some(known), Some(new)) = (owner(t, album)?, seen.owner)
        && known != new
    {
        return note_withheld(t, album);
    }
    let known: Option<(i64, i64)> = t
        .prepare_cached("SELECT epoch, version FROM album_epochs WHERE album_id = ?")?
        .query_row([album], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    let new = (seen.epoch, seen.version);
    let known = known.map(|(epoch, version)| (epoch.cast_unsigned(), version.cast_unsigned()));
    if known.is_some_and(|known| known > new) {
        return Ok(());
    }
    if known != Some(new) {
        remember(t, album, &seen)?;
        // What is open here is older.
        let closed = t
            .prepare_cached(
                "UPDATE albums SET album_key = NULL, meta = NULL, epoch = NULL, roster = NULL
                 WHERE id = ? AND meta IS NOT NULL",
            )?
            .execute([album])?;
        if closed > 0 {
            note_withheld(t, album)?;
        }
    }
    t.prepare_cached(
        "UPDATE album_epochs SET is_saved = ?2 IS NOT NULL OR owner IS NULL,
             owner = coalesce(owner, ?2) WHERE album_id = ?1",
    )?
    .execute(params![album, seen.owner])?;
    Ok(())
}

impl Session {
    /// Not while changes are still arriving, like `save_contacts`.
    pub(crate) fn save_album_states(&self, t: &Transaction<'_>) -> Result<()> {
        type Row = (Id, i64, Vec<u8>, i64, Option<Id>);
        let rows: Vec<Row> = t
            .prepare_cached(
                "SELECT album_id, epoch, digest, version, owner FROM album_epochs
                 WHERE NOT is_saved",
            )?
            .query_map([], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            })?
            .collect::<rusqlite::Result<_>>()?;
        for (album, epoch, digest, version, owner) in rows {
            let keys: Vec<(i64, Vec<u8>)> = t
                .prepare_cached("SELECT epoch, key FROM album_keys WHERE album_id = ?")?
                .query_map([album], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?;
            let id = self.derived_id("album_state", &[album.bytes()])?;
            let saved = self.edit_record(t, PRIVATE, id, "album_state", |map| {
                map.insert("album_id".to_owned(), album.to_string().into());
                let value = json!({
                    "epoch": epoch, "version": version, "digest": to_base64(&digest),
                    "owner": owner.map(|owner| owner.to_string()),
                });
                if !keys.is_empty() {
                    let keys = keys
                        .iter()
                        .map(|(epoch, key)| (epoch.to_string(), Value::from(to_base64(key))));
                    map.insert("keys".to_owned(), keys.collect::<Map<_, _>>().into());
                }
                // Both only grow, so the newer one wins without a clock.
                let at = if version > 0 { version } else { epoch };
                map.insert("seen".to_owned(), json!({"value": value, "at": at}));
                Ok(())
            });
            match saved {
                Err(ClientError::Decrypt | ClientError::NewerVersion) => continue,
                other => other?,
            }
            t.prepare_cached("UPDATE album_epochs SET is_saved = 1 WHERE album_id = ?")?
                .execute([album])?;
        }
        Ok(())
    }

    /// After a new sign-in everything this account has decided before must be there again.
    /// `true` if albums show that some of it exists, but the server did not send it.
    pub(crate) fn is_history_missing(&self) -> Result<bool> {
        let (states, rosters) = self.db.read(|c| {
            let states: i64 = c.query_row(
                "SELECT count(*) FROM albums JOIN album_epochs ON album_id = id
                 WHERE role = 'owner' AND NOT is_saved",
                [],
                |row| row.get(0),
            )?;
            let rosters: Vec<String> = c
                .prepare("SELECT roster FROM albums WHERE roster IS NOT NULL")?
                .query_map([], |row| row.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            Ok((states, rosters))
        })?;
        for roster in rosters {
            for member in Roster::parse(&roster)?.members.keys() {
                let is_known = self.db.read(|c| {
                    let mut known =
                        c.prepare_cached("SELECT 1 FROM people WHERE account_id = ? AND is_saved")?;
                    Ok(known.exists([member])?)
                })?;
                if !is_known {
                    return Ok(true);
                }
            }
        }
        Ok(states > 0)
    }
}
