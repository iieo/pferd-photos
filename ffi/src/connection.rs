use std::sync::Arc;

use photo_client::*;

use crate::{
    PhotoSession,
    runtime::{blocking, run},
};

/// A server before anyone has signed in.
#[derive(uniffi::Object)]
pub struct PhotoServer(Arc<Connection>);

/// Remembers the entered password in derived form while the system asks for the passkey.
#[derive(uniffi::Object)]
pub struct PendingPasskey(PasskeyStep);

#[uniffi::export]
impl PendingPasskey {
    pub fn request(&self) -> PasskeyRequest {
        self.0.request.clone()
    }
}

/// The identity is proven, the library is still locked.
#[derive(uniffi::Object)]
pub struct PendingSso(SsoStep);

#[uniffi::export]
impl PendingSso {
    pub fn email(&self) -> String {
        self.0.email.clone()
    }
}

#[derive(uniffi::Enum)]
pub enum SignIn {
    SignedIn {
        session: Arc<PhotoSession>,
    },
    /// Show the passkey dialog and pass its answer to `finish_passkey`.
    PasskeyNeeded {
        step: Arc<PendingPasskey>,
    },
}

impl From<LoginOutcome> for SignIn {
    fn from(outcome: LoginOutcome) -> Self {
        match outcome {
            LoginOutcome::SignedIn(session) => Self::SignedIn {
                session: PhotoSession::new(*session),
            },
            LoginOutcome::PasskeyNeeded(step) => Self::PasskeyNeeded {
                step: Arc::new(PendingPasskey(step)),
            },
        }
    }
}

#[derive(uniffi::Enum)]
pub enum SsoSignIn {
    /// Ask for the password or the recovery words.
    Locked { step: Arc<PendingSso> },
    /// Show the passkey dialog and pass its answer to `finish_sso_passkey`.
    PasskeyNeeded { request: PasskeyRequest },
    /// There is no account yet. Register with `RegistrationProof::Sso`.
    Unknown { ticket: String, email: String },
}

impl From<SsoOutcome> for SsoSignIn {
    fn from(outcome: SsoOutcome) -> Self {
        match outcome {
            SsoOutcome::Locked(step) => Self::Locked {
                step: Arc::new(PendingSso(*step)),
            },
            SsoOutcome::PasskeyNeeded(request) => Self::PasskeyNeeded { request },
            SsoOutcome::Unknown { ticket, email } => Self::Unknown { ticket, email },
        }
    }
}

#[derive(uniffi::Record)]
pub struct NewRegistration {
    pub session: Arc<PhotoSession>,
    /// 24 words. Show them now, later they are available from `recovery_words`.
    pub recovery_words: String,
}

impl From<Registered> for NewRegistration {
    fn from(new: Registered) -> Self {
        Self {
            session: PhotoSession::new(new.session),
            recovery_words: new.recovery_words.to_string(),
        }
    }
}

#[uniffi::export]
impl PhotoServer {
    #[uniffi::constructor]
    pub fn new(config: ClientConfig) -> Result<Arc<Self>> {
        Ok(Arc::new(Self(Arc::new(Connection::new(&config)?))))
    }

    pub async fn server(&self) -> Result<ServerDetails> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.server().await }).await
    }

    pub async fn request_email_code(&self, email: String, purpose: CodePurpose) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.request_email_code(&email, purpose).await }).await
    }

    pub async fn register(
        &self,
        email: String,
        proof: RegistrationProof,
        invite: Option<String>,
        password: String,
    ) -> Result<NewRegistration> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .register(&email, proof, invite.as_deref(), password)
                .await
                .map(Into::into)
        })
        .await
    }

    pub async fn login(&self, email: String, password: String) -> Result<SignIn> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.login(&email, password).await.map(Into::into) }).await
    }

    /// `credential_json` is the answer of the system's passkey dialog.
    pub async fn finish_passkey(
        &self,
        step: Arc<PendingPasskey>,
        credential_json: String,
    ) -> Result<Arc<PhotoSession>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .finish_passkey(&step.0, &credential_json)
                .await
                .map(PhotoSession::new)
        })
        .await
    }

    pub fn start_sso(&self) -> Result<SsoRequest> {
        self.0.start_sso()
    }

    /// `Unauthorized` if it took too long, or if the person has switched it off for the account.
    pub async fn finish_sso(&self, code: String, verifier: String) -> Result<SsoSignIn> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.finish_sso(&code, &verifier).await.map(Into::into) }).await
    }

    pub async fn finish_sso_passkey(
        &self,
        challenge_id: String,
        credential_json: String,
    ) -> Result<Arc<PendingSso>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .finish_sso_passkey(&challenge_id, &credential_json)
                .await
                .map(PendingSso)
                .map(Arc::new)
        })
        .await
    }

    /// Can be tried again after a wrong password.
    pub async fn unlock_with_password(
        &self,
        step: Arc<PendingSso>,
        password: String,
    ) -> Result<Arc<PhotoSession>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .unlock_with_password(&step.0, password)
                .await
                .map(PhotoSession::new)
        })
        .await
    }

    pub async fn unlock_with_recovery_words(
        &self,
        step: Arc<PendingSso>,
        words: String,
    ) -> Result<Arc<PhotoSession>> {
        let inner = Arc::clone(&self.0);
        blocking(move || {
            inner
                .unlock_with_recovery_words(&step.0, words)
                .map(PhotoSession::new)
        })
        .await
    }

    /// Ends the session the server has already opened, if the person gives up.
    pub async fn cancel_sso(&self, step: Arc<PendingSso>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.cancel_sso(&step.0).await }).await
    }

    /// Sets a new password with the 24 words. Signs out all devices and removes passkeys.
    pub async fn recover(
        &self,
        email: String,
        words: String,
        new_password: String,
    ) -> Result<Arc<PhotoSession>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .recover(&email, words, new_password)
                .await
                .map(PhotoSession::new)
        })
        .await
    }

    /// After the server has lost its database it only knows the account number. `code` comes
    /// from `request_email_code`.
    pub async fn recover_from_storage(
        &self,
        account_id: String,
        email: String,
        code: String,
        words: String,
        new_password: String,
    ) -> Result<Arc<PhotoSession>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .recover_from_storage(&account_id, &email, &code, words, new_password)
                .await
                .map(PhotoSession::new)
        })
        .await
    }
}
