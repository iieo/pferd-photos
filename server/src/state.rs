use std::{ops::Deref, sync::Arc, time::Duration};

use sqlx::{
    PgPool,
    postgres::{PgConnectOptions, PgPoolOptions},
};
use tokio::sync::Semaphore;
use webauthn_rs::{Webauthn, WebauthnBuilder};

use crate::{
    account,
    config::Config,
    error::{Error, Result},
    limits::{Limits, Slots},
    mail::Mailer,
    oidc::Oidc,
    routes::files::EntryCounts,
    store::Store,
    types::{Bin, Bytes32, encode, random},
};

#[derive(Clone)]
pub struct App(Arc<AppInner>);

pub struct AppInner {
    pub config: Config,
    pub db: PgPool,
    /// Only for the notes of `repair`.
    pub notes_db: PgPool,
    pub store: Store,
    pub mirror: Option<Store>,
    pub mailer: Mailer,
    pub limits: Limits,
    pub upload_slots: Slots,
    pub guest_slots: Slots,
    pub wait_slots: Slots,
    pub write_slots: Slots,
    pub join_slots: Slots,
    /// Downloads keep a file or a connection to S3 open for as long as someone reads.
    pub download_slots: Slots,
    pub guest_download_slots: Slots,
    pub link_download_slots: Slots,
    pub entry_counts: EntryCounts,
    pub album_counts: EntryCounts,
    pub webauthn: Option<Webauthn>,
    pub oidc: Option<Oidc>,
    /// Derives decoys and protects short codes. Losing it with the database is harmless.
    pub secret: [u8; 32],
    hashing: Semaphore,
    decoy_hash: Vec<u8>,
}

impl Deref for App {
    type Target = AppInner;

    fn deref(&self) -> &AppInner {
        &self.0
    }
}

static MIGRATIONS: sqlx::migrate::Migrator = sqlx::migrate!();

impl App {
    pub async fn new(config: Config) -> Result<Self> {
        // Nobody waits longer than this for someone else's transaction.
        let options: PgConnectOptions = config.database_url.parse()?;
        let options = options.options([("lock_timeout", "15s")]);
        let pool = |size| {
            PgPoolOptions::new()
                .max_connections(size)
                .acquire_timeout(Duration::from_secs(10))
        };
        let db = pool(50).connect_with(options.clone()).await?;
        let notes_db = pool(8).connect_lazy_with(options);
        MIGRATIONS.run(&db).await.map_err(Error::internal)?;
        let secret = load_secret(&db).await?;
        let mirror = config.mirror.as_ref().map(Store::open).transpose()?;
        Ok(Self(Arc::new(AppInner {
            store: Store::open(&config.storage)?,
            mirror,
            mailer: Mailer::new(&config)?,
            limits: Limits::new(config.rate_limit_factor),
            upload_slots: Slots::new(8),
            guest_slots: Slots::new(32),
            wait_slots: Slots::new(16),
            write_slots: Slots::new(6),
            join_slots: Slots::new(1),
            download_slots: Slots::new(64),
            guest_download_slots: Slots::new(32),
            link_download_slots: Slots::new(256),
            entry_counts: EntryCounts::default(),
            album_counts: EntryCounts::default(),
            webauthn: webauthn(&config)?,
            oidc: config.oidc.clone().map(Oidc::new).transpose()?,
            secret,
            hashing: Semaphore::new(4),
            decoy_hash: account::hash_login_key(&Bin(random::<32>()?.to_vec()))?,
            db,
            notes_db,
            config,
        })))
    }

    pub async fn hash_login_key(&self, login_key: Bytes32) -> Result<Vec<u8>> {
        let _slot = self.hashing.acquire().await.map_err(Error::internal)?;
        tokio::task::spawn_blocking(move || account::hash_login_key(&login_key))
            .await
            .map_err(Error::internal)?
    }

    /// Takes the same time when there is no such account.
    pub async fn verify_login_key(
        &self,
        login_key: Bytes32,
        stored: Option<Vec<u8>>,
    ) -> Result<bool> {
        let known = stored.is_some();
        let stored = stored.unwrap_or_else(|| self.decoy_hash.clone());
        let _slot = self.hashing.acquire().await.map_err(Error::internal)?;
        let matches =
            tokio::task::spawn_blocking(move || account::verify_login_key(&login_key, &stored))
                .await
                .map_err(Error::internal)??;
        Ok(known && matches)
    }
}

async fn load_secret(db: &PgPool) -> Result<[u8; 32]> {
    sqlx::query("INSERT INTO settings (name, value) VALUES ('secret', $1) ON CONFLICT DO NOTHING")
        .bind(random::<32>()?)
        .execute(db)
        .await?;
    Ok(
        sqlx::query_scalar("SELECT value FROM settings WHERE name = 'secret'")
            .fetch_one(db)
            .await?,
    )
}

/// `None` when the server is reached by IP address, because passkeys need a domain.
fn webauthn(config: &Config) -> Result<Option<Webauthn>> {
    let Some(domain) = config.public_url.domain() else {
        return Ok(None);
    };
    let mut builder = WebauthnBuilder::new(domain, &config.public_url)
        .map_err(Error::internal)?
        .rp_name(&config.name);
    for app in &config.android_apps {
        let origin = format!("android:apk-key-hash:{}", encode(&app.sha256));
        builder = builder.append_allowed_origin(&origin.parse().map_err(Error::internal)?);
    }
    builder.build().map(Some).map_err(Error::internal)
}
