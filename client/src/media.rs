use std::{
    collections::VecDeque,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    pin::pin,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};

use futures_util::future::{Either, select};
use photo_core::{
    App, HEADER_LEN, Key, Length, StreamReader,
    location::{self, Edits, Removed},
};
use reqwest::Method;
use rusqlite::{OptionalExtension, params};
use tokio::io::AsyncWriteExt;
use zeroize::Zeroizing;

use crate::{
    ClientError, Result, Session, db,
    encoding::{Id, now_ms},
    http::Http,
    model::{Document, FileMeta, Private},
    retry::Stop,
    types::{MediaKind, Progress},
    wire::Kind,
};

const CACHE_BYTES: usize = 12 << 20;
const MAX_REQUEST: u64 = 4 << 20;
/// Fetched beyond what was asked for while a video plays, so that playback does not wait for
/// every single chunk.
const READ_AHEAD: u64 = 1 << 20;
const MAX_SMALL_BLOB: u64 = 40 << 20;
const DEFAULT_DISK_CACHE: u64 = 2 << 30;
const DAY_MS: i64 = 24 * 60 * 60 * 1000;

impl From<MediaKind> for Kind {
    fn from(kind: MediaKind) -> Self {
        match kind {
            MediaKind::Original => Self::Original,
            MediaKind::Thumbnail => Self::Thumbnail,
            MediaKind::Preview => Self::Preview,
            MediaKind::SmallVideo => Self::VideoSmall,
        }
    }
}

impl From<Kind> for MediaKind {
    fn from(kind: Kind) -> Self {
        match kind {
            Kind::Original => Self::Original,
            Kind::Thumbnail => Self::Thumbnail,
            Kind::Preview => Self::Preview,
            Kind::VideoSmall => Self::SmallVideo,
        }
    }
}

type Chunk = Arc<Zeroizing<Vec<u8>>>;

/// Random access to the decrypted bytes of one file on the server. Only what is asked for is
/// downloaded, and every byte is authenticated before it is returned.
pub struct MediaReader {
    http: Http,
    path: String,
    stream: StreamReader,
    stored_len: u64,
    mime: String,
    chunks: Mutex<VecDeque<(u64, Chunk)>>,
    capacity: usize,
    next_offset: AtomicU64,
    cancelled: Stop,
}

pub(crate) struct Source<'a> {
    pub path: String,
    pub key: &'a Key,
    pub kind: Kind,
    pub stored_len: u64,
    pub length: Length,
    pub mime: String,
}

impl MediaReader {
    pub(crate) async fn open(http: &Http, source: Source<'_>) -> Result<Self> {
        let stored_len = source.stored_len;
        if stored_len < HEADER_LEN as u64 {
            return Err(ClientError::invalid("size"));
        }
        // Header and first chunk in one request, for a quick start.
        let first = (HEADER_LEN + (256 << 10) + photo_core::TAG_LEN) as u64;
        let first = first.min(stored_len);
        let start = http
            .range_in_turn(&source.path, 0, first, stored_len)
            .await?;
        let (header, body) = start
            .split_first_chunk::<HEADER_LEN>()
            .ok_or_else(|| ClientError::invalid("size"))?;
        let stream = StreamReader::open(
            source.key,
            App::Photos,
            source.kind.stream(),
            header,
            stored_len,
            source.length,
        )?;
        let chunk = stream.plaintext_range(0)?;
        let chunk = usize::try_from(chunk.end - chunk.start).unwrap_or(CACHE_BYTES);
        let reader = Self {
            http: http.clone(),
            path: source.path,
            stored_len,
            mime: source.mime,
            chunks: Mutex::default(),
            capacity: (CACHE_BYTES / chunk.max(1)).clamp(2, 4096),
            next_offset: AtomicU64::new(0),
            cancelled: Stop::default(),
            stream,
        };
        let stored = reader.stream.stored_range(0)?;
        let size = usize::try_from(stored.end - stored.start).unwrap_or(usize::MAX);
        if let Some(bytes) = body.get(..size) {
            reader.keep(0, reader.stream.read(0, bytes)?);
        }
        Ok(reader)
    }

    pub const fn size(&self) -> u64 {
        self.stream.plaintext_len()
    }

    pub fn mime(&self) -> String {
        self.mime.clone()
    }

    fn keep(&self, index: u64, plain: Vec<u8>) -> Chunk {
        let plain = Arc::new(Zeroizing::new(plain));
        let mut chunks = self.chunks.lock().unwrap_or_else(PoisonError::into_inner);
        chunks.retain(|(known, _)| *known != index);
        while chunks.len() >= self.capacity {
            chunks.pop_front();
        }
        chunks.push_back((index, Arc::clone(&plain)));
        plain
    }

    fn cached(&self, index: u64) -> Option<Chunk> {
        let mut chunks = self.chunks.lock().unwrap_or_else(PoisonError::into_inner);
        let at = chunks.iter().position(|(known, _)| *known == index)?;
        let entry = chunks.remove(at)?;
        let plain = Arc::clone(&entry.1);
        chunks.push_back(entry);
        Some(plain)
    }

    /// Up to `length` bytes from `offset`, less only at the end of the file. An empty answer
    /// means that `offset` is at or behind the end.
    pub async fn read(&self, offset: u64, length: u64) -> Result<Vec<u8>> {
        let cancelled = pin!(self.cancelled.stopped());
        match select(cancelled, pin!(self.read_all(offset, length))).await {
            Either::Left(_) => Err(ClientError::Network {
                detail: "cancelled".to_owned(),
            }),
            Either::Right((bytes, _)) => bytes,
        }
    }

    /// Ends all running reads at once, and every later one, with `Network`. For a player that
    /// was closed.
    pub fn cancel(&self) {
        self.cancelled.set(true);
    }

    async fn read_all(&self, offset: u64, length: u64) -> Result<Vec<u8>> {
        let end = offset.saturating_add(length).min(self.size());
        if offset >= end {
            return Ok(Vec::new());
        }
        if length > 64 << 20 {
            return Err(ClientError::input("length"));
        }
        let is_sequential = self.next_offset.swap(end, Ordering::Relaxed) == offset;
        let mut output = Vec::with_capacity(usize::try_from(end - offset).unwrap_or(0));
        let wanted = self.stream.chunks_for(offset..end)?;
        let mut index = wanted.start;
        while index < wanted.end {
            let plain = match self.cached(index) {
                Some(plain) => plain,
                None => {
                    self.fetch(index, wanted.end, is_sequential).await?;
                    self.cached(index).ok_or(ClientError::Decrypt)?
                }
            };
            let range = self.stream.plaintext_range(index)?;
            let from = usize::try_from(offset.max(range.start) - range.start);
            let to = usize::try_from(end.min(range.end) - range.start);
            let (Ok(from), Ok(to)) = (from, to) else {
                return Err(ClientError::input("range"));
            };
            output.extend_from_slice(plain.get(from..to).ok_or(ClientError::Decrypt)?);
            index += 1;
        }
        Ok(output)
    }

    /// Loads chunk `index` and as many of the following missing ones as make sense.
    async fn fetch(&self, index: u64, wanted_end: u64, is_sequential: bool) -> Result<()> {
        let first = self.stream.stored_range(index)?;
        let limit = if is_sequential { READ_AHEAD } else { 0 };
        let room = (self.capacity as u64).saturating_sub(1).max(1);
        let mut last = index;
        let mut end = first.end;
        while last + 1 < self.stream.chunk_count() && last + 1 - index < room {
            let next = self.stream.stored_range(last + 1)?;
            let is_wanted = last + 1 < wanted_end;
            let size = next.end - first.start;
            if size > MAX_REQUEST || (!is_wanted && size > limit) || self.has(last + 1) {
                break;
            }
            last += 1;
            end = next.end;
        }
        let bytes = self
            .http
            .range_in_turn(&self.path, first.start, end, self.stored_len)
            .await?;
        // Later chunks first, so that the wanted one is the last to be displaced.
        for chunk in (index..=last).rev() {
            let range = self.stream.stored_range(chunk)?;
            let from = usize::try_from(range.start - first.start);
            let to = usize::try_from(range.end - first.start);
            let (Ok(from), Ok(to)) = (from, to) else {
                return Err(ClientError::input("range"));
            };
            let stored = bytes
                .get(from..to)
                .ok_or_else(|| ClientError::invalid("range"))?;
            self.keep(chunk, self.stream.read(chunk, stored)?);
        }
        Ok(())
    }

    fn has(&self, index: u64) -> bool {
        self.chunks
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .any(|(known, _)| *known == index)
    }
}

pub(crate) struct FileSource {
    pub key: Key,
    pub document: Document,
    pub private: Option<Document>,
    pub stored_len: u64,
}

/// Bytes on disk, `u64::MAX` until they were counted.
pub(crate) struct DiskCache {
    used: AtomicU64,
    limit: AtomicU64,
}

impl Default for DiskCache {
    fn default() -> Self {
        Self {
            used: AtomicU64::new(u64::MAX),
            limit: AtomicU64::new(DEFAULT_DISK_CACHE),
        }
    }
}

impl Session {
    pub(crate) fn file_source(&self, id: Id, kind: Kind) -> Result<FileSource> {
        type Row = (Option<Vec<u8>>, Option<String>, Option<String>, i64);
        self.db.read(|c| {
            let row: Option<Row> = c
                .prepare_cached(
                    "SELECT file_key, meta, private, size FROM file_data
                     JOIN blobs ON file_id = id AND kind = ?2 WHERE id = ?1",
                )?
                .query_row(params![id, kind.name()], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
                })
                .optional()?;
            let (key, meta, private, size) = row.ok_or(ClientError::NotFound)?;
            let (Some(key), Some(meta)) = (key, meta) else {
                return Err(ClientError::Decrypt);
            };
            Ok(FileSource {
                key: Key::from_slice(&key)?,
                document: Document::parse(meta.as_bytes())?,
                private: private
                    .map(|private| Document::parse(private.as_bytes()))
                    .transpose()?,
                stored_len: u64::try_from(size).map_err(|_| ClientError::invalid("size"))?,
            })
        })
    }

    /// For videos and large pictures. Keep the reader while the file is shown, it holds the
    /// recently used parts.
    pub async fn open_media(&self, file_id: &str, kind: MediaKind) -> Result<MediaReader> {
        let (id, kind) = (Id::parse(file_id)?, Kind::from(kind));
        let file = self.file_source(id, kind)?;
        // Without the authenticated length a shortened file would go unnoticed.
        let length = FileMeta::plaintext_len(&file.document, kind)
            .ok_or_else(|| ClientError::invalid("metadata blobs"))?;
        MediaReader::open(
            &self.http,
            Source {
                path: format!("/v1/files/{id}/blobs/{}", kind.name()),
                key: &file.key,
                kind,
                stored_len: file.stored_len,
                length: Length::Trusted(length),
                mime: match kind {
                    Kind::Original => FileMeta::read(&file.document)?.mime,
                    Kind::VideoSmall => "video/mp4".to_owned(),
                    Kind::Thumbnail | Kind::Preview => "image/*".to_owned(),
                },
            },
        )
        .await
    }

    /// Thumbnail or preview, decrypted. Comes from the disk if it was loaded before.
    pub async fn picture(&self, file_id: &str, kind: MediaKind) -> Result<Vec<u8>> {
        let (id, kind) = (Id::parse(file_id)?, Kind::from(kind));
        if !matches!(kind, Kind::Thumbnail | Kind::Preview) {
            return Err(ClientError::input("kind"));
        }
        let file = self.file_source(id, kind)?;
        if file.stored_len > MAX_SMALL_BLOB {
            return Err(ClientError::invalid("size"));
        }
        let path = self.cache_path(id, kind);
        if let Ok(stored) = tokio::fs::read(&path).await
            && stored.len() as u64 == file.stored_len
            && let Ok(plain) = decrypt_small(&file, kind, &stored)
        {
            self.note_use(id, kind)?;
            return Ok(plain);
        }
        let url = format!("/v1/files/{id}/blobs/{}", kind.name());
        let stored = self
            .http
            .range_in_turn(&url, 0, file.stored_len, file.stored_len)
            .await?;
        let plain = decrypt_small(&file, kind, &stored)?;
        // A full disk must not prevent looking at pictures.
        let _ = self.store_in_cache(id, kind, &path, &stored).await;
        Ok(plain)
    }

    /// Whether `picture` would answer without the network.
    pub fn is_picture_cached(&self, file_id: &str, kind: MediaKind) -> Result<bool> {
        self.http.check_open()?;
        Ok(self.cache_path(Id::parse(file_id)?, kind.into()).exists())
    }

    fn cache_path(&self, id: Id, kind: Kind) -> PathBuf {
        let name = id.to_string();
        let folder = name.get(..2).unwrap_or("00").to_owned();
        self.cache_dir.join(kind.name()).join(folder).join(name)
    }

    fn note_use(&self, id: Id, kind: Kind) -> Result<()> {
        let used_at: Option<i64> = self.db.read(|c| {
            Ok(
                c.prepare_cached("SELECT used_at FROM cache WHERE file_id = ? AND kind = ?")?
                    .query_row(params![id, kind.name()], |row| row.get(0))
                    .optional()?,
            )
        })?;
        // Once a day is precise enough and avoids a write for every picture that scrolls by.
        if used_at.is_some_and(|used_at| used_at < now_ms() - DAY_MS) {
            self.db.write(|t| {
                t.prepare_cached("UPDATE cache SET used_at = ? WHERE file_id = ? AND kind = ?")?
                    .execute(params![now_ms(), id, kind.name()])?;
                Ok(())
            })?;
        }
        Ok(())
    }

    async fn store_in_cache(&self, id: Id, kind: Kind, path: &Path, stored: &[u8]) -> Result<()> {
        if let Some(folder) = path.parent() {
            tokio::fs::create_dir_all(folder).await?;
        }
        write_atomically(path, stored).await?;
        let size = stored.len() as u64;
        self.db.write(|t| {
            t.prepare_cached(
                "INSERT OR REPLACE INTO cache (file_id, kind, size, used_at) VALUES (?, ?, ?, ?)",
            )?
            .execute(params![
                id,
                kind.name(),
                i64::try_from(size).unwrap_or(0),
                now_ms()
            ])?;
            Ok(())
        })?;
        if self.disk_cache.used.load(Ordering::Relaxed) == u64::MAX {
            let used: i64 = self.db.read(|c| {
                Ok(
                    c.query_row("SELECT coalesce(sum(size), 0) FROM cache", [], |row| {
                        row.get(0)
                    })?,
                )
            })?;
            self.disk_cache
                .used
                .store(u64::try_from(used).unwrap_or(0), Ordering::Relaxed);
        } else {
            self.disk_cache.used.fetch_add(size, Ordering::Relaxed);
        }
        self.shrink_cache()
    }

    /// Default: 2 GiB of thumbnails and previews.
    pub fn set_cache_limit(&self, bytes: u64) -> Result<()> {
        self.disk_cache.limit.store(bytes, Ordering::Relaxed);
        self.shrink_cache()
    }

    /// Least recently used pictures go first.
    fn shrink_cache(&self) -> Result<()> {
        let limit = self.disk_cache.limit.load(Ordering::Relaxed);
        let mut used = self.disk_cache.used.load(Ordering::Relaxed);
        if used == u64::MAX || used <= limit {
            return Ok(());
        }
        // Some room, so that this does not happen for every new picture.
        let target = limit / 10 * 9;
        while used > target {
            let old: Vec<(Id, String, i64)> = self.db.read(|c| {
                let mut statement = c.prepare_cached(
                    "SELECT file_id, kind, size FROM cache ORDER BY used_at LIMIT 200",
                )?;
                let rows =
                    statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?;
                Ok(rows.collect::<rusqlite::Result<_>>()?)
            })?;
            if old.is_empty() {
                break;
            }
            self.db.write(|t| {
                for (id, kind, size) in &old {
                    if used <= target {
                        break;
                    }
                    if let Some(kind) = Kind::from_name(kind) {
                        let _ = std::fs::remove_file(self.cache_path(*id, kind));
                    }
                    t.prepare_cached("DELETE FROM cache WHERE file_id = ? AND kind = ?")?
                        .execute(params![id, kind])?;
                    used = used.saturating_sub(u64::try_from(*size).unwrap_or(0));
                }
                Ok(())
            })?;
        }
        self.disk_cache.used.store(used, Ordering::Relaxed);
        Ok(())
    }

    /// Writes the decrypted original to `destination`. With `with_location` an own file is
    /// restored exactly as it was uploaded. Never set that for a copy that is passed on.
    pub async fn download_original(
        &self,
        file_id: &str,
        destination: &str,
        with_location: bool,
        progress: Option<Arc<dyn Progress>>,
    ) -> Result<()> {
        let id = Id::parse(file_id)?;
        let private = self
            .file_source(id, Kind::Original)?
            .private
            .filter(|_| with_location)
            .map(|private| Private::read(&private));
        let reader = self.open_media(file_id, MediaKind::Original).await?;
        let target = PathBuf::from(destination);
        let partial = self.partial()?;
        self.write_original(&reader, &partial.0, private, progress.as_deref())
            .await?;
        match tokio::fs::rename(&partial.0, &target).await {
            Err(error) if error.kind() == std::io::ErrorKind::CrossesDevices => {
                let copied = tokio::fs::copy(&partial.0, &target).await;
                if copied.is_err() {
                    let _ = tokio::fs::remove_file(&target).await;
                }
                copied?;
                Ok(())
            }
            other => Ok(other?),
        }
    }

    /// A name for a decrypted file that is not finished yet.
    pub(crate) fn partial(&self) -> Result<Partial> {
        let folder = self.data_dir.join(PARTIAL);
        std::fs::create_dir_all(&folder)?;
        Ok(Partial(folder.join(Id::random()?.to_string())))
    }

    async fn write_original(
        &self,
        reader: &MediaReader,
        path: &Path,
        private: Option<Private>,
        progress: Option<&dyn Progress>,
    ) -> Result<()> {
        write_all(reader, path, progress).await?;
        let Some(private) = private else {
            return Ok(());
        };
        let (key, path) = (self.keys.content.clone(), path.to_owned());
        tokio::task::spawn_blocking(move || restore(&path, &private, &key)).await?
    }

    /// Cached pictures of files that are gone, and half-written files.
    pub fn clear_cache(&self) -> Result<()> {
        for kind in [Kind::Thumbnail, Kind::Preview] {
            match std::fs::remove_dir_all(self.cache_dir.join(kind.name())) {
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                    return Err(error.into());
                }
                _ => {}
            }
        }
        self.disk_cache.used.store(0, Ordering::Relaxed);
        self.db.write(|t| {
            t.execute("DELETE FROM cache", [])?;
            Ok(())
        })
    }

    /// Deletes files from the trash for good. Needs a confirmed session.
    pub async fn delete_forever(&self, file_ids: &[String]) -> Result<()> {
        let ids = crate::albums::parse_ids(file_ids)?;
        for chunk in ids.chunks(crate::wire::MAX_LIST) {
            let body = serde_json::json!({"ids": chunk});
            self.http
                .send_only(Method::POST, "/v1/files/delete", &body)
                .await?;
            self.db.write(|t| {
                for id in chunk {
                    crate::sync::note_gone(t, crate::sync::PRIVATE, *id, crate::sync::FOR_GOOD)?;
                    crate::sync::forget_file(t, *id)?;
                }
                Ok(())
            })?;
        }
        // The photos are deleted by now. If this fails, the next upload run does it.
        let _ = self.tidy_edits().await;
        Ok(())
    }

    /// All files in the trash of this account.
    pub async fn empty_trash(&self) -> Result<()> {
        let ids = self.db.read(|c| {
            db::ids(
                c,
                "SELECT id FROM files WHERE own AND trashed_at IS NOT NULL",
                [],
            )
        })?;
        let ids: Vec<String> = ids.iter().map(Id::to_string).collect();
        self.delete_forever(&ids).await
    }
}

/// Emptied when a session starts, in case the app was stopped in the middle.
pub(crate) const PARTIAL: &str = "partial";

/// Disappears with this value, also if the work on it is cancelled.
pub(crate) struct Partial(pub PathBuf);

impl Drop for Partial {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

pub(crate) async fn write_all(
    reader: &MediaReader,
    path: &Path,
    progress: Option<&dyn Progress>,
) -> Result<()> {
    let mut file = tokio::fs::File::create(path).await?;
    let mut offset = 0;
    while offset < reader.size() {
        let bytes = reader.read(offset, MAX_REQUEST / 2).await?;
        file.write_all(&bytes).await?;
        offset += bytes.len() as u64;
        if let Some(progress) = progress {
            progress.on_progress(offset, reader.size());
        }
    }
    file.sync_all().await?;
    Ok(())
}

/// Brings back what was taken out before the upload. The way it was hidden cannot notice
/// changes, so the checksum of the original has to fit in the end.
fn restore(path: &Path, private: &Private, content_key: &Key) -> Result<()> {
    let expected = private.content_id.ok_or(ClientError::Decrypt)?;
    let file = std::fs::File::options().read(true).write(true).open(path)?;
    let edits = match &private.removed {
        Some(removed) => crate::encoding::from_base64(removed)
            .and_then(|bytes| Removed::from_bytes(&bytes))
            .ok_or(ClientError::Decrypt)?
            .restore(&mut location::FileSource::new(&file)?)
            .map_err(|_| ClientError::Decrypt)?,
        None => Edits::default(),
    };
    (&file).seek(SeekFrom::Start(0))?;
    let mut hasher = photo_core::ContentHasher::new(content_key)?;
    let mut buffer = vec![0; 1 << 20];
    let mut offset = 0;
    loop {
        let read = (&file).read(&mut buffer)?;
        let bytes = buffer.get_mut(..read).unwrap_or_default();
        if bytes.is_empty() {
            break;
        }
        if !edits.is_empty() {
            edits.apply(offset, bytes)?;
            (&file).seek(SeekFrom::Start(offset))?;
            (&file).write_all(bytes)?;
        }
        hasher.update(bytes);
        offset += read as u64;
    }
    if hasher.finish().as_bytes() != &expected {
        return Err(ClientError::Decrypt);
    }
    file.sync_all()?;
    Ok(())
}

fn decrypt_small(file: &FileSource, kind: Kind, stored: &[u8]) -> Result<Vec<u8>> {
    let plain = photo_core::decrypt(&file.key, App::Photos, kind.stream(), stored)?;
    let expected = FileMeta::plaintext_len(&file.document, kind);
    if expected.is_some_and(|expected| expected != plain.len() as u64) {
        return Err(ClientError::Decrypt);
    }
    Ok(plain.to_vec())
}

pub(crate) async fn write_atomically(path: &Path, bytes: &[u8]) -> Result<()> {
    // Two requests for the same picture must not write into one file.
    let mut partial = path.as_os_str().to_owned();
    partial.push(format!(".{}", Id::random()?));
    tokio::fs::write(&partial, bytes).await?;
    Ok(tokio::fs::rename(&partial, path).await?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_original_that_does_not_come_back_exactly_is_an_error() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("a.jpg");
        let content_key = Key::from_bytes([3; 32]);
        let original = b"\xFF\xD8\xFF\xE5\0\x0E48.137,11.57\xFF\xDA\0\x02pixels\xFF\xD9";
        let mut source = location::FileSource::new(std::io::Cursor::new(original)).unwrap();
        let found = location::find(&mut source, Key::from_bytes([4; 32])).unwrap();
        let mut shared = original.to_vec();
        found.edits.apply(0, &mut shared).unwrap();
        assert_ne!(shared, original);
        let mut hasher = photo_core::ContentHasher::new(&content_key).unwrap();
        hasher.update(original);
        let good = Private {
            content_id: Some(*hasher.finish().as_bytes()),
            location: None,
            removed: Some(crate::encoding::to_base64(&found.removed.to_bytes())),
            edit: None,
        };
        let attempt = |private: &Private, content: &[u8]| {
            std::fs::write(&path, content).unwrap();
            restore(&path, private, &content_key)
        };
        attempt(&good, &shared).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), original);

        let mut changed = shared.clone();
        changed[8] ^= 1;
        for removed in [None, Some("AAAA".to_owned())] {
            let bad = Private {
                removed,
                ..good.clone()
            };
            assert_eq!(attempt(&bad, &shared), Err(ClientError::Decrypt));
        }
        let unknown = Private {
            content_id: None,
            ..good.clone()
        };
        assert_eq!(attempt(&unknown, &shared), Err(ClientError::Decrypt));
        assert_eq!(attempt(&good, &changed), Err(ClientError::Decrypt));
    }
}
