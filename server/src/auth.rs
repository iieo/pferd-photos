//! Who is asking. Every protected route runs behind `require_session`.
use axum::{
    extract::{FromRequestParts, MatchedPath, Request, State},
    http::{HeaderMap, header, request::Parts},
    middleware::Next,
    response::Response,
};
use sqlx::PgExecutor;

use crate::{
    error::{Error, Result},
    limits::{self, ClientIp},
    pace::Incoming,
    routes::accounts,
    state::App,
    types::{DAY, Id, MINUTE, new_token, now, sha256},
};

pub const SESSION_IDLE: i64 = 180 * DAY;
pub const FRESH: i64 = 10 * MINUTE;

#[derive(Clone, Copy)]
pub struct Session {
    pub id: Id,
    pub account_id: Id,
    pub fresh_until: i64,
}

/// A session that proved the password, and the passkey if there is one, within 10 minutes.
pub struct Fresh(pub Session);

pub fn bearer(headers: &HeaderMap) -> Result<Vec<u8>> {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .filter(|token| token.len() == 43)
        .map(sha256)
        .ok_or(Error::Unauthorized)
}

pub async fn require_session(
    State(app): State<App>,
    client: ClientIp,
    mut request: Request,
    next: Next,
) -> Result<Response> {
    let token = bearer(request.headers())?;
    let now = now();
    let found: Option<(Id, Id, i64, i64)> = sqlx::query_as(
        "SELECT id, account_id, fresh_until, last_used_at FROM sessions
         WHERE token_hash = $1 AND last_used_at > $2",
    )
    .bind(token)
    .bind(now - SESSION_IDLE)
    .fetch_optional(&app.db)
    .await?;
    let (id, account_id, fresh_until, last_used_at) = found.ok_or(Error::Unauthorized)?;
    app.limits.check(limits::REQUESTS, account_id)?;
    if last_used_at < now - 5 * MINUTE {
        sqlx::query("UPDATE sessions SET last_used_at = $2 WHERE id = $1")
            .bind(id)
            .bind(now)
            .execute(&app.db)
            .await?;
        accounts::remember_network(&app, account_id, client).await?;
    }
    request.extensions_mut().insert(Session {
        id,
        account_id,
        fresh_until,
    });
    run_write(&app, request, next, account_id.to_string()).await
}

/// Writes can wait for each other and hold a database connection while they do. One account
/// must not take them all. Parts of uploads have their own limits.
async fn run_write(app: &App, request: Request, next: Next, key: String) -> Result<Response> {
    let is_part = request
        .extensions()
        .get::<MatchedPath>()
        .is_some_and(|path| path.as_str().contains("/parts/"));
    if request.method().is_safe() || is_part {
        return Ok(next.run(request).await);
    }
    let _slot = app.write_slots.wait(key).await?;
    // Shorter than for parts, because a dead connection keeps its slot until then.
    let idle = app.config.body_idle / 4;
    let request = request.map(|body| Incoming::new(body, idle).into_body());
    Ok(next.run(request).await)
}

impl<S: Sync> FromRequestParts<S> for Session {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self> {
        parts
            .extensions
            .get::<Self>()
            .copied()
            .ok_or(Error::Unauthorized)
    }
}

impl<S: Sync> FromRequestParts<S> for Fresh {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self> {
        let session = Session::from_request_parts(parts, state).await?;
        if session.fresh_until <= now() {
            return Err(Error::RecentLoginRequired);
        }
        Ok(Self(session))
    }
}

pub async fn new_session(
    db: impl PgExecutor<'_>,
    account_id: Id,
    device_name: &str,
    fresh: bool,
) -> Result<String> {
    let (token, hash) = new_token()?;
    let now = now();
    sqlx::query(
        "INSERT INTO sessions
         (id, account_id, token_hash, device_name, created_at, last_used_at, fresh_until)
         VALUES ($1, $2, $3, $4, $5, $5, $6)",
    )
    .bind(Id::random()?)
    .bind(account_id)
    .bind(hash)
    .bind(device_name)
    .bind(now)
    .bind(if fresh { now + FRESH } else { 0 })
    .execute(db)
    .await?;
    Ok(token)
}

/// A visitor with a link, or a television. Both see exactly one album.
#[derive(Clone, Copy)]
pub struct Guest {
    pub album_id: Id,
    pub owner_id: Id,
    pub link_id: Option<Id>,
    pub allow_upload: bool,
}

pub async fn require_guest(
    State(app): State<App>,
    client: ClientIp,
    mut request: Request,
    next: Next,
) -> Result<Response> {
    let token = bearer(request.headers())?;
    let now = now();
    let link: Option<(Id, Id, Id, bool)> = sqlx::query_as(
        "SELECT a.id, a.owner_id, l.id, l.allow_upload
         FROM link_sessions s JOIN links l ON l.id = s.link_id JOIN albums a ON a.id = l.album_id
         WHERE s.token_hash = $1 AND s.expires_at > $2
           AND (l.expires_at IS NULL OR l.expires_at > $2)",
    )
    .bind(&token)
    .bind(now)
    .fetch_optional(&app.db)
    .await?;
    let guest = if let Some((album_id, owner_id, link_id, allow_upload)) = link {
        Guest {
            album_id,
            owner_id,
            link_id: Some(link_id),
            allow_upload,
        }
    } else {
        // The join ends the session when the person who connected it loses the album.
        let (album_id, owner_id) = sqlx::query_as(
            "SELECT a.id, a.owner_id
             FROM tv_sessions t
             JOIN album_access x ON x.album_id = t.album_id AND x.account_id = t.account_id
             JOIN albums a ON a.id = t.album_id
             WHERE t.token_hash = $1 AND t.expires_at > $2",
        )
        .bind(&token)
        .bind(now)
        .fetch_optional(&app.db)
        .await?
        .ok_or(Error::Unauthorized)?;
        Guest {
            album_id,
            owner_id,
            link_id: None,
            allow_upload: false,
        }
    };
    app.limits
        .check(limits::REQUESTS, guest.link_id.unwrap_or(guest.album_id))?;
    request.extensions_mut().insert(guest);
    // By address as well, so that one visitor cannot lock out the others.
    let key = format!("{} {client}", guest.link_id.unwrap_or(guest.album_id));
    run_write(&app, request, next, key).await
}

impl<S: Sync> FromRequestParts<S> for Guest {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self> {
        parts
            .extensions
            .get::<Self>()
            .copied()
            .ok_or(Error::Unauthorized)
    }
}
