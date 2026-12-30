use std::path::PathBuf;

use photo_core::{KdfParams, Key, NewAccount, PasswordKeys, RecoveryKey, SALT_LEN, Unlocked};
use reqwest::Method;
use rusqlite::OptionalExtension;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, Zeroizing};

use crate::{
    ClientError, Result, Session,
    db::set_meta,
    encoding::{Bytes, Id, to_base64},
    http::{Http, ServerUrl},
    model,
    session::{Directories, Start},
    sync::COMPLETE,
    types::{
        AccountInfo, ClientConfig, CodePurpose, DeviceSession, PasskeyInfo, PasskeyRequest,
        Registration, RegistrationProof, ServerDetails, SsoRequest, SsoStatus, TrustedContactInfo,
    },
    wire,
};

const MIN_PASSWORD_CHARS: usize = 10;

/// A server before anyone has signed in.
pub struct Connection {
    http: Http,
    directories: Directories,
    device_name: String,
    allow_http: bool,
}

pub enum LoginOutcome {
    SignedIn(Box<Session>),
    /// Ask for the passkey and pass the answer to `Connection::finish_passkey`.
    PasskeyNeeded(PasskeyStep),
}

/// Remembers the derived password key while the system asks for the passkey.
pub struct PasskeyStep {
    pub request: PasskeyRequest,
    email: String,
    keys: PasswordKeys,
}

pub enum SsoOutcome {
    /// Continue with `Connection::unlock_with_password` or `unlock_with_recovery_words`.
    Locked(Box<SsoStep>),
    /// Pass the answer to `Connection::finish_sso_passkey`.
    PasskeyNeeded(PasskeyRequest),
    /// There is no account yet. `ticket` replaces the code from the e-mail.
    Unknown { ticket: String, email: String },
}

/// Someone has proven who they are at the identity provider. The library is still locked,
/// because the server cannot open it.
pub struct SsoStep {
    pub email: String,
    http: Http,
    token: Zeroizing<String>,
    slot: photo_core::PasswordSlot,
    storage: photo_core::StorageRecord,
}

pub struct Registered {
    pub session: Session,
    /// 24 words. Shown once now, later through `Session::recovery_words`.
    pub recovery_words: Zeroizing<String>,
}

fn user_agent(version: &str) -> String {
    let version = model::clean(version, 20);
    let is_plain = version
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'.');
    format!("photo-client/{}", if is_plain { &version } else { "0" })
}

pub(crate) fn directories(config: &ClientConfig) -> Result<Directories> {
    let absolute = |path: &str, field: &str| {
        let path = PathBuf::from(path);
        if path.is_absolute() {
            Ok(path)
        } else {
            Err(ClientError::input(field))
        }
    };
    Ok(Directories {
        data: absolute(&config.data_dir, "data_dir")?,
        cache: absolute(&config.cache_dir, "cache_dir")?,
    })
}

/// Argon2 needs a second and 128 MiB, so it must not run on a thread that serves requests.
async fn derive(
    password: Zeroizing<String>,
    salt: [u8; SALT_LEN],
    params: KdfParams,
) -> Result<PasswordKeys> {
    tokio::task::spawn_blocking(move || PasswordKeys::derive(&password, &salt, params))
        .await?
        .map_err(Into::into)
}

fn check_new_password(password: &str) -> Result<()> {
    if password.chars().count() < MIN_PASSWORD_CHARS || password.len() > 1024 {
        return Err(ClientError::input("password"));
    }
    Ok(())
}

fn login_key(key: &Key) -> wire::Secret {
    Bytes(key.expose().to_vec())
}

fn clean_email(email: &str) -> Result<String> {
    let email = email.trim().to_lowercase();
    if email.len() > 254 || !email.contains('@') || email.contains(char::is_whitespace) {
        return Err(ClientError::input("email"));
    }
    Ok(email)
}

impl Session {
    /// Opens the session that was saved in the keychain. Works offline and never deletes
    /// anything the account still needs. The errors say what helps:
    ///
    /// - `NewerVersion`: this app is too old for the data. Keep everything and update it.
    /// - `InvalidInput` with `session`: the content of the keychain is damaged. Sign in again.
    /// - `DatabaseDamaged`: sign in again, that replaces the database.
    /// - `File` and `Database`: may pass, for example when the device was not unlocked yet or
    ///   is full. Try again.
    ///
    /// Whether the server still accepts the session only shows with the first request, as
    /// `Unauthorized`. Then call `close`, sign in again and leave everything as it is.
    pub fn resume(config: &ClientConfig, mut keychain_secret: Vec<u8>) -> Result<Self> {
        let agent = user_agent(&config.app_version);
        let session = Self::restore(&directories(config)?, &keychain_secret, &agent);
        keychain_secret.zeroize();
        session
    }
}

/// Every way into an account keeps what this device already has of it, including the queue, if
/// it comes from the same server, see `Session::kept_local_data`. Everything else is replaced,
/// but only after the server has accepted the sign-in. After an error nothing has changed.
/// `close` a session that is still open before.
impl Connection {
    pub fn new(config: &ClientConfig) -> Result<Self> {
        let server = ServerUrl::parse(&config.server_url, config.allow_http)?;
        let device_name = model::clean(&config.device_name, 100);
        Ok(Self {
            http: Http::new(server, &user_agent(&config.app_version))?,
            directories: directories(config)?,
            device_name: if device_name.is_empty() {
                "App".to_owned()
            } else {
                device_name
            },
            allow_http: config.allow_http,
        })
    }

    pub async fn server(&self) -> Result<ServerDetails> {
        let info: wire::ServerInfo = self.http.get("/v1/server").await?;
        if info.api != 1 {
            return Err(ClientError::NewerVersion);
        }
        // These become links in the app.
        let web = |url: Option<String>| {
            url.filter(|url| {
                url::Url::parse(url).is_ok_and(|url| matches!(url.scheme(), "https" | "http"))
            })
        };
        Ok(ServerDetails {
            name: model::clean(&info.name, 100),
            version: model::clean(&info.version, 50),
            registration: match info.registration.as_str() {
                "open" => Registration::Open,
                "invite" => Registration::Invite,
                _ => Registration::Closed,
            },
            sso: info.sso,
            source_url: web(info.source_url),
            imprint_url: web(info.imprint_url),
            privacy_url: web(info.privacy_url),
            max_file_bytes: info.max_file_bytes,
        })
    }

    pub async fn request_email_code(&self, email: &str, purpose: CodePurpose) -> Result<()> {
        let purpose = match purpose {
            CodePurpose::Register => "register",
            CodePurpose::RecoverFromStorage => "claim",
        };
        let body = json!({"email": clean_email(email)?, "purpose": purpose});
        self.http
            .send_only(Method::POST, "/v1/accounts/verify-email", &body)
            .await
    }

    pub async fn register(
        &self,
        email: &str,
        proof: RegistrationProof,
        invite: Option<&str>,
        password: String,
    ) -> Result<Registered> {
        let password = Zeroizing::new(password);
        let email = clean_email(email)?;
        check_new_password(&password)?;
        let new =
            tokio::task::spawn_blocking(move || NewAccount::create(&password, KdfParams::ACCOUNT))
                .await??;
        let recovery_words = new.recovery_key.to_words()?;
        let mut body = json!({
            "email": email,
            "account_id": Id(new.unlocked.account_id().0),
            "password_slot": wire::PasswordSlot::from(&new.record.password),
            "storage_record": wire::StorageRecord::from(&new.record.storage),
            "login_key": login_key(&new.login_key),
            "device_name": self.device_name,
        });
        if let Some(map) = body.as_object_mut() {
            let (field, value) = match &proof {
                RegistrationProof::EmailCode { code } => ("code", code.trim()),
                RegistrationProof::Sso { ticket } => ("sso_ticket", ticket.as_str()),
            };
            map.insert(field.to_owned(), value.into());
            if let Some(invite) = invite {
                map.insert("invite".to_owned(), invite.trim().into());
            }
        }
        let answer: wire::NewSession = self.http.send(Method::POST, "/v1/accounts", &body).await?;
        let session = self.start(answer.token, email, new.unlocked, new.record.storage)?;
        // No other device can have made a link yet.
        session.db.write(|t| set_meta(t, COMPLETE, "1"))?;
        Ok(Registered {
            session,
            recovery_words,
        })
    }

    pub async fn login(&self, email: &str, password: String) -> Result<LoginOutcome> {
        let password = Zeroizing::new(password);
        let email = clean_email(email)?;
        let params: wire::PasswordParams = self
            .http
            .send(Method::POST, "/v1/login/start", &json!({"email": email}))
            .await?;
        let (salt, params) = params.checked()?;
        let keys = derive(password, salt, params).await?;
        let body = json!({
            "email": email,
            "login_key": login_key(&keys.login),
            "device_name": self.device_name,
        });
        let answer = self.http.send(Method::POST, "/v1/login", &body).await;
        match answer.map_err(wrong_password)? {
            wire::LoginAnswer::Done(done) => {
                let session = self.unlock(done, email, &keys)?;
                Ok(LoginOutcome::SignedIn(Box::new(session)))
            }
            wire::LoginAnswer::SecondFactor { second_factor } => {
                Ok(LoginOutcome::PasskeyNeeded(PasskeyStep {
                    request: passkey_request(second_factor)?,
                    email,
                    keys,
                }))
            }
        }
    }

    /// `credential_json` is the answer of the system's passkey dialog.
    pub async fn finish_passkey(
        &self,
        step: &PasskeyStep,
        credential_json: &str,
    ) -> Result<Session> {
        let body = json!({
            "challenge_id": step.request.challenge_id,
            "credential": credential(credential_json)?,
            "device_name": self.device_name,
        });
        let done = self
            .http
            .send(Method::POST, "/v1/login/passkey", &body)
            .await?;
        self.unlock(done, step.email.clone(), &step.keys)
    }

    fn unlock(&self, done: wire::LoginDone, email: String, keys: &PasswordKeys) -> Result<Session> {
        let record = photo_core::AccountRecord {
            password: done.password_slot.try_into()?,
            storage: done.storage_record.try_into()?,
        };
        same_account(done.account_id, &record.storage)?;
        let unlocked = Unlocked::with_password(&record, keys)?;
        self.start(done.token, email, unlocked, record.storage)
    }

    fn start(
        &self,
        token: String,
        email: String,
        unlocked: Unlocked,
        storage: photo_core::StorageRecord,
    ) -> Result<Session> {
        Session::start(
            &self.directories,
            Start {
                http: self.http.clone(),
                token: Zeroizing::new(token),
                email,
                unlocked,
                storage,
                allow_http: self.allow_http,
                is_new: true,
            },
        )
    }

    pub fn start_sso(&self) -> Result<SsoRequest> {
        let verifier = to_base64(Key::generate()?.expose());
        let challenge: [u8; 32] = Sha256::digest(&verifier).into();
        let path = format!("/v1/sso/start?challenge={}", to_base64(&challenge));
        Ok(SsoRequest {
            url: self.http.server().join(&path),
            verifier,
        })
    }

    /// `Unauthorized` if it took too long, or if the person has switched it off for the account.
    pub async fn finish_sso(&self, code: &str, verifier: &str) -> Result<SsoOutcome> {
        let body = json!({
            "code": code,
            "verifier": verifier,
            "device_name": self.device_name,
        });
        match self
            .http
            .send(Method::POST, "/v1/sso/finish", &body)
            .await?
        {
            wire::SsoAnswer::Done(done) => {
                Ok(SsoOutcome::Locked(Box::new(self.sso_step(done).await?)))
            }
            wire::SsoAnswer::SecondFactor { second_factor } => {
                passkey_request(second_factor).map(SsoOutcome::PasskeyNeeded)
            }
            wire::SsoAnswer::Registration { registration } => Ok(SsoOutcome::Unknown {
                email: clean_email(&registration.email)?,
                ticket: registration.sso_ticket,
            }),
        }
    }

    pub async fn finish_sso_passkey(
        &self,
        challenge_id: &str,
        credential_json: &str,
    ) -> Result<SsoStep> {
        let body = json!({
            "challenge_id": challenge_id,
            "credential": credential(credential_json)?,
        });
        let done = self
            .http
            .send(Method::POST, "/v1/login/passkey", &body)
            .await?;
        self.sso_step(done).await
    }

    async fn sso_step(&self, done: wire::LoginDone) -> Result<SsoStep> {
        let storage: photo_core::StorageRecord = done.storage_record.try_into()?;
        same_account(done.account_id, &storage)?;
        let token = Zeroizing::new(done.token);
        let http = self.http.with_token(&token)?;
        let account: wire::Account = http.get("/v1/account").await?;
        Ok(SsoStep {
            email: clean_email(&account.email)?,
            http,
            token,
            slot: done.password_slot.try_into()?,
            storage,
        })
    }

    /// Can be tried again after a wrong password.
    pub async fn unlock_with_password(&self, step: &SsoStep, password: String) -> Result<Session> {
        let password = Zeroizing::new(password);
        let keys = derive(password, step.slot.salt, step.slot.params).await?;
        let record = photo_core::AccountRecord {
            password: step.slot.clone(),
            storage: step.storage.clone(),
        };
        let unlocked =
            Unlocked::with_password(&record, &keys).map_err(|_| ClientError::WrongPassword)?;
        self.open_sso(step, unlocked)
    }

    pub fn unlock_with_recovery_words(&self, step: &SsoStep, words: String) -> Result<Session> {
        let recovery = RecoveryKey::from_words(&Zeroizing::new(words))?;
        let unlocked = Unlocked::with_recovery_key(&step.storage, &recovery)
            .map_err(|_| ClientError::WrongRecoveryKey)?;
        self.open_sso(step, unlocked)
    }

    /// Ends the session the server has already opened, if the person gives up.
    pub async fn cancel_sso(&self, step: &SsoStep) -> Result<()> {
        step.http.call(Method::POST, "/v1/logout").await
    }

    fn open_sso(&self, step: &SsoStep, unlocked: Unlocked) -> Result<Session> {
        self.start(
            step.token.to_string(),
            step.email.clone(),
            unlocked,
            step.storage.clone(),
        )
    }

    /// Sets a new password with the 24 words. Signs out all devices and removes passkeys.
    pub async fn recover(
        &self,
        email: &str,
        words: String,
        new_password: String,
    ) -> Result<Session> {
        let email = clean_email(email)?;
        let body = json!({"email": email});
        self.prove(
            "/v1/recovery",
            &body,
            None,
            None,
            email,
            words,
            new_password,
        )
        .await
    }

    /// After the server has lost its database it only knows the account number. `code` comes
    /// from `request_email_code`.
    pub async fn recover_from_storage(
        &self,
        account_id: &str,
        email: &str,
        code: &str,
        words: String,
        new_password: String,
    ) -> Result<Session> {
        let account = Id::parse(account_id.trim())?;
        let body = json!({"account_id": account});
        let email = clean_email(email)?;
        self.prove(
            "/v1/recovery/claim",
            &body,
            Some(account),
            Some(code.trim()),
            email,
            words,
            new_password,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn prove(
        &self,
        path: &str,
        start: &Value,
        account: Option<Id>,
        code: Option<&str>,
        email: String,
        words: String,
        new_password: String,
    ) -> Result<Session> {
        #[derive(serde::Deserialize)]
        struct Challenge {
            challenge: Bytes<32>,
            storage_record: wire::StorageRecord,
        }

        let (words, new_password) = (Zeroizing::new(words), Zeroizing::new(new_password));
        check_new_password(&new_password)?;
        let recovery = RecoveryKey::from_words(&words)?;
        let answer: Challenge = self
            .http
            .send(Method::POST, &format!("{path}/start"), start)
            .await?;
        let storage: photo_core::StorageRecord = answer.storage_record.try_into()?;
        if account.is_some_and(|account| account.0 != storage.account_id.0) {
            return Err(ClientError::invalid("account_id"));
        }
        let unlocked = Unlocked::with_recovery_key(&storage, &recovery)
            .map_err(|_| ClientError::WrongRecoveryKey)?;
        let challenge = <[u8; 32]>::try_from(answer.challenge.0.as_slice())
            .map_err(|_| ClientError::invalid("challenge"))?;
        let signature = unlocked
            .identity()
            .prove_recovery(&self.http.server().name(), &challenge);
        let (unlocked, slot, login) = tokio::task::spawn_blocking(move || {
            let (slot, login) = unlocked.set_password(&new_password, KdfParams::ACCOUNT)?;
            Ok::<_, photo_core::Error>((unlocked, slot, login))
        })
        .await??;
        let mut body = json!({
            "challenge": answer.challenge,
            "signature": to_base64(&signature),
            "password_slot": wire::PasswordSlot::from(&slot),
            "login_key": login_key(&login),
            "device_name": self.device_name,
        });
        if let (Some(code), Some(map)) = (code, body.as_object_mut()) {
            map.insert("email".to_owned(), email.clone().into());
            map.insert("code".to_owned(), code.into());
        }
        let done: wire::NewSession = self
            .http
            .send(Method::POST, &format!("{path}/finish"), &body)
            .await?;
        same_account(done.account_id, &storage)?;
        self.start(done.token, email, unlocked, storage)
    }
}

fn same_account(account: Id, storage: &photo_core::StorageRecord) -> Result<()> {
    if account.0 == storage.account_id.0 {
        Ok(())
    } else {
        Err(ClientError::invalid("account_id"))
    }
}

fn wrong_password(error: ClientError) -> ClientError {
    match error {
        ClientError::Unauthorized => ClientError::WrongPassword,
        other => other,
    }
}

fn passkey_request(factor: wire::SecondFactor) -> Result<PasskeyRequest> {
    if factor.challenge_id.len() > 512 || !factor.options.is_object() {
        return Err(ClientError::invalid("second_factor"));
    }
    Ok(PasskeyRequest {
        challenge_id: factor.challenge_id,
        options_json: factor.options.to_string(),
    })
}

fn credential(json: &str) -> Result<Value> {
    serde_json::from_str::<Value>(json)
        .ok()
        .filter(Value::is_object)
        .ok_or_else(|| ClientError::input("credential"))
}

impl Session {
    pub async fn account(&self) -> Result<AccountInfo> {
        let account: wire::Account = self.http.get("/v1/account").await?;
        let known_email = match &account.trusted_contact {
            Some(contact) => self.db.read(|c| {
                let email: Option<String> = c
                    .prepare_cached("SELECT email FROM people WHERE account_id = ?")?
                    .query_row([contact.account_id], |row| row.get(0))
                    .optional()?;
                Ok(email)
            })?,
            None => None,
        };
        Ok(AccountInfo {
            account_id: account.account_id.to_string(),
            email: account.email,
            used_bytes: account.used_bytes,
            quota_bytes: account.quota_bytes,
            passkeys: account
                .passkeys
                .into_iter()
                .map(|passkey| PasskeyInfo {
                    id: passkey.id,
                    name: model::clean(&passkey.name, 100),
                    created_at: passkey.created_at,
                })
                .collect(),
            trusted_contact: account.trusted_contact.map(|contact| TrustedContactInfo {
                account_id: contact.account_id.to_string(),
                email: known_email.unwrap_or_default(),
                wait_days: contact.wait_days,
                requested_at: contact.requested_at,
                available_at: contact.available_at,
                claimed_at: contact.claimed_at,
            }),
            sso: account.sso.map(|sso| SsoStatus {
                is_linked: sso.linked,
                is_allowed: sso.allowed,
            }),
        })
    }

    /// Needs a confirmed session. `false` also ends the link, and signing in that way fails with
    /// `Unauthorized` until it is allowed again.
    pub async fn set_sso_allowed(&self, is_allowed: bool) -> Result<()> {
        self.http
            .send_only(
                Method::PUT,
                "/v1/account/sso",
                &json!({"allowed": is_allowed}),
            )
            .await
            .map_err(ClientError::of_change)
    }

    pub async fn devices(&self) -> Result<Vec<DeviceSession>> {
        let sessions: wire::Sessions = self.http.get("/v1/sessions").await?;
        Ok(sessions
            .sessions
            .into_iter()
            .map(|session| DeviceSession {
                id: session.id,
                device_name: model::clean(&session.device_name, 100),
                created_at: session.created_at,
                last_used_at: session.last_used_at,
                is_current: session.current,
            })
            .collect())
    }

    pub async fn sign_out_device(&self, id: &str) -> Result<()> {
        let path = format!("/v1/sessions/{}", segment(id)?);
        self.http.call(Method::DELETE, &path).await
    }

    /// Removes everything from this device, also when the server cannot be reached. Returns
    /// whether the server knows about it. Only for someone who wants to leave: when the server
    /// has ended the session, use `close`. Fails with `Closed` and deletes nothing if this
    /// session was closed before, because another one may use the same files now.
    pub async fn sign_out(&self) -> Result<bool> {
        let told = self.http.call(Method::POST, "/v1/logout").await;
        let _nothing_runs = self.end_work().await;
        self.wipe()?;
        Ok(matches!(told, Ok(()) | Err(ClientError::Unauthorized)))
    }

    /// Needed before sensitive changes, valid for 10 minutes. With a passkey the answer is a
    /// request to pass on to `confirm_passkey`.
    pub async fn confirm(&self, password: String) -> Result<Option<PasskeyRequest>> {
        #[derive(serde::Deserialize)]
        struct Answer {
            second_factor: wire::SecondFactor,
        }

        let password = Zeroizing::new(password);
        let params: wire::PasswordParams = self
            .http
            .send(
                Method::POST,
                "/v1/login/start",
                &json!({"email": self.email}),
            )
            .await?;
        let (salt, params) = params.checked()?;
        let keys = derive(password, salt, params).await?;
        let request = self
            .http
            .request(Method::POST, "/v1/session/confirm")
            .json(&json!({"login_key": login_key(&keys.login)}));
        let response = match self.http.checked(request).await {
            Err(ClientError::Forbidden) => return Err(ClientError::WrongPassword),
            other => other?,
        };
        if response.status() == reqwest::StatusCode::NO_CONTENT {
            return Ok(None);
        }
        let answer: Answer = crate::http::small_json(response).await?;
        passkey_request(answer.second_factor).map(Some)
    }

    pub async fn confirm_passkey(&self, challenge_id: &str, credential_json: &str) -> Result<()> {
        let body = json!({
            "challenge_id": challenge_id,
            "credential": credential(credential_json)?,
        });
        self.http
            .send_only(Method::POST, "/v1/session/confirm", &body)
            .await
    }

    /// Needs a confirmed session. Signs out all other devices.
    pub async fn change_password(&self, new_password: String) -> Result<()> {
        let new_password = Zeroizing::new(new_password);
        check_new_password(&new_password)?;
        // `Unlocked` stays with the session, so the work is done on a copy.
        let master = self.unlocked.master_key().clone();
        let storage = self.storage();
        let (slot, login) = tokio::task::spawn_blocking(move || {
            Unlocked::with_master_key(&storage, master)?
                .set_password(&new_password, KdfParams::ACCOUNT)
        })
        .await??;
        let body = json!({
            "password_slot": wire::PasswordSlot::from(&slot),
            "login_key": login_key(&login),
        });
        self.http
            .send_only(Method::PUT, "/v1/account/password", &body)
            .await
            .map_err(ClientError::of_change)
    }

    /// Needs a confirmed session. Returns what WebAuthn calls
    /// `PublicKeyCredentialCreationOptions`, and an id for `finish_adding_passkey`.
    pub async fn start_adding_passkey(&self) -> Result<PasskeyRequest> {
        let factor: wire::SecondFactor = self
            .http
            .send(Method::POST, "/v1/account/passkeys/start", &json!({}))
            .await
            .map_err(ClientError::of_change)?;
        passkey_request(factor)
    }

    pub async fn finish_adding_passkey(
        &self,
        challenge_id: &str,
        name: &str,
        credential_json: &str,
    ) -> Result<()> {
        let body = json!({
            "challenge_id": challenge_id,
            "name": model::check_text("name", name, 100)?,
            "credential": credential(credential_json)?,
        });
        self.http
            .send_only(Method::POST, "/v1/account/passkeys", &body)
            .await
            .map_err(ClientError::of_change)
    }

    pub async fn remove_passkey(&self, id: &str) -> Result<()> {
        let path = format!("/v1/account/passkeys/{}", segment(id)?);
        self.http
            .call(Method::DELETE, &path)
            .await
            .map_err(ClientError::of_change)
    }

    /// Needs a confirmed session. Deletes the account with all files on the server and
    /// everything on this device. `Unauthorized` can also mean that an earlier attempt has
    /// worked and only its answer got lost.
    pub async fn delete_account(&self) -> Result<()> {
        self.http.call(Method::DELETE, "/v1/account").await?;
        let _nothing_runs = self.end_work().await;
        self.wipe()
    }
}

/// An id chosen by the server, before it becomes part of an address.
pub(crate) fn segment(id: &str) -> Result<&str> {
    let is_plain = !id.is_empty()
        && id.len() <= 512
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b));
    if is_plain {
        Ok(id)
    } else {
        Err(ClientError::input("id"))
    }
}
