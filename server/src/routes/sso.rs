use axum::{Json as Reply, extract::State, http::StatusCode, response::Redirect};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use subtle::ConstantTimeEq;

use super::{
    accounts::{SsoIdentity, finish_first_factor},
    trusted::lock_record,
};
use crate::{
    auth::Fresh,
    challenge,
    error::{Error, Result},
    limits::{self, ClientIp},
    oidc::Oidc,
    state::App,
    types::{Bytes32, Id, Json, Query, encode, label, random, sha256},
};

#[derive(Deserialize)]
pub struct Allow {
    allowed: bool,
}

/// Without `allowed` the connection ends, and the next sign-in with SSO does not bring it back.
pub async fn allow(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<Allow>,
) -> Result<StatusCode> {
    let mut tx = app.db.begin().await?;
    lock_record(&mut tx, &session).await?;
    sqlx::query(
        "UPDATE accounts SET sso_refused = NOT $2,
             oidc_issuer = CASE WHEN $2 THEN oidc_issuer END,
             oidc_subject = CASE WHEN $2 THEN oidc_subject END
         WHERE id = $1",
    )
    .bind(session.account_id)
    .bind(body.allowed)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}

fn oidc(app: &App) -> Result<&Oidc> {
    app.oidc.as_ref().ok_or(Error::NotFound)
}

fn redirect_uri(app: &App) -> String {
    app.config.link("v1/sso/callback")
}

#[derive(Serialize, Deserialize)]
struct Flow {
    verifier: String,
    nonce: String,
    app_challenge: Bytes32,
}

#[derive(Serialize, Deserialize)]
struct Outcome {
    identity: SsoIdentity,
    app_challenge: Bytes32,
}

#[derive(Deserialize)]
pub struct Start {
    /// SHA-256 of a random value that only the app knows. Another app that catches the
    /// redirect cannot finish the sign-in.
    challenge: Bytes32,
}

pub async fn start(
    State(app): State<App>,
    ip: ClientIp,
    Query(query): Query<Start>,
) -> Result<Redirect> {
    let oidc = oidc(&app)?;
    app.limits.check(limits::SSO_IP, ip)?;
    let flow = Flow {
        verifier: encode(random::<32>()?),
        nonce: encode(random::<32>()?),
        app_challenge: query.challenge,
    };
    let state = challenge::create(&app, "sso", None, &flow).await?;
    let url = oidc
        .authorization_url(
            &redirect_uri(&app),
            &state,
            &flow.nonce,
            &encode(sha256(&flow.verifier)),
        )
        .await?;
    Ok(Redirect::to(url.as_str()))
}

#[derive(Deserialize)]
pub struct Callback {
    code: Option<String>,
    state: Option<String>,
}

pub async fn callback(
    State(app): State<App>,
    ip: ClientIp,
    Query(query): Query<Callback>,
) -> Result<Redirect> {
    let oidc = oidc(&app)?;
    app.limits.check(limits::SSO_IP, ip)?;
    let mut url = oidc.config.app_url.clone();
    match receive(&app, oidc, query).await {
        Ok(code) => {
            url.query_pairs_mut().append_pair("code", &code);
        }
        Err(error) => {
            tracing::warn!(%error, "a sign-in with SSO failed");
            url.query_pairs_mut().append_pair("error", "sso_failed");
        }
    }
    Ok(Redirect::to(url.as_str()))
}

async fn receive(app: &App, oidc: &Oidc, query: Callback) -> Result<String> {
    let state = query.state.ok_or(Error::Unauthorized)?;
    let (_, flow) = challenge::take::<Flow>(app, "sso", &state).await?;
    let code = query.code.ok_or(Error::Unauthorized)?;
    let identity = oidc
        .exchange(&redirect_uri(app), &code, &flow.verifier, &flow.nonce)
        .await?;
    let outcome = Outcome {
        identity: SsoIdentity {
            issuer: identity.issuer,
            subject: identity.subject,
            email: identity.email,
        },
        app_challenge: flow.app_challenge,
    };
    challenge::create(app, "sso-done", None, &outcome).await
}

#[derive(Deserialize)]
pub struct Finish {
    code: String,
    verifier: String,
    device_name: String,
}

/// The new session is not fresh, because nobody has shown the password yet.
pub async fn finish(
    State(app): State<App>,
    ip: ClientIp,
    Json(body): Json<Finish>,
) -> Result<Reply<Value>> {
    oidc(&app)?;
    app.limits.check(limits::SSO_IP, ip)?;
    let device_name = label(&body.device_name)?;
    let (_, outcome) = challenge::take::<Outcome>(&app, "sso-done", &body.code).await?;
    if !bool::from(sha256(&body.verifier).ct_eq(&outcome.app_challenge.0)) {
        return Err(Error::Unauthorized);
    }
    let identity = outcome.identity;
    let linked: Option<Id> =
        sqlx::query_scalar("SELECT id FROM accounts WHERE oidc_issuer = $1 AND oidc_subject = $2")
            .bind(&identity.issuer)
            .bind(&identity.subject)
            .fetch_optional(&app.db)
            .await?;
    let account = match linked {
        Some(account) => Some(account),
        None => {
            let account: Option<Id> = sqlx::query_scalar(
                "UPDATE accounts SET oidc_issuer = $1, oidc_subject = $2
                 WHERE email = $3 AND oidc_subject IS NULL AND NOT sso_refused RETURNING id",
            )
            .bind(&identity.issuer)
            .bind(&identity.subject)
            .bind(&identity.email)
            .fetch_optional(&app.db)
            .await?;
            if account.is_some() {
                app.mailer.send(
                    &identity.email,
                    app.config.name.clone(),
                    format!(
                        "Dein Konto ist jetzt mit der Anmeldung über {0} verbunden. Deine Fotos \
                         öffnet weiterhin nur dein Passwort. Warst du das nicht, trenne die \
                         Verbindung in der App.\n\n\
                         Your account is now connected to the sign-in with {0}. Only your \
                         password opens your photos, as before. If this was not you, disconnect \
                         it in the app.\n",
                        identity.issuer
                    ),
                );
            }
            account
        }
    };
    if let Some(account) = account {
        return finish_first_factor(&app, account, device_name, None, ip).await;
    }
    let taken: bool = sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM accounts WHERE email = $1)")
        .bind(&identity.email)
        .fetch_one(&app.db)
        .await?;
    if taken {
        // The address moved to another person at the identity provider, or the owner refuses.
        return Err(Error::Unauthorized);
    }
    let email = identity.email.clone();
    let ticket = challenge::create(&app, "sso-register", None, &identity).await?;
    Ok(Reply(
        json!({"registration": {"sso_ticket": ticket, "email": email}}),
    ))
}
