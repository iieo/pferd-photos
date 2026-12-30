//! State that is kept between two requests and can be used once.
use serde::{Serialize, de::DeserializeOwned};
use sqlx::types::Json;

use crate::{
    error::{Error, Result},
    state::App,
    types::{Id, MINUTE, encode, now, random, sha256},
};

const VALID_FOR: i64 = 10 * MINUTE;

pub async fn create<T: Serialize + Sync>(
    app: &App,
    kind: &'static str,
    account_id: Option<Id>,
    state: &T,
) -> Result<String> {
    let id = encode(random::<32>()?);
    create_with_id(app, &id, kind, account_id, state).await?;
    Ok(id)
}

pub async fn create_with_id<T: Serialize + Sync>(
    app: &App,
    id: &str,
    kind: &'static str,
    account_id: Option<Id>,
    state: &T,
) -> Result<()> {
    sqlx::query(
        "INSERT INTO challenges (id_hash, kind, account_id, state, expires_at)
         VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(sha256(id))
    .bind(kind)
    .bind(account_id)
    .bind(Json(state))
    .bind(now() + VALID_FOR)
    .execute(&app.db)
    .await?;
    Ok(())
}

pub async fn take<T: DeserializeOwned + Send + Unpin + 'static>(
    app: &App,
    kind: &'static str,
    id: &str,
) -> Result<(Option<Id>, T)> {
    let (account_id, Json(state)) = sqlx::query_as(
        "DELETE FROM challenges WHERE id_hash = $1 AND kind = $2 AND expires_at > $3
         RETURNING account_id, state",
    )
    .bind(sha256(id))
    .bind(kind)
    .bind(now())
    .fetch_optional(&app.db)
    .await?
    .ok_or(Error::Unauthorized)?;
    Ok((account_id, state))
}
