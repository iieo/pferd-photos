use std::{collections::HashMap, net::SocketAddr, path::PathBuf, time::Duration};

use ipnet::IpNet;
use url::Url;

use crate::types::DAY;

type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Registration {
    Open,
    Invite,
    Closed,
}

#[derive(Clone)]
pub enum StorageConfig {
    Folder {
        path: PathBuf,
        fsync: bool,
    },
    S3 {
        bucket: String,
        prefix: String,
        endpoint: Option<String>,
        region: String,
        access_key: String,
        secret_key: String,
        virtual_hosted: bool,
    },
}

#[derive(Clone)]
pub struct OidcConfig {
    pub issuer: Url,
    pub client_id: String,
    pub client_secret: Option<String>,
    /// Lets people the identity provider vouches for register without an invitation.
    pub registration: bool,
    /// Where the browser returns to the app, for example `photos://sso`.
    pub app_url: Url,
}

#[derive(Clone)]
pub struct SmtpConfig {
    pub url: String,
    pub from: String,
}

#[derive(Clone)]
pub struct AndroidApp {
    pub package: String,
    pub sha256: Vec<u8>,
}

#[derive(Clone)]
pub struct Config {
    pub database_url: String,
    pub listen: SocketAddr,
    pub public_url: Url,
    pub name: String,
    pub registration: Registration,
    pub storage: StorageConfig,
    pub mirror: Option<StorageConfig>,
    pub mirror_delete_after: i64,
    pub smtp: Option<SmtpConfig>,
    pub log_codes: bool,
    pub oidc: Option<OidcConfig>,
    pub trusted_proxies: Vec<IpNet>,
    pub rate_limit_factor: u32,
    /// How long a request may stand still while it arrives.
    pub body_idle: Duration,
    pub default_quota: Option<i64>,
    pub max_file_bytes: i64,
    pub max_guest_bytes: i64,
    pub source_url: Option<String>,
    pub imprint_url: Option<String>,
    pub privacy_url: Option<String>,
    pub web_dir: Option<PathBuf>,
    pub apple_app_ids: Vec<String>,
    pub android_apps: Vec<AndroidApp>,
}

struct Vars(HashMap<String, String>);

impl Vars {
    /// `<NAME>_FILE` reads the value from a file, for Docker secrets.
    fn get(&self, name: &str) -> Result<Option<String>> {
        let name = format!("PHOTOS_{name}");
        let value = match self
            .0
            .get(&format!("{name}_FILE"))
            .filter(|v| !v.is_empty())
        {
            Some(path) => Some(
                std::fs::read_to_string(path)
                    .map_err(|error| format!("cannot read {name}_FILE: {error}"))?,
            ),
            None => self.0.get(&name).cloned(),
        };
        Ok(value
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty()))
    }

    fn require(&self, name: &str) -> Result<String> {
        self.get(name)?
            .ok_or_else(|| format!("PHOTOS_{name} is not set"))
    }

    fn parse<T: std::str::FromStr>(&self, name: &str, default: T) -> Result<T> {
        self.get(name)?.map_or(Ok(default), |value| {
            value
                .parse()
                .map_err(|_| format!("PHOTOS_{name} has an invalid value"))
        })
    }

    fn flag(&self, name: &str) -> Result<bool> {
        self.parse(name, false)
    }

    fn list(&self, name: &str) -> Result<Vec<String>> {
        Ok(self
            .get(name)?
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|item| !item.is_empty())
            .map(str::to_owned)
            .collect())
    }

    fn web_url(&self, name: &str) -> Result<Option<String>> {
        self.get(name)?
            .map(|value| match Url::parse(&value) {
                Ok(url) if matches!(url.scheme(), "http" | "https") => Ok(url.to_string()),
                _ => Err(format!("PHOTOS_{name} must be a web address")),
            })
            .transpose()
    }

    fn storage(&self, name: &str) -> Result<Option<StorageConfig>> {
        let Some(target) = self.get(name)? else {
            return Ok(None);
        };
        let Some(bucket) = target.strip_prefix("s3://") else {
            return Ok(Some(StorageConfig::Folder {
                path: target.into(),
                fsync: self.parse("STORAGE_FSYNC", true)?,
            }));
        };
        let (bucket, prefix) = bucket.split_once('/').unwrap_or((bucket, ""));
        Ok(Some(StorageConfig::S3 {
            bucket: bucket.to_owned(),
            prefix: prefix.trim_matches('/').to_owned(),
            endpoint: self.web_url(&format!("{name}_S3_ENDPOINT"))?,
            region: self
                .get(&format!("{name}_S3_REGION"))?
                .unwrap_or_else(|| "us-east-1".to_owned()),
            access_key: self.require(&format!("{name}_S3_ACCESS_KEY"))?,
            secret_key: self.require(&format!("{name}_S3_SECRET_KEY"))?,
            virtual_hosted: self.flag(&format!("{name}_S3_VIRTUAL_HOSTED"))?,
        }))
    }
}

impl Config {
    pub fn from_env() -> Result<Self> {
        Self::from_vars(std::env::vars().collect())
    }

    pub fn from_vars(vars: HashMap<String, String>) -> Result<Self> {
        let vars = Vars(vars);
        let public_url = Url::parse(&vars.require("PUBLIC_URL")?)
            .ok()
            .filter(|url| {
                matches!(url.scheme(), "http" | "https") && url.has_host() && url.path() == "/"
            })
            .ok_or("PHOTOS_PUBLIC_URL must look like https://photos.example.org")?;
        let registration = match vars.get("REGISTRATION")?.as_deref() {
            None | Some("invite") => Registration::Invite,
            Some("open") => Registration::Open,
            Some("closed") => Registration::Closed,
            Some(_) => return Err("PHOTOS_REGISTRATION must be open, invite or closed".into()),
        };
        let smtp = match vars.get("SMTP_URL")? {
            Some(url) => Some(SmtpConfig {
                url,
                from: vars.require("SMTP_FROM")?,
            }),
            None => None,
        };
        let oidc = match vars.get("OIDC_ISSUER")? {
            Some(issuer) => Some(OidcConfig {
                issuer: Url::parse(&issuer).map_err(|_| "PHOTOS_OIDC_ISSUER is not a URL")?,
                client_id: vars.require("OIDC_CLIENT_ID")?,
                client_secret: vars.get("OIDC_CLIENT_SECRET")?,
                registration: vars.flag("OIDC_REGISTRATION")?,
                app_url: Url::parse(&vars.require("OIDC_APP_URL")?)
                    .map_err(|_| "PHOTOS_OIDC_APP_URL is not a URL")?,
            }),
            None => None,
        };
        let max_file_bytes = vars.parse("MAX_FILE_BYTES", 10 << 30)?;
        if !(1..=64 << 30).contains(&max_file_bytes) {
            return Err("PHOTOS_MAX_FILE_BYTES must be at most 64 GiB".into());
        }
        let default_quota = vars.parse("DEFAULT_QUOTA_BYTES", 0_i64)?;
        let mirror_days = vars.parse("MIRROR_DELETE_DAYS", 30_i64)?;
        if default_quota < 0 || !(0..=3650).contains(&mirror_days) {
            return Err("a quota or a number of days is out of range".into());
        }
        Ok(Self {
            database_url: vars.require("DATABASE_URL")?,
            listen: vars.parse("LISTEN", SocketAddr::from(([127, 0, 0, 1], 8080)))?,
            public_url,
            name: vars
                .get("NAME")?
                .unwrap_or_else(|| "Pferd Photos".to_owned()),
            registration,
            storage: vars
                .storage("STORAGE")?
                .ok_or("PHOTOS_STORAGE is not set")?,
            mirror: vars.storage("MIRROR")?,
            mirror_delete_after: mirror_days * DAY,
            smtp,
            log_codes: vars.flag("DEV_LOG_CODES")?,
            oidc,
            trusted_proxies: vars
                .list("TRUSTED_PROXIES")?
                .iter()
                .map(|item| {
                    item.parse::<IpNet>()
                        .or_else(|_| item.parse::<std::net::IpAddr>().map(IpNet::from))
                        .map_err(|_| format!("PHOTOS_TRUSTED_PROXIES: {item} is not a network"))
                })
                .collect::<Result<_>>()?,
            rate_limit_factor: vars.parse("DEV_RATE_LIMIT_FACTOR", 1)?,
            body_idle: Duration::from_millis(vars.parse("DEV_BODY_IDLE_MS", 60_000)?),
            default_quota: Some(default_quota).filter(|quota| *quota > 0),
            max_file_bytes,
            max_guest_bytes: vars.parse("MAX_GUEST_BYTES", 10 << 30)?,
            source_url: vars.web_url("SOURCE_URL")?,
            imprint_url: vars.web_url("IMPRINT_URL")?,
            privacy_url: vars.web_url("PRIVACY_URL")?,
            web_dir: vars.get("WEB_DIR")?.map(PathBuf::from),
            apple_app_ids: vars.list("APPLE_APP_IDS")?,
            android_apps: vars
                .list("ANDROID_APPS")?
                .iter()
                .map(|item| {
                    let (package, fingerprint) = item.split_once('=')?;
                    let sha256 = hex::decode(fingerprint.replace(':', "")).ok()?;
                    (sha256.len() == 32).then(|| AndroidApp {
                        package: package.to_owned(),
                        sha256,
                    })
                })
                .collect::<Option<_>>()
                .ok_or("PHOTOS_ANDROID_APPS must look like org.example.app=AB:CD:…")?,
        })
    }

    /// The name that recovery proofs are bound to. It never comes from a request.
    pub fn server_name(&self) -> String {
        let host = self
            .public_url
            .host_str()
            .unwrap_or_default()
            .to_lowercase();
        self.public_url
            .port()
            .map_or_else(|| host.clone(), |port| format!("{host}:{port}"))
    }

    pub fn link(&self, path: &str) -> String {
        format!("{}{path}", self.public_url)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(extra: &[(&str, &str)]) -> Result<Config> {
        let base = [
            ("PHOTOS_DATABASE_URL", "postgres://localhost/x"),
            ("PHOTOS_PUBLIC_URL", "https://Photos.example.org"),
            ("PHOTOS_STORAGE", "/data"),
        ];
        Config::from_vars(
            base.iter()
                .chain(extra)
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect(),
        )
    }

    #[test]
    fn safe_defaults() {
        let config = config(&[]).unwrap();
        assert_eq!(config.registration, Registration::Invite);
        assert_eq!(config.server_name(), "photos.example.org");
        assert_eq!(config.rate_limit_factor, 1);
        assert!(!config.log_codes);
        assert!(config.trusted_proxies.is_empty());
    }

    #[test]
    fn server_name_has_only_unusual_ports() {
        let name = |url: &str| config(&[("PHOTOS_PUBLIC_URL", url)]).unwrap().server_name();
        assert_eq!(name("http://localhost:8080"), "localhost:8080");
        assert_eq!(name("https://photos.example.org:443"), "photos.example.org");
        assert_eq!(name("http://[::1]:81/"), "[::1]:81");
    }

    #[test]
    fn rejects_bad_values() {
        for (key, value) in [
            ("PHOTOS_PUBLIC_URL", "https://example.org/photos"),
            ("PHOTOS_PUBLIC_URL", "example.org"),
            ("PHOTOS_REGISTRATION", "yes"),
            ("PHOTOS_TRUSTED_PROXIES", "proxy"),
            ("PHOTOS_STORAGE", "s3://bucket"),
            ("PHOTOS_ANDROID_APPS", "org.example=12"),
            ("PHOTOS_MAX_FILE_BYTES", "-1"),
        ] {
            assert!(config(&[(key, value)]).is_err(), "{key}={value}");
        }
    }
}
