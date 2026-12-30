use axum::{
    Json as Reply,
    extract::State,
    http::{HeaderMap, StatusCode},
};
use serde::Deserialize;
use serde_json::{Value, json};

use super::albums::check_key;
use crate::{
    account::check_identity,
    auth::{Session, bearer},
    error::{Error, Result},
    limits::{self, ClientIp},
    state::App,
    sync::Write,
    types::{HOUR, Id, IdentityBytes, Json, MINUTE, Path, SealedKey, new_token, now, random},
};

/// Without letters and digits that look alike on a television.
const ALPHABET: &[u8; 32] = b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const CODE_VALID: i64 = 15 * MINUTE;
const LONGEST: i64 = 12 * HOUR;

fn new_code() -> Result<String> {
    Ok(random::<8>()?
        .iter()
        .filter_map(|byte| ALPHABET.get(usize::from(byte % 32)))
        .map(|byte| char::from(*byte))
        .collect())
}

fn normal(code: &str) -> String {
    code.chars()
        .filter(char::is_ascii_alphanumeric)
        .take(16)
        .collect::<String>()
        .to_uppercase()
}

#[derive(Deserialize)]
pub struct NewTv {
    public_key: IdentityBytes,
}

pub async fn create(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<NewTv>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::TV_NEW_IP, ip)?;
    check_identity(&body.public_key)?;
    let (token, hash) = new_token()?;
    let code = new_code()?;
    sqlx::query(
        "INSERT INTO tv_sessions (code, token_hash, public_key, expires_at)
         VALUES ($1, $2, $3, $4)",
    )
    .bind(&code)
    .bind(hash)
    .bind(&body.public_key)
    .bind(now() + CODE_VALID)
    .execute(&app.db)
    .await?;
    Ok(Reply(json!({"code": code, "tv_token": token})))
}

pub async fn show(
    State(app): State<App>,
    session: Session,
    Path(code): Path<String>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::TV_CODE, session.account_id)?;
    let public_key: IdentityBytes = sqlx::query_scalar(
        "SELECT public_key FROM tv_sessions
         WHERE code = $1 AND expires_at > $2 AND (account_id IS NULL OR account_id = $3)",
    )
    .bind(normal(&code))
    .bind(now())
    .bind(session.account_id)
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::NotFound)?;
    Ok(Reply(json!({"public_key": public_key})))
}

#[derive(Deserialize)]
pub struct Connect {
    album_id: Id,
    key_revision: Option<i64>,
    sealed_album_key: SealedKey,
}

pub async fn connect(
    State(app): State<App>,
    session: Session,
    Path(code): Path<String>,
    Json(body): Json<Connect>,
) -> Result<StatusCode> {
    app.limits.check(limits::TV_CODE, session.account_id)?;
    let mut write = Write::begin(&app.db).await?;
    let (album, _) = write.lock_album(body.album_id, session.account_id).await?;
    if let Some(key_revision) = body.key_revision {
        check_key(&mut write, session.account_id, &album, key_revision).await?;
    }
    let now = now();
    let done = sqlx::query(
        "UPDATE tv_sessions SET account_id = $3, album_id = $4, sealed_album_key = $5,
             expires_at = CASE WHEN account_id IS NULL THEN $6 ELSE expires_at END
         WHERE code = $1 AND expires_at > $2 AND (account_id IS NULL OR account_id = $3)",
    )
    .bind(normal(&code))
    .bind(now)
    .bind(session.account_id)
    .bind(body.album_id)
    .bind(&body.sealed_album_key)
    .bind(now + LONGEST)
    .execute(&mut *write.tx)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    write.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

/// For the television itself.
pub async fn status(State(app): State<App>, headers: HeaderMap) -> Result<Reply<Value>> {
    let (album, key): (Option<Id>, Option<SealedKey>) = sqlx::query_as(
        "SELECT album_id, sealed_album_key FROM tv_sessions t
         WHERE token_hash = $1 AND expires_at > $2 AND (album_id IS NULL OR EXISTS (
             SELECT 1 FROM album_access a
             WHERE a.album_id = t.album_id AND a.account_id = t.account_id))",
    )
    .bind(bearer(&headers)?)
    .bind(now())
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::Unauthorized)?;
    Ok(Reply(match (album, key) {
        (Some(album_id), Some(sealed_album_key)) => {
            json!({"album_id": album_id, "sealed_album_key": sealed_album_key})
        }
        _ => json!({}),
    }))
}

/// Ends the session, from the app that connected it or from the television.
pub async fn end(
    State(app): State<App>,
    headers: HeaderMap,
    Path(code): Path<String>,
) -> Result<StatusCode> {
    let done = sqlx::query(
        "DELETE FROM tv_sessions t WHERE code = $1 AND (token_hash = $2 OR account_id = (
             SELECT account_id FROM sessions WHERE token_hash = $2 AND last_used_at > $3))",
    )
    .bind(normal(&code))
    .bind(bearer(&headers)?)
    .bind(now() - crate::auth::SESSION_IDLE)
    .execute(&app.db)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}
