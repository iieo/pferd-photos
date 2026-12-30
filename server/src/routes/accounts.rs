use axum::{Json as Reply, extract::State, http::StatusCode, response::IntoResponse};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::{PgConnection, types::Json as Column};

use super::{passkeys, trusted::lock_record};
use crate::{
    account::{PasswordParams, PasswordSlot, StorageRecord},
    auth::{self, FRESH, Fresh, Session},
    challenge,
    config::Registration,
    error::{Error, Result, Scope},
    limits::{self, ClientIp},
    mail::Mailer,
    mirror,
    repair::{self, Target},
    state::App,
    store::{self, AccountFile},
    sync::{FileRow, Object, Write, album_sidecar},
    types::{Bin, Bytes32, Id, Json, MINUTE, Path, email, hmac, label, now, random, sha256},
};

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Purpose {
    Register,
    Claim,
}

impl Purpose {
    const fn name(self) -> &'static str {
        match self {
            Self::Register => "register",
            Self::Claim => "claim",
        }
    }
}

#[derive(Deserialize)]
pub struct VerifyEmail {
    email: String,
    purpose: Purpose,
}

/// The answer is the same in every case, only the mailbox shows what happened.
pub async fn verify_email(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<VerifyEmail>,
) -> Result<StatusCode> {
    let email = email(&body.email)?;
    app.limits.check(limits::MAIL_IP, ip)?;
    app.limits
        .check(limits::MAIL_PAIR, format!("{} {email}", ip.network()))?;
    app.limits.check(limits::MAIL_ADDRESS, &email)?;
    // In the background, so the time does not show what happened either.
    tokio::spawn(async move {
        if let Err(error) = answer_by_mail(&app, email, body.purpose).await {
            tracing::error!(%error, "an email code could not be created");
        }
    });
    Ok(StatusCode::ACCEPTED)
}

async fn answer_by_mail(app: &App, email: String, purpose: Purpose) -> Result<()> {
    let (registered, invited, unclaimed): (bool, bool, bool) = sqlx::query_as(
        "SELECT EXISTS (SELECT 1 FROM accounts WHERE email = $1),
                EXISTS (SELECT 1 FROM invites WHERE email = $1 AND expires_at > $2),
                EXISTS (SELECT 1 FROM accounts WHERE email IS NULL)",
    )
    .bind(&email)
    .bind(now())
    .fetch_one(&app.db)
    .await?;
    let allowed = match purpose {
        Purpose::Claim => unclaimed,
        Purpose::Register => match app.config.registration {
            Registration::Open => true,
            Registration::Invite => invited,
            Registration::Closed => false,
        },
    };
    if registered {
        app.mailer.send(
            &email,
            app.config.name.clone(),
            "Du hast hier schon ein Konto. Melde dich mit deinem Passwort an oder benutze \
             deinen Recovery Key.\n\nYou already have an account here. Sign in with your \
             password or use your recovery key.\n"
                .to_owned(),
        );
    } else if allowed && !matches!(app.mailer, Mailer::Off) {
        // Without mail the operator hands out codes. This must not replace them.
        let code = new_code(app, &email, purpose, None).await?;
        app.mailer.send(
            &email,
            format!("{}: {code}", app.config.name),
            format!(
                "Dein Code lautet {code}. Er gilt 10 Minuten. Wenn du ihn nicht angefordert \
                 hast, kannst du diese Mail löschen.\n\nYour code is {code}. It is valid for \
                 10 minutes. If you did not ask for it, you can delete this email.\n"
            ),
        );
    }
    Ok(())
}

/// Gives out the same code again while it is valid. Otherwise anyone could make the code in
/// someone's mail useless by asking for another one.
pub async fn new_code(
    app: &App,
    email: &str,
    purpose: Purpose,
    account: Option<Id>,
) -> Result<String> {
    let now = now();
    // A limit to one account, which only the operator sets, stays as well.
    let seed: Vec<u8> = sqlx::query_scalar(
        "INSERT INTO email_codes AS c (email, purpose, account_id, seed, attempts_left, expires_at)
         VALUES ($1, $2, $3, $4, 5, $5)
         ON CONFLICT (email, purpose) DO UPDATE SET
         (account_id, seed, attempts_left, expires_at) = (
             SELECT CASE WHEN valid THEN COALESCE(excluded.account_id, c.account_id)
                         ELSE excluded.account_id END,
                    CASE WHEN valid THEN c.seed ELSE excluded.seed END,
                    CASE WHEN valid THEN c.attempts_left ELSE excluded.attempts_left END,
                    excluded.expires_at
             FROM (SELECT c.attempts_left > 0 AND c.expires_at > $6) AS t (valid))
         RETURNING seed",
    )
    .bind(email)
    .bind(purpose.name())
    .bind(account)
    .bind(random::<32>()?)
    .bind(now + 10 * MINUTE)
    .bind(now)
    .fetch_one(&app.db)
    .await?;
    code_of(app, email, purpose, &seed)
}

fn code_of(app: &App, email: &str, purpose: Purpose, seed: &[u8]) -> Result<String> {
    let bytes = hmac(
        &app.secret,
        &[
            b"email-code",
            purpose.name().as_bytes(),
            email.as_bytes(),
            seed,
        ],
    )?;
    let number = bytes
        .first_chunk::<8>()
        .map(|bytes| u64::from_be_bytes(*bytes) % 1_000_000)
        .ok_or_else(|| Error::internal("a hash is too short"))?;
    Ok(format!("{number:06}"))
}

/// Uses up one of the five attempts. The code stays valid until `forget_code`, so a request
/// that fails for another reason can be repeated.
/// Returns the account the code was made for, if it is limited to one.
pub async fn check_code(
    app: &App,
    email: &str,
    purpose: Purpose,
    code: &str,
) -> Result<Option<Id>> {
    use subtle::ConstantTimeEq;
    let stored: Option<(Vec<u8>, Option<Id>)> = sqlx::query_as(
        "UPDATE email_codes SET attempts_left = attempts_left - 1
         WHERE email = $1 AND purpose = $2 AND attempts_left > 0 AND expires_at > $3
         RETURNING seed, account_id",
    )
    .bind(email)
    .bind(purpose.name())
    .bind(now())
    .fetch_optional(&app.db)
    .await?;
    let (seed, account) = stored.ok_or_else(wrong_code)?;
    let expected = code_of(app, email, purpose, &seed)?;
    if expected.as_bytes().ct_eq(code.trim().as_bytes()).into() {
        Ok(account)
    } else {
        Err(wrong_code())
    }
}

pub fn wrong_code() -> Error {
    Error::Rejected("the code is wrong or no longer valid", "wrong_code")
}

pub async fn forget_code(db: &mut PgConnection, email: &str, purpose: Purpose) -> Result<()> {
    let done = sqlx::query("DELETE FROM email_codes WHERE email = $1 AND purpose = $2")
        .bind(email)
        .bind(purpose.name())
        .execute(db)
        .await?;
    if done.rows_affected() == 1 {
        Ok(())
    } else {
        Err(wrong_code())
    }
}

pub fn invite_hash(code: &str) -> Vec<u8> {
    let normal: String = code
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .collect::<String>()
        .to_uppercase();
    sha256(normal)
}

#[derive(Deserialize)]
pub struct Register {
    email: String,
    #[serde(default)]
    code: String,
    /// From `POST /v1/sso/finish`, replaces `code`.
    sso_ticket: Option<String>,
    invite: Option<String>,
    account_id: Id,
    password_slot: PasswordSlot,
    storage_record: StorageRecord,
    login_key: Bytes32,
    device_name: String,
}

#[derive(Serialize)]
pub struct NewSession {
    pub token: String,
    pub account_id: Id,
}

#[derive(Serialize, Deserialize)]
pub struct SsoIdentity {
    pub issuer: String,
    pub subject: String,
    pub email: String,
}

pub async fn register(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<Register>,
) -> Result<Reply<NewSession>> {
    app.limits.check(limits::REGISTER_IP, ip)?;
    let email = email(&body.email)?;
    let device_name = label(&body.device_name)?;
    body.password_slot.check()?;
    body.storage_record.check(body.account_id)?;
    let sso = match &body.sso_ticket {
        Some(ticket) => {
            let (_, identity) =
                challenge::take::<SsoIdentity>(&app, "sso-register", ticket).await?;
            if identity.email != email {
                return Err(Error::invalid("the email address does not match"));
            }
            Some(identity)
        }
        None => None,
    };
    let vouched = sso.is_some() && app.config.oidc.as_ref().is_some_and(|sso| sso.registration);
    if app.config.registration == Registration::Closed && !vouched {
        return Err(Error::Forbidden);
    }
    if sso.is_none() {
        check_code(&app, &email, Purpose::Register, &body.code).await?;
    }
    let login_hash = app.hash_login_key(body.login_key).await?;

    let mut write = Write::begin(&app.db).await?;
    if sso.is_none() {
        forget_code(&mut write.tx, &email, Purpose::Register).await?;
    }
    if app.config.registration == Registration::Invite && !vouched {
        let used = sqlx::query(
            "DELETE FROM invites WHERE email = $1 AND code_hash = $2 AND expires_at > $3",
        )
        .bind(&email)
        .bind(invite_hash(body.invite.as_deref().unwrap_or_default()))
        .bind(now())
        .execute(&mut *write.tx)
        .await?;
        if used.rows_affected() == 0 {
            return Err(Error::Rejected(
                "the invitation is not valid for this address",
                "wrong_invite",
            ));
        }
    }
    let now = now();
    // Without a row there must be no files either. Otherwise the database was lost, and this
    // would replace someone's only way back.
    let inserted = sqlx::query(
        "INSERT INTO accounts (id, email, login_hash, password_slot, storage_record,
             public_identity, oidc_issuer, oidc_subject, quota_bytes, change_epoch, created_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) ON CONFLICT DO NOTHING",
    )
    .bind(body.account_id)
    .bind(&email)
    .bind(login_hash)
    .bind(Column(&body.password_slot))
    .bind(Column(&body.storage_record))
    .bind(&body.storage_record.public_identity)
    .bind(sso.as_ref().map(|sso| &sso.issuer))
    .bind(sso.as_ref().map(|sso| &sso.subject))
    .bind(app.config.default_quota)
    .bind(Id::random()?)
    .bind(now)
    .execute(&mut *write.tx)
    .await?;
    let path = store::account_path(body.account_id);
    if inserted.rows_affected() == 0 || app.store.get(&path).await?.is_some() {
        return Err(Error::conflict("this account already exists"));
    }
    let token = auth::new_session(&mut *write.tx, body.account_id, &device_name, true).await?;
    write
        .prepare(&app, [Target::Account(body.account_id)])
        .await?;
    let file = AccountFile {
        v: 1,
        storage_record: body.storage_record,
        created_at: now,
    };
    app.store.put_json(&path, &file).await?;
    write.commit().await?;
    remember_network(&app, body.account_id, ip).await?;
    Ok(Reply(NewSession {
        token,
        account_id: body.account_id,
    }))
}

#[derive(Deserialize)]
pub struct LoginStart {
    email: String,
}

pub async fn login_start(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<LoginStart>,
) -> Result<Reply<PasswordParams>> {
    let email = email(&body.email)?;
    app.limits.check(limits::LOGIN_START_IP, ip)?;
    let slot: Option<Column<PasswordSlot>> =
        sqlx::query_scalar("SELECT password_slot FROM accounts WHERE email = $1")
            .bind(&email)
            .fetch_optional(&app.db)
            .await?;
    let decoy = PasswordParams::decoy(&app.secret, &email)?;
    Ok(Reply(slot.map_or(decoy, |Column(slot)| PasswordParams {
        salt: slot.salt,
        memory_kib: slot.memory_kib,
        iterations: slot.iterations,
    })))
}

#[derive(Deserialize)]
pub struct Login {
    email: String,
    login_key: Bytes32,
    device_name: String,
}

#[derive(Serialize)]
pub struct SignedIn {
    token: String,
    account_id: Id,
    password_slot: PasswordSlot,
    storage_record: StorageRecord,
}

pub async fn sign_in(app: &App, account_id: Id, state: &passkeys::LoginState) -> Result<SignedIn> {
    let mut tx = app.db.begin().await?;
    // The lock makes a password change wait, which then ends this session with the others.
    let (Column(password_slot), Column(storage_record)) = sqlx::query_as(
        "SELECT password_slot, storage_record FROM accounts
         WHERE id = $1 AND ($2::bytea IS NULL OR sha256(login_hash) = $2) FOR SHARE",
    )
    .bind(account_id)
    .bind(&state.password)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(Error::Unauthorized)?;
    let fresh = state.password.is_some();
    let token = auth::new_session(&mut *tx, account_id, &state.device_name, fresh).await?;
    tx.commit().await?;
    Ok(SignedIn {
        token,
        account_id,
        password_slot,
        storage_record,
    })
}

pub async fn login(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<Login>,
) -> Result<Reply<Value>> {
    let email = email(&body.email)?;
    let device_name = label(&body.device_name)?;
    // Counted before the check, so that many at once do not slip through. Given back if the
    // password was right.
    let attempt = [
        (limits::LOGIN_IP, ip.to_string()),
        (limits::LOGIN_NETWORK, ip.network()),
        (limits::LOGIN_PAIR, format!("{ip} {email}")),
        (limits::LOGIN_ADDRESS, email.clone()),
    ];
    // Strangers can use up the last one. So it does not count where the account is at home.
    let count = if is_known_network(&app, &email, ip).await? {
        3
    } else {
        4
    };
    let attempt: Vec<_> = attempt.into_iter().take(count).collect();
    for (rule, key) in &attempt {
        app.limits.check(*rule, key)?;
    }
    let (account_id, stored): (Option<Id>, Option<Vec<u8>>) =
        sqlx::query_as("SELECT id, login_hash FROM accounts WHERE email = $1")
            .bind(&email)
            .fetch_optional(&app.db)
            .await?
            .unwrap_or_default();
    let password = stored.as_ref().map(|hash| Bin(sha256(hash).to_vec()));
    let matches = app.verify_login_key(body.login_key, stored).await?;
    let account_id = account_id.filter(|_| matches).ok_or(Error::Unauthorized)?;
    for (rule, key) in &attempt {
        app.limits.give_back(*rule, key);
    }
    finish_first_factor(&app, account_id, device_name, password, ip).await
}

/// Not the address itself, the server has no need to keep it.
fn network_hash(app: &App, account: Id, ip: ClientIp) -> Result<[u8; 32]> {
    hmac(
        &app.secret,
        &[b"network", &account.0, ip.to_string().as_bytes()],
    )
}

pub async fn remember_network(app: &App, account: Id, ip: ClientIp) -> Result<()> {
    sqlx::query(
        "INSERT INTO known_networks (account_id, network_hash, last_used_at) VALUES ($1, $2, $3)
         ON CONFLICT (account_id, network_hash) DO UPDATE SET last_used_at = excluded.last_used_at",
    )
    .bind(account)
    .bind(network_hash(app, account, ip)?)
    .bind(now())
    .execute(&app.db)
    .await?;
    Ok(())
}

async fn is_known_network(app: &App, email: &str, ip: ClientIp) -> Result<bool> {
    let account: Option<Id> = sqlx::query_scalar("SELECT id FROM accounts WHERE email = $1")
        .bind(email)
        .fetch_optional(&app.db)
        .await?;
    // Asked in both cases, so that the time says little about whether there is an account.
    let account = account.unwrap_or(Id::NONE);
    Ok(sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM known_networks WHERE account_id = $1 AND network_hash = $2)",
    )
    .bind(account)
    .bind(network_hash(app, account, ip)?)
    .fetch_one(&app.db)
    .await?)
}

/// Password or SSO succeeded. With a passkey that is only half of it.
pub async fn finish_first_factor(
    app: &App,
    account_id: Id,
    device_name: String,
    password: Option<Bytes32>,
    ip: ClientIp,
) -> Result<Reply<Value>> {
    let state = passkeys::LoginState {
        device_name,
        password,
    };
    if let Some(second_factor) = passkeys::ask(app, account_id, "login", &state).await? {
        return Ok(Reply(second_factor));
    }
    let signed_in = sign_in(app, account_id, &state).await?;
    remember_network(app, account_id, ip).await?;
    serde_json::to_value(signed_in)
        .map(Reply)
        .map_err(Error::internal)
}

pub async fn login_passkey(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<passkeys::Answer>,
) -> Result<Reply<SignedIn>> {
    app.limits.check(limits::LOGIN_IP, ip)?;
    let (account_id, state) =
        passkeys::verify::<passkeys::LoginState>(&app, "login", &body).await?;
    app.limits.give_back(limits::LOGIN_IP, ip);
    let signed_in = sign_in(&app, account_id, &state).await?;
    remember_network(&app, account_id, ip).await?;
    Ok(Reply(signed_in))
}

#[derive(Deserialize)]
#[serde(untagged)]
pub enum Confirm {
    Passkey(Box<passkeys::Answer>),
    Password { login_key: Bytes32 },
}

pub async fn confirm(
    State(app): State<App>,
    session: Session,
    Json(body): Json<Confirm>,
) -> Result<axum::response::Response> {
    app.limits.check(limits::CONFIRM, session.account_id)?;
    match body {
        Confirm::Password { login_key } => {
            let stored = sqlx::query_scalar("SELECT login_hash FROM accounts WHERE id = $1")
                .bind(session.account_id)
                .fetch_one(&app.db)
                .await?;
            // Not 401, the session itself is fine.
            if !app.verify_login_key(login_key, stored).await? {
                return Err(Error::Forbidden);
            }
            if let Some(second_factor) =
                passkeys::ask(&app, session.account_id, "confirm", &session.id).await?
            {
                return Ok(Reply(second_factor).into_response());
            }
        }
        Confirm::Passkey(answer) => {
            let (account_id, session_id) = passkeys::verify::<Id>(&app, "confirm", &answer)
                .await
                .map_err(|error| match error {
                Error::Unauthorized => Error::Forbidden,
                other => other,
            })?;
            if account_id != session.account_id || session_id != session.id {
                return Err(Error::Forbidden);
            }
        }
    }
    sqlx::query("UPDATE sessions SET fresh_until = $2 WHERE id = $1")
        .bind(session.id)
        .bind(now() + FRESH)
        .execute(&app.db)
        .await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

pub async fn sessions(State(app): State<App>, session: Session) -> Result<Reply<Value>> {
    let rows: Vec<(Id, String, i64, i64)> = sqlx::query_as(
        "SELECT id, device_name, created_at, last_used_at FROM sessions
         WHERE account_id = $1 AND last_used_at > $2 ORDER BY last_used_at DESC",
    )
    .bind(session.account_id)
    .bind(now() - auth::SESSION_IDLE)
    .fetch_all(&app.db)
    .await?;
    let sessions: Vec<Value> = rows
        .into_iter()
        .map(|(id, device_name, created_at, last_used_at)| {
            json!({
                "id": id,
                "device_name": device_name,
                "created_at": created_at,
                "last_used_at": last_used_at,
                "current": id == session.id,
            })
        })
        .collect();
    Ok(Reply(json!({"sessions": sessions})))
}

pub async fn end_session(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
) -> Result<StatusCode> {
    let done = sqlx::query("DELETE FROM sessions WHERE id = $1 AND account_id = $2")
        .bind(id)
        .bind(session.account_id)
        .execute(&app.db)
        .await?;
    if done.rows_affected() == 0 {
        return Err(Error::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn logout(State(app): State<App>, session: Session) -> Result<StatusCode> {
    sqlx::query("DELETE FROM sessions WHERE id = $1")
        .bind(session.id)
        .execute(&app.db)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn account(State(app): State<App>, session: Session) -> Result<Reply<Value>> {
    let id = session.account_id;
    type Row = (
        Option<String>,
        i64,
        Option<i64>,
        Column<StorageRecord>,
        Option<Column<PasswordSlot>>,
        bool,
        bool,
    );
    let (email, used, quota, Column(storage_record), slot, linked, refused): Row = sqlx::query_as(
        "SELECT email, used_bytes + (SELECT COALESCE(sum(size), 0)::bigint FROM uploads
                                     WHERE account_id = $1 AND inbox_id IS NULL),
                quota_bytes, storage_record, password_slot, oidc_subject IS NOT NULL, sso_refused
         FROM accounts WHERE id = $1",
    )
    .bind(id)
    .fetch_one(&app.db)
    .await?;
    let sso = app
        .config
        .oidc
        .is_some()
        .then(|| json!({"linked": linked, "allowed": !refused}));
    Ok(Reply(json!({
        "account_id": id,
        "email": email,
        "used_bytes": used,
        "quota_bytes": quota,
        "storage_record": storage_record,
        "password_slot": slot.map(|Column(slot)| slot),
        "passkeys": passkeys::list(&app, id).await?,
        "sso": sso,
        "trusted_contact": super::trusted::contact_of(&app, id).await?,
    })))
}

#[derive(Deserialize)]
pub struct NewPassword {
    password_slot: PasswordSlot,
    login_key: Bytes32,
}

pub async fn change_password(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<NewPassword>,
) -> Result<StatusCode> {
    body.password_slot.check()?;
    let login_hash = app.hash_login_key(body.login_key).await?;
    let mut tx = app.db.begin().await?;
    lock_record(&mut tx, &session).await?;
    sqlx::query("UPDATE accounts SET password_slot = $2, login_hash = $3 WHERE id = $1")
        .bind(session.account_id)
        .bind(Column(&body.password_slot))
        .bind(login_hash)
        .execute(&mut *tx)
        .await?;
    sqlx::query("DELETE FROM sessions WHERE account_id = $1 AND id <> $2")
        .bind(session.account_id)
        .bind(session.id)
        .execute(&mut *tx)
        .await?;
    end_half_open(&mut tx, session.account_id).await?;
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Neither a half finished sign-in with the old password nor a television that someone else
/// connected may survive a new password.
pub async fn end_half_open(db: &mut PgConnection, account: Id) -> Result<()> {
    for query in [
        "DELETE FROM challenges WHERE account_id = $1",
        "DELETE FROM tv_sessions WHERE account_id = $1",
    ] {
        sqlx::query(query).bind(account).execute(&mut *db).await?;
    }
    Ok(())
}

/// Everything that changes when the account goes: its files, its albums, albums with its
/// files or comments, and albums it is a member of. Returned albums come with their owner.
async fn lock_everything(app: &App, id: Id) -> Result<(Write, Vec<(Id, Id)>, Vec<FileRow>)> {
    const ALBUMS: &str = "SELECT album_id FROM album_access WHERE account_id = $1
        UNION SELECT e.album_id FROM album_entries e JOIN files f ON f.id = e.file_id
              WHERE f.owner_id = $1
        UNION SELECT album_id FROM records WHERE author_id = $1 AND album_id IS NOT NULL";
    // Another device may add something between finding and locking. Then start again.
    for _ in 0..10 {
        let mut write = Write::begin(&app.db).await?;
        let found: Vec<Id> = sqlx::query_scalar(ALBUMS)
            .bind(id)
            .fetch_all(&mut *write.tx)
            .await?;
        let albums: Vec<(Id, Id)> = sqlx::query_as(
            "SELECT id, owner_id FROM albums WHERE id = ANY($1) ORDER BY id FOR NO KEY UPDATE",
        )
        .bind(&found)
        .fetch_all(&mut *write.tx)
        .await?;
        let files: Vec<FileRow> =
            sqlx::query_as("SELECT * FROM files WHERE owner_id = $1 ORDER BY id FOR NO KEY UPDATE")
                .bind(id)
                .fetch_all(&mut *write.tx)
                .await?;
        // A guest who is sending holds these and then needs the account.
        for query in [
            "SELECT 1 FROM links l JOIN albums a ON a.id = l.album_id WHERE a.owner_id = $1
             ORDER BY l.id FOR UPDATE OF l",
            "SELECT 1 FROM uploads WHERE account_id = $1 ORDER BY id FOR UPDATE",
        ] {
            sqlx::query(query).bind(id).execute(&mut *write.tx).await?;
        }
        // From here on nothing new can belong to this account.
        sqlx::query("SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE")
            .bind(id)
            .execute(&mut *write.tx)
            .await?;
        let now_found: Vec<Id> = sqlx::query_scalar(ALBUMS)
            .bind(id)
            .fetch_all(&mut *write.tx)
            .await?;
        if now_found.iter().all(|album| found.contains(album)) {
            return Ok((write, albums, files));
        }
    }
    Err(Error::RateLimited(2, Scope::Item))
}

pub async fn delete_account(State(app): State<App>, Fresh(session): Fresh) -> Result<StatusCode> {
    let id = session.account_id;
    let (mut write, albums, files) = lock_everything(&app, id).await?;
    lock_record(&mut write.tx, &session).await?;
    let entries: Vec<(Id, Id, Id)> = sqlx::query_as(
        "SELECT a.owner_id, e.album_id, e.file_id
         FROM album_entries e JOIN files f ON f.id = e.file_id JOIN albums a ON a.id = e.album_id
         WHERE f.owner_id = $1 AND a.owner_id <> $1",
    )
    .bind(id)
    .fetch_all(&mut *write.tx)
    .await?;
    let records: Vec<(Id, Id, Id, i64)> = sqlx::query_as(
        "SELECT a.owner_id, r.album_id, r.id, COALESCE(octet_length(r.sealed), 0)::bigint
         FROM records r JOIN albums a ON a.id = r.album_id
         WHERE r.author_id = $1 AND a.owner_id <> $1",
    )
    .bind(id)
    .fetch_all(&mut *write.tx)
    .await?;
    write.touch_files(&files, true).await?;
    for (album, owner) in &albums {
        if *owner == id {
            let accounts = crate::sync::album_accounts(&mut write.tx, *album).await?;
            write.touch_whole_album(*album, &accounts).await?;
        } else {
            write.touch_album(*album, &[Object::Album(*album)]).await?;
        }
    }
    write.prepare_removal(&app, [Target::Account(id)]).await?;
    let others = albums
        .iter()
        .filter(|(_, owner)| *owner != id)
        .map(|(album, owner)| Target::Album {
            owner: *owner,
            album: *album,
        });
    write.prepare(&app, others).await?;
    let mut gone = Vec::new();
    for (owner, album, file) in entries {
        gone.push(store::entry_path(owner, album, file));
    }
    for (owner, album, record, size) in records {
        write
            .touch_album(album, &[Object::AlbumRecord { album, record }])
            .await?;
        write.charge(owner, -size);
        gone.push(store::album_record_path(owner, album, record));
    }
    mirror::delete(&app, &gone).await?;
    sqlx::query("DELETE FROM uploads WHERE account_id = $1")
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    sqlx::query("DELETE FROM accounts WHERE id = $1")
        .bind(id)
        .execute(&mut *write.tx)
        .await?;
    for (album, owner) in albums {
        if owner != id {
            let row = sqlx::query_as("SELECT * FROM albums WHERE id = $1")
                .bind(album)
                .fetch_one(&mut *write.tx)
                .await?;
            let sidecar = album_sidecar(&mut write.tx, &row).await?;
            app.store
                .put_json(&store::album_path(owner, album), &sidecar)
                .await?;
        }
    }
    write.commit().await?;
    tokio::spawn(async move { repair::run(&app, &[Target::Account(id)]).await });
    Ok(StatusCode::NO_CONTENT)
}
