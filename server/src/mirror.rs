//! The optional second copy. New and changed files arrive soon, deletions only after a while,
//! so a mistake or an attack on the server does not reach both copies at once.
//!
//! What the main storage lacks is not deleted because of that. Only `delete` counts, and only
//! while the copy belongs to this very database.
use std::collections::{BTreeMap, HashMap, HashSet};

use bytes::Bytes;
use futures_util::{StreamExt, TryStreamExt};
use serde::{Deserialize, Serialize, de::IgnoredAny};
use serde_json::Value;
use sqlx::{PgConnection, PgExecutor, Postgres, Transaction};
use tokio::sync::Mutex;

use crate::{
    error::{Error, Result},
    repair,
    state::App,
    store::{PART_SIZE, Store},
    types::{Id, MINUTE, now},
};

const STATE: &str = "mirror.json";
const BUSY: &str = "the second copy is being worked on already, try again when that is done";
/// So many failed copies in a row may mean that the second copy cannot be reached.
const MAX_IN_A_ROW: usize = 20;
/// Otherwise a run that has read an older account file could write it after `update`.
static ACCOUNT_FILES: Mutex<()> = Mutex::const_new(());

#[derive(Default, Serialize, Deserialize)]
struct State {
    /// Whose deletions these are.
    #[serde(default)]
    database: Option<Id>,
    /// Path and since when it is known to be deleted.
    #[serde(default)]
    deleted: BTreeMap<String, i64>,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Report {
    pub copied: usize,
    pub waiting: usize,
    pub deleted: usize,
    /// Gone or damaged in the main storage although the database still names them.
    pub lost: usize,
    /// Only here, and nobody deleted them. They stay until the operator decides.
    pub unclear: usize,
    pub failed: usize,
}

/// Size and time of the last change by path.
type Listing = BTreeMap<String, (u64, i64)>;

async fn list(store: &Store) -> Result<Listing> {
    store
        .list("accounts")
        .map_ok(|meta| {
            (
                meta.location.to_string(),
                (meta.size, meta.last_modified.timestamp_millis()),
            )
        })
        .try_collect()
        .await
}

/// Brings one small file up to date without waiting for the next run.
pub async fn update(app: &App, path: &str) {
    let Some(to) = &app.mirror else { return };
    if let Err(error) = copy(&app.store, to, path, 0).await {
        tracing::warn!(path, %error, "not copied, the next run tries again");
    }
}

/// Whether both names lead to the same place. Then a copy would only do harm.
pub async fn is_same(from: &Store, to: &Store) -> Result<bool> {
    let path = format!("mirror-check-{}", Id::random()?);
    from.put(&path, Bytes::from_static(b"check")).await?;
    let found = to.get(&path).await;
    from.delete(&path).await?;
    Ok(found?.is_some())
}

pub async fn run(app: &App, to: &Store, delete_after: i64) -> Result<Report> {
    let mut only = only_one(app).await?;
    let from = &app.store;
    let started = now();
    if is_same(from, to).await? {
        return Err(Error::internal(
            "PHOTOS_MIRROR leads to the main storage, nothing is mirrored",
        ));
    }
    let source = list(from).await?;
    if source.is_empty() {
        // More likely a disk that is not mounted than an empty library.
        return Err(Error::internal(
            "the main storage is empty, nothing is mirrored",
        ));
    }
    let target = list(to).await?;
    let mut state: State = to.get_json(STATE).await?.unwrap_or_default();
    let database = database_id(&app.db).await?;
    let is_ours = state.database == Some(database);
    let mut report = Report::default();

    // First, so that nothing counts as deleted once it is copied again.
    state
        .deleted
        .retain(|path, _| target.contains_key(path) && !source.contains_key(path));
    to.put_json(STATE, &state).await?;

    // The clocks of the two storages may differ. Copying a recent file twice does no harm.
    let slack = 5 * MINUTE;
    let (mut sidecars, mut blobs) = (Vec::new(), Vec::new());
    for (path, (size, modified)) in &source {
        let other = target.get(path);
        if path.ends_with(".json") {
            if other.is_none_or(|(other_size, other_modified)| {
                size != other_size || *modified + slack > *other_modified
            }) {
                sidecars.push((path.clone(), *size));
            }
        } else if other.is_none_or(|(other_size, _)| size != other_size) {
            // Content never changes under its name. With another size one of the two is damaged.
            if other.is_none() || is_intact(app, path, *size).await? {
                blobs.push((path.clone(), *size));
            } else {
                tracing::error!(
                    path,
                    "damaged in the main storage, the second copy keeps it"
                );
                report.lost += 1;
            }
        }
    }
    // Sidecars last, so that they rarely name content that is not there yet.
    for group in [blobs, sidecars] {
        let mut copies = futures_util::stream::iter(group)
            .map(|(path, size)| async move {
                let result = copy(from, to, &path, size).await;
                (path, result)
            })
            .buffer_unordered(4);
        let mut in_a_row = 0;
        while let Some((path, result)) = copies.next().await {
            match result {
                Ok(outcome) => {
                    in_a_row = 0;
                    match outcome {
                        Copy::Done => report.copied += 1,
                        Copy::Gone => {}
                        Copy::Damaged => {
                            tracing::error!(path, "damaged in the main storage, not copied");
                            report.lost += 1;
                        }
                    }
                }
                Err(error) => {
                    tracing::warn!(path, %error, "not copied, the next run tries again");
                    report.failed += 1;
                    in_a_row += 1;
                    if in_a_row == MAX_IN_A_ROW {
                        // Damaged files in the main storage must not keep the others away.
                        to.check().await?;
                        in_a_row = 0;
                    }
                }
            }
        }
    }

    let now = now();
    let on_purpose = deleted_on_purpose(app).await?;
    still_alone(&mut only).await?;
    for path in target.keys().filter(|path| !source.contains_key(*path)) {
        // Missing is not the same as deleted: the main storage may have lost it.
        if repair::is_known(app, path).await? {
            tracing::error!(
                path,
                "missing in the main storage, the second copy keeps it"
            );
            state.deleted.remove(path);
            report.lost += 1;
            continue;
        }
        // What this database has written down counts even while the copy still belongs to
        // another one. What the other one deleted says nothing here.
        let noted = on_purpose.get(path).copied();
        if noted.is_none() && !(is_ours && state.deleted.contains_key(path)) {
            report.unclear += 1;
            continue;
        }
        let since = state.deleted.entry(path.clone()).or_insert(now);
        *since = (*since).max(noted.unwrap_or(i64::MIN));
        if *since + delete_after > now {
            report.waiting += 1;
            continue;
        }
        still_alone(&mut only).await?;
        if let Err(error) = to.delete(path).await {
            tracing::warn!(path, %error, "not deleted, the next run tries again");
            report.failed += 1;
            to.check().await?;
            continue;
        }
        state.deleted.remove(path);
        report.deleted += 1;
    }
    if !is_ours && report.unclear == 0 {
        state.database = Some(database);
    }
    still_alone(&mut only).await?;
    to.put_json(STATE, &state).await?;
    let settled: Vec<&String> = on_purpose
        .keys()
        .filter(|path| source.contains_key(*path) || !target.contains_key(*path))
        .collect();
    sqlx::query("DELETE FROM deleted_files WHERE path = ANY($1) AND deleted_at < $2")
        .bind(settled)
        .bind(started)
        .execute(&app.db)
        .await?;
    if report.deleted > 0 {
        to.prune("accounts").await?;
    }
    Ok(report)
}

/// The only way in which anything below `accounts/` is deleted. The second copy follows only
/// where this was written down. Without a second copy nobody would ever read it.
pub async fn delete(app: &App, paths: &[String]) -> Result<()> {
    if app.mirror.is_some() {
        let noted: Vec<&String> = paths
            .iter()
            .filter(|path| path.starts_with("accounts/"))
            .collect();
        // Before the deletion, and even if the transaction of the caller fails. Whatever is
        // written again then no longer counts as deleted.
        sqlx::query(
            "INSERT INTO deleted_files (path, deleted_at) SELECT path, $2 FROM UNNEST($1) AS t (path)
             ON CONFLICT (path) DO UPDATE SET deleted_at = excluded.deleted_at",
        )
        .bind(noted)
        .bind(now())
        .execute(&app.notes_db)
        .await?;
    }
    app.store.delete_all(paths).await
}

/// Two runs at once would overwrite each other's list of deletions. Holds for everything that
/// uses this database, so also between the service and a command. Ends with the transaction.
async fn only_one(app: &App) -> Result<Transaction<'static, Postgres>> {
    let mut tx = app.db.begin().await?;
    let free: bool = sqlx::query_scalar("SELECT pg_try_advisory_xact_lock(7305114)")
        .fetch_one(&mut *tx)
        .await?;
    if free {
        Ok(tx)
    } else {
        Err(Error::Conflict(BUSY, Value::Null))
    }
}

/// The lock is gone if its connection broke, and a run can take hours.
async fn still_alone(only: &mut Transaction<'static, Postgres>) -> Result<()> {
    sqlx::query("SELECT 1").execute(&mut **only).await?;
    Ok(())
}

/// Path and when it was deleted.
async fn deleted_on_purpose(app: &App) -> Result<HashMap<String, i64>> {
    let paths: Vec<(String, i64)> = sqlx::query_as("SELECT path, deleted_at FROM deleted_files")
        .fetch_all(&app.db)
        .await?;
    Ok(paths.into_iter().collect())
}

/// What only the second copy still has although nobody deleted it, or not in this database.
pub async fn unclear(app: &App, to: &Store) -> Result<Vec<(String, u64)>> {
    let source = list(&app.store).await?;
    if source.is_empty() {
        return Err(Error::internal(
            "the main storage is empty, so nothing can be compared",
        ));
    }
    let state: State = to.get_json(STATE).await?.unwrap_or_default();
    let is_ours = state.database == Some(database_id(&app.db).await?);
    let on_purpose = deleted_on_purpose(app).await?;
    let mut found = Vec::new();
    for (path, (size, _)) in list(to).await? {
        let agreed =
            on_purpose.contains_key(&path) || (is_ours && state.deleted.contains_key(&path));
        if !source.contains_key(&path) && !agreed && !repair::is_known(app, &path).await? {
            found.push((path, size));
        }
    }
    Ok(found)
}

/// The operator says that `files` are to go. They still wait like every other deletion.
pub async fn give_up(app: &App, to: &Store, files: &[(String, u64)]) -> Result<()> {
    let mut only = only_one(app).await?;
    let mut state: State = to.get_json(STATE).await?.unwrap_or_default();
    let database = database_id(&app.db).await?;
    if state.database != Some(database) {
        // What is not in `files` was not decided, whatever an earlier database wanted.
        let on_purpose = deleted_on_purpose(app).await?;
        state
            .deleted
            .retain(|path, _| on_purpose.contains_key(path));
        state.database = Some(database);
    }
    let now = now();
    for (path, _) in files {
        state.deleted.insert(path.clone(), now);
    }
    still_alone(&mut only).await?;
    to.put_json(STATE, &state).await
}

/// Changes when the database starts empty or is rebuilt. What an earlier one deleted says
/// nothing then about what this one does not know.
async fn database_id(db: impl PgExecutor<'_>) -> Result<Id> {
    let id: Vec<u8> = sqlx::query_scalar(
        "INSERT INTO settings (name, value) VALUES ('database', $1)
         ON CONFLICT (name) DO UPDATE SET value = settings.value RETURNING value",
    )
    .bind(Id::random()?.0.as_slice())
    .fetch_one(db)
    .await?;
    id.try_into()
        .map(Id)
        .map_err(|_| Error::internal("the ID of the database is damaged"))
}

async fn is_intact(app: &App, path: &str, size: u64) -> Result<bool> {
    let blob = path
        .rsplit_once('-')
        .and_then(|(_, blob)| blob.parse::<Id>().ok());
    let expected: Option<i64> = sqlx::query_scalar("SELECT size FROM blobs WHERE blob_id = $1")
        .bind(blob)
        .fetch_optional(&app.db)
        .await?;
    Ok(expected.is_some_and(|expected| u64::try_from(expected) == Ok(size)))
}

/// What was deleted in the main storage, if this storage used to be a second copy.
pub async fn deleted(store: &Store) -> Result<HashSet<String>> {
    let state: State = store.get_json(STATE).await?.unwrap_or_default();
    Ok(state.deleted.into_keys().collect())
}

/// The part of it that `expire` will finish.
pub async fn deleted_here(app: &App) -> Result<HashSet<String>> {
    let state: State = app.store.get_json(STATE).await?.unwrap_or_default();
    if state.database != Some(database_id(&app.db).await?) {
        return Ok(HashSet::new());
    }
    Ok(state.deleted.into_keys().collect())
}

/// For a rebuilt database: whether what was deleted before still goes when its time comes.
pub async fn take_over(db: &mut PgConnection, store: &Store, with_deleted: bool) -> Result<()> {
    sqlx::query("DELETE FROM settings WHERE name = 'database'")
        .execute(&mut *db)
        .await?;
    let database = database_id(&mut *db).await?;
    let Some(mut state) = store.get_json::<State>(STATE).await? else {
        return Ok(());
    };
    if with_deleted {
        return store.delete(STATE).await;
    }
    state.database = Some(database);
    store.put_json(STATE, &state).await
}

/// Finishes delayed deletions in a second copy that has become the main storage.
pub async fn expire(app: &App, delete_after: i64) -> Result<()> {
    let store = &app.store;
    let Some(state) = store.get_json::<State>(STATE).await? else {
        return Ok(());
    };
    if state.database != Some(database_id(&app.db).await?) {
        return Ok(());
    }
    let before = state.deleted.len();
    let mut left = State {
        database: state.database,
        ..State::default()
    };
    let now = now();
    for (path, since) in state.deleted {
        let due = since + delete_after <= now;
        if !repair::delete_if_unknown(app, &path, due).await? {
            left.deleted.insert(path, since);
        }
    }
    if left.deleted.len() == before {
        return Ok(());
    }
    store.put_json(STATE, &left).await
}

enum Copy {
    Done,
    /// Deleted since it was listed.
    Gone,
    Damaged,
}

async fn copy(from: &Store, to: &Store, path: &str, size: u64) -> Result<Copy> {
    if i64::try_from(size).is_ok_and(|size| size <= PART_SIZE) {
        let _guard = if path.ends_with("/account.json") {
            Some(ACCOUNT_FILES.lock().await)
        } else {
            None
        };
        let Some(bytes) = from.get(path).await? else {
            return Ok(Copy::Gone);
        };
        if path.ends_with(".json") && serde_json::from_slice::<IgnoredAny>(&bytes).is_err() {
            return Ok(Copy::Damaged);
        }
        return to.put(path, bytes).await.map(|()| Copy::Done);
    }
    match from.read(path, None).await {
        Ok(stream) => to.write_stream(path, stream).await.map(|()| Copy::Done),
        Err(Error::NotFound) => Ok(Copy::Gone),
        Err(error) => Err(error),
    }
}
