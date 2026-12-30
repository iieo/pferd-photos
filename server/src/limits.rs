use std::{
    collections::HashMap,
    net::{IpAddr, Ipv6Addr, SocketAddr},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};

use axum::{
    extract::{ConnectInfo, FromRequestParts},
    http::{HeaderMap, request::Parts},
};
use ipnet::IpNet;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::{
    error::{Error, Result, Scope},
    state::App,
    types::now,
};

/// At most `max` requests per `seconds`.
#[derive(Clone, Copy)]
pub struct Rule {
    name: &'static str,
    max: u32,
    seconds: i64,
    scope: Scope,
}

const fn rule(name: &'static str, max: u32, seconds: i64, scope: Scope) -> Rule {
    Rule {
        name,
        max,
        seconds,
        scope,
    }
}

pub const REQUESTS: Rule = rule("requests", 12_000, 60, Scope::Account);
pub const MAIL_IP: Rule = rule("mail-ip", 10, 3600, Scope::Address);
pub const MAIL_PAIR: Rule = rule("mail-pair", 5, 3600, Scope::Address);
pub const MAIL_ADDRESS: Rule = rule("mail-address", 20, 3600, Scope::Address);
pub const REGISTER_IP: Rule = rule("register-ip", 30, 3600, Scope::Address);
pub const LOGIN_START_IP: Rule = rule("login-start-ip", 120, 900, Scope::Address);
pub const LOGIN_IP: Rule = rule("login-ip", 60, 900, Scope::Address);
/// Fewer than `LOGIN_ADDRESS`, so that one provider customer alone cannot use that up.
pub const LOGIN_NETWORK: Rule = rule("login-network", 60, 3600, Scope::Address);
pub const LOGIN_ADDRESS: Rule = rule("login-address", 100, 3600, Scope::Address);
pub const LOGIN_PAIR: Rule = rule("login-pair", 10, 900, Scope::Address);
pub const CONFIRM: Rule = rule("confirm", 10, 900, Scope::Item);
pub const LOOKUP: Rule = rule("lookup", 30, 3600, Scope::Item);
pub const LINK_INFO_IP: Rule = rule("link-info-ip", 120, 60, Scope::Address);
pub const LINK_OPEN_IP: Rule = rule("link-open-ip", 30, 900, Scope::Address);
pub const LINK_OPEN_NETWORK: Rule = rule("link-open-network", 100, 3600, Scope::Address);
pub const GUEST_UPLOAD_IP: Rule = rule("guest-upload-ip", 2000, 3600, Scope::Address);
pub const UPLOADS: Rule = rule("uploads", 30_000, 600, Scope::Account);
pub const TV_NEW_IP: Rule = rule("tv-new-ip", 20, 3600, Scope::Address);
pub const TV_CODE: Rule = rule("tv-code", 20, 600, Scope::Item);
pub const SSO_IP: Rule = rule("sso-ip", 60, 900, Scope::Address);
pub const TRUSTED: Rule = rule("trusted", 20, 3600, Scope::Item);

/// Start of the window and how many requests it has seen.
type Window = (i64, u32);

#[derive(Default)]
pub struct Limits {
    factor: u32,
    windows: Mutex<HashMap<(&'static str, String), Window>>,
}

impl Limits {
    pub fn new(factor: u32) -> Self {
        Self {
            factor: factor.max(1),
            windows: Mutex::default(),
        }
    }

    pub fn check(&self, rule: Rule, key: impl ToString) -> Result<()> {
        let now = now();
        let length = rule.seconds * 1000;
        let start = now - now % length;
        let mut windows = self.windows.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = windows.entry((rule.name, key.to_string())).or_default();
        if entry.0 != start {
            *entry = (start, 0);
        }
        if entry.1 >= rule.max.saturating_mul(self.factor) {
            let wait = (start + length - now).div_euclid(1000) + 1;
            return Err(Error::RateLimited(
                u64::try_from(wait).unwrap_or(1),
                rule.scope,
            ));
        }
        entry.1 += 1;
        Ok(())
    }

    /// For what should only count when it fails.
    pub fn give_back(&self, rule: Rule, key: impl ToString) {
        let mut windows = self.windows.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, count)) = windows.get_mut(&(rule.name, key.to_string())) {
            *count = count.saturating_sub(1);
        }
    }

    /// No window is longer than an hour.
    pub fn clean_up(&self) {
        let oldest = now() - 3600 * 1000;
        self.windows
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .retain(|_, (start, _)| *start >= oldest);
    }
}

pub type Slot = Arc<Semaphore>;

/// Bounds how many requests of one account hold memory or a connection at the same time.
pub struct Slots {
    per_key: usize,
    slots: Mutex<HashMap<String, Slot>>,
}

impl Slots {
    pub fn new(per_key: usize) -> Self {
        Self {
            per_key,
            slots: Mutex::default(),
        }
    }

    pub fn take(&self, key: impl ToString) -> Result<OwnedSemaphorePermit> {
        self.slot(key)
            .try_acquire_owned()
            .map_err(|_| Error::RateLimited(2, Scope::Account))
    }

    pub fn slot(&self, key: impl ToString) -> Slot {
        let mut slots = self.slots.lock().unwrap_or_else(PoisonError::into_inner);
        if slots.len() > 1000 {
            slots.retain(|_, slot| Arc::strong_count(slot) > 1);
        }
        slots
            .entry(key.to_string())
            .or_insert_with(|| Arc::new(Semaphore::new(self.per_key)))
            .clone()
    }

    /// Like `take`, but waits for a while.
    pub async fn wait(&self, key: impl ToString) -> Result<OwnedSemaphorePermit> {
        wait_for(self.slot(key)).await
    }
}

pub async fn wait_for(slot: Slot) -> Result<OwnedSemaphorePermit> {
    tokio::time::timeout(Duration::from_secs(20), slot.acquire_owned())
        .await
        .map_err(|_| Error::RateLimited(5, Scope::Account))?
        .map_err(Error::internal)
}

/// The address used for limits. IPv6 users usually own a whole /64.
#[derive(Clone, Copy)]
pub struct ClientIp(pub IpAddr);

impl ClientIp {
    /// The largest block a provider usually gives to one customer.
    pub fn network(self) -> String {
        match self.0 {
            IpAddr::V4(ip) => ip.to_string(),
            IpAddr::V6(ip) => Ipv6Addr::from_bits(ip.to_bits() & !(u128::MAX >> 48)).to_string(),
        }
    }
}

impl std::fmt::Display for ClientIp {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.0 {
            IpAddr::V4(ip) => ip.fmt(f),
            IpAddr::V6(ip) => Ipv6Addr::from_bits(ip.to_bits() & !u128::from(u64::MAX)).fmt(f),
        }
    }
}

impl FromRequestParts<App> for ClientIp {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, app: &App) -> Result<Self> {
        let ConnectInfo(peer) = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .ok_or_else(|| Error::internal("no client address"))?;
        Ok(Self(client_ip(
            peer.ip(),
            &parts.headers,
            &app.config.trusted_proxies,
        )))
    }
}

/// Reads `X-Forwarded-For` from the right and stops at the first address that is not one of
/// our proxies. Everything further left was written by the client.
fn client_ip(peer: IpAddr, headers: &HeaderMap, proxies: &[IpNet]) -> IpAddr {
    let trusted = |ip: IpAddr| proxies.iter().any(|net| net.contains(&ip));
    let mut current = peer.to_canonical();
    let forwarded: Vec<&str> = headers
        .get_all("x-forwarded-for")
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .collect();
    for hop in forwarded.iter().rev() {
        if !trusted(current) {
            break;
        }
        let Ok(ip) = hop.trim().parse::<IpAddr>() else {
            break;
        };
        current = ip.to_canonical();
    }
    current
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwarded_header_counts_only_from_trusted_proxies() {
        let ip = |text: &str| text.parse::<IpAddr>().unwrap();
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-forwarded-for",
            "6.6.6.6, 9.9.9.9, 10.0.0.2".parse().unwrap(),
        );
        let proxies = ["10.0.0.0/8".parse().unwrap()];
        assert_eq!(client_ip(ip("1.2.3.4"), &headers, &proxies), ip("1.2.3.4"));
        assert_eq!(client_ip(ip("10.0.0.1"), &headers, &proxies), ip("9.9.9.9"));
        assert_eq!(
            client_ip(ip("::ffff:10.0.0.1"), &headers, &proxies),
            ip("9.9.9.9")
        );
        assert_eq!(client_ip(ip("10.0.0.1"), &headers, &[]), ip("10.0.0.1"));
        let same = |a: &str, b: &str| ClientIp(ip(a)).to_string() == ClientIp(ip(b)).to_string();
        assert!(same("2001:db8::1", "2001:db8::ffff:1"));
        assert!(!same("2001:db8::1", "2001:db8:0:1::1"));
    }

    #[test]
    fn limits_per_key() {
        let limits = Limits::new(1);
        let rule = rule("test", 2, 3600, Scope::Item);
        assert!(limits.check(rule, "a").is_ok());
        assert!(limits.check(rule, "a").is_ok());
        assert!(matches!(
            limits.check(rule, "a"),
            Err(Error::RateLimited(..))
        ));
        assert!(limits.check(rule, "b").is_ok());
    }
}
