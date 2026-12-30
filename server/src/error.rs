use axum::{
    Json,
    http::{HeaderValue, StatusCode, header},
    response::{IntoResponse, Response},
};
use serde_json::{Value, json};

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// What has to pause after a 429.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scope {
    Account,
    Address,
    /// Only this one object or function. Everything else can go on.
    Item,
}

impl Scope {
    const fn name(self) -> &'static str {
        match self {
            Self::Account => "account",
            Self::Address => "address",
            Self::Item => "item",
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Invalid(String),
    /// Like `Invalid`, with a `reason` for apps that want to say what was wrong.
    #[error("{0}")]
    Rejected(&'static str, &'static str),
    #[error("sign in first")]
    Unauthorized,
    #[error("confirm your password first")]
    RecentLoginRequired,
    #[error("you may not do this")]
    Forbidden,
    #[error("not found")]
    NotFound,
    #[error("{0}")]
    Conflict(&'static str, Value),
    #[error("the storage quota is used up")]
    Quota,
    #[error("too many requests")]
    RateLimited(u64, Scope),
    #[error("the request stalled")]
    Stalled(#[from] crate::pace::Stalled),
    #[error("the server cannot be reached completely, try again soon")]
    Unavailable,
    #[error("the requested range is outside the file")]
    Range(i64),
    #[error("database: {0}")]
    Database(sqlx::Error),
    #[error("storage: {0}")]
    Storage(#[from] object_store::Error),
    #[error("{0}")]
    Internal(String),
}

impl From<sqlx::Error> for Error {
    fn from(error: sqlx::Error) -> Self {
        match error.as_database_error().and_then(|error| error.code()) {
            // Waited too long for a lock, or two requests waited for each other.
            Some(code) if code == "55P03" || code == "40P01" => Self::RateLimited(5, Scope::Item),
            // What this should belong to was deleted in the meantime.
            Some(code) if code == "23503" => Self::NotFound,
            // The database stops, starts, or has run out of something.
            Some(code)
                if ["08", "53", "57"]
                    .iter()
                    .any(|class| code.starts_with(class)) =>
            {
                tracing::error!(%error, "the database is not available");
                Self::Unavailable
            }
            _ if matches!(
                error,
                sqlx::Error::Io(_) | sqlx::Error::PoolClosed | sqlx::Error::WorkerCrashed
            ) =>
            {
                tracing::error!(%error, "the database is not available");
                Self::Unavailable
            }
            _ if matches!(error, sqlx::Error::PoolTimedOut) => {
                tracing::warn!("no database connection was free in time");
                Self::RateLimited(5, Scope::Account)
            }
            _ => Self::Database(error),
        }
    }
}

impl Error {
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::Invalid(message.into())
    }

    pub fn invalid_core(error: photo_core::Error) -> Self {
        Self::Invalid(error.to_string())
    }

    pub fn internal(error: impl std::fmt::Display) -> Self {
        Self::Internal(error.to_string())
    }

    pub fn scoped(self, scope: Scope) -> Self {
        match self {
            Self::RateLimited(seconds, _) => Self::RateLimited(seconds, scope),
            other => other,
        }
    }

    pub const fn conflict(message: &'static str) -> Self {
        Self::Conflict(message, Value::Null)
    }

    const fn status(&self) -> (StatusCode, &'static str) {
        match self {
            Self::Invalid(_) | Self::Rejected(..) => (StatusCode::BAD_REQUEST, "invalid_request"),
            Self::Unauthorized => (StatusCode::UNAUTHORIZED, "unauthorized"),
            Self::RecentLoginRequired => (StatusCode::FORBIDDEN, "recent_login_required"),
            Self::Forbidden => (StatusCode::FORBIDDEN, "forbidden"),
            Self::NotFound => (StatusCode::NOT_FOUND, "not_found"),
            Self::Conflict(..) => (StatusCode::CONFLICT, "conflict"),
            Self::Quota => (StatusCode::PAYLOAD_TOO_LARGE, "quota_exceeded"),
            Self::RateLimited(..) => (StatusCode::TOO_MANY_REQUESTS, "rate_limited"),
            Self::Stalled(_) => (StatusCode::REQUEST_TIMEOUT, "unavailable"),
            Self::Unavailable => (StatusCode::SERVICE_UNAVAILABLE, "unavailable"),
            Self::Range(_) => (StatusCode::RANGE_NOT_SATISFIABLE, "invalid_request"),
            Self::Database(_) | Self::Storage(_) | Self::Internal(_) => {
                (StatusCode::INTERNAL_SERVER_ERROR, "internal")
            }
        }
    }
}

impl IntoResponse for Error {
    fn into_response(self) -> Response {
        let (status, code) = self.status();
        let message = if status == StatusCode::INTERNAL_SERVER_ERROR {
            tracing::error!(error = %self, "request failed");
            "something went wrong on the server".to_owned()
        } else {
            self.to_string()
        };
        let mut error = json!({"code": code, "message": message});
        if let (Self::Conflict(_, Value::Object(extra)), Some(error)) =
            (&self, error.as_object_mut())
        {
            error.extend(extra.clone());
        }
        if let (Self::RateLimited(_, scope), Some(error)) = (&self, error.as_object_mut()) {
            error.insert("scope".to_owned(), scope.name().into());
        }
        if let (Self::Rejected(_, reason), Some(error)) = (&self, error.as_object_mut()) {
            error.insert("reason".to_owned(), (*reason).into());
        }
        let mut response = (status, Json(json!({"error": error}))).into_response();
        let extra = match self {
            Self::Unavailable => Some((header::RETRY_AFTER, "10".to_owned())),
            Self::RateLimited(seconds, _) => Some((header::RETRY_AFTER, seconds.to_string())),
            Self::Range(size) => Some((header::CONTENT_RANGE, format!("bytes */{size}"))),
            _ => None,
        };
        if let Some((name, value)) = extra
            && let Ok(value) = HeaderValue::from_str(&value)
        {
            response.headers_mut().insert(name, value);
        }
        response
    }
}
