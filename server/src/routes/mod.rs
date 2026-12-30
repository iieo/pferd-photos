pub mod accounts;
pub mod albums;
pub mod changes;
pub mod files;
pub mod links;
pub mod passkeys;
pub mod public;
pub mod records;
pub mod recovery;
pub mod site;
pub mod sso;
pub mod trusted;
pub mod tv;
pub mod uploads;

use axum::{
    Router,
    extract::{DefaultBodyLimit, MatchedPath, Request, State},
    http::{HeaderValue, StatusCode, header},
    middleware::{Next, from_fn, from_fn_with_state},
    response::{IntoResponse, Response},
    routing::{delete, get, post, put},
};

use crate::{
    auth,
    error::{Error, Result, Scope},
    limits::{self, ClientIp},
    pace::Incoming,
    state::App,
    store::PART_SIZE,
};

const SMALL_BODY: usize = 2 << 20;
const LARGE_BODY: usize = 32 << 20;
const PART_BODY: usize = PART_SIZE as usize + 1;

pub fn router(app: App) -> Router {
    let site = Router::new()
        .route("/healthz", get(site::healthz))
        .route("/.well-known/apple-app-site-association", get(site::apple))
        .route("/.well-known/assetlinks.json", get(site::android));
    let mut router = Router::new()
        .merge(guest_routes().route_layer(from_fn_with_state(app.clone(), auth::require_guest)))
        .merge(open_routes().route_layer(from_fn_with_state(app.clone(), watch_body)))
        .layer(from_fn(hide_scope))
        .merge(account_routes().route_layer(from_fn_with_state(app.clone(), auth::require_session)))
        .layer(from_fn_with_state(app.clone(), limit_address))
        .merge(site)
        .fallback(|| async { Error::NotFound })
        .method_not_allowed_fallback(|| async { Error::NotFound });
    if let Some(web_dir) = app
        .config
        .web_dir
        .as_deref()
        .filter(|dir| dir.join("index.html").is_file())
    {
        router = router.merge(site::pages(web_dir));
    }
    router
        .layer(DefaultBodyLimit::max(SMALL_BODY))
        .layer(from_fn_with_state(app.clone(), common_headers))
        .layer(from_fn(finish_writes))
        .layer(from_fn(log))
        .with_state(app)
}

/// No sign-in needed. Each handler has its own limits.
fn open_routes() -> Router<App> {
    Router::new()
        .route("/v1/server", get(site::server))
        .route("/v1/accounts/verify-email", post(accounts::verify_email))
        .route("/v1/accounts", post(accounts::register))
        .route("/v1/login/start", post(accounts::login_start))
        .route("/v1/login", post(accounts::login))
        .route("/v1/login/passkey", post(accounts::login_passkey))
        .route("/v1/recovery/start", post(recovery::start))
        .route("/v1/recovery/finish", post(recovery::finish))
        .route("/v1/recovery/claim/start", post(recovery::claim_start))
        .route("/v1/recovery/claim/finish", post(recovery::claim_finish))
        .route("/v1/sso/start", get(sso::start))
        .route("/v1/sso/callback", get(sso::callback))
        .route("/v1/sso/finish", post(sso::finish))
        .route("/v1/public/links/{id}", get(public::info))
        .route("/v1/public/links/{id}/open", post(public::open))
        .route("/v1/tv", post(tv::create))
        .route("/v1/tv/session", get(tv::status))
        // Also for the television, so it checks the token itself.
        .route("/v1/tv/{code}", delete(tv::end))
}

/// Behind `require_guest`: the token of a link or a television.
fn guest_routes() -> Router<App> {
    Router::new()
        .route("/v1/public/album", get(public::album))
        .route("/v1/public/files/{id}/blobs/{kind}", get(public::blob))
        .route("/v1/public/uploads", post(uploads::guest_create))
        .route(
            "/v1/public/uploads/{id}",
            get(uploads::guest_progress).delete(uploads::guest_cancel),
        )
        .route(
            "/v1/public/uploads/{id}/parts/{n}",
            put(uploads::guest_put_part).layer(DefaultBodyLimit::max(PART_BODY)),
        )
        .route(
            "/v1/public/uploads/{id}/complete",
            post(uploads::guest_complete),
        )
        .route("/v1/public/inbox", post(public::send))
}

/// Behind `require_session`: an account.
fn account_routes() -> Router<App> {
    Router::new()
        .route("/v1/session/confirm", post(accounts::confirm))
        .route("/v1/sessions", get(accounts::sessions))
        .route("/v1/sessions/{id}", delete(accounts::end_session))
        .route("/v1/logout", post(accounts::logout))
        .route(
            "/v1/account",
            get(accounts::account).delete(accounts::delete_account),
        )
        .route("/v1/account/password", put(accounts::change_password))
        .route("/v1/account/recovery", put(recovery::replace))
        .route("/v1/account/sso", put(sso::allow))
        .route("/v1/account/passkeys/start", post(passkeys::start))
        .route("/v1/account/passkeys", post(passkeys::finish))
        .route("/v1/account/passkeys/{id}", delete(passkeys::remove))
        .route("/v1/uploads", post(uploads::create))
        .route("/v1/uploads/{id}", get(uploads::progress))
        .route(
            "/v1/uploads/{id}/parts/{n}",
            put(uploads::put_part).layer(DefaultBodyLimit::max(PART_BODY)),
        )
        .route("/v1/uploads/{id}/complete", post(uploads::complete))
        .route("/v1/files/{id}", put(files::put).patch(files::patch))
        .route(
            "/v1/files/{id}/blobs/{kind}",
            get(files::get_blob).put(files::put_blob),
        )
        .route("/v1/files/trash", post(files::trash))
        .route("/v1/files/restore", post(files::restore))
        .route("/v1/files/delete", post(files::delete))
        .route("/v1/albums/{id}", put(albums::put).delete(albums::delete))
        .route("/v1/albums/{id}/entries", post(albums::add))
        .route("/v1/albums/{id}/entries/remove", post(albums::remove))
        .route("/v1/people/lookup", post(albums::lookup))
        .route(
            "/v1/albums/{id}/members/{account_id}",
            put(albums::put_member).delete(albums::remove_member),
        )
        .route(
            "/v1/albums/{id}/rekey",
            post(albums::rekey).layer(DefaultBodyLimit::max(LARGE_BODY)),
        )
        .route(
            "/v1/records",
            post(records::private).layer(DefaultBodyLimit::max(LARGE_BODY)),
        )
        .route(
            "/v1/albums/{id}/records",
            post(records::in_album).layer(DefaultBodyLimit::max(LARGE_BODY)),
        )
        .route("/v1/changes", get(changes::list))
        .route("/v1/changes/wait", get(changes::wait))
        .route("/v1/links", get(links::list))
        .route("/v1/links/{id}", put(links::put).delete(links::delete))
        .route("/v1/inbox", get(links::inbox))
        .route("/v1/inbox/{id}", delete(links::reject))
        .route("/v1/inbox/{id}/blobs/{kind}", get(links::inbox_blob))
        .route("/v1/inbox/{id}/accept", post(links::accept))
        .route(
            "/v1/trusted-contact",
            put(trusted::put).delete(trusted::delete),
        )
        .route("/v1/trusted-contact/reject", post(trusted::reject))
        .route("/v1/trusted-for", get(trusted::list))
        .route("/v1/trusted-for/{id}", delete(trusted::resign))
        .route("/v1/trusted-for/{id}/request", post(trusted::request))
        .route("/v1/trusted-for/{id}/claim", post(trusted::claim))
        .route("/v1/tv/{code}", get(tv::show).put(tv::connect))
}

/// A lost connection normally drops the request wherever it is. A write that has begun is
/// carried to its end instead.
async fn finish_writes(request: Request, next: Next) -> Response {
    if request.method().is_safe() {
        return next.run(request).await;
    }
    tokio::spawn(async move { next.run(request).await })
        .await
        .unwrap_or_else(|error| Error::internal(error).into_response())
}

/// The other routes do this together with their slots, see `auth`.
async fn watch_body(State(app): State<App>, request: Request, next: Next) -> Response {
    let idle = app.config.body_idle / 4;
    next.run(request.map(|body| Incoming::new(body, idle).into_body()))
        .await
}

/// Without an account every 429 looks the same. Otherwise it could show whether a limit
/// belongs to an account or link that exists.
async fn hide_scope(request: Request, next: Next) -> Response {
    let response = next.run(request).await;
    if response.status() != StatusCode::TOO_MANY_REQUESTS {
        return response;
    }
    let seconds = response
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse().ok())
        .unwrap_or(60);
    Error::RateLimited(seconds, Scope::Address).into_response()
}

async fn limit_address(
    State(app): State<App>,
    ip: ClientIp,
    request: Request,
    next: Next,
) -> Result<Response> {
    app.limits
        .check(limits::REQUESTS, ip)
        .map_err(|error| error.scoped(Scope::Address))?;
    Ok(next.run(request).await)
}

async fn common_headers(State(app): State<App>, request: Request, next: Next) -> Response {
    let mut response = next.run(request).await;
    let headers = response.headers_mut();
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    headers.insert(
        "cross-origin-resource-policy",
        HeaderValue::from_static("same-origin"),
    );
    if !headers.contains_key(header::CACHE_CONTROL) {
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    if app.config.public_url.scheme() == "https" {
        headers.insert(
            header::STRICT_TRANSPORT_SECURITY,
            HeaderValue::from_static("max-age=31536000"),
        );
    }
    response
}

/// Logs the route pattern, not the address, so no IDs and no codes end up in the log.
async fn log(request: Request, next: Next) -> Response {
    let method = request.method().clone();
    let route = request
        .extensions()
        .get::<MatchedPath>()
        .map_or("unknown", |path| path.as_str())
        .to_owned();
    let start = std::time::Instant::now();
    let response = next.run(request).await;
    let ms = start.elapsed().as_millis();
    tracing::info!(%method, route, status = response.status().as_u16(), ms, "request");
    response
}
