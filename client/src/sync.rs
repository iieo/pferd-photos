use photo_core::{Context, Key, Purpose};
use reqwest::Method;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;

use crate::{
    ClientError, Result, Session,
    albums::ready_album,
    db::{self, meta, set_meta},
    encoding::{Bytes, Id, now_ms},
    http::MAX_CHANGES,
    merge,
    model::{Document, FileMeta, LiveRole, Private},
    pins,
    roster::{self, Roster, Seen},
    types::{FileKind, SyncSummary},
    wire::{self, Change},
};

/// Stands for "no album" in the table of records.
pub(crate) const PRIVATE: Id = Id([0; 16]);
pub(crate) const CURSOR: &str = "cursor";
/// Set as soon as this device has seen everything once.
pub(crate) const COMPLETE: &str = "complete";
/// Everything is needed once more. First the changes since the last time are fetched, because
/// they also tell what was deleted.
const START_AGAIN: &str = "start_again";
/// Too much is missing on the server. It is kept until it comes back or the person decides.
const MISSING: &str = "missing";
/// What `forget_or_hold` has dropped and the app does not know yet.
const LOST_FILES: &str = "lost_files";
const LOST_ALBUMS: &str = "lost_albums";
const RETURNED_ALBUMS: &str = "returned_albums";
/// Higher than every revision in `gone`, for what never comes back with the same id.
pub(crate) const FOR_GOOD: i64 = i64::MAX;
/// Was `FOR_GOOD`, while a rebuilt server sends everything again.
const MAY_RETURN: i64 = -1;
const MAX_ROUNDS: usize = 5;
/// Changes per answer. Records can be large, and all of an answer is in memory.
const PAGE: usize = 200;
/// Enough for several million changes.
const MAX_PAGES: u32 = 50_000;
/// A rebuilt server sends one. More in a row would be an endless loop.
const MAX_RESETS: usize = 2;
/// Keeps a request well below what a phone can hold in memory.
const MAX_PUSH_BYTES: usize = 4 << 20;

struct SealedAlbum {
    owner: Id,
    sealed_key: Option<Vec<u8>>,
    shared_key: Option<Vec<u8>>,
    sealed_metadata: Vec<u8>,
}

struct OpenAlbum {
    key: Key,
    document: Document,
    /// Only for own albums.
    roster: Option<Roster>,
    seen: Seen,
}

enum Unsealed {
    Open(Box<OpenAlbum>),
    /// Correct, but replaced long ago.
    Old,
    Closed {
        owner_changed: bool,
    },
}

pub(crate) struct Pushed {
    any: bool,
    refused: Vec<Id>,
}

#[derive(Default)]
struct Applied {
    changed: bool,
    rejected: u32,
}

impl Session {
    /// Fetches changes, sends local ones and finishes interrupted key changes. The app calls
    /// it after the start, after changes and when `wait_for_changes` reports something.
    pub async fn sync(&self) -> Result<SyncSummary> {
        let mut summary = self.sync_locked().await?;
        self.finish_held().await?;
        // Last, because these are only reported once.
        self.db.write(|t| {
            summary.returned_files = t.query_row(
                "SELECT count(*) FROM returned_files JOIN files ON id = file_id
                 WHERE is_checked AND live_role IS NOT 1",
                [],
                |row| row.get(0),
            )?;
            t.execute("DELETE FROM returned_files WHERE is_checked", [])?;
            summary.returned_albums = take_count(t, RETURNED_ALBUMS)?;
            summary.lost_files = take_count(t, LOST_FILES)?;
            summary.lost_albums = take_count(t, LOST_ALBUMS)?;
            Ok(())
        })?;
        Ok(summary)
    }

    async fn sync_locked(&self) -> Result<SyncSummary> {
        let _guard = self.sync_lock.lock().await;
        let is_first = self.db.read(|c| Ok(meta(c, COMPLETE)?.is_none()))?;
        let mut applied = self.pull().await?;
        let is_history_missing = is_first && self.is_history_missing()?;
        self.db.write(|t| {
            self.save_contacts(t)?;
            self.save_album_states(t)?;
            self.reseal_own_records(t)
        })?;
        if self.push_records().await?.any {
            let more = self.pull().await?;
            applied.changed |= more.changed;
            applied.rejected += more.rejected;
        }
        let maintained = self.maintain_albums().await?;
        self.add_old_entries().await?;
        // What had to wait for a new album key.
        self.db.write(|t| self.reseal_own_records(t))?;
        let unsent = self.push_records().await?.refused;
        let (missing_files, missing_albums) = self.db.read(|c| match meta(c, MISSING)? {
            Some(_) => missing(c),
            None => Ok((0, 0)),
        })?;
        let unreadable = self.db.read(|c| {
            Ok(c.query_row(
                "SELECT (SELECT count(*) FROM file_data WHERE meta IS NULL)
                      + (SELECT count(*) FROM albums WHERE meta IS NULL)",
                [],
                |row| row.get(0),
            )?)
        })?;
        Ok(SyncSummary {
            changed: applied.changed,
            rejected: applied.rejected,
            unreadable,
            is_history_missing,
            missing_files,
            missing_albums,
            lost_files: 0,
            lost_albums: 0,
            returned_files: 0,
            returned_albums: 0,
            unsent_album_ids: unsent.iter().map(Id::to_string).collect(),
            blocked_album_ids: maintained.blocked.iter().map(Id::to_string).collect(),
            tampered_album_ids: maintained.tampered.iter().map(Id::to_string).collect(),
            left_out_file_ids: maintained.left_out.iter().map(Id::to_string).collect(),
        })
    }

    /// After `SyncSummary` has reported missing photos or albums: the server really does not
    /// have them anymore. Those still on this device are backed up again by the next backup.
    pub async fn forget_missing(&self) -> Result<()> {
        let _guard = self.sync_lock.lock().await;
        self.db.write(|t| {
            if meta(t, MISSING)?.is_some() {
                forget_unconfirmed(t)?;
            }
            Ok(())
        })
    }

    /// Waits up to 30 seconds. `true` means that `sync` will find something.
    pub async fn wait_for_changes(&self) -> Result<bool> {
        if self.db.read(|c| meta(c, START_AGAIN))?.is_some() {
            return Ok(true);
        }
        // One is enough to know that there is something.
        let mut request = self
            .http
            .request(Method::GET, "/v1/changes/wait")
            .query(&[("limit", "1")]);
        if let Some(cursor) = self.db.read(|c| meta(c, CURSOR))? {
            request = request.query(&[("after", cursor)]);
        }
        let page: wire::Changes = self.http.json(request, MAX_CHANGES).await?;
        Ok(page.reset || page.more || !page.changes.is_empty())
    }

    /// The caller holds `sync_lock`.
    async fn pull(&self) -> Result<Applied> {
        let mut total = Applied::default();
        let (mut resets, mut pages) = (0, 0);
        loop {
            pages += 1;
            if pages > MAX_PAGES {
                return Err(ClientError::invalid("too many pages"));
            }
            let before = self.db.read(|c| meta(c, CURSOR))?;
            let mut request = self
                .http
                .request(Method::GET, "/v1/changes")
                .query(&[("limit", PAGE.to_string())]);
            if let Some(cursor) = &before {
                request = request.query(&[("after", cursor)]);
            }
            let page: wire::Changes = self.http.json(request, MAX_CHANGES).await?;
            let cursor = match &page.cursor {
                Value::String(text) if text.len() <= 200 => text.clone(),
                Value::Number(number) => number.to_string(),
                _ => return Err(ClientError::invalid("cursor")),
            };
            if page.changes.len() > PAGE
                || (page.more && before.as_deref() == Some(cursor.as_str()))
            {
                return Err(ClientError::invalid("changes"));
            }
            let more = page.more;
            let is_reset = page.reset && before.is_some();
            if is_reset {
                resets += 1;
                if resets > MAX_RESETS {
                    return Err(ClientError::invalid("reset"));
                }
            }
            let applied = self.db.write(|t| {
                // Whoever has changed the position in the meantime needs other changes.
                if meta(t, CURSOR)? != before {
                    return Ok(None);
                }
                let mut applied = Applied::default();
                if is_reset {
                    expect_everything_again(t)?;
                    // Otherwise what was brought back on purpose could never be seen here, nor
                    // the same photo be saved again.
                    t.execute(
                        "UPDATE gone SET revision = ? WHERE revision = ?",
                        [MAY_RETURN, FOR_GOOD],
                    )?;
                }
                for change in page.changes {
                    match serde_json::from_value(change)
                        .map_err(|_| ClientError::invalid("change"))
                        .and_then(|change| self.apply(t, change))
                    {
                        Ok(changed) => applied.changed |= changed,
                        Err(
                            error @ (ClientError::Database { .. } | ClientError::DatabaseDamaged),
                        ) => return Err(error),
                        // One broken object must not block everything behind it.
                        Err(_) => applied.rejected += 1,
                    }
                }
                set_meta(t, CURSOR, &cursor)?;
                if !more {
                    if meta(t, START_AGAIN)?.is_some() {
                        t.execute("DELETE FROM meta WHERE name = ?", [CURSOR])?;
                        expect_everything_again(t)?;
                        return Ok(Some((applied, true)));
                    }
                    set_meta(t, COMPLETE, "1")?;
                    finish_return(t)?;
                    applied.changed |= forget_or_hold(t)?;
                }
                Ok(Some((applied, more)))
            })?;
            let Some((applied, more)) = applied else {
                continue;
            };
            total.changed |= applied.changed;
            total.rejected += applied.rejected;
            if !more {
                return Ok(total);
            }
        }
    }

    /// For changes made while holding `sync_lock`.
    pub(crate) async fn refresh(&self) -> Result<()> {
        self.pull().await.map(|_| ())
    }

    fn apply(&self, t: &Transaction<'_>, change: Change) -> Result<bool> {
        let (kind, a, b) = match &change {
            Change::File(file) => ("file", file.id, PRIVATE),
            Change::Album(album) => ("album", album.id, PRIVATE),
            Change::Entry(entry) => ("entry", entry.album_id, entry.file_id),
            Change::Record(record) => ("record", record.album_id.unwrap_or(PRIVATE), record.id),
        };
        // Also if the change is refused below: then the known state stays.
        t.prepare_cached("DELETE FROM unconfirmed WHERE kind = ? AND a = ? AND b = ?")?
            .execute(params![kind, a, b])?;
        match change {
            Change::File(file) => self.apply_file(t, file),
            Change::Album(album) => self.apply_album(t, album),
            Change::Entry(entry) => self.apply_entry(t, entry),
            Change::Record(record) => {
                let album = record.album_id.unwrap_or(PRIVATE);
                self.apply_record(t, album, record)
            }
        }
    }

    pub(crate) fn apply_file(&self, t: &Transaction<'_>, file: wire::FileChange) -> Result<bool> {
        if file.deleted {
            let is_own = t
                .prepare_cached("SELECT 1 FROM files WHERE id = ? AND own")?
                .exists([file.id])?;
            if is_own {
                note_gone(t, PRIVATE, file.id, FOR_GOOD)?;
            }
            forget_file(t, file.id)?;
            return Ok(true);
        }
        if is_gone(t, PRIVATE, file.id, 0)? {
            return Err(ClientError::invalid("deleted file"));
        }
        let is_returned = is_gone(t, PRIVATE, file.id, MAY_RETURN)?;
        let owner = file
            .owner_id
            .ok_or_else(|| ClientError::invalid("owner_id"))?;
        let sealed_metadata = file
            .sealed_metadata
            .ok_or_else(|| ClientError::invalid("sealed_metadata"))?;
        if file.blobs.len() > 4 {
            return Err(ClientError::invalid("blobs"));
        }
        let known: Option<(i64, Id)> = t
            .prepare_cached("SELECT revision, owner FROM files WHERE id = ?")?
            .query_row([file.id], |row| Ok((row.get(0)?, row.get(1)?)))
            .optional()?;
        if known.is_some_and(|(revision, known)| file.revision < revision || known != owner) {
            return Err(ClientError::invalid("revision"));
        }
        t.prepare_cached(
            "INSERT INTO files (id, owner, own, revision, created_at, trashed_at)
             VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT (id) DO UPDATE SET revision = excluded.revision,
                 created_at = excluded.created_at, trashed_at = excluded.trashed_at",
        )?
        .execute(params![
            file.id,
            owner,
            owner == self.account,
            file.revision,
            file.created_at,
            file.trashed_at
        ])?;
        t.prepare_cached(
            "INSERT INTO file_data (id, sealed_key, sealed_metadata) VALUES (?, ?, ?)
             ON CONFLICT (id) DO UPDATE SET sealed_key = excluded.sealed_key, sealed_metadata = excluded.sealed_metadata,
                 meta = CASE WHEN sealed_metadata = excluded.sealed_metadata THEN meta END",
        )?
        .execute(params![
            file.id,
            file.sealed_key.map(|key| key.0),
            sealed_metadata.0
        ])?;
        t.prepare_cached("DELETE FROM blobs WHERE file_id = ?")?
            .execute([file.id])?;
        for blob in file.blobs {
            let size = i64::try_from(blob.size).map_err(|_| ClientError::invalid("size"))?;
            t.prepare_cached(
                "INSERT OR REPLACE INTO blobs (file_id, kind, size) VALUES (?, ?, ?)",
            )?
            .execute(params![file.id, blob.kind.name(), size])?;
        }
        if is_returned {
            t.prepare_cached("DELETE FROM gone WHERE a = ? AND b = ?")?
                .execute([PRIVATE, file.id])?;
            t.prepare_cached("INSERT OR IGNORE INTO returned_files (file_id) VALUES (?)")?
                .execute([file.id])?;
            // Albums that were still open when the file was deleted.
            t.prepare_cached("DELETE FROM uploads WHERE file_id = ? AND mode = 'album'")?
                .execute([file.id])?;
            t.prepare_cached(
                "UPDATE uploads SET request = json_set(request, '$.album_ids', json('[]'))
                 WHERE file_id = ? AND mode = 'blob'",
            )?
            .execute([file.id])?;
        }
        self.open_file(t, file.id)?;
        Ok(true)
    }

    /// Decrypts a file's metadata as soon as one of its keys is there. The key may arrive
    /// later than the file, so it is not an error if none fits yet.
    fn open_file(&self, t: &Transaction<'_>, id: Id) -> Result<()> {
        struct Row {
            own: bool,
            sealed_key: Option<Vec<u8>>,
            sealed_metadata: Vec<u8>,
            file_key: Option<Vec<u8>>,
        }

        let row = t
            .prepare_cached(
                "SELECT own, sealed_key, sealed_metadata, file_key FROM files JOIN file_data
                 USING (id) WHERE id = ? AND meta IS NULL",
            )?
            .query_row([id], |row| {
                Ok(Row {
                    own: row.get(0)?,
                    sealed_key: row.get(1)?,
                    sealed_metadata: row.get(2)?,
                    file_key: row.get(3)?,
                })
            })
            .optional()?;
        let Some(row) = row else {
            return Ok(());
        };
        let context = Context::new([b"file", id.bytes()]);
        let open = |key: &Key| {
            photo_core::open(key, Purpose::Metadata, &context, &row.sealed_metadata).ok()
        };
        let mut found = row
            .file_key
            .as_deref()
            .and_then(|key| Key::from_slice(key).ok())
            .and_then(|key| open(&key).map(|plain| (key, plain)));
        if found.is_none()
            && row.own
            && let Some(sealed) = &row.sealed_key
            && let Ok(key) = self.open_file_key(id, sealed)
        {
            found = open(&key).map(|plain| (key, plain));
        }
        if found.is_none() && !row.own {
            let entries: Vec<(Id, Vec<u8>)> = t
                .prepare_cached("SELECT album_id, sealed_file_key FROM entries WHERE file_id = ?")?
                .query_map([id], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?;
            for (album, sealed) in entries {
                if let Some(key) = open_entry(&album_keys(t, album)?, album, id, &sealed)
                    && let Some(plain) = open(&key)
                {
                    found = Some((key, plain));
                    break;
                }
            }
        }
        let Some((key, plain)) = found else {
            return Ok(());
        };
        let document = Document::parse(&plain)?;
        self.store_meta(t, id, row.own, &key, &document)
    }

    pub(crate) fn store_meta(
        &self,
        t: &Transaction<'_>,
        id: Id,
        own: bool,
        key: &Key,
        document: &Document,
    ) -> Result<()> {
        let meta = FileMeta::read(document)?;
        let private = own
            .then(|| self.open_private(id, document))
            .transpose()?
            .flatten();
        let private = private.map(|private| (Private::read(&private), private.text()));
        let location = private
            .as_ref()
            .and_then(|(private, _)| private.location.as_ref());
        t.prepare_cached(
            "UPDATE files SET taken_at = ?2, tz = ?3, video = ?4, width = ?5, height = ?6,
                 duration_ms = ?7, tiny = ?8, live_role = ?9, live_file = ?10,
                 location_removed = ?11, lat = ?12, lon = ?13 WHERE id = ?1",
        )?
        .execute(params![
            id,
            meta.taken_at,
            meta.tz_offset_min,
            meta.kind == FileKind::Video,
            meta.width,
            meta.height,
            meta.duration_ms,
            meta.tiny,
            meta.live
                .map(|(role, _)| i64::from(role == LiveRole::Video)),
            meta.live.map(|(_, partner)| partner),
            meta.is_location_removed,
            location.map(|location| location.lat),
            location.map(|location| location.lon),
        ])?;
        t.prepare_cached(
            "UPDATE file_data SET file_key = ?2, meta = ?3, private = ?4, content_id = ?5
             WHERE id = ?1",
        )?
        .execute(params![
            id,
            key.expose().as_slice(),
            document.text(),
            private.as_ref().map(|(_, text)| text),
            private.as_ref().and_then(|(private, _)| private.content_id)
        ])?;
        for album in db::ids(
            t,
            "SELECT album_id FROM entries WHERE file_id = ? AND NOT usable",
            [id],
        )? {
            check_entry(t, &album_keys(t, album)?, album, id)?;
        }
        Ok(())
    }

    pub(crate) fn apply_album(
        &self,
        t: &Transaction<'_>,
        mut album: wire::AlbumChange,
    ) -> Result<bool> {
        struct Known {
            revision: i64,
            key_revision: i64,
            owner: Id,
            is_open: bool,
        }

        if album.deleted {
            forget_album(t, album.id)?;
            return Ok(true);
        }
        let invalid = |field: &str| ClientError::invalid(field);
        // Only those deleted on this device: what the server says about it can also be a mistake.
        if is_gone(t, PRIVATE, album.id, 0)? {
            return Err(invalid("deleted album"));
        }
        let is_returned = is_gone(t, PRIVATE, album.id, MAY_RETURN)?;
        let owner = album.owner_id.ok_or_else(|| invalid("owner_id"))?;
        let is_own = owner == self.account;
        let role = album.role.as_deref().unwrap_or_default();
        let is_role_valid = if is_own {
            role == "owner"
        } else {
            ["viewer", "contributor"].contains(&role)
        };
        let are_members_valid = album.members.len() <= 1000
            && (album.members.iter())
                .all(|member| ["viewer", "contributor"].contains(&member.role.as_str()));
        if !is_role_valid || !are_members_valid {
            return Err(invalid("album"));
        }
        let sealed = SealedAlbum {
            owner,
            sealed_key: album.sealed_key.take().map(|key| key.0),
            shared_key: album.shared_key.take().map(|key| key.0),
            sealed_metadata: album
                .sealed_metadata
                .take()
                .ok_or_else(|| invalid("sealed_metadata"))?
                .0,
        };
        let known = t
            .prepare_cached(
                "SELECT revision, owner, key_revision, meta IS NOT NULL FROM albums WHERE id = ?",
            )?
            .query_row([album.id], |row| {
                Ok(Known {
                    revision: row.get(0)?,
                    owner: row.get(1)?,
                    key_revision: row.get(2)?,
                    is_open: row.get(3)?,
                })
            })
            .optional()?;
        if roster::owner(t, album.id)?.is_some_and(|known| known != owner) {
            roster::note_withheld(t, album.id)?;
            return Err(invalid("owner_id"));
        }
        if known.as_ref().is_some_and(|known| {
            album.revision < known.revision
                || album.key_revision < known.key_revision
                || known.owner != owner
        }) {
            return Err(invalid("revision"));
        }
        if !is_own {
            let identity = album
                .owner_public_identity
                .as_ref()
                .ok_or_else(|| invalid("owner_public_identity"))?;
            pins::pin(t, owner, album.owner_email.as_deref(), &identity.0)?;
        }
        let opened = match self.unseal_album(t, album.id, &sealed)? {
            Unsealed::Open(opened) => Some(opened),
            Unsealed::Old => {
                refuse_album(t, &album, false)?;
                return Err(invalid("album key"));
            }
            // What can be read stays, instead of being replaced by something that cannot.
            Unsealed::Closed { owner_changed } if known.is_some_and(|known| known.is_open) => {
                refuse_album(t, &album, owner_changed)?;
                return Err(invalid("album key"));
            }
            Unsealed::Closed { .. } => None,
        };
        let is_new_key = opened.is_none()
            || !t
                .prepare_cached("SELECT 1 FROM albums WHERE id = ? AND album_key = ?")?
                .exists(params![
                    album.id,
                    opened.as_ref().map(|opened| opened.key.expose().to_vec())
                ])?;
        t.prepare_cached(
            "INSERT INTO albums (id, owner, role, revision, sealed_key, shared_key, sealed_metadata,
                 key_revision) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT (id) DO UPDATE SET role = ?3, revision = ?4, sealed_key = ?5,
                 shared_key = ?6, sealed_metadata = ?7, key_revision = ?8",
        )?
        .execute(params![
            album.id,
            owner,
            role,
            album.revision,
            sealed.sealed_key,
            sealed.shared_key,
            sealed.sealed_metadata,
            album.key_revision
        ])?;
        t.prepare_cached("DELETE FROM members WHERE album_id = ?")?
            .execute([album.id])?;
        for member in album.members {
            if member.account_id == owner {
                continue;
            }
            if member.account_id != self.account {
                pins::pin(
                    t,
                    member.account_id,
                    member.email.as_deref(),
                    &member.public_identity.0,
                )?;
            }
            t.prepare_cached(
                "INSERT OR REPLACE INTO members (album_id, account_id, role) VALUES (?, ?, ?)",
            )?
            .execute(params![album.id, member.account_id, member.role])?;
        }
        if is_new_key {
            t.prepare_cached("UPDATE entries SET usable = 0 WHERE album_id = ?")?
                .execute([album.id])?;
            note_stale(t, album.id)?;
            // Another device may have renewed it and been stopped before the links.
            t.prepare_cached("UPDATE album_links SET stale = 1 WHERE album_id = ?")?
                .execute([album.id])?;
        }
        if is_returned {
            t.prepare_cached("DELETE FROM gone WHERE a = ? AND b = ?")?
                .execute([PRIVATE, album.id])?;
            t.prepare_cached("INSERT OR IGNORE INTO returned_albums VALUES (?)")?
                .execute([album.id])?;
            add_count(t, RETURNED_ALBUMS, 1)?;
        }
        self.open_album(t, album.id)?;
        Ok(true)
    }

    /// Decrypts an album and everything that was waiting for its key.
    pub(crate) fn open_album(&self, t: &Transaction<'_>, id: Id) -> Result<()> {
        let sealed = t
            .prepare_cached(
                "SELECT owner, sealed_key, shared_key, sealed_metadata FROM albums WHERE id = ?",
            )?
            .query_row([id], |row| {
                Ok(SealedAlbum {
                    owner: row.get(0)?,
                    sealed_key: row.get(1)?,
                    shared_key: row.get(2)?,
                    sealed_metadata: row.get(3)?,
                })
            })?;
        let opened = match self.unseal_album(t, id, &sealed)? {
            Unsealed::Open(opened) => opened,
            Unsealed::Old => return Err(ClientError::invalid("album key")),
            Unsealed::Closed { owner_changed } => {
                t.prepare_cached(
                    "UPDATE albums SET album_key = NULL, meta = NULL, epoch = NULL, roster = NULL,
                         owner_changed = ? WHERE id = ?",
                )?
                .execute(params![owner_changed, id])?;
                return Ok(());
            }
        };
        roster::remember(t, id, &opened.seen)?;
        if opened.roster.is_none() {
            roster::remember_key(t, id, opened.seen.epoch, &opened.key)?;
        }
        t.prepare_cached(
            "UPDATE albums SET album_key = ?2, meta = ?3, epoch = ?4, roster = ?5,
                 owner_changed = 0, refused_revision = NULL WHERE id = ?1",
        )?
        .execute(params![
            id,
            opened.key.expose().to_vec(),
            opened.document.text(),
            opened.seen.epoch.cast_signed(),
            opened.roster.map(|roster| roster.text()).transpose()?
        ])?;
        self.open_waiting(t, id)
    }

    fn open_waiting(&self, t: &Transaction<'_>, id: Id) -> Result<()> {
        let keys = album_keys(t, id)?;
        let waiting = db::ids(
            t,
            "SELECT file_id FROM entries WHERE album_id = ? AND NOT usable",
            [id],
        )?;
        for file in waiting {
            // A broken file must not take the album with it.
            if let Err(error @ (ClientError::Database { .. } | ClientError::DatabaseDamaged)) =
                self.open_file(t, file)
            {
                return Err(error);
            }
            check_entry(t, &keys, id, file)?;
        }
        for record in db::ids(
            t,
            "SELECT id FROM records WHERE album_id = ? AND json IS NULL",
            [id],
        )? {
            self.open_record(t, id, record)?;
        }
        Ok(())
    }

    fn unseal_album(&self, c: &Connection, id: Id, sealed: &SealedAlbum) -> Result<Unsealed> {
        let closed = Unsealed::Closed {
            owner_changed: false,
        };
        let (key, epoch) = if sealed.owner == self.account {
            let context = Context::new([b"own", self.account.bytes(), id.bytes()]);
            let key = sealed.sealed_key.as_deref().and_then(|sealed| {
                photo_core::open_key(&self.keys.albums, Purpose::AlbumKey, &context, sealed).ok()
            });
            let Some(key) = key else { return Ok(closed) };
            (key, None)
        } else {
            let (identity, changed) = pins::pinned(c, sealed.owner)?;
            if changed {
                return Ok(Unsealed::Closed {
                    owner_changed: true,
                });
            }
            let own = self.unlocked.identity();
            let shared = sealed.shared_key.as_deref();
            let opened =
                shared.and_then(|shared| own.open_album_key_at(&identity, id.bytes(), shared).ok());
            let Some((key, epoch)) = opened else {
                return Ok(closed);
            };
            (key, Some(epoch))
        };
        let context = Context::new([b"album", id.bytes()]);
        let plain = photo_core::open(&key, Purpose::Metadata, &context, &sealed.sealed_metadata);
        let Some(document) = plain.ok().and_then(|plain| Document::parse(&plain).ok()) else {
            return Ok(closed);
        };
        let roster = match epoch {
            Some(_) => None,
            // The server or a member could have put together parts of different ages.
            None => match self.open_roster(id, &document) {
                Ok(roster) if roster.is_current(id, &key)? => Some(roster),
                _ => return Ok(closed),
            },
        };
        let seen = Seen {
            owner: Some(sealed.owner),
            epoch: epoch
                .or(roster.as_ref().map(|roster| roster.epoch))
                .unwrap_or_default(),
            digest: photo_core::album_key_digest(id.bytes(), &key)?,
            version: roster.as_ref().map_or(0, |roster| roster.version),
        };
        if !roster::is_fresh(c, id, &seen)? {
            roster::note_withheld(c, id)?;
            return Ok(Unsealed::Old);
        }
        Ok(Unsealed::Open(Box::new(OpenAlbum {
            key,
            document,
            roster,
            seen,
        })))
    }

    fn apply_entry(&self, t: &Transaction<'_>, entry: wire::EntryChange) -> Result<bool> {
        if entry.deleted {
            t.prepare_cached("DELETE FROM entries WHERE album_id = ? AND file_id = ?")?
                .execute([entry.album_id, entry.file_id])?;
            forget_unreachable(t, &[entry.file_id])?;
            return Ok(true);
        }
        let sealed = entry
            .sealed_file_key
            .ok_or_else(|| ClientError::invalid("sealed_file_key"))?;
        t.prepare_cached(
            "INSERT OR REPLACE INTO entries (album_id, file_id, sealed_file_key, added_at)
             VALUES (?, ?, ?, ?)",
        )?
        .execute(params![
            entry.album_id,
            entry.file_id,
            sealed.0,
            entry.added_at
        ])?;
        self.open_file(t, entry.file_id)?;
        let keys = album_keys(t, entry.album_id)?;
        check_entry(t, &keys, entry.album_id, entry.file_id)?;
        Ok(true)
    }

    fn apply_record(
        &self,
        t: &Transaction<'_>,
        album: Id,
        record: wire::RecordChange,
    ) -> Result<bool> {
        let known: Option<(i64, i64, Option<String>, bool)> = t
            .prepare_cached(
                "SELECT revision, dirty, json, deleted FROM records WHERE album_id = ? AND id = ?",
            )?
            .query_row([album, record.id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .optional()?;
        let dirty = known.as_ref().is_some_and(|known| known.1 > 0);
        if record.deleted {
            if dirty {
                // The local change is sent again on top of the deletion.
                t.prepare_cached("UPDATE records SET revision = ? WHERE album_id = ? AND id = ?")?
                    .execute(params![record.revision, album, record.id])?;
            } else {
                remove_record(t, album, record.id)?;
                note_gone(t, album, record.id, record.revision)?;
            }
            return Ok(true);
        }
        if known.is_none() && is_gone(t, album, record.id, record.revision)? {
            return Err(ClientError::invalid("deleted record"));
        }
        if known
            .as_ref()
            .is_some_and(|known| record.revision < known.0)
        {
            return Err(ClientError::invalid("revision"));
        }
        let sealed = record
            .sealed
            .ok_or_else(|| ClientError::invalid("sealed"))?;
        if album != PRIVATE && record.author_id.is_none() {
            return Err(ClientError::invalid("author_id"));
        }
        let mine: Option<Value> = known
            .as_ref()
            .filter(|_| album == PRIVATE && !dirty)
            .and_then(|known| serde_json::from_str(known.2.as_ref()?).ok());
        if let Some(mine) = mine {
            return self.merge_private(t, &record.id, record.revision, &mine, &sealed.0);
        }
        if let Some((_, _, mine, deleted)) = known.filter(|_| dirty) {
            let theirs = self.decrypt_record(t, album, record.id, record.author_id, &sealed.0)?;
            t.prepare_cached("UPDATE records SET revision = ? WHERE album_id = ? AND id = ?")?
                .execute(params![record.revision, album, record.id])?;
            if let (Some(mine), Some((theirs, _)), false) = (
                mine.and_then(|m| serde_json::from_str(&m).ok()),
                theirs,
                deleted,
            ) {
                let merged = merge::merge(&mine, &Value::from(theirs.0), now_ms());
                store_record(t, album, record.id, &merged)?;
            }
            return Ok(true);
        }
        t.prepare_cached(
            "INSERT INTO records (id, album_id, author, revision, sealed) VALUES (?, ?, ?, ?, ?)
             ON CONFLICT (album_id, id) DO UPDATE SET author = excluded.author, json = NULL,
                 revision = excluded.revision, sealed = excluded.sealed, deleted = 0",
        )?
        .execute(params![
            record.id,
            album,
            record.author_id,
            record.revision,
            sealed.0
        ])?;
        self.open_record(t, album, record.id)?;
        Ok(true)
    }

    /// The server could send an older version under a new revision. Everything in private
    /// records can be merged, so nothing that is known here gets lost.
    fn merge_private(
        &self,
        t: &Transaction<'_>,
        id: &Id,
        revision: i64,
        mine: &Value,
        sealed: &[u8],
    ) -> Result<bool> {
        t.prepare_cached("UPDATE records SET revision = ? WHERE album_id = ? AND id = ?")?
            .execute(params![revision, PRIVATE, id])?;
        let theirs = self.decrypt_record(t, PRIVATE, *id, None, sealed)?;
        // What can be read stays.
        let (theirs, _) = theirs.ok_or_else(|| ClientError::invalid("record"))?;
        let is_newer_format = theirs.check_writable().is_err();
        let theirs = Value::from(theirs.0);
        let merged = if is_newer_format {
            theirs.clone()
        } else {
            merge::merge(mine, &theirs, now_ms())
        };
        store_record(t, PRIVATE, *id, &merged)?;
        self.open_after(t, &merged)?;
        if merged != theirs {
            t.prepare_cached("UPDATE records SET dirty = dirty + 1 WHERE album_id = ? AND id = ?")?
                .execute([PRIVATE, *id])?;
        }
        Ok(true)
    }

    /// The state of an album can bring keys for what has arrived already.
    fn open_after(&self, t: &Transaction<'_>, record: &Value) -> Result<()> {
        if record.get("kind").and_then(Value::as_str) != Some("album_state") {
            return Ok(());
        }
        let album = record.get("album_id").and_then(Value::as_str);
        match album.and_then(|id| id.parse().ok()) {
            Some(album) => self.open_waiting(t, album),
            None => Ok(()),
        }
    }

    fn open_record(&self, t: &Transaction<'_>, album: Id, id: Id) -> Result<()> {
        let (author, sealed): (Option<Id>, Option<Vec<u8>>) = t
            .prepare_cached("SELECT author, sealed FROM records WHERE album_id = ? AND id = ?")?
            .query_row([album, id], |row| Ok((row.get(0)?, row.get(1)?)))?;
        let sealed = sealed.unwrap_or_default();
        if let Some((document, is_old)) = self.decrypt_record(t, album, id, author, &sealed)? {
            let value = Value::from(document.0);
            store_record(t, album, id, &value)?;
            t.prepare_cached("UPDATE records SET is_stale = ? WHERE album_id = ? AND id = ?")?
                .execute(params![is_old, album, id])?;
            if album == PRIVATE {
                self.open_after(t, &value)?;
            }
        }
        Ok(())
    }

    /// `None` if the key is not there yet or does not fit. Otherwise also whether the key has
    /// been replaced since.
    fn decrypt_record(
        &self,
        t: &Connection,
        album: Id,
        id: Id,
        author: Option<Id>,
        sealed: &[u8],
    ) -> Result<Option<(Document, bool)>> {
        let plain = if album == PRIVATE {
            let context = Context::new([self.account.bytes(), id.bytes()]);
            photo_core::open(&self.keys.records, Purpose::Record, &context, sealed)
                .ok()
                .map(|plain| (plain, false))
        } else {
            let author = author.unwrap_or(PRIVATE);
            let context = Context::new([album.bytes(), id.bytes(), author.bytes()]);
            album_keys(t, album)?
                .iter()
                .enumerate()
                .find_map(|(age, key)| {
                    let plain = photo_core::open(key, Purpose::AlbumRecord, &context, sealed);
                    Some((plain.ok()?, age > 0))
                })
        };
        Ok(plain.and_then(|(plain, is_old)| Some((Document::parse(&plain).ok()?, is_old))))
    }

    /// Only the author can replace a record. Whoever joins an album does not get the earlier
    /// keys, so everyone encrypts what they have written with the current one.
    fn reseal_own_records(&self, t: &Transaction<'_>) -> Result<()> {
        t.prepare_cached(
            "UPDATE records SET dirty = 1
             WHERE is_stale AND dirty = 0 AND NOT deleted AND author = ?1 AND json IS NOT NULL
                 AND (target IS NULL OR EXISTS (SELECT 1 FROM entries
                      WHERE entries.album_id = records.album_id AND file_id = target))",
        )?
        .execute([self.account])?;
        Ok(())
    }

    fn encrypt_record(&self, t: &Connection, album: Id, id: Id, json: &str) -> Result<Vec<u8>> {
        let plain = json.as_bytes();
        if album == PRIVATE {
            let context = Context::new([self.account.bytes(), id.bytes()]);
            let key = &self.keys.records;
            return Ok(photo_core::seal(key, Purpose::Record, &context, plain)?);
        }
        let context = Context::new([album.bytes(), id.bytes(), self.account.bytes()]);
        let keys = album_keys(t, album)?;
        let key = keys.first().ok_or(ClientError::NotFound)?;
        Ok(photo_core::seal(
            key,
            Purpose::AlbumRecord,
            &context,
            plain,
        )?)
    }

    pub(crate) async fn push_records(&self) -> Result<Pushed> {
        let mut any = false;
        // No room there. Deletions may still go through, and make some.
        let mut refused: Vec<Id> = Vec::new();
        let mut conflicts = 0;
        let mut skipped = Vec::new();
        loop {
            let batch = self.next_batch(&skipped, &refused)?;
            let Some((album, records)) = batch else {
                return Ok(Pushed { any, refused });
            };
            any = true;
            let path = if album == PRIVATE {
                "/v1/records".to_owned()
            } else {
                format!("/v1/albums/{album}/records")
            };
            let sent: Vec<(Id, i64, bool)> = records
                .iter()
                .map(|(record, dirty)| (record.id, *dirty, record.deleted))
                .collect();
            let body = wire::Records {
                records: records.into_iter().map(|(record, _)| record).collect(),
            };
            let answer: wire::RecordResults = match self.http.send(Method::POST, &path, &body).await
            {
                // The album is gone or no longer shared with this account.
                Err(ClientError::NotFound | ClientError::Forbidden) if album != PRIVATE => {
                    self.db.write(|t| {
                        for (id, _, _) in &sent {
                            remove_record(t, album, *id)?;
                        }
                        Ok(())
                    })?;
                    continue;
                }
                Err(ClientError::QuotaExceeded) if album != PRIVATE => {
                    if refused.contains(&album) {
                        skipped.push(album);
                    } else {
                        refused.push(album);
                    }
                    continue;
                }
                other => other?,
            };
            let had_conflict = self.db.write(|t| {
                let mut had_conflict = false;
                for (id, dirty, deleted) in &sent {
                    let result = answer
                        .results
                        .iter()
                        .find(|result| result.id == *id)
                        .ok_or_else(|| ClientError::invalid("results"))?;
                    if result.conflict {
                        had_conflict = true;
                        self.resolve_conflict(t, album, *id, result)?;
                    } else if *deleted {
                        let revision = result.revision.unwrap_or_default();
                        // Written again while the request was running: is sent on top of it.
                        let is_new = t
                            .prepare_cached(
                                "UPDATE records SET revision = ?3
                                 WHERE album_id = ?1 AND id = ?2 AND dirty <> ?4",
                            )?
                            .execute(params![album, id, revision, dirty])?
                            > 0;
                        if !is_new {
                            remove_record(t, album, *id)?;
                            note_gone(t, album, *id, revision)?;
                        }
                    } else {
                        let revision = result
                            .revision
                            .ok_or_else(|| ClientError::invalid("revision"))?;
                        // Changed again while the request was running: stays dirty.
                        t.prepare_cached(
                            "UPDATE records SET revision = ?3, is_stale = 0,
                                 dirty = CASE WHEN dirty = ?4 THEN 0 ELSE dirty END
                             WHERE album_id = ?1 AND id = ?2",
                        )?
                        .execute(params![album, id, revision, dirty])?;
                    }
                }
                Ok(had_conflict)
            })?;
            if had_conflict {
                conflicts += 1;
                if conflicts > MAX_ROUNDS {
                    if album == PRIVATE {
                        return Err(ClientError::Conflict);
                    }
                    // Other albums do not have to wait for this one.
                    skipped.push(album);
                    conflicts = 0;
                }
            }
        }
    }

    fn resolve_conflict(
        &self,
        t: &Transaction<'_>,
        album: Id,
        id: Id,
        result: &wire::RecordResult,
    ) -> Result<()> {
        let current = result
            .current
            .as_ref()
            .ok_or_else(|| ClientError::invalid("current"))?;
        self.apply_record(
            t,
            album,
            wire::RecordChange {
                id,
                deleted: current.deleted || current.sealed.is_none(),
                album_id: None,
                author_id: current.author_id.or(Some(self.account)),
                revision: current.revision,
                sealed: current.sealed.clone(),
            },
        )?;
        Ok(())
    }

    /// Local changes of one album or of the account, encrypted. While an album is on hold
    /// only its deletions are sent, they need no key.
    #[allow(clippy::type_complexity)]
    fn next_batch(
        &self,
        skipped: &[Id],
        only_deletions: &[Id],
    ) -> Result<Option<(Id, Vec<(wire::RecordWrite, i64)>)>> {
        type Row = (Id, i64, Option<String>, i64, bool);
        self.db.read(|c| {
            let mut next = None;
            for (album, has_deleted) in c
                .prepare_cached(
                    "SELECT album_id, max(deleted) FROM records WHERE dirty > 0 GROUP BY album_id",
                )?
                .query_map([], |row| Ok((row.get::<_, Id>(0)?, row.get::<_, bool>(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?
            {
                if skipped.contains(&album) {
                    continue;
                }
                let is_ready = album == PRIVATE
                    || !only_deletions.contains(&album)
                        && match ready_album(c, album, None) {
                            Ok(_) => true,
                            Err(ClientError::AlbumOnHold { .. } | ClientError::NotFound) => false,
                            Err(error) => return Err(error),
                        };
                if is_ready || has_deleted {
                    next = Some((album, is_ready));
                    break;
                }
            }
            let Some((album, is_ready)) = next else {
                return Ok(None);
            };
            let mut statement = c.prepare_cached(
                "SELECT id, revision, json, dirty, deleted FROM records
                 WHERE album_id = ? AND dirty > 0 AND (deleted OR ?) LIMIT ?",
            )?;
            let limit = wire::MAX_LIST as i64;
            let rows = statement.query_map(params![album, is_ready, limit], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            })?;
            let mut batch = Vec::new();
            let mut size = 0;
            for row in rows {
                let (id, revision, json, dirty, deleted): Row = row?;
                let sealed = match json.filter(|_| !deleted) {
                    Some(json) => {
                        let sealed = self.encrypt_record(c, album, id, &json)?;
                        size += sealed.len();
                        Some(Bytes::checked(sealed)?)
                    }
                    None => None,
                };
                let record = wire::RecordWrite {
                    id,
                    revision,
                    deleted: sealed.is_none(),
                    sealed,
                };
                batch.push((record, dirty));
                if size > MAX_PUSH_BYTES {
                    break;
                }
            }
            Ok(Some((album, batch)))
        })
    }

    pub(crate) fn open_private(&self, id: Id, document: &Document) -> Result<Option<Document>> {
        let Some(text) = document.str("private") else {
            return Ok(None);
        };
        let sealed =
            crate::encoding::from_base64(text).ok_or_else(|| ClientError::invalid("private"))?;
        let context = Context::new([self.account.bytes(), id.bytes()]);
        let key = &self.keys.storage;
        let plain = photo_core::open(key, Purpose::FilePrivate, &context, &sealed)?;
        Document::parse(&plain).map(Some)
    }

    pub(crate) fn seal_private(&self, id: Id, private: &Document) -> Result<String> {
        let context = Context::new([self.account.bytes(), id.bytes()]);
        let (key, plain) = (&self.keys.storage, private.text());
        let sealed = photo_core::seal(key, Purpose::FilePrivate, &context, plain.as_bytes())?;
        Ok(crate::encoding::to_base64(&sealed))
    }
}

/// Current key first, then the ones before it that this account has had itself.
pub(crate) fn album_keys(connection: &Connection, album: Id) -> Result<Vec<Key>> {
    type Row = (Option<Vec<u8>>, Option<i64>, Option<String>);
    let row: Option<Row> = connection
        .prepare_cached("SELECT album_key, epoch, roster FROM albums WHERE id = ?")?
        .query_row([album], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .optional()?;
    let Some((Some(key), epoch, roster)) = row else {
        return Ok(Vec::new());
    };
    let mut keys = vec![Key::from_slice(&key)?];
    if let Some(roster) = roster {
        keys.extend(Roster::parse(&roster)?.old_keys());
        return Ok(keys);
    }
    let old: Vec<Vec<u8>> = connection
        .prepare_cached(
            "SELECT key FROM album_keys WHERE album_id = ? AND epoch < ? ORDER BY epoch DESC",
        )?
        .query_map(params![album, epoch], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    keys.extend(old.iter().filter_map(|key| Key::from_slice(key).ok()));
    Ok(keys)
}

/// Everything that is encrypted with the key an album had until now.
pub(crate) fn note_stale(t: &Connection, album: Id) -> Result<()> {
    t.prepare_cached("UPDATE records SET is_stale = 1 WHERE album_id = ?")?
        .execute([album])?;
    Ok(())
}

/// Only an entry that contains the real key of its file makes the file part of the album.
/// The server could put any file into any album otherwise.
fn check_entry(t: &Connection, keys: &[Key], album: Id, file: Id) -> Result<()> {
    let row: Option<(Vec<u8>, Option<Vec<u8>>)> = t
        .prepare_cached(
            "SELECT sealed_file_key, file_key FROM entries JOIN file_data ON id = file_id
             WHERE album_id = ? AND file_id = ?",
        )?
        .query_row([album, file], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    let (mut is_usable, mut is_old) = (false, false);
    if let Some((sealed, Some(known))) = row {
        let is_real = |key: Key| key.expose().as_slice() == known;
        let (current, old) = keys.split_at(keys.len().min(1));
        is_usable = open_entry(current, album, file, &sealed).is_some_and(is_real);
        if !is_usable {
            is_old = open_entry(old, album, file, &sealed).is_some_and(is_real);
            is_usable = is_old;
        }
    }
    t.prepare_cached(
        "UPDATE entries SET usable = ?, is_old = ? WHERE album_id = ? AND file_id = ?",
    )?
    .execute(params![is_usable, is_old, album, file])?;
    Ok(())
}

pub(crate) fn open_entry(keys: &[Key], album: Id, file: Id, sealed: &[u8]) -> Option<Key> {
    let context = Context::new([album.bytes(), file.bytes()]);
    keys.iter()
        .find_map(|key| photo_core::open_key(key, Purpose::FileKeyInAlbum, &context, sealed).ok())
}

/// Writes the decrypted content of a record and what is looked up quickly from it.
pub(crate) fn store_record(t: &Connection, album: Id, id: Id, value: &Value) -> Result<()> {
    let text = |field: &str| value.get(field).and_then(Value::as_str);
    let kind = text("kind").unwrap_or_default();
    let target: Option<Id> = text(if kind == "auto_share" {
        "person_id"
    } else {
        "file_id"
    })
    .and_then(|id| id.parse().ok());
    t.prepare_cached(
        "UPDATE records SET kind = ?3, target = ?4, json = ?5, sealed = NULL
         WHERE album_id = ?1 AND id = ?2",
    )?
    .execute(params![album, id, kind, target, value.to_string()])?;
    if album == PRIVATE {
        match kind {
            "contact" => pins::adopt(t, value)?,
            "album_state" => roster::adopt(t, value)?,
            "link" => crate::links::adopt(t, value)?,
            _ => {}
        }
    }
    if album == PRIVATE
        && kind == "faces"
        && let Some(file) = target
    {
        t.prepare_cached("DELETE FROM faces WHERE file_id = ?")?
            .execute([file])?;
        let flag = |face: &Value, field: &str| {
            face.get(field)
                .and_then(|flag| flag.get("value"))
                .and_then(Value::as_bool)
                .unwrap_or(false)
        };
        for (face_id, face) in value
            .get("faces")
            .and_then(Value::as_object)
            .into_iter()
            .flatten()
            .take(1000)
        {
            let person: Option<Id> = face
                .get("person")
                .and_then(|person| person.get("value"))
                .and_then(Value::as_str)
                .and_then(|id| id.parse().ok());
            t.prepare_cached(
                "INSERT INTO faces (file_id, face_id, person, by_user, bad) VALUES (?, ?, ?, ?, ?)",
            )?
            .execute(params![
                file,
                face_id,
                person,
                flag(face, "by_user"),
                flag(face, "bad")
            ])?;
        }
    }
    Ok(())
}

/// The known state stays and nothing new gets into the album. For the owner this also keeps
/// whom the server names, see `Session::restore_album`.
fn refuse_album(t: &Connection, album: &wire::AlbumChange, owner_changed: bool) -> Result<()> {
    t.prepare_cached("UPDATE albums SET owner_changed = ?, refused_revision = ? WHERE id = ?")?
        .execute(params![owner_changed, album.revision, album.id])?;
    t.prepare_cached("DELETE FROM members WHERE album_id = ?")?
        .execute([album.id])?;
    for member in &album.members {
        if Some(member.account_id) != album.owner_id {
            t.prepare_cached(
                "INSERT OR REPLACE INTO members (album_id, account_id, role)
                 SELECT id, ?2, ?3 FROM albums WHERE id = ?1",
            )?
            .execute(params![album.id, member.account_id, member.role])?;
        }
    }
    Ok(())
}

pub(crate) fn note_gone(t: &Connection, a: Id, b: Id, revision: i64) -> Result<()> {
    t.prepare_cached(
        "INSERT INTO gone (a, b, revision) VALUES (?1, ?2, ?3)
         ON CONFLICT (a, b) DO UPDATE SET revision = max(revision, ?3)",
    )?
    .execute(params![a, b, revision])?;
    Ok(())
}

/// Files are never created again with the same id, records can be.
fn is_gone(t: &Connection, a: Id, b: Id, revision: i64) -> Result<bool> {
    Ok(
        t.prepare_cached("SELECT 1 FROM gone WHERE a = ? AND b = ? AND revision >= ?")?
            .exists(params![a, b, revision])?,
    )
}

fn remove_record(t: &Connection, album: Id, id: Id) -> Result<()> {
    if album == PRIVATE {
        t.prepare_cached(
            "DELETE FROM faces WHERE file_id IN (SELECT target FROM records
             WHERE album_id = ? AND id = ? AND kind = 'faces')",
        )?
        .execute([album, id])?;
    }
    t.prepare_cached("DELETE FROM records WHERE album_id = ? AND id = ?")?
        .execute([album, id])?;
    Ok(())
}

pub(crate) fn forget_file(t: &Connection, id: Id) -> Result<()> {
    for sql in [
        "DELETE FROM entries WHERE file_id = ?",
        "DELETE FROM local_files WHERE file_id = ?",
        "DELETE FROM returned_files WHERE file_id = ?",
        "DELETE FROM returned_entries WHERE file_id = ?",
        "DELETE FROM files WHERE id = ?",
    ] {
        t.prepare_cached(sql)?.execute([id])?;
    }
    Ok(())
}

/// Files of other people disappear with the last album that contained them.
pub(crate) fn forget_unreachable(t: &Connection, files: &[Id]) -> Result<()> {
    for file in files {
        t.prepare_cached(
            "DELETE FROM files WHERE id = ?1 AND own = 0
             AND NOT EXISTS (SELECT 1 FROM entries WHERE file_id = ?1)",
        )?
        .execute([file])?;
    }
    Ok(())
}

pub(crate) fn forget_album(t: &Connection, id: Id) -> Result<()> {
    let files = db::ids(t, "SELECT file_id FROM entries WHERE album_id = ?", [id])?;
    for sql in [
        "DELETE FROM entries WHERE album_id = ?",
        "DELETE FROM records WHERE album_id = ?",
        "DELETE FROM album_links WHERE album_id = ?",
        "DELETE FROM full_albums WHERE album_id = ?",
        "DELETE FROM returned_albums WHERE album_id = ?",
        "DELETE FROM returned_entries WHERE album_id = ?",
        "DELETE FROM albums WHERE id = ?",
        "UPDATE album_epochs SET is_withheld = 0 WHERE album_id = ?",
    ] {
        t.prepare_cached(sql)?.execute([id])?;
    }
    forget_unreachable(t, &files)
}

/// The next sync fetches everything once more, after the changes that are still open.
pub(crate) fn start_again(t: &Connection) -> Result<()> {
    set_meta(t, START_AGAIN, "1")
}

/// The server cannot continue from the known position, for example after it was rebuilt, and
/// sends everything from the beginning. Until that is complete the known state stays visible.
/// Local changes and uploads are kept in any case.
fn expect_everything_again(t: &Connection) -> Result<()> {
    t.execute_batch(
        "DELETE FROM unconfirmed;
         DELETE FROM meta WHERE name IN ('missing', 'start_again');
         INSERT INTO unconfirmed SELECT 'file', id, zeroblob(16) FROM files;
         INSERT INTO unconfirmed SELECT 'album', id, zeroblob(16) FROM albums;
         INSERT INTO unconfirmed SELECT 'entry', album_id, file_id FROM entries;
         INSERT INTO unconfirmed SELECT 'record', album_id, id FROM records;
         UPDATE files SET revision = 0; UPDATE albums SET revision = 0, key_revision = 0;
         UPDATE records SET revision = 0;
         DELETE FROM gone WHERE revision BETWEEN 0 AND 9223372036854775806;",
    )?;
    Ok(())
}

/// After everything was sent again. Members and links must not get back what was deleted,
/// therefore `maintain_albums` takes these entries out of shared albums.
fn finish_return(t: &Connection) -> Result<()> {
    t.execute(
        "INSERT OR IGNORE INTO returned_entries
         SELECT album_id, file_id FROM entries JOIN returned_files USING (file_id)
         WHERE NOT is_checked",
        [],
    )?;
    t.execute("UPDATE returned_files SET is_checked = 1", [])?;
    t.execute(
        "UPDATE gone SET revision = ? WHERE revision = ?",
        [FOR_GOOD, MAY_RETURN],
    )?;
    Ok(())
}

fn add_count(t: &Connection, name: &str, more: u32) -> Result<()> {
    let before = meta(t, name)?.and_then(|count| count.parse::<u32>().ok());
    let sum = before.unwrap_or_default().saturating_add(more);
    set_meta(t, name, &sum.to_string())
}

fn take_count(t: &Connection, name: &str) -> Result<u32> {
    let count = meta(t, name)?.and_then(|count| count.parse().ok());
    t.execute("DELETE FROM meta WHERE name = ?", [name])?;
    Ok(count.unwrap_or_default())
}

/// Own files and albums the server did not send again.
fn missing(c: &Connection) -> Result<(u32, u32)> {
    let row = c.query_row(
        "SELECT (SELECT count(*) FROM unconfirmed JOIN files ON id = a WHERE kind = 'file' AND own),
                (SELECT count(*) FROM unconfirmed JOIN albums ON id = a
                 WHERE kind = 'album' AND role = 'owner')",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    Ok(row)
}

/// Deletions have their own changes, so little should be missing after everything was sent
/// again. If it is a large part, something is wrong with the server.
fn forget_or_hold(t: &Connection) -> Result<bool> {
    let is_large = |missing: u32, all: u32| {
        missing >= 500 || (missing.saturating_mul(4) >= all && (missing >= 3 || missing == all))
    };
    let (files, albums) = missing(t)?;
    if files + albums > 0 {
        let (all_files, all_albums) = t.query_row(
            "SELECT (SELECT count(*) FROM files WHERE own),
                    (SELECT count(*) FROM albums WHERE role = 'owner')",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if meta(t, MISSING)?.is_some()
            || (files > 0 && is_large(files, all_files))
            || (albums > 0 && is_large(albums, all_albums))
        {
            set_meta(t, MISSING, "1")?;
            return Ok(false);
        }
        add_count(t, LOST_FILES, files)?;
        add_count(t, LOST_ALBUMS, albums)?;
    }
    forget_unconfirmed(t)
}

/// What the server did not send again does not exist there anymore.
fn forget_unconfirmed(t: &Connection) -> Result<bool> {
    let mut statement = t.prepare_cached("SELECT kind, a, b FROM unconfirmed")?;
    let rows = statement
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
        .collect::<rusqlite::Result<Vec<(String, Id, Id)>>>()?;
    for (kind, a, b) in &rows {
        match kind.as_str() {
            "file" => forget_file(t, *a)?,
            "album" => forget_album(t, *a)?,
            "entry" => {
                t.prepare_cached("DELETE FROM entries WHERE album_id = ? AND file_id = ?")?
                    .execute([a, b])?;
                forget_unreachable(t, &[*b])?;
            }
            _ => {
                let is_dirty = t
                    .prepare_cached(
                        "SELECT 1 FROM records WHERE album_id = ? AND id = ? AND dirty > 0",
                    )?
                    .exists([a, b])?;
                if !is_dirty {
                    save_again(t, *a, *b)?;
                    remove_record(t, *a, *b)?;
                }
            }
        }
    }
    t.execute("DELETE FROM unconfirmed", [])?;
    t.execute("DELETE FROM meta WHERE name = ?", [MISSING])?;
    Ok(!rows.is_empty())
}

/// What was decided about people and albums is also known without the record.
fn save_again(t: &Connection, album: Id, id: Id) -> Result<()> {
    if album != PRIVATE {
        return Ok(());
    }
    for (table, column, kind, field) in [
        ("people", "account_id", "contact", "account_id"),
        ("album_epochs", "album_id", "album_state", "album_id"),
    ] {
        t.prepare_cached(&format!(
            "UPDATE {table} SET is_saved = 0 WHERE lower(hex({column})) =
                 (SELECT json_extract(json, '$.{field}') FROM records
                  WHERE album_id = ? AND id = ? AND kind = '{kind}')"
        ))?
        .execute([album, id])?;
    }
    Ok(())
}
