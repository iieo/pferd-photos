//! Keeps storage and database in step.
//!
//! Storage is written before the transaction commits. If that commit never happens, because
//! the server stopped or refused the change at the end, storage would be ahead. So every
//! writer first leaves a note in `repairs`, in a transaction of its own, and removes it
//! together with its commit. Whatever is still there afterwards is brought in line with the
//! database.
//!
//! The writer holds the lock on its note while it works, and a repair skips locked notes.
//!
//! The database can be older than storage or miss parts of it. So being unknown to the
//! database is never a reason to delete a file. A repair removes what someone deleted, and
//! what appeared after the note of a write that failed. Everything else that nobody knows is
//! only reported, see `orphans.rs`.
use std::collections::{BTreeSet, HashSet};

use futures_util::TryStreamExt;
use sqlx::{Connection, PgConnection, types::Json as Column};

use crate::{
    account::StorageRecord,
    error::{Error, Result, Scope},
    mirror,
    state::App,
    store::{self, AccountFile, EntryFile, EntryKey, RecordFile},
    sync::{AlbumRow, FileRow, album_sidecar, blobs_of, file_sidecar},
    types::{Id, SealedKey, SealedRecord, now},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Target {
    Account(Id),
    File { owner: Id, file: Id },
    Album { owner: Id, album: Id },
    Record { owner: Id, record: Id },
}

impl Target {
    pub const fn columns(self) -> (Id, i16, Id) {
        match self {
            Self::Account(id) => (id, 1, Id::NONE),
            Self::File { owner, file } => (owner, 2, file),
            Self::Album { owner, album } => (owner, 3, album),
            Self::Record { owner, record } => (owner, 4, record),
        }
    }

    const fn from_columns(owner: Id, kind: i16, id: Id) -> Option<Self> {
        match kind {
            1 => Some(Self::Account(owner)),
            2 => Some(Self::File { owner, file: id }),
            3 => Some(Self::Album { owner, album: id }),
            4 => Some(Self::Record { owner, record: id }),
            _ => None,
        }
    }
}

/// Columns of several targets, for `UNNEST`.
pub fn columns(targets: &[Target]) -> (Vec<Id>, Vec<i16>, Vec<Id>) {
    let mut lists = (Vec::new(), Vec::new(), Vec::new());
    for (owner, kind, id) in targets.iter().map(|target| target.columns()) {
        lists.0.push(owner);
        lists.1.push(kind);
        lists.2.push(id);
    }
    lists
}

/// Everything that has been waiting for at least `age` milliseconds.
pub async fn run_pending(app: &App, age: i64) -> Result<()> {
    let waiting: Vec<(Id, i16, Id)> = sqlx::query_as(
        "SELECT owner_id, kind, object_id FROM repairs WHERE created_at <= $1
         ORDER BY created_at LIMIT 1000",
    )
    .bind(now() - age)
    .fetch_all(&app.db)
    .await?;
    let targets: Vec<Target> = waiting
        .into_iter()
        .filter_map(|(owner, kind, id)| Target::from_columns(owner, kind, id))
        .collect();
    if targets.len() >= 100 {
        tracing::info!(count = targets.len(), "comparing storage with the database");
    }
    run(app, &targets).await;
    Ok(())
}

/// Removes old versions that were replaced, unless the database names them after all.
pub async fn remove_replaced(app: &App) -> Result<()> {
    let paths: Vec<String> = sqlx::query_scalar("SELECT path FROM replaced_files LIMIT 1000")
        .fetch_all(&app.db)
        .await?;
    for path in paths {
        if let Err(error) = remove_one_replaced(app, &path).await {
            tracing::warn!(path, %error, "a replaced file stays for now, trying again later");
        }
    }
    Ok(())
}

pub async fn remove_one_replaced(app: &App, path: &str) -> Result<()> {
    if !is_known(app, path).await? {
        mirror::delete(app, &[path.to_owned()]).await?;
    }
    sqlx::query("DELETE FROM replaced_files WHERE path = $1")
        .bind(path)
        .execute(&app.db)
        .await?;
    Ok(())
}

pub async fn run(app: &App, targets: &[Target]) {
    for target in targets {
        if let Err(error) = repair(app, *target).await {
            tracing::error!(%error, "storage does not match the database yet, trying again later");
            // To the end of the line, so that others get their turn.
            let (owner, kind, id) = target.columns();
            let moved = sqlx::query(
                "UPDATE repairs SET created_at = $4
                 WHERE owner_id = $1 AND kind = $2 AND object_id = $3",
            )
            .bind(owner)
            .bind(kind)
            .bind(id)
            .bind(now())
            .execute(&app.db)
            .await;
            if let Err(error) = moved {
                tracing::error!(%error, "cannot postpone a repair");
            }
        }
    }
}

/// For objects whose own file is missing in storage. Writes it again and deletes nothing.
pub async fn check_carefully(app: &App, target: Target) -> Result<()> {
    leave_careful(app, target).await?;
    let result = repair(app, target).await;
    if result.is_err() {
        // It would fail again every minute. The next clean-up tries again.
        let (owner, kind, id) = target.columns();
        sqlx::query(
            "DELETE FROM repairs
             WHERE owner_id = $1 AND kind = $2 AND object_id = $3 AND careful",
        )
        .bind(owner)
        .bind(kind)
        .bind(id)
        .execute(&app.db)
        .await?;
    }
    result
}

async fn leave_careful(app: &App, target: Target) -> Result<()> {
    let (owner, kind, id) = target.columns();
    sqlx::query(
        "INSERT INTO repairs (owner_id, kind, object_id, careful, created_at, noted_at)
         VALUES ($1, $2, $3, true, $4, $4) ON CONFLICT DO NOTHING",
    )
    .bind(owner)
    .bind(kind)
    .bind(id)
    .bind(now())
    .execute(&app.db)
    .await?;
    Ok(())
}

/// What a repair may delete.
#[derive(Clone, Copy)]
struct Reach {
    careful: bool,
    removed: bool,
    /// Files that are not newer have nothing to do with a failed write.
    since: i64,
}

impl Reach {
    /// `None` if nothing may go, otherwise only what changed after this time.
    const fn newer_than(self, in_database: bool) -> Option<i64> {
        if self.careful {
            None
        } else if self.removed && !in_database {
            Some(i64::MIN)
        } else {
            Some(self.since)
        }
    }
}

/// From now on storage may hold things that this database has never heard of.
pub async fn database_was_restored(db: &mut PgConnection) -> Result<()> {
    for query in [
        "DELETE FROM repairs",
        "DELETE FROM deleted_files",
        "DELETE FROM replaced_files",
    ] {
        sqlx::query(query).execute(&mut *db).await?;
    }
    sqlx::query(
        "INSERT INTO settings (name, value) VALUES ('restored', $1)
         ON CONFLICT (name) DO UPDATE SET value = excluded.value",
    )
    .bind(now().to_be_bytes().as_slice())
    .execute(db)
    .await?;
    Ok(())
}

pub async fn repair(app: &App, target: Target) -> Result<()> {
    let (owner, kind, id) = target.columns();
    let mut tx = app.db.begin().await?;
    let note: Option<(bool, bool, i64)> = sqlx::query_as(
        "SELECT careful, removed, noted_at FROM repairs WHERE owner_id = $1 AND kind = $2 AND object_id = $3
         FOR UPDATE SKIP LOCKED",
    )
    .bind(owner)
    .bind(kind)
    .bind(id)
    .fetch_optional(&mut *tx)
    .await?;
    // Someone is still working on it, or it is done.
    let Some((careful, removed, noted_at)) = note else {
        return Ok(());
    };
    let restored: Option<Vec<u8>> =
        sqlx::query_scalar("SELECT value FROM settings WHERE name = 'restored'")
            .fetch_optional(&mut *tx)
            .await?;
    let restored = restored
        .and_then(|value| value.try_into().ok())
        .map_or(i64::MIN, i64::from_be_bytes);
    let reach = Reach {
        careful,
        removed,
        since: restored.max(noted_at - app.store.clock_difference()),
    };
    let done = match target {
        Target::Account(id) => account(app, &mut tx, id, reach).await?,
        Target::File { owner, file } => self::file(app, &mut tx, owner, file, reach).await?,
        Target::Album { owner, album } => self::album(app, &mut tx, owner, album, reach).await?,
        Target::Record { owner, record } => {
            self::record(app, &mut tx, owner, record, reach).await?
        }
    };
    if done {
        sqlx::query("DELETE FROM repairs WHERE owner_id = $1 AND kind = $2 AND object_id = $3")
            .bind(owner)
            .bind(kind)
            .bind(id)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
    }
    Ok(())
}

async fn account(app: &App, db: &mut PgConnection, id: Id, reach: Reach) -> Result<bool> {
    let row: Option<(Column<StorageRecord>, i64)> =
        sqlx::query_as("SELECT storage_record, created_at FROM accounts WHERE id = $1")
            .bind(id)
            .fetch_optional(&mut *db)
            .await?;
    let path = store::account_path(id);
    if let Some((Column(storage_record), created_at)) = row {
        let file = AccountFile {
            v: 1,
            storage_record,
            created_at,
        };
        app.store.put_json(&path, &file).await?;
    } else if let Some(newer_than) = reach.newer_than(false) {
        for dir in [store::account_dir(id), format!("uploads/{id}")] {
            remove_unknown(app, db, &dir, &HashSet::new(), newer_than).await?;
            app.store.prune(&dir).await?;
        }
    }
    Ok(true)
}

async fn file(app: &App, db: &mut PgConnection, owner: Id, id: Id, reach: Reach) -> Result<bool> {
    let exists: bool =
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM files WHERE id = $1 AND owner_id = $2)")
            .bind(id)
            .bind(owner)
            .fetch_one(&mut *db)
            .await?;
    // Writers lock the row first and the note second. Waiting here could block both.
    let row: Option<FileRow> = sqlx::query_as(
        "SELECT * FROM files WHERE id = $1 AND owner_id = $2 FOR NO KEY UPDATE SKIP LOCKED",
    )
    .bind(id)
    .bind(owner)
    .fetch_optional(&mut *db)
    .await?;
    if exists != row.is_some() {
        return Ok(false);
    }
    let path = store::file_path(owner, id);
    if reach.careful && app.store.get(&path).await?.is_some() {
        return Ok(true);
    }
    let blobs = blobs_of(db, &[id]).await?.remove(&id).unwrap_or_default();
    let mut known: HashSet<String> = blobs
        .iter()
        .map(|blob| store::blob_path(owner, id, blob.kind, blob.blob_id))
        .collect();
    if let Some(row) = row {
        app.store
            .put_json(&path, &file_sidecar(&row, blobs))
            .await?;
        known.insert(path);
    }
    if let Some(newer_than) = reach.newer_than(exists) {
        remove_unknown(app, db, &store::file_dir(owner, id), &known, newer_than).await?;
    }
    Ok(true)
}

async fn album(app: &App, db: &mut PgConnection, owner: Id, id: Id, reach: Reach) -> Result<bool> {
    let exists: bool =
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM albums WHERE id = $1 AND owner_id = $2)")
            .bind(id)
            .bind(owner)
            .fetch_one(&mut *db)
            .await?;
    let row: Option<AlbumRow> = sqlx::query_as(
        "SELECT * FROM albums WHERE id = $1 AND owner_id = $2 FOR NO KEY UPDATE SKIP LOCKED",
    )
    .bind(id)
    .bind(owner)
    .fetch_optional(&mut *db)
    .await?;
    if exists != row.is_some() {
        return Ok(false);
    }
    let path = store::album_path(owner, id);
    if reach.careful && app.store.get(&path).await?.is_some() {
        return Ok(true);
    }
    let mut known = HashSet::new();
    if let Some(row) = row {
        let entries: Vec<(Id, SealedKey, i64)> = sqlx::query_as(
            "SELECT file_id, sealed_file_key, added_at FROM album_entries WHERE album_id = $1",
        )
        .bind(id)
        .fetch_all(&mut *db)
        .await?;
        for entries in entries.chunks(1000) {
            let files: Vec<(String, EntryFile)> = entries
                .iter()
                .map(|(file, key, added_at)| {
                    let entry = EntryFile {
                        v: 1,
                        file_id: *file,
                        added_at: *added_at,
                        keys: vec![EntryKey {
                            key_id: row.key_id,
                            sealed_file_key: key.clone(),
                        }],
                    };
                    (store::entry_path(owner, id, *file), entry)
                })
                .collect();
            app.store.put_all(&files).await?;
            known.extend(files.into_iter().map(|(path, _)| path));
        }
        let mut last = Id::NONE;
        loop {
            let records: Vec<(Id, Id, i64, SealedRecord)> = sqlx::query_as(
                "SELECT id, author_id, revision, sealed FROM records
                 WHERE album_id = $1 AND id > $2 AND sealed IS NOT NULL ORDER BY id LIMIT 200",
            )
            .bind(id)
            .bind(last)
            .fetch_all(&mut *db)
            .await?;
            let Some((newest, ..)) = records.last() else {
                break;
            };
            last = *newest;
            let files: Vec<(String, RecordFile)> = records
                .into_iter()
                .map(|(record, author_id, revision, sealed)| {
                    let file = RecordFile {
                        v: 1,
                        id: record,
                        author_id,
                        revision,
                        sealed,
                    };
                    (store::album_record_path(owner, id, record), file)
                })
                .collect();
            app.store.put_all(&files).await?;
            known.extend(files.into_iter().map(|(path, _)| path));
        }
        let sidecar = album_sidecar(db, &row).await?;
        app.store.put_json(&path, &sidecar).await?;
        known.insert(path);
    }
    if let Some(newer_than) = reach.newer_than(exists) {
        remove_unknown(app, db, &store::album_dir(owner, id), &known, newer_than).await?;
    }
    Ok(true)
}

async fn record(app: &App, db: &mut PgConnection, owner: Id, id: Id, reach: Reach) -> Result<bool> {
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM records WHERE container_id = $1 AND id = $2)",
    )
    .bind(owner)
    .bind(id)
    .fetch_one(&mut *db)
    .await?;
    let row: Option<(Id, i64, Option<SealedRecord>)> = sqlx::query_as(
        "SELECT author_id, revision, sealed FROM records
         WHERE container_id = $1 AND id = $2 FOR UPDATE SKIP LOCKED",
    )
    .bind(owner)
    .bind(id)
    .fetch_optional(&mut *db)
    .await?;
    if exists != row.is_some() {
        return Ok(false);
    }
    let path = store::record_path(owner, id);
    match row {
        Some((author_id, revision, Some(sealed))) => {
            let file = RecordFile {
                v: 1,
                id,
                author_id,
                revision,
                sealed,
            };
            app.store.put_json(&path, &file).await?;
        }
        Some(_) if reach.careful => {}
        Some(_) => mirror::delete(app, &[path]).await?,
        None => {
            let modified = app.store.modified(&path).await?;
            still_locked(db).await?;
            if let (Some(modified), Some(newer_than)) = (modified, reach.newer_than(false))
                && modified > newer_than
            {
                mirror::delete(app, &[path]).await?;
            }
        }
    }
    Ok(true)
}

async fn remove_unknown(
    app: &App,
    db: &mut PgConnection,
    dir: &str,
    known: &HashSet<String>,
    newer_than: i64,
) -> Result<()> {
    let unknown: Vec<String> = app
        .store
        .list(dir)
        .try_filter(|object| {
            let modified = object.last_modified.timestamp_millis();
            std::future::ready(modified > newer_than)
        })
        .map_ok(|object| object.location.to_string())
        .try_filter(|path| std::future::ready(!known.contains(path)))
        .try_collect()
        .await?;
    still_locked(db).await?;
    mirror::delete(app, &unknown).await
}

/// Before anything is deleted: a lock ends together with the connection, and storage can take
/// minutes to answer.
async fn still_locked(db: &mut PgConnection) -> Result<()> {
    sqlx::query("SELECT 1").execute(db).await?;
    Ok(())
}

pub async fn leave(app: &App, targets: &[Target], removed: bool) -> Result<()> {
    leave_since(app, targets, removed, now()).await
}

/// `since` is when the writer began. A note that is left again must cover its first files.
pub async fn leave_since(app: &App, targets: &[Target], removed: bool, since: i64) -> Result<()> {
    if targets.is_empty() {
        return Ok(());
    }
    let (owners, kinds, ids) = columns(targets);
    sqlx::query(
        "INSERT INTO repairs (owner_id, kind, object_id, created_at, noted_at, removed)
         SELECT owner, kind, id, $4, $6, $5
         FROM UNNEST($1::bytea[], $2::smallint[], $3::bytea[]) AS t (owner, kind, id)
         ORDER BY owner, kind, id
         ON CONFLICT (owner_id, kind, object_id) DO UPDATE
         SET careful = false, again = true, created_at = excluded.created_at,
             noted_at = CASE WHEN repairs.careful THEN excluded.noted_at
                 ELSE LEAST(repairs.noted_at, excluded.noted_at) END,
             removed = repairs.removed OR excluded.removed",
    )
    .bind(owners)
    .bind(kinds)
    .bind(ids)
    .bind(now())
    .bind(removed)
    .bind(since)
    // Its own small pool, because the request already holds a connection of the other.
    .execute(&app.notes_db)
    .await?;
    Ok(())
}

/// Leaves the notes for `targets`, sorted, and returns once `db` holds all of them.
pub async fn announce(
    app: &App,
    db: &mut PgConnection,
    targets: &BTreeSet<Target>,
    removed: bool,
) -> Result<()> {
    let targets: Vec<Target> = targets.iter().copied().collect();
    let (owners, kinds, ids) = columns(&targets);
    // A repair or another writer may finish and take a note away in between.
    for _ in 0..20 {
        leave(app, &targets, removed).await?;
        let mut attempt = db.begin().await?;
        let held = sqlx::query(
            "SELECT 1 FROM repairs r
             JOIN UNNEST($1::bytea[], $2::smallint[], $3::bytea[]) AS t (owner, kind, id)
               ON r.owner_id = t.owner AND r.kind = t.kind AND r.object_id = t.id
             ORDER BY r.owner_id, r.kind, r.object_id FOR UPDATE OF r",
        )
        .bind(&owners)
        .bind(&kinds)
        .bind(&ids)
        .execute(&mut *attempt)
        .await?;
        if usize::try_from(held.rows_affected()).ok() == Some(targets.len()) {
            attempt.commit().await?;
            return Ok(());
        }
        // Gives the locks back. Otherwise the next `leave` would wait for this very request.
        attempt.rollback().await?;
    }
    Err(Error::RateLimited(2, Scope::Item))
}

pub fn target_of(path: &str) -> Option<Target> {
    lookup(path).map(|(target, ..)| target)
}

/// The object a path in storage belongs to, and the query that finds this very file of it.
type Lookup = (Target, &'static str, Id, Id);

fn lookup(path: &str) -> Option<Lookup> {
    let parts: Vec<&str> = path.split('/').skip(1).collect();
    let id = |text: &str| text.trim_end_matches(".json").parse::<Id>().ok();
    match parts.as_slice() {
        [owner, "account.json"] => id(owner).map(|owner| {
            (
                Target::Account(owner),
                "SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND $2 = $3)",
                Id::NONE,
                Id::NONE,
            )
        }),
        [owner, "files", file, "file.json"] => id(owner).zip(id(file)).map(|(owner, file)| {
            (
                Target::File { owner, file },
                "SELECT EXISTS (SELECT 1 FROM files WHERE owner_id = $1 AND id = $2 AND id = $3)",
                file,
                file,
            )
        }),
        [owner, "files", file, blob] => blob
            .rsplit_once('-')
            .and_then(|(_, blob)| id(blob))
            .and_then(|blob| Some((id(owner)?, id(file)?, blob)))
            .map(|(owner, file, blob)| {
                (
                    Target::File { owner, file },
                    "SELECT EXISTS (SELECT 1 FROM blobs b JOIN files f ON f.id = b.file_id
                     WHERE f.owner_id = $1 AND f.id = $2 AND b.blob_id = $3)",
                    file,
                    blob,
                )
            }),
        [owner, "albums", album, "album.json"] => id(owner).zip(id(album)).map(|(owner, album)| {
            (
                Target::Album { owner, album },
                "SELECT EXISTS (SELECT 1 FROM albums WHERE owner_id = $1 AND id = $2 AND id = $3)",
                album,
                album,
            )
        }),
        [owner, "albums", album, kind @ ("entries" | "records"), item] => id(owner)
            .and_then(|owner| Some((owner, id(album)?, id(item)?)))
            .map(|(owner, album, item)| {
                let query = if *kind == "entries" {
                    "SELECT EXISTS (SELECT 1 FROM album_entries e JOIN albums a ON a.id = e.album_id
                     WHERE a.owner_id = $1 AND a.id = $2 AND e.file_id = $3)"
                } else {
                    "SELECT EXISTS (SELECT 1 FROM records r JOIN albums a ON a.id = r.album_id
                     WHERE a.owner_id = $1 AND a.id = $2 AND r.id = $3 AND r.sealed IS NOT NULL)"
                };
                (Target::Album { owner, album }, query, album, item)
            }),
        [owner, "records", record] => id(owner).zip(id(record)).map(|(owner, record)| {
            (
                Target::Record { owner, record },
                "SELECT EXISTS (SELECT 1 FROM records
                 WHERE container_id = $1 AND id = $2 AND id = $3 AND sealed IS NOT NULL)",
                record,
                record,
            )
        }),
        _ => None,
    }
}

/// Whether the database still names this file. `false` for paths that nothing here writes.
pub async fn is_known(app: &App, path: &str) -> Result<bool> {
    let Some((target, query, object, item)) = lookup(path) else {
        return Ok(false);
    };
    Ok(sqlx::query_scalar(query)
        .bind(target.columns().0)
        .bind(object)
        .bind(item)
        .fetch_one(&app.db)
        .await?)
}

/// Deletes a file whose deletion was only delayed and is now `due`, or that the operator gave
/// up, unless the database knows it after all. `false` if it has to wait.
pub async fn delete_if_unknown(app: &App, path: &str, due: bool) -> Result<bool> {
    let Some((target, query, object, item)) = lookup(path) else {
        if !due {
            return Ok(false);
        }
        mirror::delete(app, &[path.to_owned()]).await?;
        return Ok(true);
    };
    let (owner, kind, id) = target.columns();
    if !due {
        return is_known(app, path).await;
    }
    leave_careful(app, target).await?;
    let mut tx = app.db.begin().await?;
    let free = sqlx::query(
        "SELECT 1 FROM repairs WHERE owner_id = $1 AND kind = $2 AND object_id = $3
           AND careful FOR UPDATE SKIP LOCKED",
    )
    .bind(owner)
    .bind(kind)
    .bind(id)
    .execute(&mut *tx)
    .await?;
    if free.rows_affected() == 0 {
        return Ok(false);
    }
    let known: bool = sqlx::query_scalar(query)
        .bind(owner)
        .bind(object)
        .bind(item)
        .fetch_one(&mut *tx)
        .await?;
    if !known {
        mirror::delete(app, &[path.to_owned()]).await?;
    }
    sqlx::query("DELETE FROM repairs WHERE owner_id = $1 AND kind = $2 AND object_id = $3")
        .bind(owner)
        .bind(kind)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(true)
}
