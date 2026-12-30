use axum::{Json as Reply, extract::State, http::StatusCode};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgConnection, types::Json as Column};

use crate::{
    account::{SealedFixed, StorageRecord},
    auth::{Fresh, Session},
    error::{Error, Result},
    limits,
    state::App,
    types::{DAY, Id, IdentityBytes, Json, Path, SealedKey, now},
};

/// After a refusal the contact cannot ask again right away.
const PAUSE: i64 = 7 * DAY;

fn add_times(mut value: Value, requested_at: Option<i64>, wait_days: i32) -> Value {
    if let (Some(requested_at), Some(value)) = (requested_at, value.as_object_mut()) {
        value.insert("requested_at".into(), requested_at.into());
        value.insert(
            "available_at".into(),
            (requested_at + i64::from(wait_days) * DAY).into(),
        );
    }
    value
}

pub async fn contact_of(app: &App, account: Id) -> Result<Option<Value>> {
    type Row = (Id, Option<String>, i32, Option<i64>, Option<i64>);
    let row: Option<Row> = sqlx::query_as(
        "SELECT a.id, a.email, t.wait_days, t.requested_at, t.claimed_at
         FROM trusted_contacts t JOIN accounts a ON a.id = t.contact_id WHERE t.owner_id = $1",
    )
    .bind(account)
    .fetch_optional(&app.db)
    .await?;
    Ok(row.map(|(id, email, wait_days, requested_at, claimed_at)| {
        let mut contact = json!({"account_id": id, "email": email, "wait_days": wait_days});
        if let (Some(claimed_at), Some(contact)) = (claimed_at, contact.as_object_mut()) {
            contact.insert("claimed_at".into(), claimed_at.into());
        }
        add_times(contact, requested_at, wait_days)
    }))
}

#[derive(Deserialize)]
pub struct Contact {
    pub account_id: Id,
    wait_days: i32,
    shared_recovery_key: SealedKey,
}

impl Contact {
    pub fn check(&self, owner: Id) -> Result<()> {
        if !(7..=60).contains(&self.wait_days) {
            return Err(Error::invalid("wait_days is 7 to 60"));
        }
        if self.account_id == owner {
            return Err(Error::invalid("choose another person"));
        }
        Ok(())
    }

    /// Ends whatever the contact had asked for. That they already know this recovery key stays
    /// on record.
    pub async fn store(&self, db: &mut PgConnection, owner: Id) -> Result<()> {
        let done = sqlx::query(
            "INSERT INTO trusted_contacts (owner_id, contact_id, wait_days, shared_recovery_key)
             SELECT $1, id, $3, $4 FROM accounts WHERE id = $2 AND email IS NOT NULL
             ON CONFLICT (owner_id) DO UPDATE SET
                 contact_id = excluded.contact_id, wait_days = excluded.wait_days,
                 shared_recovery_key = excluded.shared_recovery_key,
                 requested_at = NULL, reminded_at = NULL, rejected_at = NULL",
        )
        .bind(owner)
        .bind(self.account_id)
        .bind(self.wait_days)
        .bind(&self.shared_recovery_key)
        .execute(db)
        .await?;
        if done.rows_affected() == 0 {
            return Err(Error::NotFound);
        }
        Ok(())
    }
}

/// Removing or changing the contact alone would only look safe: they hold a package with the
/// recovery key.
const KEY_IS_KNOWN: Error =
    Error::conflict("the contact holds the recovery key, replace it with PUT /v1/account/recovery");

#[derive(Deserialize)]
pub struct PutContact {
    /// Which recovery key the package holds. Another device may just have replaced it.
    master_key_by_recovery: SealedFixed,
    #[serde(flatten)]
    contact: Contact,
}

pub async fn put(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<PutContact>,
) -> Result<StatusCode> {
    body.contact.check(session.account_id)?;
    let mut tx = app.db.begin().await?;
    let record = lock_record(&mut tx, &session).await?;
    if body.master_key_by_recovery != record.master_key_by_recovery {
        return Err(Error::conflict("the recovery key was replaced"));
    }
    let current: Option<Id> =
        sqlx::query_scalar("SELECT contact_id FROM trusted_contacts WHERE owner_id = $1")
            .bind(session.account_id)
            .fetch_optional(&mut *tx)
            .await?;
    if current.is_some_and(|current| current != body.contact.account_id) {
        return Err(KEY_IS_KNOWN);
    }
    body.contact.store(&mut tx, session.account_id).await?;
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Locks the account and the session. It counts again, because it may have ended while this
/// waited, and it cannot end before the change is through.
pub async fn lock_record(db: &mut PgConnection, session: &Session) -> Result<StorageRecord> {
    let Column(record) =
        sqlx::query_scalar("SELECT storage_record FROM accounts WHERE id = $1 FOR NO KEY UPDATE")
            .bind(session.account_id)
            .fetch_optional(&mut *db)
            .await?
            .ok_or(Error::Unauthorized)?;
    let valid = sqlx::query("SELECT 1 FROM sessions WHERE id = $1 FOR KEY SHARE")
        .bind(session.id)
        .execute(db)
        .await?;
    if valid.rows_affected() == 0 {
        return Err(Error::Unauthorized);
    }
    Ok(record)
}

pub async fn delete(State(app): State<App>, Fresh(session): Fresh) -> Result<StatusCode> {
    let has_contact: bool =
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM trusted_contacts WHERE owner_id = $1)")
            .bind(session.account_id)
            .fetch_one(&app.db)
            .await?;
    if has_contact {
        return Err(KEY_IS_KNOWN);
    }
    Ok(StatusCode::NO_CONTENT)
}

/// The contact no longer wants to be one.
pub async fn resign(
    State(app): State<App>,
    session: Session,
    Path(owner): Path<Id>,
) -> Result<StatusCode> {
    let done = sqlx::query("DELETE FROM trusted_contacts WHERE owner_id = $1 AND contact_id = $2")
        .bind(owner)
        .bind(session.account_id)
        .execute(&app.db)
        .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn reject(State(app): State<App>, session: Session) -> Result<StatusCode> {
    let done = sqlx::query(
        "UPDATE trusted_contacts SET requested_at = NULL, reminded_at = NULL, rejected_at = $2
         WHERE owner_id = $1 AND requested_at IS NOT NULL AND claimed_at IS NULL",
    )
    .bind(session.account_id)
    .bind(now())
    .execute(&app.db)
    .await?;
    if done.rows_affected() == 0 {
        let too_late: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM trusted_contacts
             WHERE owner_id = $1 AND claimed_at IS NOT NULL)",
        )
        .bind(session.account_id)
        .fetch_one(&app.db)
        .await?;
        if too_late {
            return Err(Error::Conflict(
                "the contact already has the recovery key, replace it",
                json!({"reason": "already_claimed"}),
            ));
        }
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn list(State(app): State<App>, session: Session) -> Result<Reply<Value>> {
    type Row = (Id, Option<String>, IdentityBytes, i32, Option<i64>);
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT a.id, a.email, a.public_identity, t.wait_days, t.requested_at
         FROM trusted_contacts t JOIN accounts a ON a.id = t.owner_id
         WHERE t.contact_id = $1 ORDER BY a.email",
    )
    .bind(session.account_id)
    .fetch_all(&app.db)
    .await?;
    let accounts: Vec<Value> = rows
        .into_iter()
        .map(|(id, email, public_identity, wait_days, requested_at)| {
            add_times(
                json!({
                    "account_id": id,
                    "email": email,
                    "public_identity": public_identity,
                    "wait_days": wait_days,
                }),
                requested_at,
                wait_days,
            )
        })
        .collect();
    Ok(Reply(json!({"accounts": accounts})))
}

pub async fn request(
    State(app): State<App>,
    session: Session,
    Path(owner): Path<Id>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::TRUSTED, session.account_id)?;
    let now = now();
    let mut tx = app.db.begin().await?;
    let (requested_at, rejected_at, wait_days, email): (
        Option<i64>,
        Option<i64>,
        i32,
        Option<String>,
    ) = sqlx::query_as(
        "SELECT t.requested_at, t.rejected_at, t.wait_days, a.email
         FROM trusted_contacts t JOIN accounts a ON a.id = t.owner_id
         WHERE t.owner_id = $1 AND t.contact_id = $2 FOR UPDATE OF t",
    )
    .bind(owner)
    .bind(session.account_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(Error::NotFound)?;
    if let Some(requested_at) = requested_at {
        return Ok(Reply(add_times(json!({}), Some(requested_at), wait_days)));
    }
    if rejected_at.is_some_and(|rejected_at| rejected_at + PAUSE > now) {
        return Err(Error::conflict("the owner refused recently"));
    }
    sqlx::query("UPDATE trusted_contacts SET requested_at = $2 WHERE owner_id = $1")
        .bind(owner)
        .bind(now)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    if let Some(email) = email {
        app.mailer
            .send(&email, app.config.name.clone(), warning(wait_days.into()));
    }
    Ok(Reply(add_times(json!({}), Some(now), wait_days)))
}

pub fn warning(days: i64) -> String {
    format!(
        "Deine Vertrauensperson hat Zugriff auf dein Konto angefragt. In {days} Tagen bekommt \
         sie ihn. Wenn du das nicht willst, öffne die App und lehne die Anfrage ab.\n\n\
         Your trusted contact has asked for access to your account and will get it in {days} \
         days. If you do not want this, open the app and refuse the request.\n"
    )
}

pub async fn claim(
    State(app): State<App>,
    session: Session,
    Path(owner): Path<Id>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::TRUSTED, session.account_id)?;
    type Row = (
        SealedKey,
        Column<StorageRecord>,
        Option<i64>,
        i32,
        Option<i64>,
        Option<String>,
    );
    let now = now();
    let mut tx = app.db.begin().await?;
    // Locked, so that the owner either refuses in time or hears that it is too late.
    let (key, Column(record), requested_at, wait_days, claimed_at, email): Row = sqlx::query_as(
        "SELECT t.shared_recovery_key, a.storage_record, t.requested_at, t.wait_days,
                t.claimed_at, a.email
         FROM trusted_contacts t JOIN accounts a ON a.id = t.owner_id
         WHERE t.owner_id = $1 AND t.contact_id = $2 FOR UPDATE OF t",
    )
    .bind(owner)
    .bind(session.account_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(Error::NotFound)?;
    if requested_at.is_none_or(|at| at + i64::from(wait_days) * DAY > now) {
        return Err(Error::Forbidden);
    }
    if claimed_at.is_none() {
        sqlx::query("UPDATE trusted_contacts SET claimed_at = $2 WHERE owner_id = $1")
            .bind(owner)
            .bind(now)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    if let (None, Some(email)) = (claimed_at, email) {
        app.mailer.send(
            &email,
            app.config.name.clone(),
            "Deine Vertrauensperson hat jetzt deinen Recovery Key und kann dein Konto öffnen. \
             Ablehnen hilft nicht mehr. Wenn du das nicht willst, ersetze in der App sofort \
             deinen Recovery Key.\n\n\
             Your trusted contact now has your recovery key and can open your account. It is \
             too late to refuse. If you do not want this, replace your recovery key in the app \
             right away.\n"
                .to_owned(),
        );
    }
    Ok(Reply(
        json!({"shared_recovery_key": key, "storage_record": record}),
    ))
}
