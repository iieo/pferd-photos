//! Rebuilds an empty database from what lies in storage.
use std::collections::{BTreeMap, HashMap, HashSet};

use futures_util::{StreamExt, TryStreamExt};
use serde::de::DeserializeOwned;
use sqlx::types::Json as Column;

use crate::{
    account::StorageRecord,
    error::{Error, Result},
    mirror, repair,
    state::App,
    store::{self, AccountFile, AlbumFile, EntryFile, FileFile, PARALLEL, RecordFile, StoredBlob},
    sync::{Object, Write, album_accounts},
    types::{BlobKind, Id, now},
};

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Report {
    pub accounts: usize,
    pub files: usize,
    pub albums: usize,
    pub entries: usize,
    pub records: usize,
    /// Deleted before, and only still in the second copy.
    pub deleted: usize,
    /// Damaged or incomplete items, named in the log.
    pub skipped: usize,
}

impl Report {
    fn skip(&mut self, path: &str, reason: &str) {
        tracing::warn!(path, reason, "left out");
        self.skipped += 1;
    }
}

#[derive(Default)]
struct Found {
    files: Vec<(Id, String)>,
    /// With their sizes.
    blobs: HashMap<String, u64>,
    albums: Vec<(Id, String)>,
    entries: Vec<((Id, Id), String)>,
    records: Vec<(Id, String)>,
    album_records: Vec<((Id, Id), String)>,
}

struct Recovery<'a> {
    app: &'a App,
    now: i64,
    write: Write,
    report: Report,
    accounts: HashSet<Id>,
    files: HashSet<Id>,
}

pub async fn is_empty(app: &App) -> Result<bool> {
    Ok(
        sqlx::query_scalar("SELECT NOT EXISTS (SELECT 1 FROM accounts)")
            .fetch_one(&app.db)
            .await?,
    )
}

/// `with_deleted` also brings back what the second copy only keeps for a while.
pub async fn recover(app: &App, with_deleted: bool) -> Result<Report> {
    if !is_empty(app).await? {
        return Err(Error::internal(
            "the database already contains accounts, recover needs an empty one",
        ));
    }
    let deleted = if with_deleted {
        HashSet::new()
    } else {
        mirror::deleted(&app.store).await?
    };
    let mut run = Recovery {
        app,
        now: now(),
        write: Write::begin(&app.db).await?,
        report: Report::default(),
        accounts: HashSet::new(),
        files: HashSet::new(),
    };
    repair::database_was_restored(&mut run.write.tx).await?;
    run.report.deleted = deleted.len();
    run.accounts(&deleted).await?;
    // Files of everyone first, because albums contain files of other people.
    let mut found = BTreeMap::new();
    for account in run.accounts.clone() {
        let items = scan(app, account, &deleted).await?;
        run.files(account, &items).await?;
        found.insert(account, items);
    }
    for (account, items) in found {
        run.albums(account, &items).await?;
        run.records(account, &items).await?;
    }
    // Before the commit, or the next start could finish the old deletions.
    mirror::take_over(&mut run.write.tx, &app.store, with_deleted).await?;
    run.write.commit().await?;
    // Only now, because someone may already be above the quota.
    sqlx::query("UPDATE accounts SET quota_bytes = $1")
        .bind(app.config.default_quota)
        .execute(&app.db)
        .await?;
    Ok(run.report)
}

async fn scan(app: &App, account: Id, deleted: &HashSet<String>) -> Result<Found> {
    let mut found = Found::default();
    let mut objects = app.store.list(&store::account_dir(account));
    while let Some(object) = objects.try_next().await? {
        let path = object.location.to_string();
        if deleted.contains(&path) {
            continue;
        }
        let parts: Vec<String> = path.split('/').skip(2).map(str::to_owned).collect();
        let parts: Vec<&str> = parts.iter().map(String::as_str).collect();
        let id = |text: &str| text.trim_end_matches(".json").parse::<Id>().ok();
        match parts.as_slice() {
            ["files", file, "file.json"] => {
                found.files.extend(id(file).map(|file| (file, path)));
            }
            ["files", ..] => {
                found.blobs.insert(path, object.size);
            }
            ["albums", album, "album.json"] => {
                found.albums.extend(id(album).map(|album| (album, path)));
            }
            ["albums", album, "entries", file] => {
                found
                    .entries
                    .extend(id(album).zip(id(file)).map(|key| (key, path)));
            }
            ["albums", album, "records", record] => {
                found
                    .album_records
                    .extend(id(album).zip(id(record)).map(|key| (key, path)));
            }
            ["records", record] => {
                found
                    .records
                    .extend(id(record).map(|record| (record, path)));
            }
            _ => {}
        }
    }
    Ok(found)
}

impl Recovery<'_> {
    /// Reads many files at once. Damaged ones are reported and left out.
    async fn load<K: Copy + Send + Sync, T: DeserializeOwned + Send>(
        &mut self,
        items: &[(K, String)],
    ) -> Result<Vec<(K, T)>> {
        let app = self.app;
        let results: Vec<(K, &String, Result<Option<T>>)> = futures_util::stream::iter(items)
            .map(|(key, path)| async move { (*key, path, app.store.get_json(path).await) })
            .buffered(PARALLEL)
            .collect()
            .await;
        let mut loaded = Vec::with_capacity(results.len());
        for (key, path, result) in results {
            match result {
                Ok(Some(value)) => loaded.push((key, value)),
                Ok(None) => self.report.skip(path, "missing"),
                // Storage did not answer. That says nothing about the file.
                Err(Error::Storage(error)) => {
                    return Err(Error::internal(format!("cannot read {path}: {error}")));
                }
                Err(error) => self.report.skip(path, &error.to_string()),
            }
        }
        Ok(loaded)
    }

    async fn accounts(&mut self, deleted: &HashSet<String>) -> Result<()> {
        let list: Vec<(Id, String)> = self
            .app
            .store
            .list_dirs("accounts")
            .await?
            .iter()
            .filter_map(|dir| dir.parse().ok())
            .map(|id| (id, store::account_path(id)))
            .filter(|(_, path)| !deleted.contains(path))
            .collect();
        for (id, account) in self.load::<Id, AccountFile>(&list).await? {
            if account.storage_record.check(id).is_err() {
                self.report.skip(&store::account_path(id), "invalid");
                continue;
            }
            sqlx::query(
                "INSERT INTO accounts
                 (id, storage_record, public_identity, change_epoch, created_at)
                 VALUES ($1, $2, $3, $4, $5)",
            )
            .bind(id)
            .bind(Column(&account.storage_record))
            .bind(&account.storage_record.public_identity)
            .bind(Id::random()?)
            .bind(account.created_at)
            .execute(&mut *self.write.tx)
            .await?;
            self.accounts.insert(id);
            self.report.accounts += 1;
        }
        Ok(())
    }

    async fn files(&mut self, account: Id, items: &Found) -> Result<()> {
        let mut contents = HashSet::new();
        for (id, file) in self.load::<Id, FileFile>(&items.files).await? {
            if file.id != id || !self.files.insert(id) {
                self.report
                    .skip(&store::file_path(account, id), "the ID does not match");
                continue;
            }
            let is_whole = |blob: &StoredBlob| {
                let path = store::blob_path(account, id, blob.kind, blob.blob_id);
                items.blobs.get(&path).copied() == u64::try_from(blob.size).ok()
            };
            // Without its original the photo has to be saved again, and the content ID would
            // refuse that.
            let has_original = file
                .blobs
                .iter()
                .any(|blob| blob.kind == BlobKind::Original && is_whole(blob));
            // Two copies can only happen if the server stopped in the middle of a change.
            let content_id = file
                .content_id
                .filter(|_| has_original)
                .filter(|content| file.trashed_at.is_some() || contents.insert(content.0.clone()));
            sqlx::query(
                "INSERT INTO files (id, owner_id, revision, content_id, sealed_key,
                                    sealed_metadata, created_at, trashed_at)
                 VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
            )
            .bind(id)
            .bind(account)
            .bind(file.revision)
            .bind(content_id)
            .bind(&file.sealed_key)
            .bind(&file.sealed_metadata)
            .bind(file.created_at)
            // The 30 days start again, because nobody can restore anything before signing in.
            .bind(file.trashed_at.map(|_| self.now))
            .execute(&mut *self.write.tx)
            .await?;
            let metadata = i64::try_from(file.sealed_metadata.0.len()).map_err(Error::internal)?;
            self.write.charge(account, metadata);
            for blob in file.blobs {
                if !is_whole(&blob) {
                    let path = store::blob_path(account, id, blob.kind, blob.blob_id);
                    self.report.skip(&path, "missing or damaged");
                    continue;
                }
                sqlx::query(
                    "INSERT INTO blobs (file_id, kind, blob_id, size) VALUES ($1, $2, $3, $4)
                     ON CONFLICT DO NOTHING",
                )
                .bind(id)
                .bind(blob.kind)
                .bind(blob.blob_id)
                .bind(blob.size)
                .execute(&mut *self.write.tx)
                .await?;
                self.write.charge(account, blob.size);
            }
            self.write.touch(account, Object::File(id));
            self.report.files += 1;
        }
        Ok(())
    }

    async fn albums(&mut self, account: Id, items: &Found) -> Result<()> {
        let mut keys: HashMap<Id, Id> = HashMap::new();
        for (id, album) in self.load::<Id, AlbumFile>(&items.albums).await? {
            let path = store::album_path(account, id);
            let inserted = sqlx::query(
                "INSERT INTO albums (id, owner_id, revision, key_id, key_revision, sealed_key,
                                     sealed_metadata, created_at)
                 VALUES ($1, $2, $3, $4, $5, $6, $7, $8) ON CONFLICT DO NOTHING",
            )
            .bind(id)
            .bind(account)
            .bind(album.revision)
            .bind(album.key_id)
            .bind(album.key_revision)
            .bind(&album.sealed_key)
            .bind(&album.sealed_metadata)
            .bind(album.created_at)
            .execute(&mut *self.write.tx)
            .await?;
            if inserted.rows_affected() == 0 || album.id != id {
                self.report.skip(&path, "belongs somewhere else");
                continue;
            }
            keys.insert(id, album.key_id);
            for member in album.members {
                let valid = matches!(member.role.as_str(), "viewer" | "contributor");
                if !self.accounts.contains(&member.account_id) || !valid {
                    self.report.skip(&path, "unknown member");
                    continue;
                }
                sqlx::query(
                    "INSERT INTO album_members (album_id, account_id, role, shared_key)
                     VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING",
                )
                .bind(id)
                .bind(member.account_id)
                .bind(member.role)
                .bind(member.shared_key)
                .execute(&mut *self.write.tx)
                .await?;
            }
            self.report.albums += 1;
        }
        for ((album, file), entry) in self.load::<(Id, Id), EntryFile>(&items.entries).await? {
            // Left over from an album that was being deleted.
            let Some(album_key) = keys.get(&album) else {
                continue;
            };
            let added_at = entry.added_at;
            let key = entry
                .current_key(*album_key)
                .filter(|_| self.files.contains(&file));
            let Some(key) = key else {
                self.report
                    .skip(&store::entry_path(account, album, file), "no file or key");
                continue;
            };
            sqlx::query(
                "INSERT INTO album_entries (album_id, file_id, sealed_file_key, added_at)
                 VALUES ($1, $2, $3, $4)",
            )
            .bind(album)
            .bind(file)
            .bind(key)
            .bind(added_at)
            .execute(&mut *self.write.tx)
            .await?;
            self.report.entries += 1;
        }
        let records = self
            .load::<(Id, Id), RecordFile>(&items.album_records)
            .await?;
        for ((album, id), record) in records {
            if keys.contains_key(&album) {
                self.record(account, Some(album), id, record).await?;
            }
        }
        for album in keys.into_keys() {
            let accounts = album_accounts(&mut self.write.tx, album).await?;
            self.write.touch_whole_album(album, &accounts).await?;
        }
        Ok(())
    }

    async fn records(&mut self, account: Id, items: &Found) -> Result<()> {
        for (id, record) in self.load::<Id, RecordFile>(&items.records).await? {
            self.record(account, None, id, record).await?;
            self.write.touch(account, Object::Record(id));
        }
        Ok(())
    }

    async fn record(
        &mut self,
        owner: Id,
        album: Option<Id>,
        id: Id,
        record: RecordFile,
    ) -> Result<()> {
        if !self.accounts.contains(&record.author_id) {
            self.report.skip(&id.to_string(), "unknown author");
            return Ok(());
        }
        let size = i64::try_from(record.sealed.0.len()).map_err(Error::internal)?;
        sqlx::query(
            "INSERT INTO records
             (container_id, id, account_id, album_id, author_id, revision, sealed)
             VALUES ($1, $2, $3, $4, $5, $6, $7)",
        )
        .bind(album.unwrap_or(owner))
        .bind(id)
        .bind(album.is_none().then_some(owner))
        .bind(album)
        .bind(record.author_id)
        .bind(record.revision)
        .bind(record.sealed)
        .execute(&mut *self.write.tx)
        .await?;
        self.write.charge(owner, size);
        self.report.records += 1;
        Ok(())
    }
}

/// A server with files but no accounts has lost its database. Starting as if nothing had
/// happened would hide that.
pub async fn needs_recovery(app: &App) -> Result<bool> {
    Ok(is_empty(app).await? && app.store.has_accounts().await?)
}

/// More likely a disk that is not mounted than an empty library.
pub async fn storage_is_missing(app: &App) -> Result<bool> {
    Ok(!is_empty(app).await? && !app.store.has_accounts().await?)
}

/// For a database that was restored from an older backup: every app syncs from the start.
pub async fn resync(app: &App) -> Result<usize> {
    if storage_is_missing(app).await? {
        return Err(Error::internal(
            "the storage is empty, but it is needed to bring the database up to date",
        ));
    }
    let mut tx = app.db.begin().await?;
    repair::database_was_restored(&mut tx).await?;
    // The backup knows sessions that were ended and requests that were refused since then.
    for query in [
        "DELETE FROM sessions",
        "DELETE FROM challenges",
        "DELETE FROM email_codes",
        "DELETE FROM link_sessions",
        "DELETE FROM tv_sessions",
        "UPDATE trusted_contacts SET requested_at = NULL, reminded_at = NULL",
    ] {
        sqlx::query(query).execute(&mut *tx).await?;
    }
    // The same for a new recovery key. The contact in the backup has the old one.
    let accounts: Vec<(Id, Column<StorageRecord>)> =
        sqlx::query_as("SELECT id, storage_record FROM accounts")
            .fetch_all(&mut *tx)
            .await?;
    for (account, Column(record)) in accounts {
        let path = store::account_path(account);
        let bytes = app.store.get(&path).await?;
        let stored = bytes
            .and_then(|bytes| serde_json::from_slice::<AccountFile>(&bytes).ok())
            .map(|file| file.storage_record)
            .filter(|stored| {
                stored.check(account).is_ok() && stored.public_identity == record.public_identity
            });
        if stored.as_ref() == Some(&record) {
            continue;
        }
        if let Some(stored) = stored {
            sqlx::query("UPDATE accounts SET storage_record = $2 WHERE id = $1")
                .bind(account)
                .bind(Column(&stored))
                .execute(&mut *tx)
                .await?;
        } else {
            tracing::warn!(
                path,
                "missing or damaged, the recovery key of the backup stays, the contact is removed"
            );
        }
        sqlx::query("DELETE FROM trusted_contacts WHERE owner_id = $1")
            .bind(account)
            .execute(&mut *tx)
            .await?;
    }
    // Someone may have taken a photo out of the trash after the backup. Its file in storage
    // knows. For everything else the 30 days start again.
    let trashed: Vec<(Id, Id)> =
        sqlx::query_as("SELECT owner_id, id FROM files WHERE trashed_at IS NOT NULL")
            .fetch_all(&mut *tx)
            .await?;
    for (owner, file) in trashed {
        let Some(bytes) = app.store.get(&store::file_path(owner, file)).await? else {
            continue;
        };
        let Ok(stored) = serde_json::from_slice::<FileFile>(&bytes) else {
            continue;
        };
        if stored.trashed_at.is_some() {
            continue;
        }
        let twin: Option<(Id, Option<Id>)> = sqlx::query_as(
            "SELECT o.id, b.blob_id
             FROM files f
             JOIN files o ON o.owner_id = f.owner_id AND o.content_id = f.content_id
                 AND o.trashed_at IS NULL
             LEFT JOIN blobs b ON b.file_id = o.id AND b.kind = 'original'
             WHERE f.id = $1",
        )
        .bind(file)
        .fetch_optional(&mut *tx)
        .await?;
        if let Some((twin, blob)) = twin {
            // The same content twice is not possible. The one that still exists counts.
            if let Some(blob) = blob
                && app
                    .store
                    .modified(&store::blob_path(owner, twin, BlobKind::Original, blob))
                    .await?
                    .is_some()
            {
                continue;
            }
            sqlx::query("UPDATE files SET trashed_at = $2 WHERE id = $1")
                .bind(twin)
                .bind(now())
                .execute(&mut *tx)
                .await?;
        }
        sqlx::query("UPDATE files SET trashed_at = NULL WHERE id = $1")
            .bind(file)
            .execute(&mut *tx)
            .await?;
    }
    sqlx::query("UPDATE files SET trashed_at = $1 WHERE trashed_at IS NOT NULL")
        .bind(now())
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    let accounts: Vec<Id> = sqlx::query_scalar("SELECT id FROM accounts")
        .fetch_all(&app.db)
        .await?;
    for account in &accounts {
        sqlx::query("UPDATE accounts SET change_epoch = $2 WHERE id = $1")
            .bind(account)
            .bind(Id::random()?)
            .execute(&app.db)
            .await?;
    }
    Ok(accounts.len())
}
