use axum::{Json as Reply, extract::State, http::StatusCode};
use photo_core::{PublicIdentity, SIGNATURE_LEN};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::types::Json as Column;

use super::{
    accounts::{self, NewSession, Purpose},
    trusted::{self, Contact},
};
use crate::{
    account::{PasswordSlot, SealedFixed, StorageRecord},
    auth::{self, Fresh},
    challenge,
    error::{Error, Result},
    limits::{self, ClientIp},
    mirror,
    repair::Target,
    state::App,
    store::{self, AccountFile},
    sync::{Object, Write},
    types::{Bin, Bytes32, Id, IdentityBytes, Json, email, encode, label, random, sha256},
};

type Signature = Bin<SIGNATURE_LEN, SIGNATURE_LEN>;

#[derive(Deserialize)]
pub struct Start {
    email: String,
}

/// Unknown addresses get a decoy that is the same every time.
pub async fn start(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<Start>,
) -> Result<Reply<Value>> {
    let email = email(&body.email)?;
    app.limits.check(limits::LOGIN_IP, ip)?;
    let found: Option<(Id, Column<StorageRecord>)> =
        sqlx::query_as("SELECT id, storage_record FROM accounts WHERE email = $1")
            .bind(&email)
            .fetch_optional(&app.db)
            .await?;
    let decoy = StorageRecord::decoy(&app.secret, &email)?;
    let account = found.as_ref().map(|(id, _)| *id);
    let record = found.map_or(decoy, |(_, Column(record))| record);
    ask(&app, "recovery", account, record).await
}

async fn ask(
    app: &App,
    kind: &'static str,
    account: Option<Id>,
    record: StorageRecord,
) -> Result<Reply<Value>> {
    let challenge = encode(random::<32>()?);
    let package = Package::of(&record);
    challenge::create_with_id(app, &challenge, kind, account, &package).await?;
    Ok(Reply(json!({
        "challenge": challenge,
        "account_id": record.account_id,
        "storage_record": record,
    })))
}

/// Which `master_key_by_recovery` an attempt started with. The signature does not depend on it,
/// so an attempt from before a new recovery key has to be recognised by this.
#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct Package(String);

impl Package {
    fn of(record: &StorageRecord) -> Self {
        Self(encode(sha256(&record.master_key_by_recovery.0)))
    }
}

/// The signature proves the recovery key, because only it (or the password) opens the
/// identity key in the storage record.
async fn verify(
    app: &App,
    kind: &'static str,
    challenge: &Bytes32,
    signature: &Signature,
) -> Result<(Id, Package)> {
    let (account, package) = challenge::take(app, kind, &encode(&challenge.0)).await?;
    let account = account.ok_or(Error::Unauthorized)?;
    let identity: IdentityBytes =
        sqlx::query_scalar("SELECT public_identity FROM accounts WHERE id = $1")
            .bind(account)
            .fetch_one(&app.db)
            .await?;
    let challenge: [u8; 32] = challenge.0.as_slice().try_into().map_err(Error::internal)?;
    let signature: [u8; SIGNATURE_LEN] =
        signature.0.as_slice().try_into().map_err(Error::internal)?;
    PublicIdentity::from_bytes(&identity.0)
        .map_err(Error::internal)?
        .verify_recovery(&app.config.server_name(), &challenge, &signature)
        .map_err(|_| Error::Unauthorized)?;
    Ok((account, package))
}

#[derive(Deserialize)]
pub struct Finish {
    challenge: Bytes32,
    signature: Signature,
    password_slot: PasswordSlot,
    login_key: Bytes32,
    device_name: String,
}

pub async fn finish(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<Finish>,
) -> Result<Reply<NewSession>> {
    app.limits.check(limits::LOGIN_IP, ip)?;
    let device_name = label(&body.device_name)?;
    body.password_slot.check()?;
    let (account_id, package) = verify(&app, "recovery", &body.challenge, &body.signature).await?;
    let login_hash = app.hash_login_key(body.login_key).await?;
    let mut tx = app.db.begin().await?;
    let Column(record) =
        sqlx::query_scalar("SELECT storage_record FROM accounts WHERE id = $1 FOR NO KEY UPDATE")
            .bind(account_id)
            .fetch_optional(&mut *tx)
            .await?
            .ok_or(Error::Unauthorized)?;
    if Package::of(&record) != package {
        return Err(Error::Unauthorized);
    }
    sqlx::query("UPDATE accounts SET password_slot = $2, login_hash = $3 WHERE id = $1")
        .bind(account_id)
        .bind(Column(&body.password_slot))
        .bind(login_hash)
        .execute(&mut *tx)
        .await?;
    for query in [
        "DELETE FROM sessions WHERE account_id = $1",
        "DELETE FROM passkeys WHERE account_id = $1",
        "DELETE FROM known_networks WHERE account_id = $1",
    ] {
        sqlx::query(query)
            .bind(account_id)
            .execute(&mut *tx)
            .await?;
    }
    accounts::end_half_open(&mut tx, account_id).await?;
    let token = auth::new_session(&mut *tx, account_id, &device_name, true).await?;
    let email: String = sqlx::query_scalar("SELECT email FROM accounts WHERE id = $1")
        .bind(account_id)
        .fetch_one(&mut *tx)
        .await?;
    tx.commit().await?;
    accounts::remember_network(&app, account_id, ip).await?;
    app.mailer.send(
        &email,
        app.config.name.clone(),
        "Dein Passwort wurde mit dem Recovery Key neu gesetzt. Alle Geräte wurden abgemeldet.\
         \n\nYour password was reset with the recovery key. All devices were signed out.\n"
            .to_owned(),
    );
    Ok(Reply(NewSession { token, account_id }))
}

#[derive(Deserialize)]
pub struct Replace {
    master_key_by_recovery: SealedFixed,
    recovery_key_by_master: SealedFixed,
    previous_master_key_by_recovery: SealedFixed,
    #[serde(deserialize_with = "Option::deserialize")]
    trusted_contact: Option<Contact>,
}

/// A new recovery key. The old one may be known to a contact, so both change together.
pub async fn replace(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<Replace>,
) -> Result<StatusCode> {
    let owner = session.account_id;
    if let Some(contact) = &body.trusted_contact {
        contact.check(owner)?;
    }
    if body.master_key_by_recovery == body.previous_master_key_by_recovery {
        return Err(Error::invalid("the recovery key has to be a new one"));
    }
    let mut write = Write::begin(&app.db).await?;
    let old = trusted::lock_record(&mut write.tx, &session).await?;
    let new = StorageRecord {
        master_key_by_recovery: body.master_key_by_recovery,
        recovery_key_by_master: body.recovery_key_by_master,
        ..old.clone()
    };
    new.check_recovery()?;
    if old == new {
        // This very request succeeded before. Since then the contact may have left.
        let contact: Option<Id> =
            sqlx::query_scalar("SELECT contact_id FROM trusted_contacts WHERE owner_id = $1")
                .bind(owner)
                .fetch_optional(&mut *write.tx)
                .await?;
        let asked = body.trusted_contact.map(|contact| contact.account_id);
        if contact.is_none() || contact == asked {
            return Ok(StatusCode::NO_CONTENT);
        }
        return Err(Error::conflict("the trusted contact was changed since"));
    }
    if old.master_key_by_recovery != body.previous_master_key_by_recovery {
        return Err(Error::conflict(
            "the recovery key was replaced on another device",
        ));
    }
    sqlx::query("DELETE FROM trusted_contacts WHERE owner_id = $1")
        .bind(owner)
        .execute(&mut *write.tx)
        .await?;
    if let Some(contact) = &body.trusted_contact {
        contact.store(&mut write.tx, owner).await?;
    }
    sqlx::query("DELETE FROM challenges WHERE account_id = $1 AND kind = 'recovery'")
        .bind(owner)
        .execute(&mut *write.tx)
        .await?;
    let (email, created_at): (Option<String>, i64) = sqlx::query_as(
        "UPDATE accounts SET storage_record = $2 WHERE id = $1 RETURNING email, created_at",
    )
    .bind(owner)
    .bind(Column(&new))
    .fetch_one(&mut *write.tx)
    .await?;
    write.prepare(&app, [Target::Account(owner)]).await?;
    let path = store::account_path(owner);
    let file = AccountFile {
        v: 1,
        storage_record: new,
        created_at,
    };
    app.store.put_json(&path, &file).await?;
    write.commit().await?;
    // At once, because the second copy still has what the old recovery key opens.
    let mirrored = app.clone();
    tokio::spawn(async move { mirror::update(&mirrored, &path).await });
    if let Some(email) = email {
        app.mailer.send(
            &email,
            app.config.name.clone(),
            "Dein Recovery Key wurde ersetzt. Schreib den neuen auf. Warst du das nicht, \
             ändere sofort dein Passwort und melde alle Geräte ab.\n\n\
             Your recovery key was replaced. Write down the new one. If this was not you, \
             change your password now and sign out all devices.\n"
                .to_owned(),
        );
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct ClaimStart {
    account_id: Id,
}

pub async fn claim_start(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<ClaimStart>,
) -> Result<Reply<Value>> {
    app.limits.check(limits::LOGIN_IP, ip)?;
    let found: Option<Column<StorageRecord>> =
        sqlx::query_scalar("SELECT storage_record FROM accounts WHERE id = $1 AND email IS NULL")
            .bind(body.account_id)
            .fetch_optional(&app.db)
            .await?;
    let decoy = StorageRecord {
        account_id: body.account_id,
        ..StorageRecord::decoy(&app.secret, &body.account_id.to_string())?
    };
    let account = found.is_some().then_some(body.account_id);
    let record = found.map_or(decoy, |Column(record)| record);
    ask(&app, "claim", account, record).await
}

#[derive(Deserialize)]
pub struct ClaimFinish {
    challenge: Bytes32,
    signature: Signature,
    email: String,
    /// From `verify-email` with the purpose `claim`. Otherwise anyone with an old account
    /// could take someone else's address and receive the albums meant for them.
    code: String,
    password_slot: PasswordSlot,
    login_key: Bytes32,
    device_name: String,
}

pub async fn claim_finish(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<ClaimFinish>,
) -> Result<Reply<NewSession>> {
    app.limits.check(limits::LOGIN_IP, ip)?;
    let email = email(&body.email)?;
    let device_name = label(&body.device_name)?;
    body.password_slot.check()?;
    let only_for = accounts::check_code(&app, &email, Purpose::Claim, &body.code).await?;
    let (account_id, _) = verify(&app, "claim", &body.challenge, &body.signature).await?;
    if only_for.is_some_and(|only| only != account_id) {
        return Err(accounts::wrong_code());
    }
    let login_hash = app.hash_login_key(body.login_key).await?;
    let mut write = Write::begin(&app.db).await?;
    accounts::forget_code(&mut write.tx, &email, Purpose::Claim).await?;
    let done = sqlx::query(
        "UPDATE accounts SET email = $2, password_slot = $3, login_hash = $4
         WHERE id = $1 AND email IS NULL
           AND NOT EXISTS (SELECT 1 FROM accounts WHERE email = $2)",
    )
    .bind(account_id)
    .bind(&email)
    .bind(Column(&body.password_slot))
    .bind(login_hash)
    .execute(&mut *write.tx)
    .await?;
    if done.rows_affected() == 0 {
        return Err(Error::conflict("this account or address is already in use"));
    }
    let token = auth::new_session(&mut *write.tx, account_id, &device_name, true).await?;
    let albums: Vec<Id> =
        sqlx::query_scalar("SELECT album_id FROM album_access WHERE account_id = $1")
            .bind(account_id)
            .fetch_all(&mut *write.tx)
            .await?;
    for album in albums {
        write.touch_album(album, &[Object::Album(album)]).await?;
    }
    write.commit().await?;
    accounts::remember_network(&app, account_id, ip).await?;
    Ok(Reply(NewSession { token, account_id }))
}
