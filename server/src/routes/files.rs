use std::{
    collections::{BTreeMap, HashMap},
    sync::{Mutex, PoisonError},
};

use axum::{
    Json as Reply,
    extract::State,
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::{IntoResponse, Response},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::PgConnection;

use super::{
    albums::check_key,
    uploads::{self, Finished},
};
use crate::{
    auth::{Fresh, Session},
    error::{Error, Result, Scope},
    limits::{self, Slot},
    mirror, pace,
    repair::{self, Target},
    state::App,
    store::{self, EntryFile, EntryKey, FileFile, StoredBlob},
    sync::{Change, FileRow, Object, Write, blobs_of, file_sidecar, file_view},
    types::{
        BlobKind, Bytes32, Id, Json, Path, SealedKey, SealedMetadata, check_list, check_unique, now,
    },
};

#[derive(Deserialize)]
pub struct NewBlob {
    pub kind: BlobKind,
    pub upload_id: Id,
}

#[derive(Deserialize)]
pub struct AlbumEntry {
    pub album_id: Id,
    pub key_revision: i64,
    pub sealed_file_key: SealedKey,
}

#[derive(Deserialize)]
pub struct NewFile {
    content_id: Bytes32,
    sealed_key: SealedKey,
    sealed_metadata: SealedMetadata,
    blobs: Vec<NewBlob>,
    #[serde(default)]
    album_entries: Vec<AlbumEntry>,
}

/// What `add_file` needs, whether the file comes from an upload or the inbox.
pub struct FileParts {
    pub content_id: Bytes32,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub album_entries: Vec<AlbumEntry>,
}

pub fn check_blobs(blobs: &[NewBlob]) -> Result<()> {
    if blobs.len() > 4 || !blobs.iter().any(|blob| blob.kind == BlobKind::Original) {
        return Err(Error::invalid("a file needs an original"));
    }
    check_unique(blobs.iter().map(|blob| blob.kind.name()))?;
    check_unique(blobs.iter().map(|blob| blob.upload_id))
}

pub async fn put(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<NewFile>,
) -> Result<Reply<SavedFile>> {
    let owner = session.account_id;
    check_blobs(&body.blobs)?;
    let mut ids: Vec<Id> = body.blobs.iter().map(|blob| blob.upload_id).collect();
    ids.sort_unstable();
    if let Some(file) = existing(&app, owner, id, &ids).await? {
        return Ok(Reply(file.into()));
    }
    let mut write = Write::begin(&app.db).await?;
    let parts = FileParts {
        content_id: body.content_id,
        sealed_key: body.sealed_key,
        sealed_metadata: body.sealed_metadata,
        album_entries: body.album_entries,
    };
    lock_albums(&mut write, owner, &parts.album_entries).await?;
    let finished = match uploads::take_finished(&mut write.tx, owner, None, &ids).await {
        // The first attempt may have finished while this one was waiting.
        Err(Error::NotFound) => {
            drop(write);
            return existing(&app, owner, id, &ids)
                .await?
                .map(|file| Reply(file.into()))
                .ok_or(Error::NotFound);
        }
        finished => finished?,
    };
    let blobs = finished
        .into_iter()
        .filter_map(|upload| {
            let kind = body
                .blobs
                .iter()
                .find(|blob| blob.upload_id == upload.id)?
                .kind;
            Some((kind, upload))
        })
        .collect();
    // First, because their reserved space becomes the space of the file.
    sqlx::query("DELETE FROM uploads WHERE id = ANY($1)")
        .bind(&ids)
        .execute(&mut *write.tx)
        .await?;
    let file = add_file(&app, &mut write, owner, id, parts, blobs).await?;
    write.commit().await?;
    uploads::discard(&app, owner, ids);
    Ok(Reply(file))
}

/// The file, if this very request succeeded before. Blobs keep the ID of their upload.
pub async fn existing(app: &App, owner: Id, id: Id, uploads: &[Id]) -> Result<Option<Change>> {
    let mut db = app.db.acquire().await?;
    let row: Option<FileRow> = sqlx::query_as("SELECT * FROM files WHERE id = $1")
        .bind(id)
        .fetch_optional(&mut *db)
        .await?;
    let Some(row) = row else { return Ok(None) };
    if row.owner_id != owner {
        return Err(Error::NotFound);
    }
    let blobs = blobs_of(&mut db, &[id])
        .await?
        .remove(&id)
        .unwrap_or_default();
    if uploads
        .iter()
        .all(|upload| blobs.iter().any(|blob| blob.blob_id == *upload))
    {
        Ok(Some(file_view(row, blobs, owner)))
    } else {
        Err(Error::conflict("a different file already has this ID"))
    }
}

pub async fn lock_albums(write: &mut Write, account: Id, entries: &[AlbumEntry]) -> Result<()> {
    check_list(entries.len())?;
    check_unique(entries.iter().map(|entry| entry.album_id))?;
    let mut entries: Vec<&AlbumEntry> = entries.iter().collect();
    entries.sort_unstable_by_key(|entry| entry.album_id);
    for entry in entries {
        let (album, role) = write.lock_album(entry.album_id, account).await?;
        role.require_contributor()?;
        check_key(write, account, &album, entry.key_revision).await?;
    }
    Ok(())
}

fn size_of(metadata: &SealedMetadata) -> Result<i64> {
    i64::try_from(metadata.0.len()).map_err(Error::internal)
}

pub async fn album_target(write: &mut Write, album: Id) -> Result<Target> {
    let owner = sqlx::query_scalar("SELECT owner_id FROM albums WHERE id = $1")
        .bind(album)
        .fetch_one(&mut *write.tx)
        .await?;
    Ok(Target::Album { owner, album })
}

#[derive(Serialize)]
pub struct SavedFile {
    #[serde(flatten)]
    file: Change,
    /// Had no room. The file is saved all the same.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    full_albums: Vec<Id>,
}

impl From<Change> for SavedFile {
    fn from(file: Change) -> Self {
        Self {
            file,
            full_albums: Vec::new(),
        }
    }
}

/// Needs the albums to be locked already.
pub async fn add_file(
    app: &App,
    write: &mut Write,
    owner: Id,
    id: Id,
    parts: FileParts,
    blobs: Vec<(BlobKind, Finished)>,
) -> Result<SavedFile> {
    check_file_key(&parts.sealed_key)?;
    let row = FileRow {
        id,
        owner_id: owner,
        revision: 1,
        content_id: Some(parts.content_id),
        sealed_key: parts.sealed_key,
        sealed_metadata: parts.sealed_metadata,
        created_at: now(),
        trashed_at: None,
    };
    let inserted = sqlx::query(
        "INSERT INTO files
         (id, owner_id, revision, content_id, sealed_key, sealed_metadata, created_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7) ON CONFLICT DO NOTHING",
    )
    .bind(row.id)
    .bind(row.owner_id)
    .bind(row.revision)
    .bind(&row.content_id)
    .bind(&row.sealed_key)
    .bind(&row.sealed_metadata)
    .bind(row.created_at)
    .execute(&mut *write.tx)
    .await?;
    if inserted.rows_affected() == 0 {
        let same: Option<Id> = sqlx::query_scalar(
            "SELECT id FROM files WHERE owner_id = $1 AND content_id = $2 AND trashed_at IS NULL",
        )
        .bind(owner)
        .bind(&row.content_id)
        .fetch_optional(&mut *write.tx)
        .await?;
        return Err(match same {
            Some(existing) => Error::Conflict(
                "this content is already in the library",
                json!({"existing_file_id": existing}),
            ),
            None => Error::NotFound,
        });
    }
    let bytes: i64 = blobs.iter().map(|(_, upload)| upload.size).sum();
    write.charge(owner, bytes + size_of(&row.sealed_metadata)?);
    let mut targets = vec![Target::File { owner, file: id }];
    for entry in &parts.album_entries {
        targets.push(album_target(write, entry.album_id).await?);
    }
    // The database may be older than the storage. Then this ID already has its content.
    let path = store::file_path(owner, id);
    if app.store.modified(&path).await?.is_some() {
        // Usually it is only what an attempt that failed has left.
        repair::repair(app, Target::File { owner, file: id }).await?;
        if app.store.modified(&path).await?.is_some() {
            return Err(Error::conflict(
                "the storage already holds a file with this ID",
            ));
        }
    }
    write.prepare(app, targets).await?;
    let mut stored = Vec::with_capacity(blobs.len());
    for (kind, upload) in &blobs {
        sqlx::query("INSERT INTO blobs (file_id, kind, blob_id, size) VALUES ($1, $2, $3, $4)")
            .bind(id)
            .bind(kind)
            .bind(upload.id)
            .bind(upload.size)
            .execute(&mut *write.tx)
            .await?;
        app.store
            .copy(
                upload.source(),
                &store::blob_path(owner, id, *kind, upload.id),
                upload.size,
            )
            .await?;
        stored.push(StoredBlob {
            kind: *kind,
            blob_id: upload.id,
            size: upload.size,
        });
    }
    app.store
        .put_json(
            &store::file_path(owner, id),
            &file_sidecar(&row, stored.clone()),
        )
        .await?;
    write.touch(owner, Object::File(id));
    let mut full_albums = Vec::new();
    for entry in parts.album_entries {
        let album = entry.album_id;
        if !add_entries(app, write, album, &[(id, entry.sealed_file_key)]).await? {
            // The photo is safe without the album. The change tells the device, which may have
            // entered it already, that it is not in there.
            write.touch(owner, Object::Entry { album, file: id });
            full_albums.push(album);
        }
    }
    Ok(SavedFile {
        file: file_view(row, stored, owner),
        full_albums,
    })
}

/// Room for many more entries than photos, but not for filling someone's disk with them.
const MAX_ENTRIES: i64 = 500_000;
/// Less than `MAX_REKEY_ENTRIES`, so that every album can get a new key in one request.
const MAX_ALBUM_ENTRIES: i64 = 100_000;

/// How many entries something has at most, counted within the last hour. Counting them for
/// every photo would make a large library slow.
#[derive(Default)]
pub struct EntryCounts(Mutex<HashMap<Id, (i64, i64)>>);

impl EntryCounts {
    const VALID: i64 = 60 * 60 * 1000;

    /// Takes room for `more` if it is there. What was removed since the last count only
    /// shows in a new one, so `query` runs again before the answer is no.
    async fn take(
        &self,
        db: &mut PgConnection,
        id: Id,
        more: i64,
        max: i64,
        query: &'static str,
    ) -> Result<bool> {
        if self.add(id, more, max) {
            return Ok(true);
        }
        let present: i64 = sqlx::query_scalar(query)
            .bind(id)
            .bind(max)
            .fetch_one(db)
            .await?;
        let mut counts = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        counts.retain(|_, (_, counted_at)| now() - *counted_at < Self::VALID);
        let fits = present + more <= max;
        counts.insert(id, (if fits { present + more } else { present }, now()));
        Ok(fits)
    }

    fn add(&self, id: Id, more: i64, max: i64) -> bool {
        let mut counts = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match counts.get_mut(&id) {
            Some((count, counted_at))
                if *count + more <= max && now() - *counted_at < Self::VALID =>
            {
                *count += more;
                true
            }
            _ => false,
        }
    }
}

/// A sealed file key has less than 100 bytes. Keys do not count towards the quota.
const MAX_FILE_KEY: usize = 512;

pub fn check_file_key(key: &SealedKey) -> Result<()> {
    if key.0.len() > MAX_FILE_KEY {
        return Err(Error::invalid(format!(
            "a file key has at most {MAX_FILE_KEY} bytes"
        )));
    }
    Ok(())
}

/// Needs the album to be locked and the files to belong to the caller. `false` if there is no
/// room for all of them, then nothing has changed.
pub async fn add_entries(
    app: &App,
    write: &mut Write,
    album: Id,
    entries: &[(Id, SealedKey)],
) -> Result<bool> {
    let (owner, key_id): (Id, Id) =
        sqlx::query_as("SELECT owner_id, key_id FROM albums WHERE id = $1")
            .bind(album)
            .fetch_one(&mut *write.tx)
            .await?;
    for (_, key) in entries {
        check_file_key(key)?;
    }
    let known: BTreeMap<Id, i64> = sqlx::query_as::<_, (Id, i64)>(
        "SELECT file_id, added_at FROM album_entries WHERE album_id = $1 AND file_id = ANY($2)",
    )
    .bind(album)
    .bind(entries.iter().map(|(file, _)| *file).collect::<Vec<_>>())
    .fetch_all(&mut *write.tx)
    .await?
    .into_iter()
    .collect();
    let new = i64::try_from(entries.len() - known.len()).map_err(Error::internal)?;
    let in_album = "SELECT count(*) FROM (
             SELECT 1 FROM album_entries WHERE album_id = $1 LIMIT $2) AS t";
    let in_all = "SELECT count(*) FROM (
             SELECT 1 FROM album_entries e JOIN albums a ON a.id = e.album_id
             WHERE a.owner_id = $1 LIMIT $2) AS t";
    let (albums, accounts) = (&app.album_counts, &app.entry_counts);
    if !albums
        .take(&mut write.tx, album, new, MAX_ALBUM_ENTRIES, in_album)
        .await?
        || !accounts
            .take(&mut write.tx, owner, new, MAX_ENTRIES, in_all)
            .await?
    {
        return Ok(false);
    }
    let now = now();
    let mut files = Vec::with_capacity(entries.len());
    for (file, sealed_file_key) in entries {
        let added_at = known.get(file).copied().unwrap_or(now);
        files.push((
            store::entry_path(owner, album, *file),
            EntryFile {
                v: 1,
                file_id: *file,
                added_at,
                keys: vec![EntryKey {
                    key_id,
                    sealed_file_key: sealed_file_key.clone(),
                }],
            },
        ));
        sqlx::query(
            "INSERT INTO album_entries (album_id, file_id, sealed_file_key, added_at)
             VALUES ($1, $2, $3, $4)
             ON CONFLICT (album_id, file_id) DO UPDATE
             SET sealed_file_key = excluded.sealed_file_key",
        )
        .bind(album)
        .bind(file)
        .bind(sealed_file_key)
        .bind(added_at)
        .execute(&mut *write.tx)
        .await?;
    }
    app.store.put_all(&files).await?;
    let objects: Vec<Object> = entries
        .iter()
        .flat_map(|(file, _)| [Object::File(*file), Object::Entry { album, file: *file }])
        .collect();
    write.touch_album(album, &objects).await?;
    Ok(true)
}

#[derive(Deserialize)]
pub struct EditFile {
    revision: i64,
    sealed_metadata: SealedMetadata,
}

pub async fn patch(
    State(app): State<App>,
    session: Session,
    Path(id): Path<Id>,
    Json(body): Json<EditFile>,
) -> Result<Reply<Value>> {
    let owner = session.account_id;
    let (mut write, files) = Write::lock_files(&app.db, owner, &[id]).await?;
    let mut file = files.into_iter().next().ok_or(Error::NotFound)?;
    let blobs = blobs_of(&mut write.tx, &[id])
        .await?
        .remove(&id)
        .unwrap_or_default();
    if file.sealed_metadata == body.sealed_metadata && file.revision == body.revision + 1 {
        return Ok(Reply(json!({"revision": file.revision})));
    }
    if file.revision != body.revision {
        let current = file_view(file, blobs, owner);
        return Err(Error::Conflict(
            "the file was changed on another device",
            json!({"current": current}),
        ));
    }
    write.charge(
        owner,
        size_of(&body.sealed_metadata)? - size_of(&file.sealed_metadata)?,
    );
    write
        .prepare(&app, [Target::File { owner, file: id }])
        .await?;
    file.revision += 1;
    file.sealed_metadata = body.sealed_metadata;
    sqlx::query("UPDATE files SET revision = $2, sealed_metadata = $3 WHERE id = $1")
        .bind(id)
        .bind(file.revision)
        .bind(&file.sealed_metadata)
        .execute(&mut *write.tx)
        .await?;
    app.store
        .put_json(&store::file_path(owner, id), &file_sidecar(&file, blobs))
        .await?;
    let revision = file.revision;
    write.touch_files(&[file], false).await?;
    write.commit().await?;
    Ok(Reply(json!({"revision": revision})))
}

#[derive(Deserialize)]
pub struct ReplaceBlob {
    upload_id: Id,
}

pub async fn put_blob(
    State(app): State<App>,
    session: Session,
    Path((id, kind)): Path<(Id, BlobKind)>,
    Json(body): Json<ReplaceBlob>,
) -> Result<Reply<Change>> {
    let owner = session.account_id;
    let (mut write, files) = Write::lock_files(&app.db, owner, &[id]).await?;
    let file = files.into_iter().next().ok_or(Error::NotFound)?;
    let mut blobs = blobs_of(&mut write.tx, &[id])
        .await?
        .remove(&id)
        .unwrap_or_default();
    if blobs
        .iter()
        .any(|blob| blob.kind == kind && blob.blob_id == body.upload_id)
    {
        return Ok(Reply(file_view(file, blobs, owner)));
    }
    if kind == BlobKind::Original {
        return Err(Error::conflict("the original cannot be replaced"));
    }
    let upload = uploads::take_finished(&mut write.tx, owner, None, &[body.upload_id])
        .await?
        .into_iter()
        .next()
        .ok_or(Error::NotFound)?;
    let old = blobs
        .iter()
        .position(|blob| blob.kind == kind)
        .map(|index| blobs.remove(index));
    let replaced = old
        .as_ref()
        .map(|old| store::blob_path(owner, id, kind, old.blob_id));
    if let Some(path) = &replaced {
        sqlx::query("INSERT INTO replaced_files (path) VALUES ($1) ON CONFLICT DO NOTHING")
            .bind(path)
            .execute(&mut *write.tx)
            .await?;
    }
    sqlx::query("DELETE FROM uploads WHERE id = $1")
        .bind(upload.id)
        .execute(&mut *write.tx)
        .await?;
    write.charge(
        owner,
        upload.size - old.as_ref().map_or(0, |blob| blob.size),
    );
    write
        .prepare(&app, [Target::File { owner, file: id }])
        .await?;
    app.store
        .copy(
            upload.source(),
            &store::blob_path(owner, id, kind, upload.id),
            upload.size,
        )
        .await?;
    blobs.push(StoredBlob {
        kind,
        blob_id: upload.id,
        size: upload.size,
    });
    app.store
        .put_json(
            &store::file_path(owner, id),
            &file_sidecar(&file, blobs.clone()),
        )
        .await?;
    sqlx::query(
        "INSERT INTO blobs (file_id, kind, blob_id, size) VALUES ($1, $2, $3, $4)
         ON CONFLICT (file_id, kind) DO UPDATE
         SET blob_id = excluded.blob_id, size = excluded.size",
    )
    .bind(id)
    .bind(kind)
    .bind(upload.id)
    .bind(upload.size)
    .execute(&mut *write.tx)
    .await?;
    write
        .touch_files(std::slice::from_ref(&file), false)
        .await?;
    write.commit().await?;
    uploads::discard(&app, owner, vec![upload.id]);
    if let Some(path) = replaced
        && let Err(error) = repair::remove_one_replaced(&app, &path).await
    {
        tracing::warn!(%error, "a replaced file stays for now, trying again later");
    }
    Ok(Reply(file_view(file, blobs, owner)))
}

pub async fn get_blob(
    State(app): State<App>,
    session: Session,
    Path((id, kind)): Path<(Id, BlobKind)>,
    headers: HeaderMap,
) -> Result<Response> {
    let found: Option<(Id, Id, i64)> = sqlx::query_as(
        "SELECT f.owner_id, b.blob_id, b.size
         FROM files f JOIN blobs b ON b.file_id = f.id AND b.kind = $2
         WHERE f.id = $1 AND (f.owner_id = $3 OR EXISTS (
             SELECT 1 FROM shared_file_access s WHERE s.file_id = f.id AND s.account_id = $3))",
    )
    .bind(id)
    .bind(kind)
    .bind(session.account_id)
    .fetch_optional(&app.db)
    .await?;
    let (owner, blob, size) = found.ok_or(Error::NotFound)?;
    let path = store::blob_path(owner, id, kind, blob);
    let slots = vec![app.download_slots.slot(session.account_id)];
    serve(&app, &path, blob, size, &headers, slots).await
}

/// Sends stored bytes, or the part that `Range` asks for. Holds a place in each of `slots`
/// until the last byte has left.
pub async fn serve(
    app: &App,
    path: &str,
    blob: Id,
    size: i64,
    headers: &HeaderMap,
    slots: Vec<Slot>,
) -> Result<Response> {
    let etag = format!("\"{blob}\"");
    let is_current = |name| {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value == etag)
    };
    let mut common = HeaderMap::new();
    common.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    // Encrypted and never changed under the same ETag.
    common.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, max-age=31536000, immutable"),
    );
    common.insert(
        header::ETAG,
        HeaderValue::from_str(&etag).map_err(Error::internal)?,
    );
    if is_current(header::IF_NONE_MATCH) {
        return Ok((StatusCode::NOT_MODIFIED, common).into_response());
    }
    common.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    let range = headers
        .get(header::RANGE)
        .filter(|_| !headers.contains_key(header::IF_RANGE) || is_current(header::IF_RANGE))
        .and_then(|value| value.to_str().ok())
        .map_or(Ok(None), |value| parse_range(value, size))?;
    let (status, start, end) = match range {
        Some((start, end)) => {
            let text = format!("bytes {start}-{}/{size}", end - 1);
            common.insert(
                header::CONTENT_RANGE,
                HeaderValue::from_str(&text).map_err(Error::internal)?,
            );
            (StatusCode::PARTIAL_CONTENT, start, end)
        }
        None => (StatusCode::OK, 0, size),
    };
    common.insert(header::CONTENT_LENGTH, HeaderValue::from(end - start));
    let bounds = range
        .map(|_| Ok::<_, std::num::TryFromIntError>(u64::try_from(start)?..u64::try_from(end)?))
        .transpose()
        .map_err(Error::internal)?;
    let mut places = Vec::with_capacity(slots.len());
    for slot in slots {
        places.push(
            limits::wait_for(slot)
                .await
                .map_err(|error| error.scoped(Scope::Item))?,
        );
    }
    let stream = app.store.read(path, bounds).await?;
    // Longer than for uploads: buffers on the way can hold several megabytes, and a slow device
    // needs minutes for them.
    let body = pace::outgoing(stream, app.config.body_idle * 10, places);
    Ok((status, common, body).into_response())
}

/// `None` means "send everything", which is also the answer to several ranges at once.
fn parse_range(value: &str, size: i64) -> Result<Option<(i64, i64)>> {
    let Some((first, last)) = value
        .strip_prefix("bytes=")
        .and_then(|range| range.split_once('-'))
    else {
        return Ok(None);
    };
    let number = |text: &str| {
        text.bytes()
            .all(|byte| byte.is_ascii_digit())
            .then(|| text.parse::<i64>().unwrap_or(i64::MAX))
    };
    let (start, end) = match (
        first.is_empty(),
        last.is_empty(),
        number(first),
        number(last),
    ) {
        (true, false, _, Some(count)) => ((size - count).max(0), size),
        (false, true, Some(start), _) => (start, size),
        (false, false, Some(start), Some(last)) if start <= last => {
            (start, last.saturating_add(1).min(size))
        }
        _ => return Ok(None),
    };
    if start >= end {
        return Err(Error::Range(size));
    }
    Ok(Some((start, end)))
}

#[derive(Deserialize)]
pub struct Ids {
    ids: Vec<Id>,
}

impl Ids {
    fn check(&self) -> Result<()> {
        check_list(self.ids.len())?;
        check_unique(self.ids.iter())
    }
}

pub async fn trash(
    State(app): State<App>,
    session: Session,
    Json(body): Json<Ids>,
) -> Result<Reply<Value>> {
    body.check()?;
    let (mut write, files) = Write::lock_files(&app.db, session.account_id, &body.ids).await?;
    let now = now();
    let files: Vec<FileRow> = files
        .into_iter()
        .filter(|file| file.trashed_at.is_none())
        .map(|file| FileRow {
            trashed_at: Some(now),
            ..file
        })
        .collect();
    set_trashed(&app, &mut write, &files, Some(now)).await?;
    write.commit().await?;
    Ok(Reply(json!({"ids": body.ids})))
}

async fn set_trashed(
    app: &App,
    write: &mut Write,
    files: &[FileRow],
    trashed_at: Option<i64>,
) -> Result<()> {
    let ids: Vec<Id> = files.iter().map(|file| file.id).collect();
    sqlx::query("UPDATE files SET trashed_at = $2 WHERE id = ANY($1)")
        .bind(&ids)
        .bind(trashed_at)
        .execute(&mut *write.tx)
        .await?;
    let mut blobs = blobs_of(&mut write.tx, &ids).await?;
    let sidecars: Vec<_> = files
        .iter()
        .map(|file| {
            let blobs = blobs.remove(&file.id).unwrap_or_default();
            (
                store::file_path(file.owner_id, file.id),
                file_sidecar(file, blobs),
            )
        })
        .collect();
    let targets = files.iter().map(|file| Target::File {
        owner: file.owner_id,
        file: file.id,
    });
    write.prepare(app, targets).await?;
    app.store.put_all(&sidecars).await?;
    write.touch_files(files, true).await
}

/// Files whose content was added again in the meantime stay in the trash and are listed in
/// `conflicts`.
pub async fn restore(
    State(app): State<App>,
    session: Session,
    Json(body): Json<Ids>,
) -> Result<Reply<Value>> {
    body.check()?;
    let owner = session.account_id;
    let (mut write, files) = Write::lock_files(&app.db, owner, &body.ids).await?;
    let mut restored = Vec::new();
    let mut conflicts = Vec::new();
    for file in files.into_iter().filter(|file| file.trashed_at.is_some()) {
        // One by one, because two copies in the same request may be equal too.
        let done = sqlx::query(
            "UPDATE files SET trashed_at = NULL WHERE id = $1 AND NOT EXISTS (
                 SELECT 1 FROM files o WHERE o.owner_id = $2 AND o.content_id = $3
                 AND o.trashed_at IS NULL)",
        )
        .bind(file.id)
        .bind(owner)
        .bind(&file.content_id)
        .execute(&mut *write.tx)
        .await?;
        if done.rows_affected() == 1 {
            restored.push(FileRow {
                trashed_at: None,
                ..file
            });
        } else {
            let existing: Option<Id> = sqlx::query_scalar(
                "SELECT id FROM files
                 WHERE owner_id = $1 AND content_id = $2 AND trashed_at IS NULL",
            )
            .bind(owner)
            .bind(&file.content_id)
            .fetch_optional(&mut *write.tx)
            .await?;
            conflicts.push(json!({"id": file.id, "existing_file_id": existing}));
        }
    }
    set_trashed(&app, &mut write, &restored, None).await?;
    write.commit().await?;
    Ok(Reply(json!({
        "ids": restored.iter().map(|file| file.id).collect::<Vec<_>>(),
        "conflicts": conflicts,
    })))
}

pub async fn delete(
    State(app): State<App>,
    Fresh(session): Fresh,
    Json(body): Json<Ids>,
) -> Result<Reply<Value>> {
    body.check()?;
    delete_files(&app, session.account_id, &body.ids, None).await?;
    Ok(Reply(json!({"ids": body.ids})))
}

/// With `trashed_before` only those that have been in the trash since then.
pub async fn delete_files(
    app: &App,
    owner: Id,
    ids: &[Id],
    trashed_before: Option<i64>,
) -> Result<()> {
    let (mut write, mut files) = Write::lock_files(&app.db, owner, ids).await?;
    if let Some(before) = trashed_before {
        files.retain(|file| file.trashed_at.is_some_and(|trashed| trashed < before));
        // Nobody is asking for this deletion right now, so storage has to agree. Someone may
        // have taken the photo out of the trash after the backup this database came from.
        let mut agreed = Vec::with_capacity(files.len());
        for file in files {
            let bytes = app.store.get(&store::file_path(owner, file.id)).await?;
            let stored = bytes.and_then(|bytes| serde_json::from_slice::<FileFile>(&bytes).ok());
            if stored.is_some_and(|stored| stored.trashed_at.is_none()) {
                tracing::error!(
                    "a photo is in the trash only for the database, so it stays. If the \
                     database came from a backup, run `server resync`"
                );
            } else {
                agreed.push(file);
            }
        }
        files = agreed;
    }
    if files.iter().any(|file| file.trashed_at.is_none()) {
        return Err(Error::conflict("only files in the trash can be deleted"));
    }
    let ids: Vec<Id> = files.iter().map(|file| file.id).collect();
    write.touch_files(&files, true).await?;
    let bytes: i64 = sqlx::query_scalar(
        "SELECT (SELECT COALESCE(sum(size), 0) FROM blobs WHERE file_id = ANY($1))::bigint
              + (SELECT COALESCE(sum(octet_length(sealed_metadata)), 0)
                 FROM files WHERE id = ANY($1))::bigint",
    )
    .bind(&ids)
    .fetch_one(&mut *write.tx)
    .await?;
    let entries: Vec<(Id, Id, Id)> = sqlx::query_as(
        "SELECT a.owner_id, e.album_id, e.file_id
         FROM album_entries e JOIN albums a ON a.id = e.album_id WHERE e.file_id = ANY($1)",
    )
    .bind(&ids)
    .fetch_all(&mut *write.tx)
    .await?;
    let targets: Vec<Target> = ids
        .iter()
        .map(|file| Target::File { owner, file: *file })
        .collect();
    write.prepare_removal(app, targets.iter().copied()).await?;
    let albums = entries.iter().map(|(owner, album, _)| Target::Album {
        owner: *owner,
        album: *album,
    });
    write.prepare(app, albums).await?;
    let gone: Vec<String> = entries
        .into_iter()
        .map(|(owner, album, file)| store::entry_path(owner, album, file))
        .collect();
    mirror::delete(app, &gone).await?;
    sqlx::query("DELETE FROM files WHERE id = ANY($1)")
        .bind(&ids)
        .execute(&mut *write.tx)
        .await?;
    write.charge(owner, -bytes);
    write.commit().await?;
    let app = app.clone();
    tokio::spawn(async move { repair::run(&app, &targets).await });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges() {
        let parse = |text: &str| parse_range(text, 100);
        assert_eq!(parse("bytes=0-9").unwrap(), Some((0, 10)));
        assert_eq!(parse("bytes=90-").unwrap(), Some((90, 100)));
        assert_eq!(parse("bytes=-5").unwrap(), Some((95, 100)));
        assert_eq!(parse("bytes=-500").unwrap(), Some((0, 100)));
        assert_eq!(
            parse("bytes=50-99999999999999999999").unwrap(),
            Some((50, 100))
        );
        for odd in [
            "bytes=5-1",
            "bytes=0-1,4-5",
            "bytes=a-b",
            "lines=1-2",
            "bytes=-",
        ] {
            assert_eq!(parse(odd).unwrap(), None, "{odd}");
        }
        assert!(matches!(parse("bytes=100-"), Err(Error::Range(100))));
        assert!(matches!(parse("bytes=-0"), Err(Error::Range(100))));
    }
}
