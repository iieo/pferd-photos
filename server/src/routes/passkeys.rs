use axum::{Json as Reply, extract::State, http::StatusCode};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sqlx::types::Json as Column;
use webauthn_rs::{
    Webauthn,
    prelude::{
        Passkey, PasskeyAuthentication, PasskeyRegistration, PublicKeyCredential,
        RegisterPublicKeyCredential, Uuid,
    },
};

use super::trusted::lock_record;
use crate::{
    auth::Fresh,
    challenge,
    error::{Error, Result},
    state::App,
    types::{Bytes32, Id, Json, Path, label, now},
};

#[derive(Serialize, Deserialize)]
pub struct LoginState {
    pub device_name: String,
    /// Hash of the stored password hash that was checked. None after SSO, which does not make
    /// the session fresh.
    pub password: Option<Bytes32>,
}

#[derive(Deserialize)]
pub struct Answer {
    challenge_id: String,
    credential: PublicKeyCredential,
}

#[derive(Serialize, Deserialize)]
struct Asked<T> {
    passkey: PasskeyAuthentication,
    then: T,
}

fn webauthn(app: &App) -> Result<&Webauthn> {
    app.webauthn
        .as_ref()
        .ok_or_else(|| Error::invalid("passkeys need a server with a domain name"))
}

async fn credentials(app: &App, account: Id) -> Result<Vec<(Id, Passkey)>> {
    let rows: Vec<(Id, Column<Passkey>)> =
        sqlx::query_as("SELECT id, credential FROM passkeys WHERE account_id = $1")
            .bind(account)
            .fetch_all(&app.db)
            .await?;
    Ok(rows
        .into_iter()
        .map(|(id, Column(key))| (id, key))
        .collect())
}

/// `None` if the account has no passkey.
pub async fn ask<T: Serialize + Sync>(
    app: &App,
    account: Id,
    kind: &'static str,
    then: &T,
) -> Result<Option<Value>> {
    let keys: Vec<Passkey> = credentials(app, account)
        .await?
        .into_iter()
        .map(|(_, key)| key)
        .collect();
    if keys.is_empty() {
        return Ok(None);
    }
    let (options, passkey) = webauthn(app)?
        .start_passkey_authentication(&keys)
        .map_err(Error::internal)?;
    let challenge_id =
        challenge::create(app, kind, Some(account), &Asked { passkey, then }).await?;
    Ok(Some(json!({
        "second_factor": {"challenge_id": challenge_id, "options": options}
    })))
}

pub async fn verify<T: DeserializeOwned + Send + Unpin + 'static>(
    app: &App,
    kind: &'static str,
    answer: &Answer,
) -> Result<(Id, T)> {
    let (account, asked) = challenge::take::<Asked<T>>(app, kind, &answer.challenge_id).await?;
    let account = account.ok_or(Error::Unauthorized)?;
    let result = webauthn(app)?
        .finish_passkey_authentication(&answer.credential, &asked.passkey)
        .map_err(|_| Error::Unauthorized)?;
    // The passkey may have been removed while the question was open.
    let (id, mut key) = credentials(app, account)
        .await?
        .into_iter()
        .find(|(_, key)| key.cred_id() == result.cred_id())
        .ok_or(Error::Unauthorized)?;
    if key.update_credential(&result) == Some(true) {
        sqlx::query("UPDATE passkeys SET credential = $2 WHERE id = $1")
            .bind(id)
            .bind(Column(key))
            .execute(&app.db)
            .await?;
    }
    Ok((account, asked.then))
}

pub async fn list(app: &App, account: Id) -> Result<Vec<Value>> {
    let rows: Vec<(Id, String, i64)> = sqlx::query_as(
        "SELECT id, name, created_at FROM passkeys WHERE account_id = $1 ORDER BY created_at",
    )
    .bind(account)
    .fetch_all(&app.db)
    .await?;
    Ok(rows
        .into_iter()
        .map(|(id, name, created_at)| json!({"id": id, "name": name, "created_at": created_at}))
        .collect())
}

pub async fn start(State(app): State<App>, Fresh(session): Fresh) -> Result<Reply<Value>> {
    let known = credentials(&app, session.account_id).await?;
    if known.len() >= 10 {
        return Err(Error::conflict("an account can have at most 10 passkeys"));
    }
    let email: String = sqlx::query_scalar("SELECT email FROM accounts WHERE id = $1")
        .bind(session.account_id)
        .fetch_one(&app.db)
        .await?;
    let known = known.iter().map(|(_, key)| key.cred_id().clone()).collect();
    let (options, state) = webauthn(&app)?
        .start_passkey_registration(
            Uuid::from_bytes(session.account_id.0),
            &email,
            &email,
            Some(known),
        )
        .map_err(Error::internal)?;
    let challenge_id =
        challenge::create(&app, "new-passkey", Some(session.account_id), &state).await?;
    Ok(Reply(
        json!({"challenge_id": challenge_id, "options": options}),
    ))
}

#[derive(Deserialize)]
pub struct NewPasskey {
    challenge_id: String,
    name: String,
    credential: RegisterPublicKeyCredential,
}

pub async fn finish(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<NewPasskey>,
) -> Result<Reply<Value>> {
    let name = label(&body.name)?;
    let (account, state) =
        challenge::take::<PasskeyRegistration>(&app, "new-passkey", &body.challenge_id)
            .await
            .map_err(|_| Error::invalid("this request is no longer valid, start again"))?;
    if account != Some(session.account_id) {
        return Err(Error::NotFound);
    }
    let key = webauthn(&app)?
        .finish_passkey_registration(&body.credential, &state)
        .map_err(|_| Error::invalid("the passkey could not be verified"))?;
    let (id, created_at) = (Id::random()?, now());
    let mut tx = app.db.begin().await?;
    lock_record(&mut tx, &session).await?;
    sqlx::query(
        "INSERT INTO passkeys (id, account_id, name, credential, created_at)
         VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(id)
    .bind(session.account_id)
    .bind(&name)
    .bind(Column(key))
    .bind(created_at)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(Reply(
        json!({"id": id, "name": name, "created_at": created_at}),
    ))
}

pub async fn remove(
    State(app): State<App>,
    Fresh(session): Fresh,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let mut tx = app.db.begin().await?;
    lock_record(&mut tx, &session).await?;
    let done = sqlx::query("DELETE FROM passkeys WHERE id = $1 AND account_id = $2")
        .bind(id)
        .bind(session.account_id)
        .execute(&mut *tx)
        .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}
