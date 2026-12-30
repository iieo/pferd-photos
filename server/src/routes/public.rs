//! What visitors with a link and televisions can reach.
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
    files::{NewBlob, check_blobs, serve},
    links::DEFAULT_UPLOAD_LIMIT,
    uploads,
};
use crate::{
    account::PasswordParams,
    auth::Guest,
    error::{Error, Result, Scope},
    limits::{self, ClientIp},
    state::App,
    store,
    sync::{BlobView, blobs_of},
    types::{
        BlobKind, Bytes32, HOUR, Id, IdentityBytes, Json, Path, Query, SealedKey, SealedMetadata,
        new_token, now, sha256,
    },
};

pub async fn info(
    State(app): State<App>,
    ip: ClientIp,
    Path(id): Path<Id>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::LINK_INFO_IP, ip)?;
    let password: Option<Column<PasswordParams>> = sqlx::query_scalar(
        "SELECT password FROM links WHERE id = $1 AND (expires_at IS NULL OR expires_at > $2)",
    )
    .bind(id)
    .bind(now())
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::NotFound)?;
    let mut reply = json!({"requires_access": true});
    if let (Some(Column(password)), Some(reply)) = (password, reply.as_object_mut()) {
        reply.insert("password".into(), json!(password));
    }
    Ok(Reply(reply))
}

#[derive(Deserialize)]
pub struct Open {
    access_key: Bytes32,
}

#[derive(sqlx::FromRow)]
struct OpenRow {
    access_hash: Vec<u8>,
    album_id: Id,
    sealed_album_key: SealedKey,
    allow_upload: bool,
    items_left: i32,
    bytes_used: i64,
    public_identity: IdentityBytes,
}

pub async fn open(
    State(app): State<App>,
    ip: ClientIp,
    Path(id): Path<Id>,
    Json(body): Json<Open>,
) -> Result<Reply<Value>> {
    use subtle::ConstantTimeEq;
    // Only by where the visitor comes from. A limit for the link itself would let anyone who
    // has seen its ID keep all others out.
    let attempt = [
        (limits::LINK_OPEN_IP, ip.to_string()),
        (limits::LINK_OPEN_NETWORK, format!("{} {id}", ip.network())),
    ];
    for (rule, key) in &attempt {
        app.limits.check(*rule, key)?;
    }
    let link: OpenRow = sqlx::query_as(
        "SELECT l.access_hash, l.album_id, l.sealed_album_key, l.allow_upload, o.public_identity,
                GREATEST(COALESCE(l.upload_limit, $3) - l.uploads_used, 0) AS items_left,
                (SELECT COALESCE(sum(size), 0)::bigint FROM uploads
                 WHERE link_id = l.id) AS bytes_used
         FROM links l JOIN albums a ON a.id = l.album_id JOIN accounts o ON o.id = a.owner_id
         WHERE l.id = $1 AND (l.expires_at IS NULL OR l.expires_at > $2)",
    )
    .bind(id)
    .bind(now())
    .bind(DEFAULT_UPLOAD_LIMIT)
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::NotFound)?;
    if !bool::from(sha256(&body.access_key.0).ct_eq(&link.access_hash)) {
        return Err(Error::Forbidden);
    }
    for (rule, key) in &attempt {
        app.limits.give_back(*rule, key);
    }
    let (token, hash) = new_token()?;
    let mut tx = app.db.begin().await?;
    sqlx::query("UPDATE links SET views = views + 1 WHERE id = $1")
        .bind(id)
        .execute(&mut *tx)
        .await?;
    sqlx::query("INSERT INTO link_sessions (token_hash, link_id, expires_at) VALUES ($1, $2, $3)")
        .bind(hash)
        .bind(id)
        .bind(now() + HOUR)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    // Only the limits of the link. How much space the owner has left is not for visitors.
    let upload = link.allow_upload.then(|| {
        let bytes_left = (app.config.max_guest_bytes - link.bytes_used).max(0);
        json!({
            "items_left": link.items_left,
            "bytes_left": bytes_left,
            "max_file_bytes": app.config.max_file_bytes,
        })
    });
    let mut reply = json!({
        "token": token,
        "album_id": link.album_id,
        "sealed_album_key": link.sealed_album_key,
        "allow_upload": link.allow_upload,
        "owner_public_identity": link.public_identity,
    });
    if let (Some(upload), Some(reply)) = (upload, reply.as_object_mut()) {
        reply.insert("upload".into(), upload);
    }
    Ok(Reply(reply))
}

/// Where a page ended: a time and an ID.
pub fn place(after: &str) -> Result<(i64, Id)> {
    after
        .split_once('-')
        .and_then(|(time, id)| Some((time.parse().ok()?, id.parse().ok()?)))
        .ok_or_else(|| Error::invalid("after comes from next of the previous page"))
}

#[derive(Deserialize)]
pub struct Page {
    after: Option<String>,
}

const PAGE: i64 = 500;
/// A page ends early where its descriptions get larger than this.
const PAGE_BYTES: i64 = 4 << 20;

pub async fn album(
    State(app): State<App>,
    guest: Guest,
    Query(page): Query<Page>,
) -> Result<Reply<Value>> {
    let (time, file) = match page.after.as_deref() {
        None => (0, Id::NONE),
        Some(after) => place(after)?,
    };
    let mut db = app.db.acquire().await?;
    let sealed_metadata: SealedMetadata =
        sqlx::query_scalar("SELECT sealed_metadata FROM albums WHERE id = $1")
            .bind(guest.album_id)
            .fetch_optional(&mut *db)
            .await?
            .ok_or(Error::NotFound)?;
    let rows: Vec<(Id, SealedKey, SealedMetadata, i64, bool)> = sqlx::query_as(
        "SELECT file_id, sealed_file_key, sealed_metadata, added_at,
                count(*) OVER () < found OR found = $4
         FROM (
             SELECT *, count(*) OVER () AS found,
                    sum(octet_length(sealed_metadata) + octet_length(sealed_file_key))
                        OVER (ORDER BY added_at, file_id ROWS UNBOUNDED PRECEDING)
                    - octet_length(sealed_metadata) - octet_length(sealed_file_key) AS before
             FROM (
                 SELECT e.file_id, e.sealed_file_key, f.sealed_metadata, e.added_at
                 FROM album_entries e JOIN files f ON f.id = e.file_id AND f.trashed_at IS NULL
                 WHERE e.album_id = $1 AND (e.added_at, e.file_id) > ($2, $3)
                 ORDER BY e.added_at, e.file_id LIMIT $4
             ) AS page
         ) AS sized
         WHERE before < $5 ORDER BY added_at, file_id",
    )
    .bind(guest.album_id)
    .bind(time)
    .bind(file)
    .bind(PAGE)
    .bind(PAGE_BYTES)
    .fetch_all(&mut *db)
    .await?;
    let next = rows
        .last()
        .filter(|(.., more)| *more)
        .map(|(file, _, _, added_at, _)| format!("{added_at}-{file}"));
    let ids: Vec<Id> = rows.iter().map(|(file, ..)| *file).collect();
    let mut blobs = blobs_of(&mut db, &ids).await?;
    let entries: Vec<Value> = rows
        .into_iter()
        .map(|(file_id, sealed_file_key, sealed_metadata, ..)| {
            let blobs: Vec<BlobView> = blobs
                .remove(&file_id)
                .unwrap_or_default()
                .into_iter()
                .map(BlobView::from)
                .collect();
            json!({
                "file_id": file_id,
                "sealed_file_key": sealed_file_key,
                "sealed_metadata": sealed_metadata,
                "blobs": blobs,
            })
        })
        .collect();
    let mut reply = json!({"sealed_metadata": sealed_metadata, "entries": entries});
    if let (Some(next), Some(reply)) = (next, reply.as_object_mut()) {
        reply.insert("next".into(), next.into());
    }
    Ok(Reply(reply))
}

pub async fn blob(
    State(app): State<App>,
    guest: Guest,
    client: ClientIp,
    Path((id, kind)): Path<(Id, BlobKind)>,
    headers: HeaderMap,
) -> Result<Response> {
    let (owner, blob, size): (Id, Id, i64) = sqlx::query_as(
        "SELECT f.owner_id, b.blob_id, b.size
         FROM album_entries e
         JOIN files f ON f.id = e.file_id AND f.trashed_at IS NULL
         JOIN blobs b ON b.file_id = f.id AND b.kind = $3
         WHERE e.album_id = $1 AND e.file_id = $2",
    )
    .bind(guest.album_id)
    .bind(id)
    .bind(kind)
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::NotFound)?;
    let path = store::blob_path(owner, id, kind, blob);
    let link = guest.link_id.unwrap_or(guest.album_id);
    let slots = vec![
        app.guest_download_slots.slot(format!("{link} {client}")),
        app.link_download_slots.slot(link),
    ];
    serve(&app, &path, blob, size, &headers, slots)
        .await
        // Without an account it is always the address, see docs/schnittstelle.md.
        .map_err(|error| error.scoped(Scope::Address))
}

#[derive(Deserialize)]
pub struct NewInboxItem {
    id: Id,
    guest_key: SealedKey,
    sealed_metadata: SealedMetadata,
    blobs: Vec<NewBlob>,
}

/// The ID becomes the file ID later. Whether it collides with an existing file is only
/// checked then, so guests cannot use this to ask about files.
pub async fn send(
    State(app): State<App>,
    guest: Guest,
    Json(body): Json<NewInboxItem>,
) -> Result<StatusCode> {
    let link = guest
        .link_id
        .filter(|_| guest.allow_upload)
        .ok_or(Error::Forbidden)?;
    check_blobs(&body.blobs)?;
    let mut ids: Vec<Id> = body.blobs.iter().map(|blob| blob.upload_id).collect();
    ids.sort_unstable();
    let mut tx = app.db.begin().await?;
    let (used, limit): (i32, Option<i32>) = sqlx::query_as(
        "SELECT uploads_used, upload_limit FROM links WHERE id = $1 FOR NO KEY UPDATE",
    )
    .bind(link)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(Error::NotFound)?;
    let sent_before: Vec<Id> = sqlx::query_scalar(
        "SELECT id FROM uploads
         WHERE account_id = $1 AND inbox_id = $2 AND link_id = $3 ORDER BY id",
    )
    .bind(guest.owner_id)
    .bind(body.id)
    .bind(link)
    .fetch_all(&mut *tx)
    .await?;
    if sent_before == ids {
        return Ok(StatusCode::NO_CONTENT);
    }
    if used >= limit.unwrap_or(DEFAULT_UPLOAD_LIMIT) {
        return Err(Error::Quota);
    }
    let finished = uploads::take_finished(&mut tx, guest.owner_id, Some(link), &ids).await?;
    let bytes: i64 = finished.iter().map(|upload| upload.size).sum();
    let done = sqlx::query(
        "INSERT INTO inbox
         (owner_id, id, link_id, album_id, guest_key, sealed_metadata, created_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7) ON CONFLICT DO NOTHING",
    )
    .bind(guest.owner_id)
    .bind(body.id)
    .bind(link)
    .bind(guest.album_id)
    .bind(&body.guest_key)
    .bind(&body.sealed_metadata)
    .bind(now())
    .execute(&mut *tx)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::conflict("use another ID"));
    }
    for blob in &body.blobs {
        sqlx::query("UPDATE uploads SET inbox_id = $2, inbox_kind = $3 WHERE id = $1")
            .bind(blob.upload_id)
            .bind(body.id)
            .bind(blob.kind.name())
            .execute(&mut *tx)
            .await?;
    }
    sqlx::query("UPDATE links SET uploads_used = uploads_used + 1 WHERE id = $1")
        .bind(link)
        .execute(&mut *tx)
        .await?;
    // Last, like everywhere, see `sync`. Until now it counted as a running upload.
    sqlx::query("UPDATE accounts SET used_bytes = used_bytes + $2 WHERE id = $1")
        .bind(guest.owner_id)
        .bind(bytes)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}
