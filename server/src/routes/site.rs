//! Server information, the web pages and the files that connect links with the apps.
use std::path::{Path as FsPath, PathBuf};

use axum::{
    Json as Reply, Router,
    extract::{Request, State},
    http::{HeaderValue, StatusCode, header},
    middleware::{Next, from_fn},
    response::Response,
};
use serde_json::{Value, json};
use tower_http::services::{ServeDir, ServeFile};

use crate::{
    error::{Error, Result},
    limits::{self, ClientIp},
    state::App,
};

pub async fn server(State(app): State<App>) -> Reply<Value> {
    let config = &app.config;
    Reply(json!({
        "name": config.name,
        "version": env!("CARGO_PKG_VERSION"),
        "api": 1,
        "registration": config.registration,
        "sso": app.oidc.is_some(),
        "source_url": config.source_url,
        "imprint_url": config.imprint_url,
        "privacy_url": config.privacy_url,
        "max_file_bytes": config.max_file_bytes,
    }))
}

pub async fn healthz(State(app): State<App>, ip: ClientIp) -> Result<StatusCode> {
    app.limits.check(limits::LINK_INFO_IP, ip)?;
    sqlx::query("SELECT 1").execute(&app.db).await?;
    app.store.check().await?;
    Ok(StatusCode::OK)
}

pub async fn apple(State(app): State<App>) -> Result<Reply<Value>> {
    let ids = &app.config.apple_app_ids;
    if ids.is_empty() {
        return Err(Error::NotFound);
    }
    Ok(Reply(json!({
        "applinks": {"details": [{
            "appIDs": ids,
            "components": [{"/": "/s/*"}, {"/": "/tv"}],
        }]},
        "webcredentials": {"apps": ids},
    })))
}

pub async fn android(State(app): State<App>) -> Result<Reply<Value>> {
    if app.config.android_apps.is_empty() {
        return Err(Error::NotFound);
    }
    let apps: Vec<Value> = app
        .config
        .android_apps
        .iter()
        .map(|app| {
            let fingerprint: Vec<String> = app
                .sha256
                .iter()
                .map(|byte| format!("{byte:02X}"))
                .collect();
            json!({
                "relation": [
                    "delegate_permission/common.handle_all_urls",
                    "delegate_permission/common.get_login_creds",
                ],
                "target": {
                    "namespace": "android_app",
                    "package_name": app.package,
                    "sha256_cert_fingerprints": [fingerprint.join(":")],
                },
            })
        })
        .collect();
    Ok(Reply(Value::Array(apps)))
}

// WebAssembly needs its own exception, `unsafe-eval` for scripts stays forbidden.
const CONTENT_SECURITY_POLICY: &str = "default-src 'none'; \
    script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; font-src 'self'; \
    img-src 'self' blob: data:; media-src 'self' blob:; connect-src 'self'; \
    worker-src 'self' blob:; manifest-src 'self'; base-uri 'none'; form-action 'none'; \
    frame-ancestors 'none'";

fn compressed(path: PathBuf) -> ServeFile {
    ServeFile::new(path).precompressed_br().precompressed_gzip()
}

/// Files of the build below `/s/`, and its page for every other address there, because the
/// app on that page reads the link itself. The build may put compressed copies next to them,
/// `.br` and `.gz`. Nothing else is compressed: the size of an answer with secrets could tell
/// something about them.
pub fn pages(web_dir: &FsPath) -> Router<App> {
    let index = web_dir.join("index.html");
    let tv = Some(web_dir.join("tv.html"))
        .filter(|path: &PathBuf| path.is_file())
        .unwrap_or_else(|| index.clone());
    Router::new()
        .route_service("/tv", compressed(tv))
        .nest_service(
            "/s",
            ServeDir::new(web_dir)
                .precompressed_br()
                .precompressed_gzip()
                .fallback(compressed(index)),
        )
        .layer(from_fn(page_headers))
}

async fn page_headers(request: Request, next: Next) -> Response {
    // Vite puts a content hash into the names below `assets/`.
    let hashed = request.uri().path().contains("/assets/");
    let mut response = next.run(request).await;
    let found = response.status().is_success();
    let headers = response.headers_mut();
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(CONTENT_SECURITY_POLICY),
    );
    headers.insert(
        "cross-origin-opener-policy",
        HeaderValue::from_static("same-origin"),
    );
    headers.insert(
        "permissions-policy",
        HeaderValue::from_static("camera=(), geolocation=(), microphone=()"),
    );
    // A missing asset falls back to the page, which must not be cached under its name.
    let is_page = headers
        .get(header::CONTENT_TYPE)
        .is_some_and(|kind| kind.as_bytes().starts_with(b"text/html"));
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static(if hashed && found && !is_page {
            "public, max-age=31536000, immutable"
        } else {
            "no-cache"
        }),
    );
    response
}
