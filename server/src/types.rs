use std::{fmt, str::FromStr};

use axum::{
    extract::{FromRequest, FromRequestParts, Request},
    http::request::Parts,
};
use base64::{Engine, prelude::BASE64_URL_SAFE_NO_PAD};
use hmac::{Hmac, KeyInit, Mac};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::DeserializeOwned};
use sha2::{Digest, Sha256};

use crate::error::{Error, Result};
use crate::pace::Stalled;

pub const MAX_LIST: usize = 500;
pub const MINUTE: i64 = 60 * 1000;
pub const HOUR: i64 = 60 * MINUTE;
pub const DAY: i64 = 24 * HOUR;

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default, sqlx::Type)]
#[sqlx(transparent)]
pub struct Id(pub [u8; 16]);

impl Id {
    pub const NONE: Self = Self([0; 16]);

    pub fn random() -> Result<Self> {
        random().map(Self)
    }
}

impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&hex::encode(self.0))
    }
}

impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl FromStr for Id {
    type Err = Error;

    fn from_str(text: &str) -> Result<Self> {
        let mut bytes = [0; 16];
        if text.bytes().any(|byte| byte.is_ascii_uppercase())
            || hex::decode_to_slice(text, &mut bytes).is_err()
            || bytes == [0; 16]
        {
            return Err(Error::invalid("an ID is 32 lowercase hex characters"));
        }
        Ok(Self(bytes))
    }
}

impl Serialize for Id {
    fn serialize<S: Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Id {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        String::deserialize(deserializer)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}

/// Bytes that are base64url in JSON. `MIN` and `MAX` bound the decoded length.
#[derive(Clone, PartialEq, Eq, Default, sqlx::Type)]
#[sqlx(transparent, no_pg_array)]
pub struct Bin<const MIN: usize, const MAX: usize>(pub Vec<u8>);

pub type SealedKey = Bin<1, 4096>;
pub type SealedMetadata = Bin<1, 65_536>;
pub type SealedRecord = Bin<1, 262_144>;
pub type Bytes32 = Bin<32, 32>;
/// An X-Wing encapsulation key followed by an Ed25519 key.
pub type IdentityBytes = Bin<1248, 1248>;

impl<const MIN: usize, const MAX: usize> fmt::Debug for Bin<MIN, MAX> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{} bytes]", self.0.len())
    }
}

impl<const MIN: usize, const MAX: usize> Serialize for Bin<MIN, MAX> {
    fn serialize<S: Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
        serializer.serialize_str(&encode(&self.0))
    }
}

impl<'de, const MIN: usize, const MAX: usize> Deserialize<'de> for Bin<MIN, MAX> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        use serde::de::Error as _;
        let text = String::deserialize(deserializer)?;
        let bytes = BASE64_URL_SAFE_NO_PAD
            .decode(&text)
            .map_err(|_| D::Error::custom("expected base64url without padding"))?;
        if !(MIN..=MAX).contains(&bytes.len()) {
            return Err(D::Error::custom(format!(
                "expected {MIN} to {MAX} bytes, got {}",
                bytes.len()
            )));
        }
        Ok(Self(bytes))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, sqlx::Type)]
#[serde(rename_all = "snake_case")]
#[sqlx(type_name = "text", rename_all = "snake_case")]
pub enum BlobKind {
    Original,
    Thumbnail,
    Preview,
    VideoSmall,
}

impl BlobKind {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Original => "original",
            Self::Thumbnail => "thumbnail",
            Self::Preview => "preview",
            Self::VideoSmall => "video_small",
        }
    }
}

pub fn encode(bytes: impl AsRef<[u8]>) -> String {
    BASE64_URL_SAFE_NO_PAD.encode(bytes)
}

pub fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| Error::internal("no secure randomness"))?;
    Ok(bytes)
}

pub fn sha256(bytes: impl AsRef<[u8]>) -> Vec<u8> {
    Sha256::digest(bytes).to_vec()
}

pub fn hmac(key: &[u8], parts: &[&[u8]]) -> Result<[u8; 32]> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).map_err(Error::internal)?;
    for part in parts {
        mac.update(&(part.len() as u64).to_be_bytes());
        mac.update(part);
    }
    Ok(mac.finalize().into_bytes().into())
}

/// A random bearer token and the hash that is stored instead of it.
pub fn new_token() -> Result<(String, Vec<u8>)> {
    let token = encode(random::<32>()?);
    let hash = sha256(&token);
    Ok((token, hash))
}

pub fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| i64::try_from(elapsed.as_millis()).ok())
        .unwrap_or_default()
}

pub fn check_list(len: usize) -> Result<()> {
    if len > MAX_LIST {
        return Err(Error::invalid(format!(
            "at most {MAX_LIST} items per request"
        )));
    }
    Ok(())
}

pub fn check_unique<T: Ord>(items: impl Iterator<Item = T>) -> Result<()> {
    let mut items: Vec<T> = items.collect();
    let before = items.len();
    items.sort_unstable();
    items.dedup();
    if items.len() != before {
        return Err(Error::invalid("the list contains the same item twice"));
    }
    Ok(())
}

pub fn label(text: &str) -> Result<String> {
    let text = text.trim();
    if text.is_empty() || text.chars().count() > 100 || text.chars().any(char::is_control) {
        return Err(Error::invalid("a name has 1 to 100 characters"));
    }
    Ok(text.to_owned())
}

pub fn email(text: &str) -> Result<String> {
    let text = text.trim().to_lowercase();
    let valid = text.len() <= 254
        && text.bytes().all(|byte| byte.is_ascii_graphic())
        && text.parse::<lettre::Address>().is_ok()
        && !text.contains(['"', '[', ']', '<', '>', ',', ';', ':', '\\']);
    if valid {
        Ok(text)
    } else {
        Err(Error::invalid("this is not a valid email address"))
    }
}

/// Like `axum::Json`, with our error format.
pub struct Json<T>(pub T);

impl<S: Send + Sync, T: DeserializeOwned> FromRequest<S> for Json<T> {
    type Rejection = Error;

    async fn from_request(request: Request, state: &S) -> Result<Self> {
        axum::Json::from_request(request, state)
            .await
            .map(|axum::Json(value)| Self(value))
            .map_err(|rejection| {
                let mut cause = std::error::Error::source(&rejection);
                while let Some(error) = cause {
                    if error.is::<Stalled>() {
                        return Stalled.into();
                    }
                    cause = error.source();
                }
                Error::invalid(rejection.body_text())
            })
    }
}

pub struct Path<T>(pub T);

impl<S: Send + Sync, T: DeserializeOwned + Send> FromRequestParts<S> for Path<T> {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self> {
        axum::extract::Path::from_request_parts(parts, state)
            .await
            .map(|axum::extract::Path(value)| Self(value))
            .map_err(|_| Error::invalid("the address contains an invalid ID"))
    }
}

pub struct Query<T>(pub T);

impl<S: Send + Sync, T: DeserializeOwned> FromRequestParts<S> for Query<T> {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self> {
        axum::extract::Query::from_request_parts(parts, state)
            .await
            .map(|axum::extract::Query(value)| Self(value))
            .map_err(|_| Error::invalid("the query parameters are invalid"))
    }
}
