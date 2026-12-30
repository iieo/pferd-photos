use axum::{
    Json as Reply,
    body::{Body, Bytes},
    extract::State,
    http::{HeaderMap, StatusCode},
};
use serde::{Deserialize, Serialize};
use sqlx::PgConnection;

use crate::{
    auth::{Guest, Session},
    error::{Error, Result, Scope},
    limits::{self, ClientIp},
    pace::Incoming,
    state::App,
    store::{self, PART_SIZE, part_count, part_path, upload_path},
    types::{Id, Json, Path, now, sha256},
};

const MAX_OPEN: i64 = 500;
const MAX_OPEN_PER_LINK: i64 = 50;

/// Whose quota an upload uses, and the link it came through.
#[derive(Clone, Copy)]
struct Uploader {
    account: Id,
    link: Option<Id>,
}

impl From<Session> for Uploader {
    fn from(session: Session) -> Self {
        Self {
            account: session.account_id,
            link: None,
        }
    }
}

impl TryFrom<Guest> for Uploader {
    type Error = Error;

    fn try_from(guest: Guest) -> Result<Self> {
        if !guest.allow_upload || guest.link_id.is_none() {
            return Err(Error::Forbidden);
        }
        Ok(Self {
            account: guest.owner_id,
            link: guest.link_id,
        })
    }
}

#[derive(Deserialize)]
pub struct NewUpload {
    size: i64,
}

#[derive(Serialize)]
pub struct Created {
    upload_id: Id,
    part_size: i64,
}

#[derive(Serialize)]
pub struct Progress {
    size: i64,
    part_size: i64,
    parts: Vec<i32>,
}

pub async fn create(
    State(app): State<App>,
    session: Session,
    Json(body): Json<NewUpload>,
) -> Result<Reply<Created>> {
    app.limits.check(limits::UPLOADS, session.account_id)?;
    start(&app, session.into(), body.size).await
}

pub async fn guest_create(
    State(app): State<App>,
    ip: ClientIp,
    guest: Guest,
    Json(body): Json<NewUpload>,
) -> Result<Reply<Created>> {
    app.limits.check(limits::GUEST_UPLOAD_IP, ip)?;
    start(&app, guest.try_into()?, body.size).await
}

async fn start(app: &App, uploader: Uploader, size: i64) -> Result<Reply<Created>> {
    if !(1..=app.config.max_file_bytes).contains(&size) {
        return Err(Error::invalid(format!(
            "a file has 1 to {} bytes",
            app.config.max_file_bytes
        )));
    }
    let mut tx = app.db.begin().await?;
    // The lock makes parallel uploads see each other in the sums below.
    let (used, quota): (i64, Option<i64>) = sqlx::query_as(
        "SELECT used_bytes, quota_bytes FROM accounts WHERE id = $1 FOR NO KEY UPDATE",
    )
    .bind(uploader.account)
    .fetch_one(&mut *tx)
    .await?;
    let (reserved, open, open_by_link): (i64, i64, i64) = sqlx::query_as(
        "SELECT COALESCE(sum(size), 0)::bigint,
                count(*) FILTER (WHERE link_id IS NULL),
                count(*) FILTER (WHERE link_id = $2)
         FROM uploads WHERE account_id = $1 AND inbox_id IS NULL",
    )
    .bind(uploader.account)
    .bind(uploader.link)
    .fetch_one(&mut *tx)
    .await?;
    let total = used.saturating_add(reserved).saturating_add(size);
    if quota.is_some_and(|quota| total > quota) {
        return Err(Error::Quota);
    }
    if let Some(link) = uploader.link {
        let by_link: i64 = sqlx::query_scalar(
            "SELECT COALESCE(sum(size), 0)::bigint FROM uploads WHERE link_id = $1",
        )
        .bind(link)
        .fetch_one(&mut *tx)
        .await?;
        if by_link.saturating_add(size) > app.config.max_guest_bytes {
            return Err(Error::Quota);
        }
        if open_by_link >= MAX_OPEN_PER_LINK {
            return Err(Error::RateLimited(60, Scope::Account));
        }
    } else if open >= MAX_OPEN {
        return Err(Error::RateLimited(60, Scope::Account));
    }
    let upload_id = Id::random()?;
    sqlx::query(
        "INSERT INTO uploads (id, account_id, link_id, size, created_at, active_at)
         VALUES ($1, $2, $3, $4, $5, $5)",
    )
    .bind(upload_id)
    .bind(uploader.account)
    .bind(uploader.link)
    .bind(size)
    .bind(now())
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(Reply(Created {
        upload_id,
        part_size: PART_SIZE,
    }))
}

const FIND: &str = "SELECT size, completed FROM uploads
    WHERE id = $1 AND account_id = $2 AND link_id IS NOT DISTINCT FROM $3 AND inbox_id IS NULL";

async fn find(
    db: &mut PgConnection,
    query: &'static str,
    uploader: Uploader,
    id: Id,
) -> Result<(i64, bool)> {
    sqlx::query_as(query)
        .bind(id)
        .bind(uploader.account)
        .bind(uploader.link)
        .fetch_optional(db)
        .await?
        .ok_or(Error::NotFound)
}

pub async fn put_part(
    State(app): State<App>,
    session: Session,
    Path((id, n)): Path<(Id, i32)>,
    headers: HeaderMap,
    body: Body,
) -> Result<StatusCode> {
    let _slot = app.upload_slots.take(session.account_id)?;
    store_part(&app, session.into(), id, n, &headers, body).await
}

pub async fn guest_put_part(
    State(app): State<App>,
    guest: Guest,
    client: ClientIp,
    Path((id, n)): Path<(Id, i32)>,
    headers: HeaderMap,
    body: Body,
) -> Result<StatusCode> {
    let link = guest.link_id.unwrap_or(guest.album_id);
    let _slots = (
        app.upload_slots.take(format!("{link} {client}"))?,
        app.guest_slots.take(link)?,
    );
    store_part(&app, guest.try_into()?, id, n, &headers, body).await
}

async fn store_part(
    app: &App,
    uploader: Uploader,
    id: Id,
    n: i32,
    headers: &HeaderMap,
    body: Body,
) -> Result<StatusCode> {
    let expected_hash = headers
        .get("x-content-sha256")
        .and_then(|value| hex::decode(value.as_bytes()).ok())
        .filter(|hash| hash.len() == 32)
        .ok_or_else(|| Error::invalid("X-Content-SHA256 is missing or invalid"))?;
    let (size, completed) = find(&mut *app.db.acquire().await?, FIND, uploader, id).await?;
    if completed {
        return Err(Error::conflict("this upload is already complete"));
    }
    if !(0..part_count(size)).contains(&n) {
        return Err(Error::invalid("there is no such part"));
    }
    let length = (size - i64::from(n) * PART_SIZE).min(PART_SIZE);
    // This can take many minutes, so no connection to the database is held here.
    let length = usize::try_from(length).map_err(Error::internal)?;
    let bytes = read_exactly(Incoming::new(body, app.config.body_idle), length).await?;
    let hashed = bytes.clone();
    let hash = tokio::task::spawn_blocking(move || sha256(&hashed))
        .await
        .map_err(Error::internal)?;
    if hash != expected_hash {
        return Err(Error::invalid("the part does not match X-Content-SHA256"));
    }
    app.store
        .put(&part_path(uploader.account, id, n), bytes)
        .await?;
    let known = sqlx::query(
        "WITH upload AS (UPDATE uploads SET active_at = $3 WHERE id = $1 RETURNING id)
         INSERT INTO upload_parts (upload_id, n) SELECT id, $2 FROM upload
         ON CONFLICT (upload_id, n) DO UPDATE SET n = excluded.n",
    )
    .bind(id)
    .bind(n)
    .bind(now())
    .execute(&app.db)
    .await?;
    if known.rows_affected() == 0 {
        // Cancelled in the meantime.
        discard(app, uploader.account, vec![id]);
        return Err(Error::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn read_exactly(mut body: Incoming, length: usize) -> Result<Bytes> {
    let wrong_length = || Error::invalid(format!("this part must have {length} bytes"));
    let mut bytes = Vec::new();
    while let Some(chunk) = body.next().await? {
        let chunk = chunk.map_err(|_| Error::invalid("the upload was interrupted"))?;
        if bytes.len() + chunk.len() > length {
            return Err(wrong_length());
        }
        bytes.extend_from_slice(&chunk);
    }
    if bytes.len() != length {
        return Err(wrong_length());
    }
    Ok(bytes.into())
}

pub async fn progress(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<Reply<Progress>> {
    show(&app, session.into(), id).await
}

pub async fn guest_progress(
    State(app): State<App>,
    guest: Guest,
    Path(id): Path<Id>,
) -> Result<Reply<Progress>> {
    show(&app, guest.try_into()?, id).await
}

async fn show(app: &App, uploader: Uploader, id: Id) -> Result<Reply<Progress>> {
    let mut db = app.db.acquire().await?;
    let (size, _) = find(&mut db, FIND, uploader, id).await?;
    let parts = sqlx::query_scalar("SELECT n FROM upload_parts WHERE upload_id = $1 ORDER BY n")
        .bind(id)
        .fetch_all(&mut *db)
        .await?;
    Ok(Reply(Progress {
        size,
        part_size: PART_SIZE,
        parts,
    }))
}

pub async fn complete(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    finish(&app, session.into(), id).await
}

pub async fn guest_complete(
    State(app): State<App>,
    guest: Guest,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    finish(&app, guest.try_into()?, id).await
}

/// A guest takes back what was not sent yet. The random ID is only known to the device that
/// began the upload, so it is the proof that it is theirs.
pub async fn guest_cancel(
    State(app): State<App>,
    guest: Guest,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let uploader: Uploader = guest.try_into()?;
    let done = sqlx::query(
        "DELETE FROM uploads WHERE id = $1 AND account_id = $2 AND link_id = $3
         AND inbox_id IS NULL",
    )
    .bind(id)
    .bind(uploader.account)
    .bind(uploader.link)
    .execute(&app.db)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    discard(&app, uploader.account, vec![id]);
    Ok(StatusCode::NO_CONTENT)
}

async fn finish(app: &App, uploader: Uploader, id: Id) -> Result<StatusCode> {
    // Joining gigabytes takes a while. Only this slot is held meanwhile, no connection.
    let _slot = app
        .join_slots
        .take(id)
        .map_err(|error| error.scoped(Scope::Item))?;
    let mut db = app.db.acquire().await?;
    let (size, completed) = find(&mut db, FIND, uploader, id).await?;
    if completed {
        return Ok(StatusCode::NO_CONTENT);
    }
    let parts: i64 = sqlx::query_scalar("SELECT count(*) FROM upload_parts WHERE upload_id = $1")
        .bind(id)
        .fetch_one(&mut *db)
        .await?;
    drop(db);
    if parts != i64::from(part_count(size)) {
        return Err(Error::conflict("some parts are missing"));
    }
    if let Err(error) = app.store.join(uploader.account, id, size).await {
        // Its parts are gone if it was cancelled in the meantime.
        find(&mut *app.db.acquire().await?, FIND, uploader, id).await?;
        return Err(error);
    }
    let done = sqlx::query("UPDATE uploads SET completed = true, active_at = $2 WHERE id = $1")
        .bind(id)
        .bind(now())
        .execute(&app.db)
        .await?;
    if done.rows_affected() == 0 {
        // Cancelled in the meantime.
        discard(app, uploader.account, vec![id]);
        return Err(Error::NotFound);
    }
    let parts: Vec<String> = (0..part_count(size))
        .map(|n| part_path(uploader.account, id, n))
        .collect();
    if let Err(error) = app.store.delete_all(&parts).await {
        tracing::warn!(%error, "uploaded parts are cleaned up later");
    }
    Ok(StatusCode::NO_CONTENT)
}

/// A finished upload, locked until the transaction ends.
pub struct Finished {
    pub id: Id,
    pub size: i64,
    path: String,
}

pub async fn take_finished(
    db: &mut PgConnection,
    account: Id,
    link: Option<Id>,
    ids: &[Id],
) -> Result<Vec<Finished>> {
    let rows: Vec<(Id, i64)> = sqlx::query_as(
        "SELECT id, size FROM uploads
         WHERE id = ANY($1) AND account_id = $2 AND link_id IS NOT DISTINCT FROM $3
           AND inbox_id IS NULL AND completed
         ORDER BY id FOR UPDATE",
    )
    .bind(ids)
    .bind(account)
    .bind(link)
    .fetch_all(db)
    .await?;
    if rows.len() != ids.len() {
        return Err(Error::NotFound);
    }
    Ok(rows
        .into_iter()
        .map(|(id, size)| Finished::new(account, id, size))
        .collect())
}

impl Finished {
    pub fn new(account: Id, id: Id, size: i64) -> Self {
        Self {
            path: upload_path(account, id),
            id,
            size,
        }
    }

    pub fn source(&self) -> &str {
        &self.path
    }
}

/// Removes uploads whose content has moved on. Whatever stays behind is found by the daily
/// clean-up.
pub fn discard(app: &App, account: Id, uploads: Vec<Id>) {
    let store = app.store.clone();
    tokio::spawn(async move {
        for id in uploads {
            if let Err(error) = store.delete_dir(&store::upload_dir(account, id)).await {
                tracing::warn!(%error, "an upload is cleaned up later");
            }
        }
    });
}
