//! Links as their owner manages them, and the inbox for uploads by guests.
use axum::{
    Json as Reply,
    extract::State,
    http::{HeaderMap, StatusCode},
    response::Response,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::types::Json as Column;

use super::{
    albums::check_key,
    files::{self, AlbumEntry, FileParts, NewBlob, serve},
    public::place,
    uploads::{self, Finished},
};
use crate::{
    account::PasswordParams,
    auth::Session,
    error::{Error, Result},
    state::App,
    store::upload_path,
    sync::Write,
    types::{BlobKind, Bytes32, Id, Json, Path, Query, SealedKey, SealedMetadata, now, sha256},
};

pub const DEFAULT_UPLOAD_LIMIT: i32 = 200;
const MAX_LINKS: i64 = 1000;
const MAX_UPLOAD_LIMIT: i32 = 10_000;

#[derive(Deserialize)]
pub struct PutLink {
    album_id: Id,
    key_revision: Option<i64>,
    sealed_label: SealedKey,
    sealed_secret: SealedKey,
    sealed_album_key: SealedKey,
    password: Option<PasswordParams>,
    access_key: Bytes32,
    expires_at: Option<i64>,
    allow_upload: bool,
    upload_limit: Option<i32>,
}

pub async fn put(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<PutLink>,
) -> Result<StatusCode> {
    if let Some(password) = &body.password {
        password.check()?;
    }
    if body
        .upload_limit
        .is_some_and(|limit| !(1..=MAX_UPLOAD_LIMIT).contains(&limit))
    {
        return Err(Error::invalid(format!(
            "upload_limit is 1 to {MAX_UPLOAD_LIMIT} photos"
        )));
    }
    let mut write = Write::begin(&app.db).await?;
    let (album, role) = write.lock_album(body.album_id, session.account_id).await?;
    role.require_owner()?;
    if let Some(key_revision) = body.key_revision {
        check_key(&mut write, session.account_id, &album, key_revision).await?;
    }
    let others: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM links l JOIN albums a ON a.id = l.album_id
         WHERE a.owner_id = $1 AND l.id <> $2",
    )
    .bind(session.account_id)
    .bind(id)
    .fetch_one(&mut *write.tx)
    .await?;
    if others >= MAX_LINKS {
        return Err(Error::conflict("the account has too many links"));
    }
    let access_hash = sha256(&body.access_key.0);
    // Only a link in one of this account's albums is replaced.
    let done = sqlx::query(
        "INSERT INTO links (id, album_id, sealed_label, sealed_secret, sealed_album_key,
             password, access_hash, expires_at, allow_upload, upload_limit, created_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
         ON CONFLICT (id) DO UPDATE SET
             album_id = excluded.album_id, sealed_label = excluded.sealed_label,
             sealed_secret = excluded.sealed_secret,
             sealed_album_key = excluded.sealed_album_key, password = excluded.password,
             access_hash = excluded.access_hash, expires_at = excluded.expires_at,
             allow_upload = excluded.allow_upload, upload_limit = excluded.upload_limit
         WHERE EXISTS (SELECT 1 FROM albums a WHERE a.id = links.album_id AND a.owner_id = $12)",
    )
    .bind(id)
    .bind(body.album_id)
    .bind(&body.sealed_label)
    .bind(&body.sealed_secret)
    .bind(&body.sealed_album_key)
    .bind(body.password.map(Column))
    .bind(&access_hash)
    .bind(body.expires_at)
    .bind(body.allow_upload)
    .bind(body.upload_limit)
    .bind(now())
    .bind(session.account_id)
    .execute(&mut *write.tx)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    // Visitors open the link again and get the new key.
    sqlx::query("DELETE FROM link_sessions WHERE link_id = $1")
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(sqlx::FromRow)]
struct LinkRow {
    id: Id,
    album_id: Id,
    sealed_label: SealedKey,
    sealed_secret: SealedKey,
    has_password: bool,
    expires_at: Option<i64>,
    allow_upload: bool,
    upload_limit: Option<i32>,
    views: i64,
    created_at: i64,
}

pub async fn list(State(app): State<App>, session: Session) -> Result<Reply<Value>> {
    let rows: Vec<LinkRow> = sqlx::query_as(
        "SELECT l.*, l.password IS NOT NULL AS has_password
         FROM links l JOIN albums a ON a.id = l.album_id
         WHERE a.owner_id = $1 ORDER BY l.created_at",
    )
    .bind(session.account_id)
    .fetch_all(&app.db)
    .await?;
    let links: Vec<Value> = rows
        .into_iter()
        .map(|link| {
            let mut value = json!({
                "id": link.id,
                "album_id": link.album_id,
                "sealed_label": link.sealed_label,
                "sealed_secret": link.sealed_secret,
                "has_password": link.has_password,
                "allow_upload": link.allow_upload,
                "views": link.views,
                "created_at": link.created_at,
            });
            if let Some(value) = value.as_object_mut() {
                if let Some(expires_at) = link.expires_at {
                    value.insert("expires_at".into(), expires_at.into());
                }
                if let Some(limit) = link.upload_limit {
                    value.insert("upload_limit".into(), limit.into());
                }
            }
            value
        })
        .collect();
    Ok(Reply(json!({"links": links})))
}

pub async fn delete(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let mut tx = app.db.begin().await?;
    let done = sqlx::query(
        "DELETE FROM links l USING albums a
         WHERE l.id = $1 AND a.id = l.album_id AND a.owner_id = $2",
    )
    .bind(id)
    .bind(session.account_id)
    .execute(&mut *tx)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    // What guests had not sent yet no longer needs space. What they sent stays in the inbox.
    let open: Vec<Id> = sqlx::query_scalar(
        "DELETE FROM uploads WHERE account_id = $1 AND link_id = $2 AND inbox_id IS NULL
         RETURNING id",
    )
    .bind(session.account_id)
    .bind(id)
    .fetch_all(&mut *tx)
    .await?;
    tx.commit().await?;
    uploads::discard(&app, session.account_id, open);
    Ok(StatusCode::NO_CONTENT)
}

const INBOX_PAGE: usize = 500;

#[derive(Deserialize)]
pub struct InboxPage {
    after: Option<String>,
}

pub async fn inbox(
    State(app): State<App>,
    session: Session,
    Query(page): Query<InboxPage>,
) -> Result<Reply<Value>> {
    let (time, last) = page
        .after
        .as_deref()
        .map_or(Ok((i64::MIN, Id::NONE)), place)?;
    type Row = (Id, Id, Id, SealedKey, SealedMetadata, i64);
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT id, link_id, album_id, guest_key, sealed_metadata, created_at
         FROM inbox WHERE owner_id = $1 AND (created_at, id) > ($2, $3)
         ORDER BY created_at, id LIMIT 500",
    )
    .bind(session.account_id)
    .bind(time)
    .bind(last)
    .fetch_all(&app.db)
    .await?;
    let next = rows
        .last()
        .filter(|_| rows.len() == INBOX_PAGE)
        .map(|(id, .., created_at)| format!("{created_at}-{id}"));
    let blobs: Vec<(Id, String, i64)> = sqlx::query_as(
        "SELECT inbox_id, inbox_kind, size FROM uploads
         WHERE account_id = $1 AND inbox_id = ANY($2) ORDER BY inbox_kind",
    )
    .bind(session.account_id)
    .bind(rows.iter().map(|(id, ..)| *id).collect::<Vec<_>>())
    .fetch_all(&app.db)
    .await?;
    let items: Vec<Value> = rows
        .into_iter()
        .map(
            |(id, link_id, album_id, guest_key, sealed_metadata, created_at)| {
                let blobs: Vec<Value> = blobs
                    .iter()
                    .filter(|(inbox_id, ..)| *inbox_id == id)
                    .map(|(_, kind, size)| json!({"kind": kind, "size": size}))
                    .collect();
                json!({
                    "id": id,
                    "link_id": link_id,
                    "album_id": album_id,
                    "guest_key": guest_key,
                    "sealed_metadata": sealed_metadata,
                    "blobs": blobs,
                    "created_at": created_at,
                })
            },
        )
        .collect();
    let mut reply = json!({"items": items});
    if let (Some(next), Some(reply)) = (next, reply.as_object_mut()) {
        reply.insert("next".into(), next.into());
    }
    Ok(Reply(reply))
}

pub async fn inbox_blob(
    State(app): State<App>,
    session: Session,
    Path((id, kind)): Path<(Id, BlobKind)>,
    headers: HeaderMap,
) -> Result<Response> {
    let (upload, size): (Id, i64) = sqlx::query_as(
        "SELECT id, size FROM uploads
         WHERE account_id = $1 AND inbox_id = $2 AND inbox_kind = $3",
    )
    .bind(session.account_id)
    .bind(id)
    .bind(kind.name())
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::NotFound)?;
    let path = upload_path(session.account_id, upload);
    let slots = vec![app.download_slots.slot(session.account_id)];
    serve(&app, &path, upload, size, &headers, slots).await
}

#[derive(Deserialize)]
pub struct Accept {
    content_id: Bytes32,
    sealed_key: SealedKey,
    sealed_metadata: SealedMetadata,
    #[serde(default)]
    album_entries: Vec<AlbumEntry>,
    /// Smaller versions the guest's browser could not make.
    #[serde(default)]
    blobs: Vec<NewBlob>,
}

pub async fn accept(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<Accept>,
) -> Result<Reply<files::SavedFile>> {
    let owner = session.account_id;
    let mut write = Write::begin(&app.db).await?;
    files::lock_albums(&mut write, owner, &body.album_entries).await?;
    let rows: Vec<(Id, i64, BlobKind)> = sqlx::query_as(
        "SELECT id, size, inbox_kind FROM uploads
         WHERE account_id = $1 AND inbox_id = $2 ORDER BY id FOR UPDATE",
    )
    .bind(owner)
    .bind(id)
    .fetch_all(&mut *write.tx)
    .await?;
    if rows.is_empty() {
        drop(write);
        let extra: Vec<Id> = body.blobs.iter().map(|blob| blob.upload_id).collect();
        return files::existing(&app, owner, id, &extra)
            .await?
            .map(|file| Reply(file.into()))
            .ok_or(Error::NotFound);
    }
    let waiting = rows.iter().map(|(_, size, _)| size).sum();
    let mut blobs: Vec<(BlobKind, Finished)> = rows
        .into_iter()
        .map(|(upload, size, kind)| (kind, Finished::new(owner, upload, size)))
        .collect();
    let mut extra: Vec<Id> = body.blobs.iter().map(|blob| blob.upload_id).collect();
    extra.sort_unstable();
    for upload in uploads::take_finished(&mut write.tx, owner, None, &extra).await? {
        let kind = body
            .blobs
            .iter()
            .find(|blob| blob.upload_id == upload.id)
            .map(|blob| blob.kind)
            .ok_or(Error::NotFound)?;
        if blobs.iter().any(|(other, _)| *other == kind) {
            return Err(Error::invalid("the guest already sent this kind of blob"));
        }
        blobs.push((kind, upload));
    }
    let used: Vec<Id> = blobs.iter().map(|(_, upload)| upload.id).collect();
    let parts = FileParts {
        content_id: body.content_id,
        sealed_key: body.sealed_key,
        sealed_metadata: body.sealed_metadata,
        album_entries: body.album_entries,
    };
    remove(&mut write, owner, id, &used, waiting).await?;
    let file = files::add_file(&app, &mut write, owner, id, parts, blobs).await?;
    write.commit().await?;
    uploads::discard(&app, owner, used);
    Ok(Reply(file))
}

/// `bytes` is what the item in the inbox took up.
async fn remove(write: &mut Write, owner: Id, id: Id, uploads: &[Id], bytes: i64) -> Result<()> {
    write.charge(owner, -bytes);
    sqlx::query("DELETE FROM uploads WHERE id = ANY($1)")
        .bind(uploads)
        .execute(&mut *write.tx)
        .await?;
    sqlx::query("DELETE FROM inbox WHERE owner_id = $1 AND id = $2")
        .bind(owner)
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    Ok(())
}

pub async fn reject(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let owner = session.account_id;
    let mut write = Write::begin(&app.db).await?;
    // The item and not its uploads decide, or one without any could never go away.
    let found = sqlx::query("SELECT 1 FROM inbox WHERE owner_id = $1 AND id = $2 FOR UPDATE")
        .bind(owner)
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    if found.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    let rows: Vec<(Id, i64)> = sqlx::query_as(
        "SELECT id, size FROM uploads WHERE account_id = $1 AND inbox_id = $2 ORDER BY id FOR UPDATE",
    )
    .bind(owner)
    .bind(id)
    .fetch_all(&mut *write.tx)
    .await?;
    let bytes = rows.iter().map(|(_, size)| size).sum();
    let used: Vec<Id> = rows.into_iter().map(|(id, _)| id).collect();
    remove(&mut write, owner, id, &used, bytes).await?;
    write.commit().await?;
    uploads::discard(&app, owner, used);
    Ok(StatusCode::NO_CONTENT)
}
