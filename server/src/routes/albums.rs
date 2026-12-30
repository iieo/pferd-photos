use std::collections::{BTreeMap, BTreeSet};

use axum::{Json as Reply, extract::State, http::StatusCode};
use serde::Deserialize;
use serde_json::{Value, json};

use super::files::{add_entries, check_file_key};
use crate::{
    auth::Session,
    error::{Error, Result},
    limits, mirror,
    repair::{self, Target},
    state::App,
    store::{self, EntryFile, EntryKey},
    sync::{AlbumRow, Change, Object, Role, Write, album_accounts, album_sidecar, view},
    types::{
        Id, IdentityBytes, Json, Path, Query, SealedKey, SealedMetadata, check_list, check_unique,
        email, now,
    },
};

const MAX_ALBUMS: i64 = 5000;
const MAX_MEMBERS: i64 = 200;
pub const MAX_REKEY_ENTRIES: usize = 150_000;

#[derive(Deserialize)]
pub struct PutAlbum {
    sealed_key: SealedKey,
    sealed_metadata: SealedMetadata,
    revision: Option<i64>,
}

async fn current(write: &mut Write, account: Id, album: Id) -> Result<Change> {
    view(&mut write.tx, account, &[Object::Album(album)])
        .await?
        .into_iter()
        .next()
        .ok_or(Error::NotFound)
}

async fn outdated(write: &mut Write, account: Id, album: Id) -> Result<Error> {
    let current = current(write, account, album).await?;
    Ok(Error::Conflict(
        "the album was changed on another device",
        json!({"current": current}),
    ))
}

pub async fn put(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<PutAlbum>,
) -> Result<Reply<Value>> {
    let owner = session.account_id;
    let mut write = Write::begin(&app.db).await?;
    let mut album = AlbumRow {
        id,
        owner_id: owner,
        revision: 1,
        key_id: Id::random()?,
        key_revision: 1,
        sealed_key: body.sealed_key,
        sealed_metadata: body.sealed_metadata,
        created_at: now(),
    };
    let created = body.revision.is_none()
        && sqlx::query(
            "INSERT INTO albums
             (id, owner_id, revision, key_id, key_revision, sealed_key, sealed_metadata, created_at)
             VALUES ($1, $2, $3, $4, $8, $5, $6, $7) ON CONFLICT DO NOTHING",
        )
        .bind(id)
        .bind(owner)
        .bind(album.revision)
        .bind(album.key_id)
        .bind(&album.sealed_key)
        .bind(&album.sealed_metadata)
        .bind(album.created_at)
        .bind(album.key_revision)
        .execute(&mut *write.tx)
        .await?
        .rows_affected()
            == 1;
    if created {
        let albums: i64 = sqlx::query_scalar("SELECT count(*) FROM albums WHERE owner_id = $1")
            .bind(owner)
            .fetch_one(&mut *write.tx)
            .await?;
        if albums > MAX_ALBUMS {
            return Err(Error::conflict("the account has too many albums"));
        }
    } else {
        let (row, role) = write.lock_album(id, owner).await?;
        role.require_owner()?;
        let same =
            row.sealed_key == album.sealed_key && row.sealed_metadata == album.sealed_metadata;
        if same
            && body
                .revision
                .is_none_or(|revision| row.revision == revision + 1)
        {
            return Ok(Reply(revisions(&row)));
        }
        if body.revision != Some(row.revision) {
            return Err(outdated(&mut write, owner, id).await?);
        }
        album = AlbumRow {
            revision: row.revision + 1,
            sealed_key: album.sealed_key,
            sealed_metadata: album.sealed_metadata,
            ..row
        };
        sqlx::query(
            "UPDATE albums SET revision = $2, sealed_key = $3, sealed_metadata = $4 WHERE id = $1",
        )
        .bind(id)
        .bind(album.revision)
        .bind(&album.sealed_key)
        .bind(&album.sealed_metadata)
        .execute(&mut *write.tx)
        .await?;
    }
    save(&app, &mut write, &album).await?;
    write.touch_album(id, &[Object::Album(id)]).await?;
    write.commit().await?;
    Ok(Reply(revisions(&album)))
}

const fn target(album: &AlbumRow) -> Target {
    Target::Album {
        owner: album.owner_id,
        album: album.id,
    }
}

fn revisions(album: &AlbumRow) -> Value {
    json!({"revision": album.revision, "key_revision": album.key_revision})
}

/// Refuses anything that was sealed with or for an album key that has been replaced since.
/// Needs the album to be locked.
pub async fn check_key(
    write: &mut Write,
    account: Id,
    album: &AlbumRow,
    key_revision: i64,
) -> Result<()> {
    if album.key_revision == key_revision {
        return Ok(());
    }
    let current = current(write, account, album.id).await?;
    Err(Error::Conflict(
        "the album has a new key",
        json!({"current": current}),
    ))
}

async fn save(app: &App, write: &mut Write, album: &AlbumRow) -> Result<()> {
    write.prepare(app, [target(album)]).await?;
    let sidecar = album_sidecar(&mut write.tx, album).await?;
    app.store
        .put_json(&store::album_path(album.owner_id, album.id), &sidecar)
        .await
}

pub async fn delete(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = match write.lock_album(id, session.account_id).await {
        Err(Error::NotFound) if was_mine(&mut write, session.account_id, id).await? => {
            return Ok(StatusCode::NO_CONTENT);
        }
        other => other?,
    };
    role.require_owner()?;
    let accounts = album_accounts(&mut write.tx, id).await?;
    write.touch_whole_album(id, &accounts).await?;
    let bytes: i64 = sqlx::query_scalar(
        "SELECT COALESCE(sum(octet_length(sealed)), 0)::bigint FROM records WHERE album_id = $1",
    )
    .bind(id)
    .fetch_one(&mut *write.tx)
    .await?;
    write.charge(album.owner_id, -bytes);
    let target = target(&album);
    write.prepare_removal(&app, [target]).await?;
    sqlx::query("DELETE FROM albums WHERE id = $1")
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    write.commit().await?;
    tokio::spawn(async move { repair::run(&app, &[target]).await });
    Ok(StatusCode::NO_CONTENT)
}

/// Repeating a delete is fine. Only this account's own history is consulted.
async fn was_mine(write: &mut Write, account: Id, album: Id) -> Result<bool> {
    Ok(sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM changes WHERE account_id = $1 AND kind = 1 AND a = $2)
            AND NOT EXISTS (SELECT 1 FROM albums WHERE id = $2)",
    )
    .bind(account)
    .bind(album)
    .fetch_one(&mut *write.tx)
    .await?)
}

#[derive(Deserialize)]
pub struct NewEntry {
    file_id: Id,
    sealed_file_key: SealedKey,
}

#[derive(Deserialize)]
pub struct NewEntries {
    key_revision: i64,
    entries: Vec<NewEntry>,
}

pub async fn add(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<NewEntries>,
) -> Result<StatusCode> {
    check_list(body.entries.len())?;
    check_unique(body.entries.iter().map(|entry| entry.file_id))?;
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = write.lock_album(id, session.account_id).await?;
    role.require_contributor()?;
    check_key(&mut write, session.account_id, &album, body.key_revision).await?;
    let entries: Vec<(Id, SealedKey)> = body
        .entries
        .into_iter()
        .map(|entry| (entry.file_id, entry.sealed_file_key))
        .collect();
    let own = sqlx::query(
        "SELECT id FROM files WHERE id = ANY($1) AND owner_id = $2 ORDER BY id FOR SHARE",
    )
    .bind(entries.iter().map(|(file, _)| *file).collect::<Vec<_>>())
    .bind(session.account_id)
    .execute(&mut *write.tx)
    .await?;
    if usize::try_from(own.rows_affected()).ok() != Some(entries.len()) {
        return Err(Error::NotFound);
    }
    write.prepare(&app, [target(&album)]).await?;
    if !add_entries(&app, &mut write, id, &entries).await? {
        return Err(Error::Conflict(
            "the album has too many photos",
            json!({"reason": "album_full"}),
        ));
    }
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct FileIds {
    file_ids: Vec<Id>,
}

pub async fn remove(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<FileIds>,
) -> Result<StatusCode> {
    check_list(body.file_ids.len())?;
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = write.lock_album(id, session.account_id).await?;
    let entries: Vec<(Id, Id)> = sqlx::query_as(
        "SELECT e.file_id, f.owner_id FROM album_entries e JOIN files f ON f.id = e.file_id
         WHERE e.album_id = $1 AND e.file_id = ANY($2)",
    )
    .bind(id)
    .bind(&body.file_ids)
    .fetch_all(&mut *write.tx)
    .await?;
    if role != Role::Owner
        && entries
            .iter()
            .any(|(_, owner)| *owner != session.account_id)
    {
        return Err(Error::Forbidden);
    }
    let files: Vec<Id> = entries.into_iter().map(|(file, _)| file).collect();
    remove_entries(&app, &mut write, &album, &files).await?;
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn remove_entries(
    app: &App,
    write: &mut Write,
    album: &AlbumRow,
    files: &[Id],
) -> Result<()> {
    let paths: Vec<String> = files
        .iter()
        .map(|file| store::entry_path(album.owner_id, album.id, *file))
        .collect();
    write.prepare(app, [target(album)]).await?;
    mirror::delete(app, &paths).await?;
    sqlx::query("DELETE FROM album_entries WHERE album_id = $1 AND file_id = ANY($2)")
        .bind(album.id)
        .bind(files)
        .execute(&mut *write.tx)
        .await?;
    let objects: Vec<Object> = files
        .iter()
        .flat_map(|file| {
            [
                Object::Entry {
                    album: album.id,
                    file: *file,
                },
                Object::File(*file),
            ]
        })
        .collect();
    write.touch_album(album.id, &objects).await
}

#[derive(Deserialize)]
pub struct Lookup {
    email: String,
}

pub async fn lookup(
    State(app): State<App>,
    session: Session,
    Json(body): Json<Lookup>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::LOOKUP, session.account_id)?;
    let email = email(&body.email)?;
    let (account_id, public_identity): (Id, IdentityBytes) =
        sqlx::query_as("SELECT id, public_identity FROM accounts WHERE email = $1")
            .bind(email)
            .fetch_optional(&app.db)
            .await?
            .ok_or(Error::NotFound)?;
    Ok(Reply(
        json!({"account_id": account_id, "public_identity": public_identity}),
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemberRole {
    Viewer,
    Contributor,
}

impl MemberRole {
    const fn name(&self) -> &'static str {
        match self {
            Self::Viewer => "viewer",
            Self::Contributor => "contributor",
        }
    }
}

#[derive(Deserialize)]
pub struct PutMember {
    key_revision: i64,
    role: MemberRole,
    shared_key: SealedKey,
}

pub async fn put_member(
    State(app): State<App>,
    session: Session,
    Path((id, member)): Path<(Id, Id)>,
    Json(body): Json<PutMember>,
) -> Result<StatusCode> {
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = write.lock_album(id, session.account_id).await?;
    role.require_owner()?;
    check_key(&mut write, session.account_id, &album, body.key_revision).await?;
    if member == album.owner_id {
        return Err(Error::invalid("the owner is always part of the album"));
    }
    let (exists, known, members): (bool, bool, i64) = sqlx::query_as(
        "SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $2 AND email IS NOT NULL),
                EXISTS (SELECT 1 FROM album_members WHERE album_id = $1 AND account_id = $2),
                (SELECT count(*) FROM album_members WHERE album_id = $1)",
    )
    .bind(id)
    .bind(member)
    .fetch_one(&mut *write.tx)
    .await?;
    if !exists && !known {
        return Err(Error::NotFound);
    }
    if !known && members >= MAX_MEMBERS {
        return Err(Error::conflict("the album has too many members"));
    }
    sqlx::query(
        "INSERT INTO album_members (album_id, account_id, role, shared_key)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (album_id, account_id) DO UPDATE
         SET role = excluded.role, shared_key = excluded.shared_key",
    )
    .bind(id)
    .bind(member)
    .bind(body.role.name())
    .bind(body.shared_key)
    .execute(&mut *write.tx)
    .await?;
    save(&app, &mut write, &album).await?;
    write.touch_album(id, &[Object::Album(id)]).await?;
    if !known {
        write.touch_whole_album(id, &[member]).await?;
    }
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct Leaving {
    /// Also what they wrote. Works after they have left as well.
    #[serde(default)]
    records: bool,
}

/// The photos of whoever leaves go with them. Nobody else could remove them on their behalf.
pub async fn remove_member(
    State(app): State<App>,
    session: Session,
    Path((id, member)): Path<(Id, Id)>,
    Query(leaving): Query<Leaving>,
) -> Result<StatusCode> {
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = match write.lock_album(id, session.account_id).await {
        Err(Error::NotFound)
            if member == session.account_id
                && was_mine(&mut write, session.account_id, id).await? =>
        {
            return Ok(StatusCode::NO_CONTENT);
        }
        other => other?,
    };
    if member != session.account_id {
        role.require_owner()?;
    }
    if member == album.owner_id {
        return Err(Error::invalid("the owner is always part of the album"));
    }
    if leaving.records {
        remove_records(&app, &mut write, &album, member).await?;
    }
    let accounts = album_accounts(&mut write.tx, id).await?;
    if !accounts.contains(&member) {
        write.commit().await?;
        return Ok(StatusCode::NO_CONTENT);
    }
    write.touch_whole_album(id, &[member]).await?;
    let files: Vec<Id> = sqlx::query_scalar(
        "SELECT e.file_id FROM album_entries e JOIN files f ON f.id = e.file_id
         WHERE e.album_id = $1 AND f.owner_id = $2",
    )
    .bind(id)
    .bind(member)
    .fetch_all(&mut *write.tx)
    .await?;
    remove_entries(&app, &mut write, &album, &files).await?;
    sqlx::query("DELETE FROM album_members WHERE album_id = $1 AND account_id = $2")
        .bind(id)
        .bind(member)
        .execute(&mut *write.tx)
        .await?;
    save(&app, &mut write, &album).await?;
    write.touch_album(id, &[Object::Album(id)]).await?;
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn remove_records(app: &App, write: &mut Write, album: &AlbumRow, author: Id) -> Result<()> {
    let gone: Vec<(Id, i64)> = sqlx::query_as(
        "SELECT id, octet_length(sealed)::bigint FROM records
         WHERE album_id = $1 AND author_id = $2 AND sealed IS NOT NULL ORDER BY id FOR UPDATE",
    )
    .bind(album.id)
    .bind(author)
    .fetch_all(&mut *write.tx)
    .await?;
    if gone.is_empty() {
        return Ok(());
    }
    write.prepare(app, [target(album)]).await?;
    let paths: Vec<String> = gone
        .iter()
        .map(|(record, _)| store::album_record_path(album.owner_id, album.id, *record))
        .collect();
    mirror::delete(app, &paths).await?;
    sqlx::query(
        "UPDATE records SET sealed = NULL, revision = revision + 1
         WHERE album_id = $1 AND author_id = $2 AND sealed IS NOT NULL",
    )
    .bind(album.id)
    .bind(author)
    .execute(&mut *write.tx)
    .await?;
    write.charge(
        album.owner_id,
        -gone.iter().map(|(_, size)| size).sum::<i64>(),
    );
    let objects: Vec<Object> = gone
        .into_iter()
        .map(|(record, _)| Object::AlbumRecord {
            album: album.id,
            record,
        })
        .collect();
    write.touch_album(album.id, &objects).await
}

#[derive(Deserialize)]
pub struct RekeyMember {
    account_id: Id,
    shared_key: SealedKey,
}

#[derive(Deserialize)]
pub struct Rekey {
    revision: i64,
    sealed_key: SealedKey,
    sealed_metadata: SealedMetadata,
    members: Vec<RekeyMember>,
    entries: Vec<NewEntry>,
}

/// Replaces the album key everywhere or not at all. In storage, entries first get the new
/// key next to the old one. Writing `album.json` then switches all of them at once.
pub async fn rekey(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<Rekey>,
) -> Result<Reply<Value>> {
    if body.entries.len() > MAX_REKEY_ENTRIES {
        return Err(Error::invalid("the album is too large"));
    }
    for entry in &body.entries {
        check_file_key(&entry.sealed_file_key)?;
    }
    let mut write = Write::begin(&app.db).await?;
    let (row, role) = write.lock_album(id, session.account_id).await?;
    role.require_owner()?;
    if row.revision == body.revision + 1 && row.sealed_key == body.sealed_key {
        return Ok(Reply(revisions(&row)));
    }
    let members: Vec<Id> =
        sqlx::query_scalar("SELECT account_id FROM album_members WHERE album_id = $1")
            .bind(id)
            .fetch_all(&mut *write.tx)
            .await?;
    // Only what the owner can see. The files that others have in their trash keep the old key.
    // The lock on the album keeps the trash, new entries and new members out until the end.
    let entries: BTreeMap<Id, (SealedKey, i64)> = sqlx::query_as::<_, (Id, SealedKey, i64)>(
        "SELECT e.file_id, e.sealed_file_key, e.added_at
         FROM album_entries e JOIN files f ON f.id = e.file_id
         WHERE e.album_id = $1 AND (f.trashed_at IS NULL OR f.owner_id = $2)",
    )
    .bind(id)
    .bind(session.account_id)
    .fetch_all(&mut *write.tx)
    .await?
    .into_iter()
    .map(|(file, key, added_at)| (file, (key, added_at)))
    .collect();
    check_unique(body.members.iter().map(|member| member.account_id))?;
    check_unique(body.entries.iter().map(|entry| entry.file_id))?;
    let complete = members.iter().copied().collect::<BTreeSet<_>>()
        == body
            .members
            .iter()
            .map(|member| member.account_id)
            .collect()
        && entries.keys().copied().collect::<BTreeSet<_>>()
            == body.entries.iter().map(|entry| entry.file_id).collect();
    if row.revision != body.revision || !complete {
        return Err(outdated(&mut write, session.account_id, id).await?);
    }
    let old_key = row.key_id;
    let album = AlbumRow {
        revision: row.revision + 1,
        key_id: Id::random()?,
        key_revision: row.revision + 1,
        sealed_key: body.sealed_key,
        sealed_metadata: body.sealed_metadata,
        ..row
    };
    let mut files = Vec::with_capacity(body.entries.len());
    for entry in &body.entries {
        let Some((old_sealed, added_at)) = entries.get(&entry.file_id) else {
            continue;
        };
        files.push((
            store::entry_path(album.owner_id, id, entry.file_id),
            EntryFile {
                v: 1,
                file_id: entry.file_id,
                added_at: *added_at,
                keys: vec![
                    EntryKey {
                        key_id: album.key_id,
                        sealed_file_key: entry.sealed_file_key.clone(),
                    },
                    EntryKey {
                        key_id: old_key,
                        sealed_file_key: old_sealed.clone(),
                    },
                ],
            },
        ));
    }
    sqlx::query(
        "UPDATE albums SET revision = $2, key_revision = $2, key_id = $3, sealed_key = $4, sealed_metadata = $5
         WHERE id = $1",
    )
    .bind(id)
    .bind(album.revision)
    .bind(album.key_id)
    .bind(&album.sealed_key)
    .bind(&album.sealed_metadata)
    .execute(&mut *write.tx)
    .await?;
    let (ids, keys): (Vec<Id>, Vec<Vec<u8>>) = body
        .members
        .into_iter()
        .map(|member| (member.account_id, member.shared_key.0))
        .unzip();
    sqlx::query(
        "UPDATE album_members m SET shared_key = t.key
         FROM UNNEST($2::bytea[], $3::bytea[]) AS t (id, key)
         WHERE m.album_id = $1 AND m.account_id = t.id",
    )
    .bind(id)
    .bind(ids)
    .bind(keys)
    .execute(&mut *write.tx)
    .await?;
    let (ids, keys): (Vec<Id>, Vec<Vec<u8>>) = body
        .entries
        .into_iter()
        .map(|entry| (entry.file_id, entry.sealed_file_key.0))
        .unzip();
    sqlx::query(
        "UPDATE album_entries e SET sealed_file_key = t.key
         FROM UNNEST($2::bytea[], $3::bytea[]) AS t (id, key)
         WHERE e.album_id = $1 AND e.file_id = t.id",
    )
    .bind(id)
    .bind(&ids)
    .bind(keys)
    .execute(&mut *write.tx)
    .await?;
    // Televisions still hold the old key.
    sqlx::query("DELETE FROM tv_sessions WHERE album_id = $1")
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    write.prepare(&app, [target(&album)]).await?;
    app.store.put_all(&files).await?;
    save(&app, &mut write, &album).await?;
    let mut objects = vec![Object::Album(id)];
    objects.extend(
        ids.into_iter()
            .map(|file| Object::Entry { album: id, file }),
    );
    write.touch_album(id, &objects).await?;
    write.commit().await?;
    Ok(Reply(revisions(&album)))
}
