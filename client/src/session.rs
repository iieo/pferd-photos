use std::path::{Path, PathBuf};

use photo_core::{Context, Key, Purpose, Unlocked};
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, Zeroizing};

use crate::{
    ClientError, Result,
    db::{self, Database},
    encoding::{Bytes, Id, SealedKey, from_base64, to_base64},
    http::{Http, ServerUrl},
    media::DiskCache,
    paths::Base,
    retry::Stop,
    sync::{CURSOR, start_again},
    upload::PARALLEL_PARTS,
    wire,
};

/// A signed-in account on this device. Reading works without a connection.
pub struct Session {
    pub(crate) http: Http,
    pub(crate) account: Id,
    pub(crate) email: String,
    pub(crate) unlocked: Unlocked,
    pub(crate) storage: std::sync::RwLock<photo_core::StorageRecord>,
    /// Prepared, but not confirmed yet.
    pub(crate) new_recovery: tokio::sync::Mutex<Option<photo_core::StorageRecord>>,
    pub(crate) keys: Keys,
    pub(crate) db: Database,
    pub(crate) data_dir: PathBuf,
    pub(crate) base: Base,
    pub(crate) cache_dir: PathBuf,
    kept_local_data: bool,
    token: Zeroizing<String>,
    allow_http: bool,
    pub(crate) sync_lock: tokio::sync::Mutex<()>,
    pub(crate) upload_lock: tokio::sync::Mutex<()>,
    pub(crate) part_slots: tokio::sync::Semaphore,
    pub(crate) stop: Stop,
    pub(crate) disk_cache: DiskCache,
}

pub(crate) struct Keys {
    pub albums: Key,
    pub storage: Key,
    pub content: Key,
    pub records: Key,
    pub links: Key,
}

/// What the app puts into the keychain. Anyone who has it can read the whole library.
#[derive(Serialize, Deserialize)]
struct Saved {
    v: u32,
    server_url: String,
    allow_http: bool,
    email: String,
    token: String,
    master_key: String,
    storage_record: wire::StorageRecord,
}

impl Drop for Saved {
    fn drop(&mut self) {
        self.token.zeroize();
        self.master_key.zeroize();
    }
}

pub(crate) struct Directories {
    pub data: PathBuf,
    pub cache: PathBuf,
}

pub(crate) struct Start {
    pub http: Http,
    pub token: Zeroizing<String>,
    pub email: String,
    pub unlocked: Unlocked,
    pub storage: photo_core::StorageRecord,
    pub allow_http: bool,
    /// The server has just accepted a sign-in. What this device knows about the account stays:
    /// the server must not be able to make it forget which keys and people were replaced.
    pub is_new: bool,
}

/// The server the local database belongs to.
const SERVER: &str = "server";

impl Session {
    pub(crate) fn start(directories: &Directories, start: Start) -> Result<Self> {
        let unlocked = start.unlocked;
        let account = Id(unlocked.account_id().0);
        let data_dir = directories.data.join(account.to_string());
        let cache_dir = directories.cache.join(account.to_string());
        std::fs::create_dir_all(data_dir.join("staging"))?;
        std::fs::create_dir_all(&cache_dir)?;
        remove_dir(&data_dir.join(crate::media::PARTIAL))?;
        let http = start.http.with_token(&start.token)?;
        let path = data_dir.join("library.db");
        let key = unlocked.local_database_key()?;
        let server = http.server().as_str();
        let (db, kept_local_data) = match open_known(&path, &key, server, start.is_new)? {
            Some(db) => (db, true),
            None => {
                Database::delete(&path)?;
                (Database::open(&path, &key)?, false)
            }
        };
        if start.is_new || !kept_local_data {
            begin_again(&db, &data_dir.join("staging"), &cache_dir)?;
        }
        db.write(|t| db::set_meta(t, SERVER, server))?;
        let storage = crate::recovery::newest(&db, &unlocked, start.storage)?;
        let base = Base::new(directories.data.clone());
        db.write(|t| base.migrate(t, account))?;
        let keys = Keys {
            albums: unlocked.albums_key()?,
            storage: unlocked.storage_key()?,
            content: unlocked.content_id_key()?,
            records: unlocked.records_key()?,
            links: unlocked.links_key()?,
        };
        if start.is_new {
            for directory in [&directories.data, &directories.cache] {
                remove_other_accounts(directory, account);
            }
        }
        Ok(Self {
            http,
            account,
            email: start.email,
            unlocked,
            storage: std::sync::RwLock::new(storage),
            new_recovery: tokio::sync::Mutex::new(None),
            keys,
            db,
            data_dir,
            base,
            cache_dir,
            kept_local_data,
            token: start.token,
            allow_http: start.allow_http,
            sync_lock: tokio::sync::Mutex::new(()),
            upload_lock: tokio::sync::Mutex::new(()),
            part_slots: tokio::sync::Semaphore::new(PARALLEL_PARTS),
            stop: Stop::default(),
            disk_cache: DiskCache::default(),
        })
    }

    /// For the keychain of the system and nothing else. Contains the master key.
    pub fn keychain_secret(&self) -> Result<Zeroizing<Vec<u8>>> {
        let saved = Saved {
            v: 1,
            server_url: self.http.server().as_str().to_owned(),
            allow_http: self.allow_http,
            email: self.email.clone(),
            token: self.token.to_string(),
            master_key: to_base64(self.unlocked.master_key().expose()),
            storage_record: (&self.storage()).into(),
        };
        serde_json::to_vec(&saved)
            .map(Zeroizing::new)
            .map_err(|_| ClientError::input("session"))
    }

    pub(crate) fn restore(
        directories: &Directories,
        secret: &[u8],
        user_agent: &str,
    ) -> Result<Self> {
        let start = Self::read_secret(secret, user_agent).map_err(|error| match error {
            ClientError::NewerVersion => error,
            _ => ClientError::input("session"),
        })?;
        Self::start(directories, start)
    }

    fn read_secret(secret: &[u8], user_agent: &str) -> Result<Start> {
        #[derive(Deserialize)]
        struct Version {
            v: u32,
        }

        let damaged = |_| ClientError::input("session");
        let version: Version = serde_json::from_slice(secret).map_err(damaged)?;
        if version.v != 1 {
            return Err(ClientError::NewerVersion);
        }
        let saved: Saved = serde_json::from_slice(secret).map_err(damaged)?;
        let master = Zeroizing::new(
            from_base64(&saved.master_key).ok_or_else(|| ClientError::input("session"))?,
        );
        let storage: photo_core::StorageRecord = saved.storage_record.clone().try_into()?;
        let unlocked = Unlocked::with_master_key(&storage, Key::from_slice(&master)?)?;
        let server = ServerUrl::parse(&saved.server_url, saved.allow_http)?;
        let http = Http::new(server, user_agent)?;
        http.with_token(&saved.token)?;
        Ok(Start {
            http,
            token: Zeroizing::new(saved.token.clone()),
            email: saved.email.clone(),
            unlocked,
            storage,
            allow_http: saved.allow_http,
            is_new: false,
        })
    }

    pub fn account_id(&self) -> String {
        self.account.to_string()
    }

    pub fn email(&self) -> String {
        self.email.clone()
    }

    pub fn server_url(&self) -> String {
        self.http.server().as_str().to_owned()
    }

    /// Whether this device already had data of this account from this server. If not, the
    /// library starts empty, and what the app has noted itself about uploads no longer counts.
    pub fn kept_local_data(&self) -> bool {
        self.kept_local_data
    }

    /// Ends this session on this device and deletes nothing. Call it when the server answers
    /// `Unauthorized`, before signing in again: the same account on the same server then goes
    /// on with the same data and the same queue.
    ///
    /// Running work ends first, some of it with `Network`. Every later call fails with
    /// `Closed`. The server is not told. To delete the data of a closed session, open it again
    /// with `resume` and call `sign_out`.
    pub async fn close(&self) -> Result<()> {
        let _nothing_runs = self.end_work().await;
        self.db.close();
        Ok(())
    }

    /// The database is still open, so if this is cancelled it can be called again.
    pub(crate) async fn end_work(&self) -> impl Sized + '_ {
        self.http.close();
        self.stop.set(true);
        // In the order in which everything else takes them.
        let recovery = self.new_recovery.lock().await;
        let uploads = self.upload_lock.lock().await;
        let sync = self.sync_lock.lock().await;
        (recovery, uploads, sync)
    }

    /// A random id, needed before queueing both halves of a Live Photo.
    pub fn new_id(&self) -> Result<String> {
        Id::random().map(|id| id.to_string())
    }

    /// The database and all local copies. The caller has ended all work before.
    pub(crate) fn wipe(&self) -> Result<()> {
        // Another process or an older session may still have the files open.
        self.db.write(|t| {
            t.execute_batch(
                "DELETE FROM files; DELETE FROM albums; DELETE FROM entries; DELETE FROM records;
                 DELETE FROM faces; DELETE FROM people; DELETE FROM uploads; DELETE FROM meta;
                 DELETE FROM cache; DELETE FROM local_files; DELETE FROM album_links;
                 DELETE FROM unconfirmed; DELETE FROM album_epochs; DELETE FROM gone;
                 DELETE FROM revoked_links; DELETE FROM album_keys;
                 DELETE FROM location_checks; DELETE FROM full_albums;
                 DELETE FROM returned_files; DELETE FROM returned_entries;
                 DELETE FROM returned_albums;
                 DELETE FROM face_scans; DELETE FROM forgotten_files;
                 DELETE FROM late_edits;",
            )?;
            Ok(())
        })?;
        Database::delete(&self.data_dir.join("library.db"))?;
        remove_dir(&self.data_dir)?;
        remove_dir(&self.cache_dir)?;
        self.db.close();
        Ok(())
    }

    pub(crate) fn seal_file_key(&self, file: Id, key: &Key) -> Result<SealedKey> {
        let context = Context::new([self.account.bytes(), file.bytes()]);
        seal_key(&self.keys.storage, Purpose::FileKeyInStorage, &context, key)
    }

    pub(crate) fn open_file_key(&self, file: Id, sealed: &[u8]) -> Result<Key> {
        let context = Context::new([self.account.bytes(), file.bytes()]);
        let key = &self.keys.storage;
        Ok(photo_core::open_key(
            key,
            Purpose::FileKeyInStorage,
            &context,
            sealed,
        )?)
    }
}

pub(crate) fn seal_key(
    wrapping: &Key,
    purpose: Purpose,
    context: &Context,
    key: &Key,
) -> Result<SealedKey> {
    Ok(Bytes(photo_core::seal_key(
        wrapping, purpose, context, key,
    )?))
}

pub(crate) fn seal_entry(album: Id, album_key: &Key, file: Id, key: &Key) -> Result<SealedKey> {
    let context = Context::new([album.bytes(), file.bytes()]);
    seal_key(album_key, Purpose::FileKeyInAlbum, &context, key)
}

/// `None` if there is nothing yet, or something this session must not go on with. A database
/// that is damaged is only replaced after a sign-in, never silently when the app starts.
fn open_known(path: &Path, key: &[u8; 32], server: &str, is_new: bool) -> Result<Option<Database>> {
    if !path.try_exists()? {
        return Ok(None);
    }
    let opened = Database::open(path, key).and_then(|db| {
        if is_new {
            db.check()?;
        }
        let known = db.read(|c| db::meta(c, SERVER))?;
        Ok((db, known))
    });
    match opened {
        Err(ClientError::DatabaseDamaged) if is_new => Ok(None),
        Err(error) => Err(error),
        // Databases of earlier versions do not say which server they belong to. It is the one
        // in the keychain, but after a sign-in nobody can tell.
        Ok((db, None)) => Ok((!is_new).then_some(db)),
        Ok((db, Some(known))) => Ok((known == server).then_some(db)),
    }
}

/// Only one account is signed in on a device. What cannot be deleted is tried again with the
/// next sign-in, and nobody can read it without the key of that account.
fn remove_other_accounts(directory: &Path, account: Id) {
    let Ok(entries) = std::fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let other = name.to_str().and_then(|name| Id::parse(name).ok());
        if other.is_some_and(|other| other != account) {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

fn begin_again(database: &Database, staging: &Path, cache: &Path) -> Result<()> {
    let (parts, has_uploads, has_cache) = database.write(|t| {
        // The server has just sent its record. Only while a change of the recovery key is open
        // the one from before is needed, to find out what became of it.
        t.execute(
            "DELETE FROM meta WHERE name = ? AND NOT EXISTS (SELECT 1 FROM meta WHERE name = ?)",
            [crate::recovery::STORAGE, crate::recovery::SENT],
        )?;
        // They carry the token of the session before.
        let parts: Vec<(Id, Id)> = t
            .prepare("SELECT file_id, part_id FROM upload_parts")?
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        t.execute("DELETE FROM upload_parts", [])?;
        // The known position stays: with it the server tells whether it was rebuilt and what
        // was deleted. After that everything is compared once with what is here.
        if db::meta(t, CURSOR)?.is_some() {
            start_again(t)?;
        }
        let (has_uploads, has_cache): (bool, bool) = t.query_row(
            "SELECT EXISTS (SELECT 1 FROM uploads), EXISTS (SELECT 1 FROM cache)",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        Ok((parts, has_uploads, has_cache))
    })?;
    for (file, part) in parts {
        let _ = std::fs::remove_file(staging.join(file.to_string()).join(format!("part-{part}")));
    }
    if !has_uploads {
        clear(staging)?;
    }
    if !has_cache {
        clear(cache)?;
    }
    Ok(())
}

fn clear(directory: &Path) -> Result<()> {
    for entry in std::fs::read_dir(directory)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            std::fs::remove_dir_all(entry.path())?;
        } else {
            std::fs::remove_file(entry.path())?;
        }
    }
    Ok(())
}

fn remove_dir(directory: &Path) -> Result<()> {
    match std::fs::remove_dir_all(directory) {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error.into()),
        _ => Ok(()),
    }
}
