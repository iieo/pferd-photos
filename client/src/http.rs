use std::{pin::pin, sync::Arc, time::Duration};

use bytes::Bytes as Body;
use futures_util::{
    StreamExt,
    future::{Either, select},
};
use reqwest::{Method, RequestBuilder, Response, StatusCode, header};
use rustls::{ClientConfig, crypto::ring};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use url::{Host, Url};
use zeroize::Zeroizing;

use crate::{
    ClientError, Result,
    retry::Stop,
    wire::{ConflictBody, ConflictDetail},
};

const MAX_ANSWER: usize = 4 << 20;
/// 200 changes with records of the largest allowed size.
pub(crate) const MAX_CHANGES: usize = 72 << 20;

/// The address of a server, checked against downgrades to plain http.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServerUrl(Url);

impl ServerUrl {
    /// `allow_http` is for development. Even then http is only accepted for this machine
    /// and private networks.
    pub fn parse(text: &str, allow_http: bool) -> Result<Self> {
        let text = text.trim();
        let text = if text.contains("://") {
            text.to_owned()
        } else {
            format!("https://{text}")
        };
        let mut url = Url::parse(&text).map_err(|_| ClientError::input("server"))?;
        let host = url.host().ok_or_else(|| ClientError::input("server"))?;
        let plain = !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some();
        if plain {
            return Err(ClientError::input("server"));
        }
        match url.scheme() {
            "https" => {}
            "http" if allow_http && is_private(&host) => {}
            "http" => return Err(ClientError::InsecureUrl),
            _ => return Err(ClientError::input("server")),
        }
        let path = url.path().trim_end_matches('/').to_owned();
        url.set_path(&path);
        Ok(Self(url))
    }

    pub fn join(&self, path: &str) -> String {
        format!("{}{path}", self.as_str())
    }

    pub fn as_str(&self) -> &str {
        self.0.as_str().trim_end_matches('/')
    }

    /// How a recovery proof names this server, see `Identity::prove_recovery`.
    pub fn name(&self) -> String {
        let host = self.0.host_str().unwrap_or_default().to_lowercase();
        self.0
            .port()
            .map_or_else(|| host.clone(), |port| format!("{host}:{port}"))
    }

    pub fn is_https(&self) -> bool {
        self.0.scheme() == "https"
    }
}

fn is_private(host: &Host<&str>) -> bool {
    match host {
        Host::Domain(name) => *name == "localhost" || name.ends_with(".localhost"),
        Host::Ipv4(ip) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        Host::Ipv6(ip) => ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local(),
    }
}

#[derive(Clone)]
pub struct Http {
    client: reqwest::Client,
    /// The time limit for an answer includes sending the body, and joining a large upload
    /// takes the server a while.
    patient: reqwest::Client,
    server: ServerUrl,
    token: Option<Arc<Zeroizing<String>>>,
    closed: Arc<Stop>,
}

#[derive(Deserialize)]
struct ErrorBody {
    error: ErrorDetail,
}

#[derive(Deserialize)]
struct ErrorDetail {
    code: String,
    /// What has to wait after too many requests.
    scope: Option<String>,
    /// What was wrong with an invalid request, or why there is a conflict.
    reason: Option<String>,
}

impl Http {
    pub fn new(server: ServerUrl, user_agent: &str) -> Result<Self> {
        let tls = tls_config()?;
        let client = |answer_within: Duration| {
            reqwest::Client::builder()
                .tls_backend_preconfigured(tls.clone())
                .https_only(server.is_https())
                // A redirect could move the token or an upload to another host.
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(Duration::from_secs(15))
                .read_timeout(answer_within)
                .user_agent(user_agent)
                .build()
        };
        Ok(Self {
            client: client(Duration::from_secs(60))?,
            patient: client(Duration::from_secs(15 * 60))?,
            server,
            token: None,
            closed: Arc::default(),
        })
    }

    pub fn with_token(&self, token: &str) -> Result<Self> {
        let valid =
            (16..=512).contains(&token.len()) && token.bytes().all(|b| b.is_ascii_graphic());
        if !valid {
            return Err(ClientError::invalid("token"));
        }
        Ok(Self {
            token: Some(Arc::new(Zeroizing::new(token.to_owned()))),
            // Only for this session, the connection can open the next one.
            closed: Arc::default(),
            ..self.clone()
        })
    }

    pub fn close(&self) {
        self.closed.set(true);
    }

    pub fn check_open(&self) -> Result<()> {
        if self.closed.is_set() {
            return Err(ClientError::Closed);
        }
        Ok(())
    }

    /// What is on its way ends like a broken connection, because the server may have carried it
    /// out. `Closed` always means that nothing was sent.
    async fn until_closed<T>(&self, work: impl Future<Output = Result<T>>) -> Result<T> {
        match select(pin!(work), pin!(self.closed.stopped())).await {
            Either::Left((result, _)) => result,
            Either::Right(_) => Err(interrupted()),
        }
    }

    pub const fn server(&self) -> &ServerUrl {
        &self.server
    }

    /// For uploads that the operating system carries out on its own.
    pub fn authorization(&self) -> Option<String> {
        self.token
            .as_ref()
            .map(|token| format!("Bearer {}", token.as_str()))
    }

    pub fn request(&self, method: Method, path: &str) -> RequestBuilder {
        self.authorized(self.client.request(method, self.server.join(path)))
    }

    /// For requests that may take many minutes.
    pub fn slow_request(&self, method: Method, path: &str) -> RequestBuilder {
        self.authorized(self.patient.request(method, self.server.join(path)))
    }

    fn authorized(&self, request: RequestBuilder) -> RequestBuilder {
        match &self.token {
            Some(token) => request.bearer_auth(token.as_str()),
            None => request,
        }
    }

    pub async fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T> {
        self.json(self.request(Method::GET, path), MAX_ANSWER).await
    }

    pub async fn request_json<T: DeserializeOwned>(&self, method: Method, path: &str) -> Result<T> {
        self.json(self.request(method, path), MAX_ANSWER).await
    }

    pub async fn send<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: &(impl Serialize + Sync),
    ) -> Result<T> {
        self.json(self.request(method, path).json(body), MAX_ANSWER)
            .await
    }

    /// Like `send`, but gives back what the server says about a conflict.
    pub async fn send_or_conflict<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: &(impl Serialize + Sync),
    ) -> Result<std::result::Result<T, ConflictDetail>> {
        match self.accepted_or_conflict(method, path, body).await? {
            Ok(response) => self.until_closed(small_json(response)).await.map(Ok),
            Err(conflict) => Ok(Err(conflict)),
        }
    }

    /// The same for answers without content.
    pub async fn accepted_or_conflict(
        &self,
        method: Method,
        path: &str,
        body: &(impl Serialize + Sync),
    ) -> Result<std::result::Result<Response, ConflictDetail>> {
        self.check_open()?;
        self.until_closed(async {
            let response = self.request(method, path).json(body).send().await?;
            if response.status() == StatusCode::CONFLICT {
                let body = read(response, MAX_ANSWER).await?;
                let detail = serde_json::from_slice::<ConflictBody>(&body);
                return Ok(Err(detail.map(|body| body.error).unwrap_or_default()));
            }
            accepted(response).await.map(Ok)
        })
        .await
    }

    pub async fn send_only(
        &self,
        method: Method,
        path: &str,
        body: &(impl Serialize + Sync),
    ) -> Result<()> {
        self.checked(self.request(method, path).json(body)).await?;
        Ok(())
    }

    pub async fn call(&self, method: Method, path: &str) -> Result<()> {
        self.checked(self.request(method, path)).await?;
        Ok(())
    }

    pub async fn json<T: DeserializeOwned>(
        &self,
        request: RequestBuilder,
        max: usize,
    ) -> Result<T> {
        let response = self.checked(request).await?;
        parse(&self.until_closed(read(response, max)).await?)
    }

    pub async fn checked(&self, request: RequestBuilder) -> Result<Response> {
        self.check_open()?;
        self.until_closed(async { accepted(request.send().await?).await })
            .await
    }

    /// Like `range`, but waits when too many downloads are running at once. Nobody has to see
    /// that as an error.
    pub async fn range_in_turn(
        &self,
        path: &str,
        start: u64,
        end: u64,
        total: u64,
    ) -> Result<Body> {
        const ATTEMPTS: u32 = 4;
        const LONGEST_WAIT_SECS: u64 = 30;
        let mut attempt = 1;
        loop {
            match self.range(path, start, end, total).await {
                Err(ClientError::RateLimited {
                    retry_after_secs,
                    is_only_this: true,
                }) if attempt < ATTEMPTS && retry_after_secs <= LONGEST_WAIT_SECS => {
                    attempt += 1;
                    let time = Duration::from_secs(retry_after_secs.max(1));
                    if !self.closed.wait(time).await {
                        return Err(ClientError::Closed);
                    }
                }
                other => return other,
            }
        }
    }

    /// Exactly the bytes `start..end` of a stored blob that is `total` bytes long.
    pub async fn range(&self, path: &str, start: u64, end: u64, total: u64) -> Result<Body> {
        let last = end
            .checked_sub(1)
            .filter(|last| *last >= start)
            .ok_or_else(|| ClientError::input("range"))?;
        let request = self
            .request(Method::GET, path)
            .header(header::RANGE, format!("bytes={start}-{last}"));
        let response = self.checked(request).await?;
        let expected = format!("bytes {start}-{last}/{total}");
        let matches = response.status() == StatusCode::PARTIAL_CONTENT
            && response
                .headers()
                .get(header::CONTENT_RANGE)
                .is_some_and(|value| value.as_bytes() == expected.as_bytes());
        let is_whole = response.status() == StatusCode::OK && start == 0 && end == total;
        if !matches && !is_whole {
            return Err(ClientError::invalid("range"));
        }
        let size = usize::try_from(end - start).map_err(|_| ClientError::input("range"))?;
        let body = self.until_closed(read(response, size)).await?;
        if body.len() != size {
            return Err(interrupted());
        }
        Ok(body.into())
    }
}

fn interrupted() -> ClientError {
    ClientError::Network {
        detail: "connection interrupted".to_owned(),
    }
}

async fn accepted(response: Response) -> Result<Response> {
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status();
    let retry_after_secs = response
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok()?.parse().ok())
        .unwrap_or(60);
    let body = read(response, 64 * 1024).await.unwrap_or_default();
    Err(failure(status, retry_after_secs, &body))
}

pub(crate) fn parse<T: DeserializeOwned>(body: &[u8]) -> Result<T> {
    // The error's position is harmless, its text could quote the body.
    serde_json::from_slice(body).map_err(|error| {
        ClientError::invalid(format!("line {} column {}", error.line(), error.column()))
    })
}

pub(crate) async fn small_json<T: DeserializeOwned>(response: Response) -> Result<T> {
    parse(&read(response, MAX_ANSWER).await?)
}

async fn read(response: Response, max: usize) -> Result<Vec<u8>> {
    let mut body = Vec::new();
    let mut stream = response.bytes_stream();
    while let Some(piece) = stream.next().await {
        let piece = piece?;
        if body.len() + piece.len() > max {
            return Err(ClientError::invalid("too large"));
        }
        body.extend_from_slice(&piece);
    }
    Ok(body)
}

pub(crate) fn failure(status: StatusCode, retry_after_secs: u64, body: &[u8]) -> ClientError {
    let detail = serde_json::from_slice::<ErrorBody>(body)
        .map(|body| body.error)
        .ok();
    let is_only_this = detail
        .as_ref()
        .is_some_and(|detail| detail.scope.as_deref() == Some("item"));
    let reason = detail.as_ref().and_then(|detail| detail.reason.clone());
    let code = detail
        .map(|detail| detail.code)
        .filter(|code| code.len() <= 64 && code.bytes().all(|b| b.is_ascii_graphic()))
        .unwrap_or_default();
    match (status.as_u16(), code.as_str()) {
        (_, "recent_login_required") => ClientError::RecentLoginRequired,
        (401, _) => ClientError::Unauthorized,
        (403, _) => ClientError::Forbidden,
        (404, _) => ClientError::NotFound,
        (409, _) if reason.as_deref() == Some("already_claimed") => ClientError::AlreadyClaimed,
        (409, _) => ClientError::Conflict,
        (413, _) => ClientError::QuotaExceeded,
        (429, _) => ClientError::RateLimited {
            retry_after_secs,
            is_only_this,
        },
        // From something in front of the server, which is down or overloaded.
        // 408 is a transfer that stood still.
        (408 | 502..=504, _) => ClientError::Server {
            code: "unavailable".to_owned(),
        },
        (500.., _) => ClientError::Server {
            code: "internal".to_owned(),
        },
        (400, "invalid_request") if reason.as_deref() == Some("wrong_code") => {
            ClientError::WrongCode
        }
        (400, "invalid_request") if reason.as_deref() == Some("wrong_invite") => {
            ClientError::WrongInvite
        }
        (_, "") => ClientError::Server {
            code: status.as_u16().to_string(),
        },
        _ => ClientError::Server { code },
    }
}

/// Deprecated because it lacks post-quantum key exchange. Everything secret is encrypted before
/// it gets here, and ring builds for all targets without further tools.
#[allow(deprecated)]
fn tls_config() -> Result<ClientConfig> {
    let provider = Arc::new(ring::default_provider());
    let builder = ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|_| tls_failed())?;
    Ok(with_system_roots(builder, provider)?.with_no_client_auth())
}

type NeedsRoots = rustls::ConfigBuilder<ClientConfig, rustls::WantsVerifier>;
type HasRoots = rustls::ConfigBuilder<ClientConfig, rustls::client::WantsClientCert>;

#[cfg(not(target_os = "android"))]
fn with_system_roots(
    builder: NeedsRoots,
    provider: Arc<rustls::crypto::CryptoProvider>,
) -> Result<HasRoots> {
    let verifier = rustls_platform_verifier::Verifier::new(provider).map_err(|_| tls_failed())?;
    Ok(builder
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier)))
}

/// The verifier for Android would need Java code in the app. The system's certificates are
/// readable files, so they are used directly. Certificates a user or a company has added
/// are left out, which is also the default for Android apps.
#[cfg(target_os = "android")]
fn with_system_roots(
    builder: NeedsRoots,
    _provider: Arc<rustls::crypto::CryptoProvider>,
) -> Result<HasRoots> {
    use rustls::pki_types::{CertificateDer, pem::PemObject};

    let mut roots = rustls::RootCertStore::empty();
    for directory in [
        "/apex/com.android.conscrypt/cacerts",
        "/system/etc/security/cacerts",
    ] {
        let Ok(files) = std::fs::read_dir(directory) else {
            continue;
        };
        for file in files.flatten() {
            if let Ok(certificate) = CertificateDer::from_pem_file(file.path()) {
                let _ = roots.add(certificate);
            }
        }
        if !roots.is_empty() {
            return Ok(builder.with_root_certificates(roots));
        }
    }
    Err(tls_failed())
}

fn tls_failed() -> ClientError {
    ClientError::Network {
        detail: "no certificates".to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_https_except_for_development() {
        let ok = |text: &str, http: bool| ServerUrl::parse(text, http).map(|s| s.name());
        assert_eq!(
            ok("photos.example.org", false).unwrap(),
            "photos.example.org"
        );
        assert_eq!(
            ok("https://Photos.Example.org:443/", false).unwrap(),
            "photos.example.org"
        );
        assert_eq!(ok("https://x.org:8443", false).unwrap(), "x.org:8443");
        assert_eq!(
            ok("http://localhost:8080", false),
            Err(ClientError::InsecureUrl)
        );
        for private in [
            "localhost:8080",
            "127.0.0.1:1",
            "10.0.2.2:8080",
            "192.168.1.4",
            "[::1]:9",
        ] {
            assert!(ok(&format!("http://{private}"), true).is_ok(), "{private}");
        }
        for public in ["example.org", "8.8.8.8", "localhost.evil.org", "172.32.0.1"] {
            assert_eq!(
                ok(&format!("http://{public}"), true),
                Err(ClientError::InsecureUrl)
            );
        }
        for bad in [
            "ftp://x.org",
            "https://a:b@x.org",
            "https://x.org/?q=1",
            "https://x.org/#a",
            "",
        ] {
            assert!(ok(bad, true).is_err(), "{bad}");
        }
        let nested = ServerUrl::parse("https://x.org/photos/", false).unwrap();
        assert_eq!(nested.join("/v1/server"), "https://x.org/photos/v1/server");
        let root = ServerUrl::parse("https://x.org", false).unwrap();
        assert_eq!(root.join("/v1/server"), "https://x.org/v1/server");
    }

    #[test]
    fn errors_are_typed_and_do_not_echo_odd_codes() {
        let make = |status: u16, body: &str| {
            failure(StatusCode::from_u16(status).unwrap(), 7, body.as_bytes())
        };
        let body = r#"{"error":{"code":"recent_login_required","message":""}}"#;
        assert_eq!(make(403, body), ClientError::RecentLoginRequired);
        assert_eq!(make(403, "<html>"), ClientError::Forbidden);
        assert_eq!(
            make(429, ""),
            ClientError::RateLimited {
                retry_after_secs: 7,
                is_only_this: false,
            }
        );
        for (scope, expected) in [("item", true), ("account", false), ("other", false)] {
            let body = format!(r#"{{"error":{{"code":"rate_limited","scope":"{scope}"}}}}"#);
            assert_eq!(
                make(429, &body),
                ClientError::RateLimited {
                    retry_after_secs: 7,
                    is_only_this: expected,
                }
            );
        }
        let odd = r#"{"error":{"code":"a b\n","message":""}}"#;
        assert_eq!(
            make(400, odd),
            ClientError::Server {
                code: "400".to_owned()
            }
        );
        assert!(make(503, "").is_temporary());
        assert!(make(408, "").is_temporary());
    }
}
