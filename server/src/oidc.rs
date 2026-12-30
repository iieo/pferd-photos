//! OpenID Connect with PKCE. It only proves who someone is, the photos stay encrypted.
use std::sync::Arc;

use jsonwebtoken::{Algorithm, DecodingKey, Validation, decode, decode_header, jwk::JwkSet};
use serde::{Deserialize, de::DeserializeOwned};
use tokio::sync::Mutex;
use url::Url;

use crate::{
    config::OidcConfig,
    error::{Error, Result},
    types::{HOUR, now},
};

const MAX_RESPONSE: usize = 1 << 20;
/// Only signatures. With an HMAC algorithm a public key could be used as the secret.
const ALGORITHMS: [Algorithm; 9] = [
    Algorithm::RS256,
    Algorithm::RS384,
    Algorithm::RS512,
    Algorithm::PS256,
    Algorithm::PS384,
    Algorithm::PS512,
    Algorithm::ES256,
    Algorithm::ES384,
    Algorithm::EdDSA,
];

pub struct Oidc {
    pub config: OidcConfig,
    http: reqwest::Client,
    provider: Mutex<Option<(i64, Arc<Provider>)>>,
}

struct Provider {
    metadata: Metadata,
    keys: JwkSet,
}

#[derive(Deserialize)]
struct Metadata {
    issuer: String,
    authorization_endpoint: Url,
    token_endpoint: Url,
    jwks_uri: Url,
    #[serde(default)]
    token_endpoint_auth_methods_supported: Vec<String>,
}

#[derive(Deserialize)]
struct Tokens {
    id_token: String,
}

#[derive(Deserialize)]
struct Claims {
    iss: String,
    sub: String,
    nonce: Option<String>,
    azp: Option<String>,
    email: Option<String>,
    #[serde(default)]
    email_verified: bool,
}

pub struct Identity {
    pub issuer: String,
    pub subject: String,
    pub email: String,
}

impl Oidc {
    pub fn new(config: OidcConfig) -> Result<Self> {
        // The addresses come from the operator's identity provider. Redirects are off, so it
        // cannot send the server anywhere else.
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .https_only(config.issuer.scheme() == "https")
            .timeout(std::time::Duration::from_secs(10))
            .no_proxy()
            .build()
            .map_err(Error::internal)?;
        Ok(Self {
            config,
            http,
            provider: Mutex::default(),
        })
    }

    async fn provider(&self, reload: bool) -> Result<Arc<Provider>> {
        let mut cached = self.provider.lock().await;
        if let Some((until, provider)) = &*cached
            && !reload
            && *until > now()
        {
            return Ok(provider.clone());
        }
        let issuer = self.config.issuer.as_str().trim_end_matches('/');
        let metadata: Metadata = self
            .fetch(
                self.http
                    .get(format!("{issuer}/.well-known/openid-configuration")),
            )
            .await?;
        if metadata.issuer.trim_end_matches('/') != issuer {
            return Err(Error::internal(
                "the identity provider names another issuer",
            ));
        }
        let keys = self.fetch(self.http.get(metadata.jwks_uri.clone())).await?;
        let provider = Arc::new(Provider { metadata, keys });
        *cached = Some((now() + HOUR, provider.clone()));
        Ok(provider)
    }

    async fn fetch<T: DeserializeOwned>(&self, request: reqwest::RequestBuilder) -> Result<T> {
        // Errors from reqwest can contain the address, never the body.
        let failed = |error: reqwest::Error| {
            Error::internal(format!("identity provider: {}", error.without_url()))
        };
        let mut response = request
            .send()
            .await
            .map_err(failed)?
            .error_for_status()
            .map_err(failed)?;
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(failed)? {
            if body.len() + chunk.len() > MAX_RESPONSE {
                return Err(Error::internal("the identity provider sent too much"));
            }
            body.extend_from_slice(&chunk);
        }
        serde_json::from_slice(&body)
            .map_err(|_| Error::internal("the identity provider sent something unexpected"))
    }

    pub async fn authorization_url(
        &self,
        redirect_uri: &str,
        state: &str,
        nonce: &str,
        code_challenge: &str,
    ) -> Result<Url> {
        let mut url = self
            .provider(false)
            .await?
            .metadata
            .authorization_endpoint
            .clone();
        url.query_pairs_mut()
            .append_pair("response_type", "code")
            .append_pair("client_id", &self.config.client_id)
            .append_pair("redirect_uri", redirect_uri)
            .append_pair("scope", "openid email")
            .append_pair("state", state)
            .append_pair("nonce", nonce)
            .append_pair("code_challenge", code_challenge)
            .append_pair("code_challenge_method", "S256");
        Ok(url)
    }

    pub async fn exchange(
        &self,
        redirect_uri: &str,
        code: &str,
        verifier: &str,
        nonce: &str,
    ) -> Result<Identity> {
        let provider = self.provider(false).await?;
        let mut form = vec![
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirect_uri),
            ("code_verifier", verifier),
        ];
        let mut request = self.http.post(provider.metadata.token_endpoint.clone());
        let methods = &provider.metadata.token_endpoint_auth_methods_supported;
        let basic = methods.is_empty() || methods.iter().any(|name| name == "client_secret_basic");
        match &self.config.client_secret {
            Some(secret) if basic => {
                let encode = |text: &str| {
                    url::form_urlencoded::byte_serialize(text.as_bytes()).collect::<String>()
                };
                request = request.basic_auth(encode(&self.config.client_id), Some(encode(secret)));
            }
            Some(secret) => {
                form.push(("client_id", &self.config.client_id));
                form.push(("client_secret", secret));
            }
            None => form.push(("client_id", &self.config.client_id)),
        }
        let tokens: Tokens = self.fetch(request.form(&form)).await?;
        self.verify(&tokens.id_token, nonce).await
    }

    async fn verify(&self, token: &str, nonce: &str) -> Result<Identity> {
        let header = decode_header(token).map_err(|_| Error::Unauthorized)?;
        if !ALGORITHMS.contains(&header.alg) {
            return Err(Error::Unauthorized);
        }
        let mut provider = self.provider(false).await?;
        let kid = header.kid.as_deref();
        if kid.is_some_and(|kid| provider.keys.find(kid).is_none()) {
            provider = self.provider(true).await?;
        }
        let key = match kid {
            Some(kid) => provider.keys.find(kid),
            None => provider
                .keys
                .keys
                .first()
                .filter(|_| provider.keys.keys.len() == 1),
        }
        .ok_or(Error::Unauthorized)?;
        let key = DecodingKey::from_jwk(key).map_err(|_| Error::Unauthorized)?;
        let mut validation = Validation::new(header.alg);
        validation.set_audience(&[&self.config.client_id]);
        validation.set_issuer(&[&provider.metadata.issuer]);
        validation.set_required_spec_claims(&["exp", "iss", "aud", "sub"]);
        let claims = decode::<Claims>(token, &key, &validation)
            .map_err(|_| Error::Unauthorized)?
            .claims;
        if claims.nonce.as_deref() != Some(nonce)
            || claims.azp.is_some_and(|azp| azp != self.config.client_id)
        {
            return Err(Error::Unauthorized);
        }
        // An unverified address would let someone take over an existing account.
        let email = claims
            .email
            .filter(|_| claims.email_verified)
            .ok_or(Error::Unauthorized)?;
        Ok(Identity {
            issuer: claims.iss,
            subject: claims.sub,
            email: crate::types::email(&email)?,
        })
    }
}
