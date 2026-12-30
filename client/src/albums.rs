use photo_core::{Context, Key, Purpose};
use reqwest::Method;
use rusqlite::{OptionalExtension, params};
use serde_json::json;

use crate::{
    ClientError, Result, Session, db,
    encoding::{Bytes, Id, SealedMetadata, now_ms},
    model::{self, AlbumMeta, Document},
    pins::{self, Accepted, CHANGED},
    roster::{Approved, Roster},
    session::{seal_entry, seal_key},
    sync::{COMPLETE, album_keys, forget_album, forget_unreachable, note_stale, open_entry},
    types::{Added, AlbumEdit, AlbumHold, AlbumInfo, AlbumMember, AlbumRole, Trust},
    wire::{self, MAX_LIST},
};

pub(crate) const MAX_ROUNDS: usize = 5;

pub(crate) struct AlbumState {
    pub id: Id,
    owner: Id,
    pub revision: i64,
    pub key_revision: i64,
    pub role: AlbumRole,
    pub key: Key,
    pub document: Document,
    pub epoch: u64,
    sealed_key: Vec<u8>,
    /// Only for own albums, and the only source for who may have the key.
    pub roster: Option<Roster>,
    /// Whom the server names.
    listed: Vec<(Id, AlbumRole)>,
    /// The server's revision, if what it has does not fit to what is known here.
    refused: Option<i64>,
}

/// What renewing the key now would mean.
struct Renewal {
    next: Roster,
    /// `None` for members who must not have the new key yet.
    keys: Vec<(Id, Option<photo_core::PublicIdentity>)>,
    is_needed: bool,
}

/// Who or what gets the key of an album for the first time.
#[derive(Clone)]
pub(crate) enum Joining {
    Member(Id, Approved),
    Link(Id, Option<i64>),
    Television(Id, i64),
}

pub(crate) fn on_hold(id: Id) -> ClientError {
    ClientError::AlbumOnHold {
        album_id: id.to_string(),
    }
}

/// `joining` is in the owner's state already, but not yet on the server.
fn plan_renewal(
    c: &rusqlite::Connection,
    state: &AlbumState,
    joining: Option<Id>,
) -> Result<Renewal> {
    plan_with(c, state, state.roster()?.clone(), joining)
}

fn plan_with(
    c: &rusqlite::Connection,
    state: &AlbumState,
    mut next: Roster,
    joining: Option<Id>,
) -> Result<Renewal> {
    let before = next.members.len();
    let is_listed = |id: &Id| state.listed.iter().any(|(listed, _)| listed == id);
    next.members
        .retain(|id, _| joining == Some(*id) || is_listed(id));
    let mut is_needed = next.renew || next.members.len() < before;
    // The server keeps an expired link, and whoever had it still knows the key.
    is_needed |= next.drop_expired(now_ms());
    let mut keys = Vec::with_capacity(next.members.len());
    for (account, approved) in &mut next.members {
        if !is_listed(account) {
            continue;
        }
        let pinned = match pins::load(c, *account) {
            Err(ClientError::NotFound) => None,
            other => Some(other?),
        };
        let key = pinned.and_then(|pinned| {
            let digest = pinned.identity.fingerprint();
            // Still the same key: a new address makes no difference then.
            let is_same = !pinned.has_other_key && approved.identity.0 == digest;
            // That takes a deliberate confirmation, not just what the server said first.
            let is_confirmed = !pinned.is_changed && pinned.accepted == Accepted::OnPurpose;
            (is_same || is_confirmed).then_some((pinned.identity, digest))
        });
        match key {
            Some((identity, digest)) => {
                is_needed |= approved.identity.0 != digest;
                approved.identity = Bytes(digest.to_vec());
                keys.push((*account, Some(identity)));
            }
            None => {
                is_needed |= !approved.is_waiting();
                approved.wait();
                keys.push((*account, None));
            }
        }
    }
    Ok(Renewal {
        next,
        keys,
        is_needed,
    })
}

/// Why nothing may be encrypted with the current key of the album.
fn hold(
    c: &rusqlite::Connection,
    state: &AlbumState,
    joining: Option<Id>,
) -> Result<Option<AlbumHold>> {
    if state.refused.is_some() {
        return Ok(Some(AlbumHold::OlderState));
    }
    if state.role != AlbumRole::Owner {
        return Ok(None);
    }
    if state.unexpected()?.iter().any(|id| joining != Some(*id)) {
        return Ok(Some(AlbumHold::UnexpectedMembers));
    }
    let is_needed = plan_renewal(c, state, joining)?.is_needed;
    Ok(is_needed.then_some(AlbumHold::RenewingKey))
}

/// The owner of an album of someone else has another key now, or their address belongs to
/// another account. A new address alone makes no difference.
fn has_owner_changed(c: &rusqlite::Connection, state: &AlbumState) -> Result<bool> {
    if state.role == AlbumRole::Owner {
        return Ok(false);
    }
    let owner = pins::load(c, state.owner)?;
    Ok(owner.has_other_key || owner.is_moved)
}

/// The album if something may be encrypted for it now.
pub(crate) fn ready_album(
    c: &rusqlite::Connection,
    id: Id,
    joining: Option<Id>,
) -> Result<AlbumState> {
    let state = match album_state(c, id) {
        Err(ClientError::Decrypt | ClientError::NewerVersion) => return Err(on_hold(id)),
        other => other?,
    };
    if has_owner_changed(c, &state)? || hold(c, &state, joining)?.is_some() {
        return Err(on_hold(id));
    }
    Ok(state)
}

fn album_state(c: &rusqlite::Connection, id: Id) -> Result<AlbumState> {
    type Row = (
        i64,
        String,
        Option<Vec<u8>>,
        Option<String>,
        Option<Vec<u8>>,
        i64,
        Option<i64>,
        Option<String>,
        Option<i64>,
        Id,
    );
    let row: Option<Row> = c
        .prepare_cached(
            "SELECT revision, role, album_key, meta, sealed_key, key_revision, epoch, roster,
                    refused_revision, owner FROM albums WHERE id = ?",
        )?
        .query_row([id], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
                row.get(6)?,
                row.get(7)?,
                row.get(8)?,
                row.get(9)?,
            ))
        })
        .optional()?;
    let (revision, role_text, key, meta, sealed_key, key_revision, epoch, roster, refused, owner) =
        row.ok_or(ClientError::NotFound)?;
    let (Some(key), Some(meta)) = (key, meta) else {
        return Err(ClientError::Decrypt);
    };
    Ok(AlbumState {
        id,
        owner,
        revision,
        key_revision,
        role: role(&role_text),
        key: Key::from_slice(&key)?,
        document: Document::parse(meta.as_bytes())?,
        sealed_key: sealed_key.unwrap_or_default(),
        epoch: epoch.ok_or(ClientError::Decrypt)?.cast_unsigned(),
        roster: roster.map(|text| Roster::parse(&text)).transpose()?,
        listed: c
            .prepare_cached("SELECT account_id, role FROM members WHERE album_id = ?")?
            .query_map([id], |row| {
                Ok((row.get(0)?, role(&row.get::<_, String>(1)?)))
            })?
            .collect::<rusqlite::Result<_>>()?,
        refused,
    })
}

impl AlbumState {
    fn roster(&self) -> Result<&Roster> {
        self.roster.as_ref().ok_or(ClientError::Forbidden)
    }

    /// Fails if the server has something older, or names someone else than the owner and
    /// `joining`.
    pub fn check_members(&self, joining: Option<Id>) -> Result<()> {
        if self.refused.is_some() {
            return Err(on_hold(self.id));
        }
        if self.unexpected()?.iter().any(|id| joining != Some(*id)) {
            return Err(ClientError::UnexpectedMembers {
                album_id: self.id.to_string(),
            });
        }
        Ok(())
    }

    fn unexpected(&self) -> Result<Vec<Id>> {
        let roster = self.roster()?;
        Ok(self
            .listed
            .iter()
            .map(|(id, _)| *id)
            .filter(|id| !roster.members.contains_key(id))
            .collect())
    }
}

#[derive(Default)]
pub(crate) struct Maintained {
    /// The identity of a member has changed.
    pub blocked: Vec<Id>,
    /// The server names people the owner never added.
    pub tampered: Vec<Id>,
    /// Files that were taken out of a shared album, because they could contain a location.
    pub left_out: Vec<Id>,
}

pub(crate) fn role(name: &str) -> AlbumRole {
    match name {
        "owner" => AlbumRole::Owner,
        "contributor" => AlbumRole::Contributor,
        _ => AlbumRole::Viewer,
    }
}

const fn role_name(role: AlbumRole) -> Result<&'static str> {
    match role {
        AlbumRole::Contributor => Ok("contributor"),
        AlbumRole::Viewer => Ok("viewer"),
        AlbumRole::Owner => Err(ClientError::Forbidden),
    }
}

pub(crate) const fn trust(verified: bool, changed: bool) -> Trust {
    match (changed, verified) {
        (true, _) => Trust::Changed,
        (false, true) => Trust::Verified,
        (false, false) => Trust::Unverified,
    }
}

impl Session {
    /// Newest photo first. Albums that cannot be decrypted yet are left out, except those
    /// whose owner's safety code has changed.
    pub fn albums(&self) -> Result<Vec<AlbumInfo>> {
        self.album_list(None)
    }

    pub fn album(&self, id: &str) -> Result<AlbumInfo> {
        self.album_list(Some(Id::parse(id)?))?
            .pop()
            .ok_or(ClientError::NotFound)
    }

    fn album_list(&self, only: Option<Id>) -> Result<Vec<AlbumInfo>> {
        type Row = (
            Id,
            Id,
            String,
            Option<String>,
            bool,
            u32,
            Option<i64>,
            Option<Id>,
        );
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT a.id, a.owner, a.role, a.meta, a.owner_changed, count(f.id),
                        max(f.taken_at),
                        (SELECT e2.file_id FROM entries e2 JOIN files f2 ON f2.id = e2.file_id
                         WHERE e2.album_id = a.id AND e2.usable AND f2.trashed_at IS NULL
                               AND f2.taken_at IS NOT NULL
                         ORDER BY f2.taken_at DESC, f2.id LIMIT 1)
                 FROM albums a
                 LEFT JOIN entries e ON e.album_id = a.id AND e.usable
                 LEFT JOIN files f ON f.id = e.file_id AND f.trashed_at IS NULL
                      AND f.taken_at IS NOT NULL AND f.live_role IS NOT 1
                 WHERE (?1 IS NULL OR a.id = ?1) AND (a.meta IS NOT NULL OR a.owner_changed)
                 GROUP BY a.id ORDER BY max(f.taken_at) DESC NULLS LAST, a.id",
            )?;
            let rows: Vec<Row> = statement
                .query_map([only], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                        row.get(7)?,
                    ))
                })?
                .collect::<rusqlite::Result<_>>()?;
            let mut albums = Vec::with_capacity(rows.len());
            for (id, owner, role_text, meta, owner_changed, count, newest, newest_file) in rows {
                let meta = meta
                    .map(|meta| Document::parse(meta.as_bytes()))
                    .transpose()?;
                let meta = meta.as_ref().map(AlbumMeta::read);
                let cover = meta.as_ref().and_then(|meta| meta.cover);
                let is_there = c
                    .prepare_cached(
                        "SELECT 1 FROM entries WHERE album_id = ? AND file_id = ? AND usable",
                    )?
                    .exists(params![id, cover])?;
                let (hold, has_moved) = match album_state(c, id) {
                    Err(ClientError::Decrypt | ClientError::NewerVersion) => (None, false),
                    state => {
                        let state = state?;
                        (hold(c, &state, None)?, has_owner_changed(c, &state)?)
                    }
                };
                albums.push(AlbumInfo {
                    id: id.to_string(),
                    name: meta
                        .as_ref()
                        .map(|meta| meta.name.clone())
                        .unwrap_or_default(),
                    description: meta.as_ref().and_then(|meta| meta.description.clone()),
                    cover_file_id: cover
                        .filter(|_| is_there)
                        .or(newest_file)
                        .map(|id| id.to_string()),
                    oldest_first: meta.is_some_and(|meta| meta.oldest_first),
                    count,
                    newest_taken_at: newest,
                    role: role(&role_text),
                    owner_id: owner.to_string(),
                    members: self.album_members(c, id, owner)?,
                    owner_changed: owner_changed || has_moved,
                    hold,
                    is_full: count >= MAX_ENTRIES || is_full(c, id)?,
                });
            }
            Ok(albums)
        })
    }

    /// Everyone but this account. In own albums the owner's state counts, not the server.
    fn album_members(
        &self,
        c: &rusqlite::Connection,
        album: Id,
        owner: Id,
    ) -> Result<Vec<AlbumMember>> {
        let roster: Option<Roster> = c
            .prepare_cached("SELECT roster FROM albums WHERE id = ?")?
            .query_row([album], |row| row.get::<_, Option<String>>(0))?
            .map(|text| Roster::parse(&text))
            .transpose()?;
        let mut statement = c.prepare_cached(&format!(
            "SELECT m.account_id, m.role, coalesce(p.email, ''), coalesce(p.verified, 0),
                    coalesce({CHANGED}, 0)
             FROM (SELECT ?2 AS account_id, 'owner' AS role
                   UNION ALL SELECT account_id, role FROM members WHERE album_id = ?1) m
             LEFT JOIN people p ON p.account_id = m.account_id
             WHERE m.account_id <> ?3 ORDER BY m.role = 'owner' DESC, p.email",
        ))?;
        let rows = statement
            .query_map([album, owner, self.account], |row| {
                Ok((
                    row.get::<_, Id>(0)?,
                    AlbumMember {
                        account_id: row.get::<_, Id>(0)?.to_string(),
                        role: role(&row.get::<_, String>(1)?),
                        email: row.get(2)?,
                        trust: trust(row.get(3)?, row.get(4)?),
                        is_unexpected: false,
                    },
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows
            .into_iter()
            .map(|(id, mut member)| {
                if let Some(roster) = &roster {
                    match roster.members.get(&id) {
                        Some(approved) => member.role = approved.role(),
                        None => member.is_unexpected = true,
                    }
                }
                member
            })
            .collect())
    }

    pub(crate) fn album_state(&self, id: Id) -> Result<AlbumState> {
        self.db.read(|c| album_state(c, id))
    }

    /// Fails with `AlbumOnHold` while nothing may be encrypted with the album's key.
    pub(crate) fn ready_album(&self, id: Id) -> Result<AlbumState> {
        self.db.read(|c| ready_album(c, id, None))
    }

    /// The same after trying to end the hold. The caller holds `sync_lock`.
    pub(crate) async fn prepare_album(&self, id: Id) -> Result<AlbumState> {
        match self.album_state(id) {
            Ok(state) if state.role != AlbumRole::Owner => {}
            Err(ClientError::Decrypt | ClientError::NewerVersion) => {}
            other => {
                other?;
                self.renew_key_if_needed(id).await?;
            }
        }
        self.ready_album(id)
    }

    fn seal_album_meta(
        &self,
        id: Id,
        key: &Key,
        document: &mut Document,
        roster: &Roster,
    ) -> Result<SealedMetadata> {
        self.seal_roster(id, document, roster)?;
        // Up to version 1 of the owner's state everyone could read them here.
        document.set_or_remove("old_keys", None::<String>);
        // Guests compare it with the identity the server gives them.
        let own = self.unlocked.identity().public().fingerprint();
        document.set("owner_identity", crate::encoding::to_base64(&own));
        let context = Context::new([b"album", id.bytes()]);
        let text = document.text();
        Bytes::checked(photo_core::seal(
            key,
            Purpose::Metadata,
            &context,
            text.as_bytes(),
        )?)
    }

    fn seal_own_album_key(&self, id: Id, key: &Key) -> Result<crate::encoding::SealedKey> {
        let context = Context::new([b"own", self.account.bytes(), id.bytes()]);
        seal_key(&self.keys.albums, Purpose::AlbumKey, &context, key)
    }

    pub async fn create_album(&self, name: &str) -> Result<String> {
        let name = model::check_text("name", name, 200)?;
        if name.is_empty() {
            return Err(ClientError::input("name"));
        }
        let (id, key) = (Id::random()?, Key::generate()?);
        let mut document = Document::new();
        document.set("name", name);
        document.set("created_at", now_ms());
        let body = wire::AlbumWrite {
            sealed_key: self.seal_own_album_key(id, &key)?,
            sealed_metadata: self.seal_album_meta(
                id,
                &key,
                &mut document,
                &Roster::new(id, &key)?,
            )?,
            revision: None,
        };
        let answer: wire::AlbumRevision = self
            .http
            .send(Method::PUT, &format!("/v1/albums/{id}"), &body)
            .await?;
        self.db.write(|t| {
            t.execute(
                "INSERT OR IGNORE INTO albums
                 (id, owner, role, revision, key_revision, sealed_key, sealed_metadata)
                 VALUES (?, ?, ?, ?, ?, ?, ?)",
                params![
                    id,
                    self.account,
                    "owner",
                    answer.revision,
                    answer.key_revision,
                    body.sealed_key.0,
                    body.sealed_metadata.0
                ],
            )?;
            self.open_album(t, id)
        })?;
        Ok(id.to_string())
    }

    pub async fn edit_album(&self, id: &str, edit: AlbumEdit) -> Result<()> {
        let id = Id::parse(id)?;
        let name = edit
            .name
            .map(|name| model::check_text("name", &name, 200))
            .transpose()?;
        if name.as_ref().is_some_and(String::is_empty) {
            return Err(ClientError::input("name"));
        }
        let description = edit
            .description
            .map(|text| model::check_text("description", &text, 4000))
            .transpose()?;
        let cover = edit.cover_file_id.map(|id| Id::parse(&id)).transpose()?;
        let _guard = self.sync_lock.lock().await;
        self.prepare_album(id).await?;
        self.change_album(id, |document, _| {
            if let Some(name) = &name {
                document.set("name", name.clone());
            }
            if let Some(text) = &description {
                document.set_or_remove("description", (!text.is_empty()).then(|| text.clone()));
            }
            if let Some(cover) = cover {
                document.set("cover_file_id", cover.to_string());
            }
            if let Some(oldest_first) = edit.oldest_first {
                let sort = if oldest_first {
                    "oldest_first"
                } else {
                    "newest_first"
                };
                document.set("sort", sort);
            }
            Ok(())
        })
        .await
    }

    /// Applies the same change again on top of whatever another device has written.
    pub(crate) async fn change_album(
        &self,
        id: Id,
        change: impl Fn(&mut Document, &mut Roster) -> Result<()> + Send + Sync,
    ) -> Result<()> {
        for _ in 0..MAX_ROUNDS {
            let mut state = self.album_state(id)?;
            if state.refused.is_some() {
                return Err(on_hold(id));
            }
            let mut roster = state.roster.take().ok_or(ClientError::Forbidden)?;
            state.document.check_writable()?;
            change(&mut state.document, &mut roster)?;
            roster.version += 1;
            let body = wire::AlbumWrite {
                sealed_key: Bytes(state.sealed_key),
                sealed_metadata: self.seal_album_meta(
                    id,
                    &state.key,
                    &mut state.document,
                    &roster,
                )?,
                revision: Some(state.revision),
            };
            let path = format!("/v1/albums/{id}");
            match self.http.send(Method::PUT, &path, &body).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                Err(error) => return Err(error),
                Ok(wire::Revision { revision }) => {
                    return self.db.write(|t| {
                        t.execute(
                            "UPDATE albums SET revision = ?2, sealed_metadata = ?3
                             WHERE id = ?1 AND revision < ?2",
                            params![id, revision, body.sealed_metadata.0],
                        )?;
                        self.open_album(t, id)
                    });
                }
            }
        }
        Err(ClientError::Conflict)
    }

    /// The photos stay in the library.
    pub async fn delete_album(&self, id: &str) -> Result<()> {
        let id = Id::parse(id)?;
        self.http
            .call(Method::DELETE, &format!("/v1/albums/{id}"))
            .await?;
        self.db.write(|t| {
            crate::sync::note_gone(t, crate::sync::PRIVATE, id, crate::sync::FOR_GOOD)?;
            forget_album(t, id)
        })
    }

    /// Own files only. Files that could contain a location do not get into shared albums:
    /// `leave_out_unsafe` skips them, without it nothing is added and the error counts them.
    /// `AlbumFull` if there is no room for all of them. Of more than 500 files the first ones
    /// can be in the album then.
    pub async fn add_to_album(
        &self,
        id: &str,
        file_ids: &[String],
        leave_out_unsafe: bool,
    ) -> Result<Added> {
        let id = Id::parse(id)?;
        let files = parse_ids(file_ids)?;
        match self.add_files(id, files.clone(), leave_out_unsafe).await {
            Err(ClientError::AlbumOnHold { .. }) => {
                let is_shared = self
                    .album_state(id)
                    .map_or(Ok(true), |s| self.is_shared(&s))?;
                if is_shared && !leave_out_unsafe {
                    none_unsafe(&self.unsafe_files(&files)?)?;
                }
                self.add_later(id, &files)?;
                Ok(Added::Later)
            }
            other => other.map(|()| Added::Now),
        }
    }

    pub(crate) async fn add_files(
        &self,
        id: Id,
        files: Vec<Id>,
        leave_out_unsafe: bool,
    ) -> Result<()> {
        if !leave_out_unsafe && self.is_shared(&self.ready_album(id)?)? {
            none_unsafe(&self.unsafe_files(&files)?)?;
        }
        for chunk in files.chunks(MAX_LIST) {
            self.add_entries(id, chunk, leave_out_unsafe).await?;
        }
        Ok(())
    }

    /// Always seals with the current album key. If it was renewed in the meantime, the
    /// server refuses and it is done again with the new one.
    async fn add_entries(&self, id: Id, files: &[Id], leave_out_unsafe: bool) -> Result<()> {
        for _ in 0..MAX_ROUNDS {
            match self.add_with_key(id, files, leave_out_unsafe).await {
                Err(ClientError::Conflict) => {
                    let _guard = self.sync_lock.lock().await;
                    self.refresh().await?;
                }
                other => return other,
            }
        }
        Err(ClientError::Conflict)
    }

    /// `Conflict` if the key this device knows is not the current one.
    async fn add_with_key(&self, id: Id, files: &[Id], leave_out_unsafe: bool) -> Result<()> {
        let state = self.ready_album(id)?;
        if state.role == AlbumRole::Viewer {
            return Err(ClientError::Forbidden);
        }
        // Every time: the album could have been shared since the last one.
        let unsafe_files = if self.is_shared(&state)? {
            self.unsafe_files(files)?
        } else {
            Vec::new()
        };
        if !leave_out_unsafe {
            none_unsafe(&unsafe_files)?;
        }
        let entries = files
            .iter()
            .filter(|file| !unsafe_files.contains(file))
            .map(|file| {
                let key = self.file_key(*file, true)?;
                Ok(wire::FileEntry {
                    file_id: *file,
                    sealed_file_key: seal_entry(id, &state.key, *file, &key)?,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        if entries.is_empty() {
            return Ok(());
        }
        let path = format!("/v1/albums/{id}/entries");
        let body = json!({"key_revision": state.key_revision, "entries": entries});
        let answer = self
            .http
            .accepted_or_conflict(Method::POST, &path, &body)
            .await?;
        if let Err(conflict) = answer {
            if !conflict.is_full_album() {
                return Err(ClientError::Conflict);
            }
            self.db.write(|t| note_full(t, id))?;
            return Err(ClientError::AlbumFull {
                album_id: id.to_string(),
            });
        }
        self.db.write(|t| {
            has_room(t, id)?;
            for entry in &entries {
                let sealed = &entry.sealed_file_key.0;
                store_entry(t, id, state.key_revision, entry.file_id, sealed)?;
            }
            Ok(())
        })
    }

    pub async fn remove_from_album(&self, id: &str, file_ids: &[String]) -> Result<()> {
        let id = Id::parse(id)?;
        let files = parse_ids(file_ids)?;
        for chunk in files.chunks(MAX_LIST) {
            let path = format!("/v1/albums/{id}/entries/remove");
            self.http
                .send_only(Method::POST, &path, &json!({"file_ids": chunk}))
                .await?;
            self.db.write(|t| {
                for file in chunk {
                    t.execute(
                        "DELETE FROM entries WHERE album_id = ? AND file_id = ?",
                        [id, *file],
                    )?;
                }
                has_room(t, id)?;
                forget_unreachable(t, chunk)
            })?;
        }
        Ok(())
    }

    pub(crate) fn is_shared(&self, state: &AlbumState) -> Result<bool> {
        if state.role != AlbumRole::Owner || !state.listed.is_empty() || state.roster()?.is_shared()
        {
            return Ok(true);
        }
        self.db.read(|c| {
            // Links and televisions of other devices are only known after that.
            if db::meta(c, COMPLETE)?.is_none() {
                return Ok(true);
            }
            Ok(
                c.prepare_cached("SELECT 1 FROM album_links WHERE album_id = ?")?
                    .exists([state.id])?,
            )
        })
    }

    fn unsafe_files(&self, files: &[Id]) -> Result<Vec<Id>> {
        self.db.read(|c| {
            let mut statement =
                c.prepare_cached("SELECT 1 FROM files WHERE id = ? AND location_removed")?;
            let mut found = Vec::new();
            for file in files {
                if !statement.exists([file])? {
                    found.push(*file);
                }
            }
            Ok(found)
        })
    }

    fn unsafe_in_album(&self, album: Id) -> Result<Vec<Id>> {
        self.db.read(|c| {
            db::ids(
                c,
                "SELECT id FROM files JOIN entries ON file_id = id
                 WHERE album_id = ? AND own AND NOT location_removed",
                [album],
            )
        })
    }

    /// Renews the key and gives the new one to someone for the first time, so that they cannot
    /// open what was in the album earlier, even if the server has kept it. From the same
    /// moment every device knows that the album is shared. The caller holds `sync_lock`.
    ///
    /// Files that could contain a location leave the album first, or without `leave_out` the
    /// error counts them.
    pub(crate) async fn renew_for(&self, id: Id, joining: &Joining, leave_out: bool) -> Result<()> {
        let account = match joining {
            Joining::Member(account, _) => Some(*account),
            _ => None,
        };
        for _ in 0..MAX_ROUNDS {
            let state = self.album_state(id)?;
            let mut roster = state.roster()?.clone();
            state.check_members(account)?;
            let files = self.unsafe_in_album(id)?;
            if !leave_out {
                none_unsafe(&files)?;
            }
            if !files.is_empty() {
                if self.is_shared(&state)? {
                    self.take_out_of_shared(id, &files).await?;
                } else {
                    self.take_out(id, &files).await?;
                }
                continue;
            }
            match joining {
                Joining::Member(account, approved) => {
                    roster.members.insert(*account, approved.clone());
                }
                Joining::Link(link, until) => roster.add_link(*link, *until)?,
                Joining::Television(..) => {}
            }
            let mut plan = self.db.read(|c| plan_with(c, &state, roster, account))?;
            // The server ends the connection to all of them with every new key.
            plan.next.televisions.clear();
            if let Joining::Television(television, until) = joining {
                plan.next.televisions.insert(*television, *until);
            }
            match self.renew_key(state, plan).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                other => {
                    other?;
                    return self.renew_links().await;
                }
            }
        }
        Err(ClientError::Conflict)
    }

    pub(crate) fn check_locations(&self, album: Id) -> Result<()> {
        none_unsafe(&self.unsafe_in_album(album)?)
    }

    async fn take_out(&self, album: Id, files: &[Id]) -> Result<()> {
        let files: Vec<String> = files.iter().map(Id::to_string).collect();
        self.remove_from_album(&album.to_string(), &files).await
    }

    fn has_entry(&self, album: Id, file: Id) -> Result<bool> {
        self.db.read(|c| {
            let mut entry =
                c.prepare_cached("SELECT 1 FROM entries WHERE album_id = ? AND file_id = ?")?;
            Ok(entry.exists([album, file])?)
        })
    }

    /// The server could have kept the entries, and the album key opens them. Noted first, so
    /// that an interruption does not leave the old key in use.
    async fn take_out_of_shared(&self, album: Id, files: &[Id]) -> Result<()> {
        self.change_album(album, |_, roster| {
            roster.renew = true;
            Ok(())
        })
        .await?;
        self.take_out(album, files).await?;
        self.renew_key_if_needed(album).await
    }

    pub(crate) fn file_key(&self, id: Id, must_be_own: bool) -> Result<Key> {
        self.db.read(|c| {
            let row: Option<(bool, Option<Vec<u8>>)> = c
                .prepare_cached(
                    "SELECT own, file_key FROM files JOIN file_data USING (id) WHERE id = ?",
                )?
                .query_row([id], |row| Ok((row.get(0)?, row.get(1)?)))
                .optional()?;
            let (own, key) = row.ok_or(ClientError::NotFound)?;
            if must_be_own && !own {
                return Err(ClientError::Forbidden);
            }
            Ok(Key::from_slice(&key.ok_or(ClientError::Decrypt)?)?)
        })
    }

    /// `account_id` comes from `find_contact`. The album key is encrypted for the identity
    /// this device knows, never for one the server supplies in passing.
    ///
    /// Files that could contain a location are not shared. With `leave_out_unsafe` they leave
    /// the album first, without it the error says how many there are.
    pub async fn invite(
        &self,
        album_id: &str,
        account_id: &str,
        role: AlbumRole,
        leave_out_unsafe: bool,
    ) -> Result<()> {
        let (id, account) = (Id::parse(album_id)?, Id::parse(account_id)?);
        if role == AlbumRole::Owner {
            return Err(ClientError::Forbidden);
        }
        if account == self.account {
            return Err(ClientError::input("account_id"));
        }
        let _guard = self.sync_lock.lock().await;
        let approved = Approved {
            viewer: role == AlbumRole::Viewer,
            identity: Bytes(self.trusted_identity(account)?.fingerprint().to_vec()),
        };
        self.refresh().await?;
        let state = self.album_state(id)?;
        let is_listed = state.listed.iter().any(|(listed, _)| *listed == account);
        let known = state.roster()?.members.get(&account);
        let has_key = is_listed && known.is_some_and(|known| known.identity == approved.identity);
        if !has_key && !leave_out_unsafe {
            self.check_locations(id)?;
        }
        self.db.write(|t| {
            pins::note_shared(t, account)?;
            self.save_contacts(t)
        })?;
        if has_key {
            self.prepare_album(id).await?;
            self.change_album(id, |_, roster| {
                roster.members.insert(account, approved.clone());
                Ok(())
            })
            .await?;
        } else {
            let joining = Joining::Member(account, approved);
            self.renew_for(id, &joining, leave_out_unsafe).await?;
        }
        self.send_member_key(id, account).await
    }

    /// Only for someone in the owner's state. The caller holds `sync_lock`.
    async fn send_member_key(&self, id: Id, account: Id) -> Result<()> {
        for _ in 0..MAX_ROUNDS {
            let state = self.db.read(|c| ready_album(c, id, Some(account)))?;
            // A renewal on another device could have dropped the person again.
            let approved = state
                .roster()?
                .members
                .get(&account)
                .ok_or(ClientError::Conflict)?;
            let identity = self.trusted_identity(account)?;
            if approved.identity.0 != identity.fingerprint() {
                return Err(ClientError::IdentityChanged {
                    account_id: account.to_string(),
                });
            }
            let own = self.unlocked.identity();
            let shared = own.share_album_key_at(&identity, id.bytes(), state.epoch, &state.key)?;
            let body = json!({
                "role": role_name(approved.role())?,
                "key_revision": state.key_revision,
                "shared_key": Bytes::<4096>(shared),
            });
            let path = format!("/v1/albums/{id}/members/{account}");
            match self.http.send_only(Method::PUT, &path, &body).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                Err(error) => return Err(error),
                Ok(()) => return self.refresh().await,
            }
        }
        Err(ClientError::Conflict)
    }

    /// The identity to encrypt for. Fails while the server claims a different one.
    pub(crate) fn trusted_identity(&self, account: Id) -> Result<photo_core::PublicIdentity> {
        let pinned = self.db.read(|c| pins::load(c, account))?;
        if pinned.is_changed {
            return Err(ClientError::IdentityChanged {
                account_id: account.to_string(),
            });
        }
        Ok(pinned.identity)
    }

    /// Also renews the album key, so that nothing added later can be read by this person.
    /// Fails with `UnexpectedMembers` if the server does not let go of them. They have no
    /// access to anything new in that case either.
    /// `delete_comments` also deletes all comments and likes of this person in the album.
    pub async fn remove_member(
        &self,
        album_id: &str,
        account_id: &str,
        delete_comments: bool,
    ) -> Result<()> {
        let (id, account) = (Id::parse(album_id)?, Id::parse(account_id)?);
        let _guard = self.sync_lock.lock().await;
        // First the owner's own state. Whatever fails after it is finished by a later sync.
        self.change_album(id, |_, roster| {
            roster.members.remove(&account);
            roster.renew = true;
            if delete_comments {
                roster.erase.insert(account);
            }
            Ok(())
        })
        .await?;
        self.delete_member(id, account).await?;
        self.renew_key_if_needed(id).await?;
        if delete_comments {
            self.refresh().await?;
        }
        Ok(())
    }

    async fn delete_member(&self, id: Id, account: Id) -> Result<()> {
        let path = format!("/v1/albums/{id}/members/{account}");
        match self.http.call(Method::DELETE, &path).await {
            Err(ClientError::NotFound) => {}
            other => other?,
        }
        self.refresh().await
    }

    pub async fn leave_album(&self, album_id: &str) -> Result<()> {
        let id = Id::parse(album_id)?;
        let path = format!("/v1/albums/{id}/members/{}", self.account);
        self.http.call(Method::DELETE, &path).await?;
        self.db.write(|t| forget_album(t, id))
    }

    /// Finishes what an earlier run or another device has left undone.
    pub(crate) async fn maintain_albums(&self) -> Result<Maintained> {
        self.finish_revocations().await?;
        let own = self.db.read(|c| {
            db::ids(
                c,
                "SELECT id FROM albums WHERE role = 'owner' AND meta IS NOT NULL",
                [],
            )
        })?;
        let mut maintained = Maintained::default();
        for id in own {
            match self.maintain_album(id, &mut maintained).await {
                Err(ClientError::UnexpectedMembers { .. }) => maintained.tampered.push(id),
                // About this album only. The next sync tries again.
                Err(
                    ClientError::NewerVersion
                    | ClientError::Conflict
                    | ClientError::NotFound
                    | ClientError::Decrypt
                    | ClientError::IdentityChanged { .. }
                    | ClientError::AlbumOnHold { .. },
                ) => {}
                other => other?,
            }
            if self.has_waiting_member(id)? {
                maintained.blocked.push(id);
            }
        }
        self.leave_others_albums().await?;
        let withheld = self
            .db
            .read(|c| db::ids(c, "SELECT album_id FROM album_epochs WHERE is_withheld", []))?;
        for id in withheld {
            if !maintained.tampered.contains(&id) {
                maintained.tampered.push(id);
            }
        }
        self.renew_links().await?;
        Ok(maintained)
    }

    fn has_waiting_member(&self, id: Id) -> Result<bool> {
        match self.album_state(id) {
            Err(ClientError::NotFound | ClientError::Decrypt | ClientError::NewerVersion) => {
                Ok(false)
            }
            state => {
                let state = state?;
                let plan = self.db.read(|c| plan_renewal(c, &state, None))?;
                Ok(plan.keys.iter().any(|(_, key)| key.is_none()))
            }
        }
    }

    async fn maintain_album(&self, id: Id, maintained: &mut Maintained) -> Result<()> {
        if self.is_returned(id)? {
            self.stop_sharing(id).await?;
        }
        if self.is_shared(&self.album_state(id)?)? {
            let returned = self.returned_in_album(id)?;
            if !returned.is_empty() {
                self.take_out_of_shared(id, &returned).await?;
            }
            // Another device can have added something at the moment of sharing.
            let mut files = self.unsafe_in_album(id)?;
            // Of the others it is not known yet whether something is wrong.
            files.retain(|file| self.file_key(*file, true).is_ok());
            if !files.is_empty() {
                let result = self.take_out_of_shared(id, &files).await;
                files.retain(|file| !self.has_entry(id, *file).unwrap_or(true));
                maintained.left_out.append(&mut files);
                result?;
            }
        }
        self.db.write(|t| {
            t.execute("DELETE FROM returned_entries WHERE album_id = ?", [id])?;
            Ok(())
        })?;
        self.renew_key_if_needed(id).await
    }

    fn is_returned(&self, id: Id) -> Result<bool> {
        self.db.read(|c| {
            Ok(
                c.prepare_cached("SELECT 1 FROM returned_albums WHERE album_id = ?")?
                    .exists([id])?,
            )
        })
    }

    fn returned_in_album(&self, id: Id) -> Result<Vec<Id>> {
        self.db.read(|c| {
            db::ids(
                c,
                "SELECT file_id FROM returned_entries JOIN entries USING (album_id, file_id)
                 WHERE album_id = ?",
                [id],
            )
        })
    }

    /// For a deleted album that a rebuilt server has again: it stays, but only for its owner.
    async fn stop_sharing(&self, id: Id) -> Result<()> {
        let state = self.album_state(id)?;
        let links: Vec<Id> = state.roster()?.links.keys().copied().collect();
        self.db.write(|t| {
            links
                .iter()
                .try_for_each(|link| self.note_revoked(t, *link, id))
        })?;
        if self.is_shared(&state)? {
            self.change_album(id, |_, roster| {
                roster.members.clear();
                roster.televisions.clear();
                roster.renew = true;
                Ok(())
            })
            .await?;
            self.finish_revocations().await?;
        }
        // From here on nobody else gets the key, so that its photos can stay.
        self.db.write(|t| {
            t.execute("DELETE FROM returned_entries WHERE album_id = ?", [id])?;
            Ok(())
        })?;
        self.renew_key_if_needed(id).await?;
        self.db.write(|t| {
            t.execute("DELETE FROM returned_albums WHERE album_id = ?", [id])?;
            Ok(())
        })
    }

    /// Own photos that were deleted and came back leave the albums of other people.
    async fn leave_others_albums(&self) -> Result<()> {
        let albums = self.db.read(|c| {
            db::ids(
                c,
                "SELECT DISTINCT album_id FROM returned_entries JOIN albums ON id = album_id
                 WHERE role <> 'owner'",
                [],
            )
        })?;
        for album in albums {
            match self.take_out(album, &self.returned_in_album(album)?).await {
                Err(ClientError::NotFound | ClientError::Forbidden) => {}
                other => other?,
            }
            self.db.write(|t| {
                t.execute("DELETE FROM returned_entries WHERE album_id = ?", [album])?;
                Ok(())
            })?;
        }
        Ok(())
    }

    /// Own photos that were in the trash while the owner has renewed the key.
    pub(crate) async fn add_old_entries(&self) -> Result<()> {
        let old: Vec<(Id, Id)> = self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT e.album_id, e.file_id FROM entries e JOIN files f ON f.id = e.file_id
                 JOIN albums a ON a.id = e.album_id
                 WHERE e.is_old AND f.own AND f.trashed_at IS NULL AND a.role = 'contributor'
                     AND NOT EXISTS (SELECT 1 FROM returned_entries r
                                     WHERE r.album_id = e.album_id AND r.file_id = e.file_id)
                 ORDER BY e.album_id LIMIT 5000",
            )?;
            let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        for group in old.chunk_by(|a, b| a.0 == b.0) {
            let Some((album, _)) = group.first() else {
                continue;
            };
            let files: Vec<Id> = group.iter().map(|(_, file)| *file).collect();
            for chunk in files.chunks(MAX_LIST) {
                match self.add_with_key(*album, chunk, true).await {
                    // The next sync tries again.
                    Err(
                        ClientError::Conflict
                        | ClientError::NotFound
                        | ClientError::Forbidden
                        | ClientError::Decrypt
                        | ClientError::AlbumOnHold { .. },
                    ) => break,
                    other => other?,
                }
            }
        }
        Ok(())
    }

    /// The caller holds `sync_lock`.
    pub(crate) async fn renew_key_if_needed(&self, id: Id) -> Result<()> {
        let state = self.album_state(id)?;
        if state.refused.is_some() {
            return Err(on_hold(id));
        }
        if state.roster()?.renew {
            // A removal that did not reach the server.
            for account in state.unexpected()? {
                self.delete_member(id, account).await?;
            }
        }
        for _ in 0..MAX_ROUNDS {
            let state = self.album_state(id)?;
            if state.refused.is_some() {
                return Err(on_hold(id));
            }
            if !state.unexpected()?.is_empty() {
                return Err(ClientError::UnexpectedMembers {
                    album_id: id.to_string(),
                });
            }
            let mut plan = self.db.read(|c| plan_renewal(c, &state, None))?;
            self.db.write(|t| {
                for (account, _) in plan.keys.iter().filter(|(_, key)| key.is_none()) {
                    pins::distrust(t, *account)?;
                }
                Ok(())
            })?;
            if !plan.is_needed {
                let wrong_role = state.listed.iter().find(|(account, role)| {
                    let member = plan.next.members.get(account);
                    member.is_some_and(|member| !member.is_waiting() && member.role() != *role)
                });
                return match wrong_role {
                    // An interrupted change of the role.
                    Some((account, _)) => self.send_member_key(id, *account).await,
                    None => Ok(()),
                };
            }
            plan.next.televisions.clear();
            match self.renew_key(state, plan).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                other => {
                    other?;
                    return self.renew_links().await;
                }
            }
        }
        Err(ClientError::Conflict)
    }

    /// Writes the state this device knows back to a server that only has an older one, for
    /// example after it was restored from a backup. Only for own albums, and only if the
    /// person wants that: everything the server says about the album is replaced and it gets
    /// a new key. Members the server has forgotten are added again, except those whose safety
    /// code has changed. Does nothing if the album is fine.
    ///
    /// `Decrypt` if this device does not have the newer state either. Then another device of
    /// this account has to do it.
    pub async fn restore_album(&self, album_id: &str) -> Result<()> {
        let id = Id::parse(album_id)?;
        let _guard = self.sync_lock.lock().await;
        self.refresh().await?;
        let state = self.album_state(id)?;
        let roster = state.roster()?.clone();
        if state.refused.is_none() {
            return Ok(());
        }
        for account in state.unexpected()? {
            self.delete_member(id, account).await?;
        }
        for round in 0.. {
            let mut state = self.album_state(id)?;
            let Some(revision) = state.refused else {
                break;
            };
            if !state.unexpected()?.is_empty() {
                return Err(ClientError::UnexpectedMembers {
                    album_id: id.to_string(),
                });
            }
            let mut plan = self.db.read(|c| plan_renewal(c, &state, None))?;
            plan.next.televisions.clear();
            state.revision = revision;
            match self.renew_key(state, plan).await {
                Err(ClientError::Conflict) if round < MAX_ROUNDS => self.refresh().await?,
                other => {
                    other?;
                    break;
                }
            }
        }
        for (account, approved) in roster.members {
            let state = self.album_state(id)?;
            let is_there = state.roster()?.members.contains_key(&account);
            let is_same = self
                .trusted_identity(account)
                .is_ok_and(|identity| approved.identity.0 == identity.fingerprint());
            if is_there || !is_same {
                continue;
            }
            // They were members before, and the key was just renewed.
            self.change_album(id, |_, roster| {
                roster.members.insert(account, approved.clone());
                Ok(())
            })
            .await?;
            match self.send_member_key(id, account).await {
                // The account does not exist anymore.
                Err(ClientError::NotFound) => {}
                other => other?,
            }
        }
        self.renew_links().await
    }

    async fn renew_key(&self, mut state: AlbumState, plan: Renewal) -> Result<()> {
        let mut roster = plan.next;
        let id = state.id;
        state.document.check_writable()?;
        // Every removal ends here, also one that was interrupted.
        for account in std::mem::take(&mut roster.erase) {
            let path = format!("/v1/albums/{id}/members/{account}?records=true");
            match self.http.call(Method::DELETE, &path).await {
                Err(ClientError::NotFound) => {}
                other => other?,
            }
        }
        let new_key = Key::generate()?;
        roster.replace_key(id, &state.key, &new_key)?;
        roster.version += 1;
        let own = self.unlocked.identity();
        let members = plan
            .keys
            .iter()
            .map(|(account, identity)| {
                let shared = match identity {
                    Some(identity) => {
                        own.share_album_key_at(identity, id.bytes(), roster.epoch, &new_key)?
                    }
                    // The server wants something for everyone. This opens nothing.
                    None => Key::generate()?.expose().to_vec(),
                };
                Ok(wire::MemberKey {
                    account_id: *account,
                    shared_key: Bytes(shared),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let (entries, broken) = self.reseal_entries(id, &new_key)?;
        for chunk in broken.chunks(MAX_LIST) {
            let path = format!("/v1/albums/{id}/entries/remove");
            self.http
                .send_only(Method::POST, &path, &json!({"file_ids": chunk}))
                .await?;
        }
        // Noted first: if the app is stopped after the answer, the links are still repaired.
        self.db.write(|t| {
            t.execute("UPDATE album_links SET stale = 1 WHERE album_id = ?", [id])?;
            Ok(())
        })?;
        let body = wire::Rekey {
            revision: state.revision,
            sealed_key: self.seal_own_album_key(id, &new_key)?,
            sealed_metadata: self.seal_album_meta(id, &new_key, &mut state.document, &roster)?,
            members,
            entries,
        };
        let path = format!("/v1/albums/{id}/rekey");
        // A large album takes a while.
        let request = self.http.slow_request(Method::POST, &path).json(&body);
        let answer: wire::AlbumRevision = self.http.json(request, 1 << 20).await?;
        self.db.write(|t| {
            t.execute(
                "UPDATE albums SET revision = ?2, sealed_key = ?3, sealed_metadata = ?4,
                     key_revision = ?5, album_key = NULL, meta = NULL WHERE id = ?1",
                params![
                    id,
                    answer.revision,
                    body.sealed_key.0,
                    body.sealed_metadata.0,
                    answer.key_revision
                ],
            )?;
            for entry in &body.entries {
                t.prepare_cached(
                    "UPDATE entries SET sealed_file_key = ?3, usable = 0 WHERE album_id = ?1 AND file_id = ?2",
                )?
                .execute(params![id, entry.file_id, entry.sealed_file_key.0])?;
            }
            note_stale(t, id)?;
            self.open_album(t, id)
        })
    }

    /// Every key comes out of the entry itself. Taking the one this device knows for the file
    /// would hand out any private photo that the server puts into the album. Entries that do
    /// not open are useless to everyone and are removed, otherwise a member could prevent the
    /// renewal by adding one. So are those of deleted photos that came back.
    fn reseal_entries(&self, id: Id, new_key: &Key) -> Result<(Vec<wire::FileEntry>, Vec<Id>)> {
        type Row = (Id, Vec<u8>, Option<Vec<u8>>, Option<bool>);
        self.db.read(|c| {
            let keys = album_keys(c, id)?;
            let mut statement = c.prepare_cached(
                "SELECT file_id, sealed_file_key, file_key, own FROM entries
                 LEFT JOIN file_data d ON d.id = file_id LEFT JOIN files f ON f.id = file_id
                 WHERE album_id = ?",
            )?;
            let mut is_returned = c.prepare_cached(
                "SELECT 1 FROM returned_entries WHERE album_id = ? AND file_id = ?",
            )?;
            let rows = statement
                .query_map([id], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
                })?
                .collect::<rusqlite::Result<Vec<Row>>>()?;
            let (mut entries, mut broken) = (Vec::with_capacity(rows.len()), Vec::new());
            for (file, sealed, known, own) in rows {
                let key = open_entry(&keys, id, file, &sealed).filter(|key| match &known {
                    Some(known) => key.expose().as_slice() == known,
                    None => own != Some(true),
                });
                match key.filter(|_| !is_returned.exists([id, file]).unwrap_or(true)) {
                    Some(key) => entries.push(wire::FileEntry {
                        file_id: file,
                        sealed_file_key: seal_entry(id, new_key, file, &key)?,
                    }),
                    None => broken.push(file),
                }
            }
            Ok((entries, broken))
        })
    }
}

fn none_unsafe(files: &[Id]) -> Result<()> {
    if files.is_empty() {
        return Ok(());
    }
    Err(ClientError::LocationNotRemoved {
        count: u32::try_from(files.len()).unwrap_or(u32::MAX),
    })
}

/// For an entry this device has made itself.
pub(crate) fn store_entry(
    t: &rusqlite::Connection,
    album: Id,
    key_revision: i64,
    file: Id,
    sealed_file_key: &[u8],
) -> Result<()> {
    // With another key by now the server's entry is a different one and comes with a sync.
    t.prepare_cached(
        "INSERT INTO entries (album_id, file_id, sealed_file_key, added_at, usable)
         SELECT ?1, ?2, ?3, ?4, 1 FROM albums WHERE id = ?1 AND key_revision = ?5
         ON CONFLICT (album_id, file_id) DO UPDATE SET sealed_file_key = excluded.sealed_file_key,
             usable = 1, is_old = 0",
    )?
    .execute(params![
        album,
        file,
        sealed_file_key,
        now_ms(),
        key_revision
    ])?;
    // Added again on purpose.
    t.prepare_cached("DELETE FROM returned_entries WHERE album_id = ? AND file_id = ?")?
        .execute([album, file])?;
    Ok(())
}

/// The server refuses more.
const MAX_ENTRIES: u32 = 100_000;

pub(crate) fn note_full(t: &rusqlite::Connection, album: Id) -> Result<()> {
    t.prepare_cached("INSERT OR REPLACE INTO full_albums VALUES (?, ?)")?
        .execute(params![album, now_ms()])?;
    Ok(())
}

fn has_room(t: &rusqlite::Connection, album: Id) -> Result<()> {
    t.prepare_cached("DELETE FROM full_albums WHERE album_id = ?")?
        .execute([album])?;
    Ok(())
}

fn is_full(c: &rusqlite::Connection, album: Id) -> Result<bool> {
    Ok(
        c.prepare_cached("SELECT 1 FROM full_albums WHERE album_id = ?")?
            .exists([album])?,
    )
}

pub(crate) fn parse_ids(ids: &[String]) -> Result<Vec<Id>> {
    let mut parsed = ids
        .iter()
        .map(|id| Id::parse(id))
        .collect::<Result<Vec<_>>>()?;
    parsed.sort();
    parsed.dedup();
    Ok(parsed)
}
