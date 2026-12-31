//! The queue of uploads. A file is read twice: once to recognise duplicates, to find its
//! location data and to note a digest of every chunk, and again to encrypt it part by part.
//! Every part can be made again at any time, because header, digests and location patches are
//! stored. The digests make sure that the same ciphertext comes out.

use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU32, AtomicU64, Ordering},
    },
};

use futures_util::{
    StreamExt, TryStreamExt,
    future::{Either, select},
    stream,
};
use photo_core::{
    App, ChunkSize, HEADER_LEN, Key, StreamWriter, TAG_LEN,
    location::{self, Edits},
};
use reqwest::Method;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    ClientError, Result, Session,
    albums::{MAX_ROUNDS, store_entry},
    db,
    encoding::{Bytes, Id, now_ms, to_base64},
    files::{media_name, seal_file_meta},
    model::{self, Document, Private},
    paths::Base,
    retry::Repeat,
    saved_edit::{self, Edit},
    session::seal_entry,
    types::{
        AlbumRole, BackgroundPart, Camera, FileKind, Header, Location, MediaKind, Progress, Queued,
        UploadRequest, UploadState, UploadStatus, UploadSummary,
    },
    wire::{self, Kind},
};

const DIGEST_LEN: usize = 16;
const PARALLEL_FILES: usize = 3;
/// For the whole session: every part takes `part_size` bytes of memory.
pub(crate) const PARALLEL_PARTS: usize = 4;
const MAX_PICTURE: usize = 32 << 20;
/// So many files in a row mean that the server is down, not that something is wrong with them.
const MAX_UNAVAILABLE: u32 = 5;
/// After this time the operating system has given up on a part.
const HANDED_OUT_MS: i64 = 48 * 60 * 60 * 1000;

/// What the metadata is made of later. In the encrypted database until then.
#[derive(Clone, Serialize, Deserialize)]
struct Saved {
    name: String,
    mime: String,
    is_video: bool,
    taken_at: i64,
    tz_offset_min: Option<i32>,
    width: u32,
    height: u32,
    duration_ms: Option<u32>,
    camera: Option<[Option<String>; 3]>,
    location: Option<(f64, f64, Option<f64>, Option<String>)>,
    tiny: Option<String>,
    album_ids: Vec<Id>,
    live_partner: Option<Id>,
    is_location_removed: bool,
    /// What was taken out of the original, for the owner's own export.
    removed: Option<String>,
    /// Other photos of this device with the same content.
    more_local_ids: Vec<String>,
    #[serde(default)]
    caption: Option<String>,
    #[serde(default)]
    edit: Option<Edit>,
}

#[derive(Clone)]
struct Item {
    file_id: Id,
    mode: String,
    saved: Saved,
    content_id: Option<Vec<u8>>,
    file_key: Option<Key>,
    local_id: Option<String>,
}

#[derive(Clone)]
struct Blob {
    kind: Kind,
    path: PathBuf,
    delete_source: bool,
    plain_size: u64,
    stored_size: u64,
    header: Vec<u8>,
    /// Empty if `path` is already encrypted.
    digests: Arc<Vec<u8>>,
    edits: Arc<Edits>,
    upload_id: Option<Id>,
    part_size: u64,
    is_complete: bool,
}

struct Scan {
    plain_size: u64,
    digests: Vec<u8>,
    content_id: Option<[u8; 32]>,
    edits: Edits,
    /// `None` if the file is not understood. It is stored as it is then.
    removed: Option<Vec<u8>>,
}

fn scan(path: &Path, content_key: Option<&Key>) -> Result<Scan> {
    let mut file = File::open(path)?;
    let mut source = location::FileSource::new(file.try_clone()?)?;
    // Only the owner's original has to come back.
    let found = match content_key {
        Some(_) => location::find(&mut source, Key::generate()?)?,
        None => location::find_to_erase(&mut source)?,
    };
    let edits = found.edits;
    let back = content_key
        .map(|_| {
            found.removed.restore(&mut Shared {
                source: &mut source,
                edits: &edits,
            })
        })
        .transpose()?;
    file.seek(SeekFrom::Start(0))?;
    let mut hasher = content_key
        .map(photo_core::ContentHasher::new)
        .transpose()?;
    let mut buffer = vec![0; ChunkSize::LARGE.bytes()];
    let (mut plain_size, mut digests) = (0_u64, Vec::new());
    loop {
        let read = read_up_to(&mut file, &mut buffer)?;
        let bytes = buffer.get(..read).unwrap_or_default();
        if bytes.is_empty() {
            break;
        }
        // Nobody would notice a mistake here before the original is needed again.
        if let Some(back) = back.as_ref().filter(|back| !back.is_empty()) {
            let mut again = bytes.to_vec();
            edits.apply(plain_size, &mut again)?;
            back.apply(plain_size, &mut again)?;
            if again != bytes {
                return Err(ClientError::SourceChanged);
            }
        }
        if let Some(hasher) = &mut hasher {
            hasher.update(bytes);
        }
        digests.extend(digest(bytes));
        plain_size += read as u64;
        if read < buffer.len() {
            break;
        }
    }
    if plain_size == 0 {
        return Err(ClientError::input("path"));
    }
    Ok(Scan {
        plain_size,
        digests,
        content_id: hasher.map(|hasher| *hasher.finish().as_bytes()),
        removed: found.is_clean.then(|| found.removed.to_bytes()),
        edits,
    })
}

/// The checksum of a guest's file, and whether there is nothing left to take out.
pub(crate) fn check_received(path: &Path, content_key: &Key) -> Result<([u8; 32], bool)> {
    let mut file = File::open(path)?;
    let mut hasher = photo_core::ContentHasher::new(content_key)?;
    let mut buffer = vec![0; ChunkSize::LARGE.bytes()];
    loop {
        let read = read_up_to(&mut file, &mut buffer)?;
        hasher.update(buffer.get(..read).unwrap_or_default());
        if read < buffer.len() {
            break;
        }
    }
    let found = location::find(&mut location::FileSource::new(file)?, Key::generate()?)?;
    let is_plain = found.is_clean && found.edits.is_empty();
    Ok((*hasher.finish().as_bytes(), is_plain))
}

/// The file as others get it.
struct Shared<'a> {
    source: &'a mut dyn location::Source,
    edits: &'a Edits,
}

impl location::Source for Shared<'_> {
    fn len(&self) -> u64 {
        self.source.len()
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> std::io::Result<()> {
        self.source.read_at(offset, buffer)?;
        self.edits.apply(offset, buffer)
    }
}

fn digest(bytes: &[u8]) -> [u8; DIGEST_LEN] {
    let full: [u8; 32] = Sha256::digest(bytes).into();
    full.first_chunk().copied().unwrap_or_default()
}

fn read_up_to(file: &mut File, buffer: &mut [u8]) -> Result<usize> {
    let mut filled = 0;
    while let Some(rest) = buffer.get_mut(filled..).filter(|rest| !rest.is_empty()) {
        match file.read(rest) {
            Ok(0) => break,
            Ok(read) => filled += read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(filled)
}

fn part_count(blob: &Blob) -> u64 {
    blob.stored_size.div_ceil(blob.part_size.max(1))
}

fn part_len(blob: &Blob, n: u64) -> u64 {
    (blob.stored_size - n * blob.part_size).min(blob.part_size)
}

/// The encrypted bytes of part `n`.
fn make_part(blob: &Blob, key: &Key, n: u64) -> Result<Vec<u8>> {
    let start = n * blob.part_size;
    let length = usize::try_from(part_len(blob, n)).map_err(|_| ClientError::input("size"))?;
    let end = start + length as u64;
    let mut file = File::open(&blob.path)?;
    if blob.digests.is_empty() {
        let mut part = vec![0; length];
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(&mut part)
            .map_err(|_| ClientError::SourceChanged)?;
        return Ok(part);
    }

    let chunk = ChunkSize::LARGE.bytes() as u64;
    let stored_chunk = chunk + TAG_LEN as u64;
    let header_len = HEADER_LEN as u64;
    let chunks = blob.plain_size.div_ceil(chunk).max(1);
    let first = start.saturating_sub(header_len) / stored_chunk;
    let last = (end.saturating_sub(header_len + 1) / stored_chunk).min(chunks - 1);
    let header = <[u8; HEADER_LEN]>::try_from(blob.header.as_slice())
        .map_err(|_| ClientError::SourceChanged)?;
    let kind = blob.kind.stream();
    let mut writer = StreamWriter::resume(key, App::Photos, kind, &header, first)?;
    // Where the first chunk (or the header in front of it) begins in the stored file.
    let mut output = Vec::with_capacity(length + 2 * ChunkSize::LARGE.bytes());
    let mut output_start = header_len + first * stored_chunk;
    if start < header_len {
        output.extend_from_slice(&header);
        output_start = 0;
    }
    file.seek(SeekFrom::Start(first * chunk))?;
    let mut buffer = vec![0; ChunkSize::LARGE.bytes()];
    for index in first..=last {
        let read = read_up_to(&mut file, &mut buffer)?;
        let plain = buffer.get_mut(..read).ok_or(ClientError::SourceChanged)?;
        let offset = index * chunk;
        let at = usize::try_from(index).map_err(|_| ClientError::SourceChanged)? * DIGEST_LEN;
        let is_same = blob.digests.get(at..at + DIGEST_LEN) == Some(digest(plain).as_slice())
            && read as u64 == (blob.plain_size - offset).min(chunk);
        if !is_same {
            return Err(ClientError::SourceChanged);
        }
        blob.edits.apply(offset, plain)?;
        output.extend(writer.write(plain, index + 1 == chunks)?);
    }
    let from = usize::try_from(start - output_start).map_err(|_| ClientError::SourceChanged)?;
    output
        .get(from..from + length)
        .map(<[u8]>::to_vec)
        .ok_or(ClientError::SourceChanged)
}

/// Small versions come from the app, which knows how to write a plain picture.
pub(crate) fn without_location(mut picture: Vec<u8>) -> Result<Vec<u8>> {
    if picture.is_empty() || picture.len() > MAX_PICTURE {
        return Err(ClientError::input("picture"));
    }
    let mut source = location::FileSource::new(std::io::Cursor::new(picture.clone()))?;
    let found = location::find_to_erase(&mut source)?;
    if !found.is_clean {
        return Err(ClientError::input("picture"));
    }
    found.edits.apply(0, &mut picture)?;
    Ok(picture)
}

fn camera(camera: &Camera) -> [Option<String>; 3] {
    [&camera.make, &camera.model, &camera.lens].map(|text| {
        text.as_deref()
            .map(|text| model::clean(text, 100))
            .filter(|text| !text.is_empty())
    })
}

impl Saved {
    fn read(request: &UploadRequest) -> Result<Self> {
        let is_offset_valid = request
            .tz_offset_min
            .is_none_or(|offset| (-1080..=1080).contains(&offset));
        if !model::is_sane_time(request.taken_at) || !is_offset_valid {
            return Err(ClientError::input("taken_at"));
        }
        if request
            .location
            .as_ref()
            .is_some_and(|location| !location.is_valid())
        {
            return Err(ClientError::input("location"));
        }
        Ok(Self {
            name: model::file_name(&request.name),
            mime: request.mime.clone(),
            is_video: request.kind == FileKind::Video,
            taken_at: request.taken_at,
            tz_offset_min: request.tz_offset_min,
            width: request.width,
            height: request.height,
            duration_ms: request.duration_ms,
            camera: request.camera.as_ref().map(camera),
            location: request.location.as_ref().map(|location| {
                (
                    location.lat,
                    location.lon,
                    location.alt,
                    location.place.clone(),
                )
            }),
            tiny: request
                .tiny
                .as_ref()
                .filter(|tiny| tiny.len() <= 64)
                .map(|tiny| to_base64(tiny)),
            album_ids: crate::albums::parse_ids(&request.album_ids)?,
            live_partner: request
                .live_partner_id
                .as_deref()
                .map(Id::parse)
                .transpose()?,
            is_location_removed: false,
            removed: None,
            more_local_ids: Vec::new(),
            caption: request
                .caption
                .as_deref()
                .map(|text| model::check_text("caption", text, 4000))
                .transpose()?
                .filter(|text| !text.is_empty()),
            edit: None,
        })
    }

    fn document(&self) -> Document {
        let mut document = Document::new();
        document.set("name", self.name.clone());
        document.set("mime", self.mime.clone());
        let kind = if self.is_video {
            FileKind::Video
        } else {
            FileKind::Photo
        };
        document.set("media", media_name(kind));
        document.set("taken_at", self.taken_at);
        document.set_or_remove("tz_offset_min", self.tz_offset_min);
        document.set("width", self.width);
        document.set("height", self.height);
        document.set_or_remove("duration_ms", self.duration_ms);
        document.set_or_remove("tiny", self.tiny.clone());
        document.set_or_remove("caption", self.caption.clone());
        if let Some([make, model, lens]) = &self.camera {
            let mut camera = serde_json::Map::new();
            for (name, value) in [("make", make), ("model", model), ("lens", lens)] {
                if let Some(value) = value {
                    camera.insert(name.to_owned(), value.clone().into());
                }
            }
            document.set_or_remove("camera", (!camera.is_empty()).then_some(camera));
        }
        if let Some(partner) = self.live_partner {
            let role = media_name(kind);
            document.set(
                "live",
                json!({"role": role, "file_id": partner.to_string()}),
            );
        }
        if self.is_location_removed {
            document.set("location_removed", true);
        }
        document
    }

    fn private(&self, content_id: &[u8]) -> Document {
        let location = self
            .location
            .clone()
            .map(|(lat, lon, alt, place)| Location {
                lat,
                lon,
                alt,
                place,
            });
        let mut private = Document::new();
        private.set("content_id", to_base64(content_id));
        Private::write(&mut private, location.as_ref());
        private.set_or_remove("removed", self.removed.clone());
        if self.edit.is_some() {
            Edit::write(&mut private, self.edit.as_ref());
        }
        private
    }
}

struct Run {
    done: AtomicU64,
    total: AtomicU64,
    progress: Option<Arc<dyn Progress>>,
    /// Files in a row for which the server was not available.
    unavailable: AtomicU32,
}

impl Run {
    fn add(&self, bytes: u64) {
        let done = self.done.fetch_add(bytes, Ordering::Relaxed) + bytes;
        if let Some(progress) = &self.progress {
            progress.on_progress(done, self.total.load(Ordering::Relaxed).max(done));
        }
    }
}

enum Outcome {
    Finished,
    /// Only an album is missing that is on hold.
    Held,
    /// The operating system still sends some of its parts, or the run was stopped.
    Waiting,
}

impl Session {
    /// Reads the file once and puts it into the queue. Works without a connection.
    pub async fn queue_upload(&self, request: UploadRequest) -> Result<Queued> {
        let mut saved = Saved::read(&request)?;
        let file_id = match &request.file_id {
            Some(id) => Id::parse(id)?,
            None => Id::random()?,
        };
        let edit = request.saved_edit.as_ref();
        let edit = edit.map(|edit| Edit::check(file_id, edit)).transpose()?;
        let path = PathBuf::from(&request.path);
        let content_key = self.keys.content.clone();
        let mut original = {
            let path = path.clone();
            tokio::task::spawn_blocking(move || scan(&path, Some(&content_key))).await??
        };
        let content_id = original
            .content_id
            .ok_or_else(|| ClientError::input("path"))?;
        saved.is_location_removed = original.removed.is_some();
        saved.removed = original.removed.as_deref().map(to_base64);
        if let Some(existing) = self.join_existing(&content_id, &saved, &request)? {
            return Ok(Queued::AlreadyThere {
                file_id: existing.to_string(),
                is_left_out: self.is_left_out(&saved)?,
            });
        }

        let file_key = Key::generate()?;
        if self
            .seal_document(file_id, &file_key, &saved, &content_id, &[])
            .is_err()
        {
            // More was hidden than fits. The original stays complete, but private.
            saved.removed = None;
            saved.is_location_removed = false;
            original.edits = Edits::default();
            self.seal_document(file_id, &file_key, &saved, &content_id, &[])?;
        }
        if edit.is_some() {
            // Only now: a large edit must not decide what can be shared.
            saved.edit = edit;
            self.check_queued_edit(file_id, &file_key, &saved, &content_id)?;
        }

        let mut blobs = vec![new_blob(
            Kind::Original,
            path.clone(),
            request.delete_when_done,
            original,
            &file_key,
        )?];
        if let Some(small) = &request.small_video_path {
            blobs.push(self.scan_small_video(small, &file_key).await?);
        }
        let folder = self.staging(file_id);
        std::fs::create_dir_all(&folder)?;
        for (kind, picture) in [
            (Kind::Thumbnail, Some(request.thumbnail)),
            (Kind::Preview, request.preview),
        ] {
            let Some(picture) = picture else { continue };
            let picture = without_location(picture)?;
            let sealed = photo_core::encrypt(
                &file_key,
                App::Photos,
                kind.stream(),
                ChunkSize::SMALL,
                &picture,
            )?;
            let path = folder.join(kind.name());
            std::fs::write(&path, &sealed)?;
            blobs.push(Blob {
                kind,
                path,
                delete_source: false,
                plain_size: picture.len() as u64,
                stored_size: sealed.len() as u64,
                header: Vec::new(),
                digests: Arc::default(),
                edits: Arc::default(),
                upload_id: None,
                part_size: 0,
                is_complete: false,
            });
        }
        let inserted = self.db.write(|t| {
            insert_upload(
                t,
                file_id,
                "new",
                &saved,
                Some(&content_id),
                Some(&file_key),
                request.local_id.as_deref(),
            )?;
            if !saved.is_location_removed {
                crate::recheck::note_checked(t, file_id)?;
            }
            blobs
                .iter()
                .try_for_each(|blob| insert_blob(t, file_id, blob, &self.base))
        });
        if inserted.is_err() {
            let _ = std::fs::remove_dir_all(&folder);
        }
        inserted?;
        Ok(Queued::Upload {
            file_id: file_id.to_string(),
            is_left_out: self.is_left_out(&saved)?,
        })
    }

    /// Whether a shared album was wanted that does not get this file.
    fn is_left_out(&self, saved: &Saved) -> Result<bool> {
        // An album that cannot be read now may be shared.
        if saved.is_location_removed {
            return Ok(false);
        }
        for album in &saved.album_ids {
            match self.album_state(*album) {
                Err(ClientError::NotFound) => {}
                Err(ClientError::Decrypt | ClientError::NewerVersion) => return Ok(true),
                state => {
                    if self.is_shared(&state?)? {
                        return Ok(true);
                    }
                }
            }
        }
        Ok(false)
    }

    /// The same content is already in the library or in the queue.
    fn join_existing(
        &self,
        content_id: &[u8; 32],
        saved: &Saved,
        request: &UploadRequest,
    ) -> Result<Option<Id>> {
        let existing = self.file_with_content(content_id)?;
        let joined = self.db.write(|t| {
            if let Some(existing) = existing {
                if let Some(local_id) = &request.local_id {
                    remember_local(t, local_id, existing)?;
                }
                let missing: Vec<Id> = saved
                    .album_ids
                    .iter()
                    .copied()
                    .filter(|album| !has_entry(t, *album, existing).unwrap_or(false))
                    .collect();
                if !missing.is_empty() {
                    join_queue(t, existing, &missing, None).and_then(|is_queued| {
                        if is_queued {
                            return Ok(());
                        }
                        let saved = Saved {
                            album_ids: missing.clone(),
                            ..saved.clone()
                        };
                        insert_upload(t, existing, "album", &saved, None, None, None)
                    })?;
                }
                return Ok(Some(existing));
            }
            let queued = db::ids(
                t,
                "SELECT file_id FROM uploads WHERE content_id = ?",
                params![content_id.as_slice()],
            )?;
            let Some(queued) = queued.first().copied() else {
                return Ok(None);
            };
            join_queue(t, queued, &saved.album_ids, request.local_id.as_deref())?;
            Ok(Some(queued))
        })?;
        if joined.is_some() && request.delete_when_done {
            let path = self.base.store(Path::new(&request.path));
            if path.is_ok_and(|path| self.is_queued_path(&path).is_ok_and(|queued| !queued)) {
                let _ = std::fs::remove_file(&request.path);
            }
        }
        Ok(joined)
    }

    fn is_queued_path(&self, stored: &str) -> Result<bool> {
        self.db.read(|c| {
            Ok(
                c.prepare_cached("SELECT 1 FROM upload_blobs WHERE path = ?")?
                    .exists([stored])?,
            )
        })
    }

    async fn scan_small_video(&self, path: &str, file_key: &Key) -> Result<Blob> {
        let path = PathBuf::from(path);
        let source = path.clone();
        let found = tokio::task::spawn_blocking(move || scan(&source, None)).await??;
        if found.removed.is_none() {
            return Err(ClientError::input("small_video_path"));
        }
        new_blob(Kind::VideoSmall, path, true, found, file_key)
    }

    /// The smaller version of a video, when it was made after the upload was queued or
    /// finished. `path` is deleted afterwards.
    pub async fn add_small_video(&self, file_id: &str, path: &str) -> Result<()> {
        let id = Id::parse(file_id)?;
        let queued: Option<(String, Option<Vec<u8>>)> = self.db.read(|c| {
            Ok(
                c.prepare_cached("SELECT mode, file_key FROM uploads WHERE file_id = ?")?
                    .query_row([id], |row| Ok((row.get(0)?, row.get(1)?)))
                    .optional()?,
            )
        })?;
        let key = match queued.as_ref().and_then(|(_, key)| key.as_deref()) {
            Some(key) => Key::from_slice(key)?,
            None => self.file_key(id, true)?,
        };
        if self.file_source(id, Kind::VideoSmall).is_ok() {
            let _ = std::fs::remove_file(path);
            return Ok(());
        }
        let blob = self.scan_small_video(path, &key).await?;
        self.db.write(|t| {
            let mode: Option<String> = t
                .prepare_cached("SELECT mode FROM uploads WHERE file_id = ?")?
                .query_row([id], |row| row.get(0))
                .optional()?;
            match mode.as_deref() {
                Some("new" | "blob") => {}
                // Its albums are kept for afterwards.
                Some(_) => {
                    t.execute(
                        "UPDATE uploads SET mode = 'blob', state = 'waiting', error = NULL,
                             file_key = ?2 WHERE file_id = ?1",
                        params![id, key.expose().as_slice()],
                    )?;
                }
                None => insert_upload(t, id, "blob", &Saved::empty(), None, Some(&key), None)?,
            }
            insert_blob(t, id, &blob, &self.base)
        })
    }

    fn staging(&self, id: Id) -> PathBuf {
        self.data_dir.join("staging").join(id.to_string())
    }

    pub fn uploads(&self) -> Result<Vec<UploadStatus>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT u.file_id, u.request, u.local_id, u.state, u.error,
                        coalesce(sum(b.sent), 0), coalesce(sum(b.stored_size), 0), u.next_at
                 FROM uploads u LEFT JOIN upload_blobs b USING (file_id)
                 GROUP BY u.file_id ORDER BY u.created_at, u.rowid",
            )?;
            let rows = statement.query_map([], |row| {
                let sent: i64 = row.get(5)?;
                let total: i64 = row.get(6)?;
                Ok(UploadStatus {
                    file_id: row.get::<_, Id>(0)?.to_string(),
                    name: serde_json::from_str::<Saved>(&row.get::<_, String>(1)?)
                        .map(|saved| saved.name)
                        .unwrap_or_default(),
                    local_id: row.get(2)?,
                    state: match row.get::<_, String>(3)?.as_str() {
                        "running" => UploadState::Running,
                        "failed" => UploadState::Failed,
                        "blocked" => UploadState::Blocked,
                        "missing" => UploadState::SourceMissing,
                        _ => UploadState::Waiting,
                    },
                    error: row.get(4)?,
                    sent_bytes: u64::try_from(sent.min(total)).unwrap_or(0),
                    total_bytes: u64::try_from(total).unwrap_or(0),
                    next_attempt_at: row.get(7)?,
                })
            })?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// The photo on the device is left alone. What the server already has expires there.
    pub fn cancel_upload(&self, file_id: &str) -> Result<()> {
        let id = Id::parse(file_id)?;
        let sources = self.db.write(|t| {
            let sources = own_sources(t, id, &self.base)?;
            t.execute("DELETE FROM uploads WHERE file_id = ?", [id])?;
            Ok(sources)
        })?;
        self.clean_up(id, &sources);
        Ok(())
    }

    /// Lets blocked and waiting uploads try again at once, for example after making room.
    pub fn retry_uploads(&self) -> Result<()> {
        self.db.write(|t| {
            t.execute(
                "UPDATE uploads SET state = 'waiting', error = NULL, next_at = NULL, attempts = 0
                 WHERE state <> 'running'",
                [],
            )?;
            Ok(())
        })
    }

    fn clean_up(&self, id: Id, sources: &[PathBuf]) {
        let _ = std::fs::remove_dir_all(self.staging(id));
        for source in sources {
            let _ = std::fs::remove_file(source);
        }
    }

    /// Ends a running `run_uploads` at once. Parts on their way are broken off and sent again later.
    pub fn stop_uploads(&self) {
        self.stop.set(true);
    }

    /// Works through the queue. Fails without connection and when the session has ended,
    /// problems of single files are only noted. With `RateLimited` the server wants no uploads
    /// from this account for the given time, further calls fail until then without asking it.
    /// A second call waits for the first. See `uploads_resume_at` for when to call again.
    pub async fn run_uploads(&self, progress: Option<Arc<dyn Progress>>) -> Result<UploadSummary> {
        let _guard = self.upload_lock.lock().await;
        self.http.check_open()?;
        self.stop.set(false);
        self.check_pause()?;
        let started_at = now_ms();
        self.db.write(|t| {
            t.execute(
                "UPDATE uploads SET state = 'waiting' WHERE state IN ('running', 'failed')",
                [],
            )?;
            t.execute(
                "DELETE FROM upload_parts WHERE handed_at < ?",
                [now_ms() - HANDED_OUT_MS],
            )?;
            Ok(())
        })?;
        let run = Run {
            done: AtomicU64::new(0),
            total: AtomicU64::new(0),
            progress,
            unavailable: AtomicU32::new(0),
        };
        let mut summary = UploadSummary::default();
        let mut tried = HashSet::new();
        // Files that are added meanwhile are taken along.
        loop {
            let waiting: Vec<Id> = self
                .due_uploads()?
                .into_iter()
                .filter(|id| tried.insert(*id))
                .collect();
            self.check_pause()?;
            if waiting.is_empty() || self.stop.is_set() {
                break;
            }
            let bytes: i64 = self.db.read(|c| {
                Ok(c.query_row(
                    "SELECT coalesce(sum(stored_size - sent), 0) FROM upload_blobs",
                    [],
                    |row| row.get(0),
                )?)
            })?;
            let done = run.done.load(Ordering::Relaxed);
            run.total
                .store(done + u64::try_from(bytes).unwrap_or(0), Ordering::Relaxed);
            let run = &run;
            let results = stream::iter(waiting)
                .map(|id| async move { self.run_one(id, run).await })
                .buffer_unordered(PARALLEL_FILES);
            futures_util::pin_mut!(results);
            while let Some(result) = results.next().await {
                if result?.is_some_and(|outcome| matches!(outcome, Outcome::Finished)) {
                    summary.finished += 1;
                }
            }
        }
        if !self.stop.is_set() && self.check_pause().is_ok() {
            // Nobody waits for this. The next run continues.
            let _ = self.tidy_edits().await;
            let _ = self.check_locations_again().await;
        }
        self.db.read(|c| {
            let count = |state: &str| -> Result<u32> {
                Ok(
                    c.prepare_cached("SELECT count(*) FROM uploads WHERE state = ?")?
                        .query_row([state], |row| row.get(0))?,
                )
            };
            summary.failed = count("failed")?;
            summary.blocked = count("blocked")? + count("missing")?;
            summary.waiting = count("waiting")? + count("held")?;
            summary.full_album_ids = db::ids(
                c,
                "SELECT album_id FROM full_albums WHERE noted_at >= ?",
                [started_at],
            )?
            .iter()
            .map(Id::to_string)
            .collect();
            Ok(())
        })?;
        Ok(summary)
    }

    /// An error means that the rest of the queue would fail the same way.
    async fn run_one(&self, id: Id, run: &Run) -> Result<Option<Outcome>> {
        if self.stop.is_set() || self.check_pause().is_err() {
            return Ok(None);
        }
        self.set_state(id, "running", None)?;
        let mut result = self.upload_file(id, run).await;
        if matches!(result, Err(ClientError::File { .. })) {
            match self.lost_source(id)? {
                Some(Kind::Original) => {
                    self.set_state(id, "missing", Some("source_missing"))?;
                    return Ok(None);
                }
                Some(Kind::VideoSmall) => {
                    self.drop_small_video(id)?;
                    result = self.upload_file(id, run).await;
                }
                Some(_) => {
                    self.set_state(id, "blocked", Some("picture_missing"))?;
                    return Ok(None);
                }
                None => {}
            }
        }
        let error = match result {
            Ok(Outcome::Waiting) => {
                self.set_state(id, "waiting", None)?;
                return Ok(Some(Outcome::Waiting));
            }
            Ok(Outcome::Held) => return Ok(Some(Outcome::Held)),
            Ok(Outcome::Finished) => {
                run.unavailable.store(0, Ordering::Relaxed);
                return Ok(Some(Outcome::Finished));
            }
            Err(error) => error,
        };
        if self.postpone(id, &error)? {
            let is_down = !matches!(error, ClientError::RateLimited { .. })
                && run.unavailable.fetch_add(1, Ordering::Relaxed) + 1 >= MAX_UNAVAILABLE;
            return if is_down { Err(error) } else { Ok(None) };
        }
        let (state, ends_run) = match &error {
            ClientError::Network { .. } | ClientError::Unauthorized | ClientError::Closed => {
                ("waiting", true)
            }
            ClientError::Server { code } if code == "internal" => ("failed", false),
            ClientError::Conflict | ClientError::NotFound => ("failed", false),
            // Such as a file that is locked together with the device.
            ClientError::File { .. } => ("failed", false),
            ClientError::QuotaExceeded => ("blocked", true),
            _ => ("blocked", false),
        };
        self.set_state(id, state, Some(error_name(&error)))?;
        if ends_run { Err(error) } else { Ok(None) }
    }

    /// Lets a file wait after a problem that passes, or everything if it is about the account.
    fn postpone(&self, id: Id, error: &ClientError) -> Result<bool> {
        let is_internal = matches!(error, ClientError::Server { code } if code == "internal");
        if !error.is_temporary() || error.is_offline() || is_internal {
            return Ok(false);
        }
        if self.stop.is_set() {
            self.set_state(id, "waiting", None)?;
        } else if let ClientError::RateLimited {
            retry_after_secs, ..
        } = error
            && error.is_for_everything()
        {
            self.pause_uploads(*retry_after_secs)?;
            self.set_state(id, "waiting", Some(error_name(error)))?;
        } else {
            self.defer_upload(id, error, error_name(error))?;
        }
        Ok(true)
    }

    /// Which source is really gone. Files that only cannot be read right now do not count.
    fn lost_source(&self, id: Id) -> Result<Option<Kind>> {
        let blobs = self.db.read(|c| load_blobs(c, id, &self.base))?;
        Ok(blobs
            .iter()
            .filter(|blob| !blob.is_complete)
            .find(|blob| matches!(blob.path.try_exists(), Ok(false)))
            .map(|blob| blob.kind))
    }

    /// A video is complete without its smaller version, which can be added again later.
    fn drop_small_video(&self, id: Id) -> Result<()> {
        self.db.write(|t| {
            t.execute(
                "DELETE FROM upload_blobs WHERE file_id = ? AND kind = ?",
                params![id, Kind::VideoSmall.name()],
            )?;
            Ok(())
        })
    }

    /// Provides the original again after `SourceMissing`, for example by a new export. It
    /// has to be exactly the same file, otherwise this fails with `SourceChanged`. The file
    /// keeps its id and what was already sent.
    pub async fn replace_upload_source(
        &self,
        file_id: &str,
        path: &str,
        delete_when_done: bool,
    ) -> Result<()> {
        let id = Id::parse(file_id)?;
        let content_id = self
            .db
            .read(|c| load_item(c, id))?
            .and_then(|item| item.content_id)
            .ok_or(ClientError::NotFound)?;
        let path = PathBuf::from(path);
        let key = self.keys.content.clone();
        let found = {
            let path = path.clone();
            tokio::task::spawn_blocking(move || scan(&path, Some(&key))).await??
        };
        if found.content_id.map(Vec::from) != Some(content_id) {
            return Err(ClientError::SourceChanged);
        }
        let stored = self.base.store(&path)?;
        let before = self.db.write(|t| {
            let kind = Kind::Original.name();
            let before: (String, bool) = t
                .query_row(
                    "SELECT path, delete_source FROM upload_blobs WHERE file_id = ? AND kind = ?",
                    params![id, kind],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()?
                .ok_or(ClientError::NotFound)?;
            t.execute(
                "UPDATE upload_blobs SET path = ?3, delete_source = ?4
                 WHERE file_id = ?1 AND kind = ?2",
                params![id, kind, stored, delete_when_done],
            )?;
            t.execute(
                "UPDATE uploads SET state = 'waiting', error = NULL
                 WHERE file_id = ? AND (state = 'missing' OR error = 'source_changed')",
                [id],
            )?;
            Ok(before)
        })?;
        let (old, was_own) = before;
        if was_own && old != stored && !self.is_queued_path(&old)? {
            let _ = std::fs::remove_file(self.base.resolve(&old)?);
        }
        Ok(())
    }

    fn set_state(&self, id: Id, state: &str, error: Option<&str>) -> Result<()> {
        self.db.write(|t| {
            t.prepare_cached(
                "UPDATE uploads SET state = ?, error = ?, next_at = NULL WHERE file_id = ?",
            )?
            .execute(params![state, error, id])?;
            Ok(())
        })
    }

    async fn upload_file(&self, id: Id, run: &Run) -> Result<Outcome> {
        // The second round is for uploads that the server has given up after a week, and for
        // albums that are left when the file is done.
        for round in 0..3 {
            let Some(item) = self.db.read(|c| load_item(c, id))? else {
                return Ok(Outcome::Waiting);
            };
            if item.mode == "album" {
                return self.finish_albums(&item).await;
            }
            let blobs = self.db.read(|c| load_blobs(c, id, &self.base))?;
            for blob in blobs {
                match self.upload_blob(&item, blob, run).await {
                    Ok(Outcome::Finished) => {}
                    other => return other,
                }
            }
            let result = if item.mode == "blob" {
                self.finish_blob(&item).await
            } else {
                self.finish_new(&item).await
            };
            let rest = self.db.read(|c| load_item(c, id))?;
            match result {
                Ok(Outcome::Finished) if rest.as_ref().is_some_and(|rest| rest.mode == "album") => {
                    continue;
                }
                Err(ClientError::NotFound) if round == 0 => self.db.write(|t| {
                    t.execute(
                        "UPDATE upload_blobs SET upload_id = NULL, complete = 0, sent = 0
                         WHERE file_id = ?",
                        [id],
                    )?;
                    t.execute("DELETE FROM upload_parts WHERE file_id = ?", [id])?;
                    Ok(())
                })?,
                other => return other,
            }
        }
        Err(ClientError::NotFound)
    }

    /// Makes sure that the server expects this blob, and returns which parts it lacks.
    async fn missing_parts(&self, id: Id, blob: &mut Blob) -> Result<Vec<u64>> {
        if let Some(upload_id) = blob.upload_id {
            let path = format!("/v1/uploads/{upload_id}");
            let state = self
                .repeat(Repeat::Safe, || self.http.get::<wire::UploadState>(&path))
                .await;
            match state {
                Ok(state) => {
                    if state.size != blob.stored_size || state.part_size != blob.part_size {
                        return Err(ClientError::invalid("upload"));
                    }
                    let there: HashSet<u64> = state.parts.into_iter().collect();
                    let missing: Vec<u64> = (0..part_count(blob))
                        .filter(|n| !there.contains(n))
                        .collect();
                    let open: u64 = missing.iter().map(|n| part_len(blob, *n)).sum();
                    self.db.write(|t| {
                        set_sent(t, id, blob.kind, blob.stored_size.saturating_sub(open))
                    })?;
                    return Ok(missing);
                }
                Err(ClientError::NotFound) => {}
                Err(error) => return Err(error),
            }
        }
        // A second one would take up storage until it expires.
        let body = json!({"size": blob.stored_size});
        let start: wire::UploadStart = self
            .repeat(Repeat::OnlyIfRefused, || {
                self.http.send(Method::POST, "/v1/uploads", &body)
            })
            .await?;
        if !(64 * 1024..=16 << 20).contains(&start.part_size) {
            return Err(ClientError::invalid("part_size"));
        }
        blob.upload_id = Some(start.upload_id);
        blob.part_size = start.part_size;
        self.db.write(|t| {
            t.execute(
                "DELETE FROM upload_parts WHERE file_id = ? AND kind = ?",
                params![id, blob.kind.name()],
            )?;
            t.execute(
                "UPDATE upload_blobs SET upload_id = ?3, part_size = ?4, sent = 0, complete = 0
                 WHERE file_id = ?1 AND kind = ?2",
                params![
                    id,
                    blob.kind.name(),
                    start.upload_id,
                    i64::try_from(start.part_size).unwrap_or(0)
                ],
            )?;
            Ok(())
        })?;
        Ok((0..part_count(blob)).collect())
    }

    async fn upload_blob(&self, item: &Item, mut blob: Blob, run: &Run) -> Result<Outcome> {
        if blob.is_complete {
            return Ok(Outcome::Finished);
        }
        let id = item.file_id;
        let missing = self.missing_parts(id, &mut blob).await?;
        let handed: HashSet<i64> = self.db.read(|c| {
            let mut statement =
                c.prepare_cached("SELECT n FROM upload_parts WHERE file_id = ? AND kind = ?")?;
            let rows = statement.query_map(params![id, blob.kind.name()], |row| row.get(0))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        let is_handed = |n: &u64| i64::try_from(*n).is_ok_and(|n| handed.contains(&n));
        let (elsewhere, here): (Vec<u64>, Vec<u64>) = missing.into_iter().partition(is_handed);
        let blob = &blob;
        let is_stopped = stream::iter(here.into_iter().map(Ok))
            .map_ok(|n| self.send_part(item, blob, n, run))
            .try_buffer_unordered(PARALLEL_PARTS)
            .try_fold(false, |stopped, sent| async move { Ok(stopped || !sent) })
            .await?;
        if is_stopped || !elsewhere.is_empty() {
            return Ok(Outcome::Waiting);
        }
        self.complete(id, blob).await?;
        Ok(Outcome::Finished)
    }

    async fn complete(&self, id: Id, blob: &Blob) -> Result<()> {
        let upload_id = blob.upload_id.ok_or(ClientError::NotFound)?;
        let path = format!("/v1/uploads/{upload_id}/complete");
        self.repeat(Repeat::Safe, || async {
            let request = self.http.slow_request(Method::POST, &path);
            self.http.checked(request).await.map(|_| ())
        })
        .await?;
        self.db.write(|t| {
            t.execute(
                "UPDATE upload_blobs SET complete = 1, sent = stored_size
                 WHERE file_id = ? AND kind = ? AND upload_id = ?",
                params![id, blob.kind.name(), upload_id],
            )?;
            Ok(())
        })
    }

    /// Returns `false` if the run was stopped.
    async fn send_part(&self, item: &Item, blob: &Blob, n: u64, run: &Run) -> Result<bool> {
        // While it waits for another attempt, a part takes neither memory nor a slot.
        let sent = self
            .repeat(Repeat::Safe, || self.send_part_once(item, blob, n))
            .await?;
        let Some(size) = sent else {
            return Ok(false);
        };
        self.db
            .write(|t| add_sent(t, item.file_id, blob.kind, size))?;
        run.add(size);
        Ok(true)
    }

    async fn send_part_once(&self, item: &Item, blob: &Blob, n: u64) -> Result<Option<u64>> {
        let _slot = self
            .part_slots
            .acquire()
            .await
            .map_err(|_| ClientError::Conflict)?;
        if self.stop.is_set() {
            return Ok(None);
        }
        self.check_pause()?;
        let upload_id = blob.upload_id.ok_or(ClientError::NotFound)?;
        let (part, hash) = {
            let (blob, key) = (blob.clone(), item.file_key.clone());
            let key = key.ok_or(ClientError::Decrypt)?;
            tokio::task::spawn_blocking(move || {
                let part = make_part(&blob, &key, n)?;
                let hash = hex::encode(Sha256::digest(&part));
                Ok::<_, ClientError>((part, hash))
            })
            .await??
        };
        let size = part.len() as u64;
        let request = self
            .http
            .slow_request(Method::PUT, &format!("/v1/uploads/{upload_id}/parts/{n}"))
            .header("X-Content-SHA256", hash)
            .header("Content-Type", "application/octet-stream")
            .body(part);
        // A phone gives only seconds after the app was left, less than some parts need. What
        // arrived of this one does not count, so the next run sends it again.
        match select(pin!(self.http.checked(request)), pin!(self.stop.stopped())).await {
            Either::Left((answer, _)) => answer.map(|_| Some(size)),
            Either::Right(_) => Ok(None),
        }
    }

    async fn finish_albums(&self, item: &Item) -> Result<Outcome> {
        let id = item.file_id;
        let mut held = Vec::new();
        for album in &item.saved.album_ids {
            let added = self
                .repeat(Repeat::Safe, || self.add_files(*album, vec![id], true))
                .await;
            match added {
                // The album is gone or cannot be changed anymore. The photo is safe.
                Err(ClientError::NotFound | ClientError::Forbidden) => {}
                // Noted for the person. It would be just as full the next time.
                Err(ClientError::AlbumFull { .. }) => {}
                Err(ClientError::AlbumOnHold { .. }) => held.push(*album),
                other => other?,
            }
        }
        self.db.write(|t| {
            let Some(mut current) = load_item(t, id)? else {
                return Ok(Outcome::Finished);
            };
            // More may have been asked for in the meantime.
            let is_done = |album: &Id| item.saved.album_ids.contains(album);
            current.saved.album_ids.retain(|album| !is_done(album));
            let has_more = !current.saved.album_ids.is_empty();
            current.saved.album_ids.append(&mut held);
            if current.saved.album_ids.is_empty() {
                t.execute("DELETE FROM uploads WHERE file_id = ?", [id])?;
                return Ok(Outcome::Finished);
            }
            let request =
                serde_json::to_string(&current.saved).map_err(|_| ClientError::input("request"))?;
            let (state, error) = if has_more {
                ("waiting", None)
            } else {
                ("held", Some(ON_HOLD))
            };
            t.execute(
                "UPDATE uploads SET request = ?2, state = ?3, error = ?4, next_at = NULL
                 WHERE file_id = ?1",
                params![id, request, state, error],
            )?;
            Ok(Outcome::Held)
        })
    }

    /// Notes the wish. `finish_held` carries it out.
    pub(crate) fn add_later(&self, album: Id, files: &[Id]) -> Result<()> {
        self.db.write(|t| {
            for file in files {
                if join_queue(t, *file, &[album], None)? {
                    continue;
                }
                let name: Option<String> = t
                    .prepare_cached(
                        "SELECT json_extract(meta, '$.name') FROM file_data WHERE id = ?",
                    )?
                    .query_row([file], |row| row.get(0))
                    .optional()?
                    .flatten();
                let saved = Saved {
                    name: name.unwrap_or_default(),
                    album_ids: vec![album],
                    ..Saved::empty()
                };
                insert_upload(t, *file, "album", &saved, None, None, None)?;
                t.execute(
                    "UPDATE uploads SET state = 'held', error = ? WHERE file_id = ?",
                    params![ON_HOLD, file],
                )?;
            }
            Ok(())
        })
    }

    /// Adds photos to albums whose hold is over. A running upload does that itself.
    pub(crate) async fn finish_held(&self) -> Result<()> {
        let held = self.db.read(|c| {
            db::ids(
                c,
                "SELECT file_id FROM uploads WHERE state = 'held'
                     OR (mode = 'album' AND state = 'waiting' AND next_at IS NULL)",
                [],
            )
        })?;
        let mut released = Vec::new();
        let mut known = HashMap::new();
        for id in held {
            let Some(item) = self.db.read(|c| load_item(c, id))? else {
                continue;
            };
            for album in item.saved.album_ids {
                let is_on_hold = match known.get(&album) {
                    Some(known) => *known,
                    None => {
                        let state = self.ready_album(album);
                        let is_on_hold = matches!(state, Err(ClientError::AlbumOnHold { .. }));
                        known.insert(album, is_on_hold);
                        is_on_hold
                    }
                };
                if !is_on_hold {
                    released.push(id);
                    break;
                }
            }
        }
        if released.is_empty() {
            return Ok(());
        }
        self.db.write(|t| {
            for id in &released {
                t.prepare_cached(
                    "UPDATE uploads SET state = 'waiting', error = NULL WHERE file_id = ?",
                )?
                .execute([id])?;
            }
            Ok(())
        })?;
        let Ok(_guard) = self.upload_lock.try_lock() else {
            return Ok(());
        };
        if self.check_pause().is_err() {
            return Ok(());
        }
        self.http.check_open()?;
        self.stop.set(false);
        let run = Run {
            done: AtomicU64::new(0),
            total: AtomicU64::new(0),
            progress: None,
            unavailable: AtomicU32::new(0),
        };
        for id in released {
            // What went wrong is noted with the upload, and the next run tries again.
            if self.run_one(id, &run).await.is_err() {
                break;
            }
        }
        Ok(())
    }

    async fn finish_blob(&self, item: &Item) -> Result<Outcome> {
        let id = item.file_id;
        for blob in self.db.read(|c| load_blobs(c, id, &self.base))? {
            // The length first: readers refuse a blob whose length nobody has signed.
            let note_size = |_: &Self, document: &mut Document| {
                let mut sizes = match document.get("blobs") {
                    Some(Value::Object(sizes)) => sizes.clone(),
                    _ => return Err(ClientError::invalid("metadata blobs")),
                };
                sizes.insert(blob.kind.name().to_owned(), blob.plain_size.into());
                document.set("blobs", sizes);
                Ok(())
            };
            // Based on a revision: what arrives twice is noticed and merged.
            self.repeat(Repeat::Safe, || self.change_file(id, note_size))
                .await?;
            let path = format!("/v1/files/{id}/blobs/{}", blob.kind.name());
            let body = json!({"upload_id": blob.upload_id});
            let file: wire::FileChange = self
                .repeat(Repeat::Safe, || self.http.send(Method::PUT, &path, &body))
                .await?;
            self.keep_file(id, file)?;
            self.db.write(|t| {
                t.execute(
                    "DELETE FROM upload_blobs WHERE file_id = ? AND kind = ?",
                    params![id, blob.kind.name()],
                )?;
                Ok(())
            })?;
            if blob.delete_source {
                let _ = std::fs::remove_file(&blob.path);
            }
        }
        self.db.write(|t| {
            let has_more = t
                .prepare_cached("SELECT 1 FROM upload_blobs WHERE file_id = ?")?
                .exists([id])?;
            let current = load_item(t, id)?.filter(|_| !has_more);
            match current.map(|item| item.saved.album_ids.is_empty()) {
                Some(true) => t.execute("DELETE FROM uploads WHERE file_id = ?", [id])?,
                Some(false) => t.execute(
                    "UPDATE uploads SET mode = 'album', file_key = NULL WHERE file_id = ?",
                    [id],
                )?,
                None => 0,
            };
            Ok(())
        })?;
        self.clean_up(id, &[]);
        Ok(Outcome::Finished)
    }

    /// The server's answer to an own write, checked like any other change.
    fn keep_file(&self, id: Id, file: wire::FileChange) -> Result<()> {
        if file.id != id || file.deleted || file.owner_id != Some(self.account) {
            return Err(ClientError::invalid("file"));
        }
        self.db.write(|t| self.apply_file(t, file).map(|_| ()))
    }

    fn seal_document(
        &self,
        id: Id,
        key: &Key,
        saved: &Saved,
        content_id: &[u8],
        blobs: &[Blob],
    ) -> Result<crate::encoding::SealedMetadata> {
        let mut document = saved.document();
        let sizes: serde_json::Map<String, Value> = blobs
            .iter()
            .map(|blob| (blob.kind.name().to_owned(), blob.plain_size.into()))
            .collect();
        document.set("blobs", sizes);
        let private = saved.private(content_id);
        document.set("private", self.seal_private(id, &private)?);
        let sealed = seal_file_meta(id, key, &document)?;
        // Room for a caption and a small video later. With an edit `check_room` has seen to it.
        if saved.edit.is_none() && sealed.0.len() > 42 * 1024 {
            return Err(ClientError::input("size"));
        }
        Ok(sealed)
    }

    fn check_queued_edit(&self, id: Id, key: &Key, saved: &Saved, content: &[u8]) -> Result<()> {
        let mut document = saved.document();
        let private = saved.private(content);
        document.set("private", self.seal_private(id, &private)?);
        self.check_room(id, key, &document)
    }

    /// Changes what is sent with an upload, if this file is one.
    pub(crate) fn set_queued_edit(
        &self,
        t: &Transaction<'_>,
        id: Id,
        edit: Option<&Edit>,
    ) -> Result<bool> {
        let Some(mut item) = load_item(t, id)?.filter(|item| item.mode == "new") else {
            return Ok(false);
        };
        item.saved.edit = edit.cloned();
        if let (Some(_), Some(key), Some(content)) = (edit, &item.file_key, &item.content_id) {
            self.check_queued_edit(id, key, &item.saved, content)?;
        }
        let request =
            serde_json::to_string(&item.saved).map_err(|_| ClientError::input("request"))?;
        t.execute(
            "UPDATE uploads SET request = ? WHERE file_id = ?",
            params![request, id],
        )?;
        Ok(true)
    }

    /// Albums of the request that still accept photos, and those that are on hold. The photo
    /// does not wait for them.
    fn entries(&self, item: &Item, key: &Key) -> Result<(Vec<wire::Entry>, Vec<Id>)> {
        let (mut entries, mut held) = (Vec::new(), Vec::new());
        for id in &item.saved.album_ids {
            let state = match self.ready_album(*id) {
                Err(ClientError::NotFound) => continue,
                Err(ClientError::AlbumOnHold { .. }) => {
                    held.push(*id);
                    continue;
                }
                other => other?,
            };
            if state.role == AlbumRole::Viewer {
                continue;
            }
            if !item.saved.is_location_removed && self.is_shared(&state)? {
                continue;
            }
            entries.push(wire::Entry {
                album_id: *id,
                key_revision: state.key_revision,
                sealed_file_key: seal_entry(*id, &state.key, item.file_id, key)?,
            });
        }
        Ok((entries, held))
    }

    async fn finish_new(&self, item: &Item) -> Result<Outcome> {
        let id = item.file_id;
        let key = item.file_key.as_ref().ok_or(ClientError::Decrypt)?;
        for _ in 0..MAX_ROUNDS {
            // Read again: it may have been cancelled, or more albums were asked for.
            let Some(item) = self.db.read(|c| load_item(c, id))? else {
                return Ok(Outcome::Waiting);
            };
            let blobs: Vec<Blob> = self
                .db
                .read(|c| load_blobs(c, id, &self.base))?
                .into_iter()
                .filter(|blob| blob.is_complete)
                .collect();
            let content_id = item.content_id.clone().ok_or(ClientError::Decrypt)?;
            let (album_entries, held) = self.entries(&item, key)?;
            let body = wire::NewFile {
                content_id: Bytes(content_id.clone()),
                sealed_key: self.seal_file_key(id, key)?,
                sealed_metadata: self.seal_document(id, key, &item.saved, &content_id, &blobs)?,
                blobs: blobs
                    .iter()
                    .filter_map(|blob| {
                        Some(wire::BlobRef {
                            kind: blob.kind,
                            upload_id: blob.upload_id?,
                        })
                    })
                    .collect(),
                album_entries,
            };
            let path = format!("/v1/files/{id}");
            let answer = self
                .repeat(Repeat::Safe, || {
                    self.http
                        .send_or_conflict::<wire::SavedFile>(Method::PUT, &path, &body)
                })
                .await;
            let file = match answer {
                // Either an album or an upload has disappeared.
                Err(ClientError::NotFound) => {
                    let before = body.album_entries.len();
                    self.refresh_locked().await?;
                    if self.entries(&item, key)?.0.len() < before {
                        continue;
                    }
                    return Err(ClientError::NotFound);
                }
                other => other?,
            };
            match file {
                Ok(saved) => {
                    self.keep_file(id, saved.file)?;
                    self.after_new(&item, &body, &blobs, &held, &saved.full_albums)?;
                    return Ok(Outcome::Finished);
                }
                Err(conflict) => {
                    self.refresh_locked().await?;
                    // The server's word is not enough: the file has to be readable here and
                    // to have this content. Only then the copy on the device counts as saved.
                    let same = self.file_with_content(&content_id)?;
                    if let Some(existing) = same {
                        self.switch_to_existing(&item, existing)?;
                        if let Some(item) = self.db.read(|c| load_item(c, existing))? {
                            return self.finish_albums(&item).await;
                        }
                        return Ok(Outcome::Finished);
                    }
                    if conflict.existing_file_id.is_some() {
                        return Err(ClientError::invalid("existing_file_id"));
                    }
                }
            }
        }
        Err(ClientError::Conflict)
    }

    async fn refresh_locked(&self) -> Result<()> {
        self.repeat(Repeat::Safe, || async {
            let _guard = self.sync_lock.lock().await;
            self.refresh().await
        })
        .await
    }

    fn after_new(
        &self,
        item: &Item,
        body: &wire::NewFile,
        sent: &[Blob],
        held: &[Id],
        full: &[Id],
    ) -> Result<()> {
        let id = item.file_id;
        let is_done = self.db.write(|t| {
            for entry in &body.album_entries {
                if full.contains(&entry.album_id) {
                    crate::albums::note_full(t, entry.album_id)?;
                    continue;
                }
                store_entry(
                    t,
                    entry.album_id,
                    entry.key_revision,
                    id,
                    &entry.sealed_file_key.0,
                )?;
            }
            // Asked for by a duplicate while the request was running.
            let current = load_item(t, id)?;
            let current = current.as_ref().map_or(&item.saved, |item| &item.saved);
            // Changed while the request was running, or while its answer was lost.
            if self.stored_edit(t, id)? != current.edit {
                saved_edit::note_late(t, id, current.edit.as_ref())?;
            }
            for local_id in item.local_id.iter().chain(&current.more_local_ids) {
                remember_local(t, local_id, id)?;
            }
            for blob in sent {
                t.execute(
                    "DELETE FROM upload_blobs WHERE file_id = ? AND kind = ?",
                    params![id, blob.kind.name()],
                )?;
            }
            let rest: i64 = t.query_row(
                "SELECT count(*) FROM upload_blobs WHERE file_id = ?",
                [id],
                |row| row.get(0),
            )?;
            let late: Vec<Id> = current
                .album_ids
                .iter()
                .copied()
                .filter(|album| !item.saved.album_ids.contains(album) || held.contains(album))
                .collect();
            let saved = Saved {
                album_ids: late,
                edit: None,
                ..current.clone()
            };
            if rest > 0 {
                let request =
                    serde_json::to_string(&saved).map_err(|_| ClientError::input("request"))?;
                t.execute(
                    "UPDATE uploads SET mode = 'blob', state = 'waiting', content_id = NULL,
                         local_id = NULL, request = ?2 WHERE file_id = ?1",
                    params![id, request],
                )?;
                return Ok(false);
            }
            t.execute("DELETE FROM uploads WHERE file_id = ?", [id])?;
            if !saved.album_ids.is_empty() {
                insert_upload(t, id, "album", &saved, None, None, None)?;
            }
            Ok(true)
        })?;
        let sources: Vec<PathBuf> = sent
            .iter()
            .filter(|blob| blob.delete_source)
            .map(|blob| blob.path.clone())
            .collect();
        if is_done {
            self.clean_up(id, &sources);
        } else {
            for source in sources {
                let _ = std::fs::remove_file(source);
            }
        }
        Ok(())
    }

    /// Another device was faster with the same photo.
    fn switch_to_existing(&self, item: &Item, existing: Id) -> Result<()> {
        let sources = self.db.write(|t| {
            let sources = own_sources(t, item.file_id, &self.base)?;
            let edit = load_item(t, item.file_id)?.and_then(|item| item.saved.edit);
            t.execute("DELETE FROM uploads WHERE file_id = ?", [item.file_id])?;
            for local_id in item.local_id.iter().chain(&item.saved.more_local_ids) {
                remember_local(t, local_id, existing)?;
            }
            if edit
                .as_ref()
                .is_some_and(|edit| edit.original != Some(existing))
                && self.stored_edit(t, existing)?.is_none()
            {
                saved_edit::note_late(t, existing, edit.as_ref())?;
            }
            let is_queued = join_queue(t, existing, &item.saved.album_ids, None)?;
            if !item.saved.album_ids.is_empty() && !is_queued {
                insert_upload(t, existing, "album", &item.saved, None, None, None)?;
            }
            Ok(sources)
        })?;
        self.clean_up(item.file_id, &sources);
        Ok(())
    }

    /// Encrypted parts for the operating system to send, at least one if anything is left
    /// and otherwise at most `max_bytes`. They are files on this device until they are
    /// reported. Needs a connection.
    pub async fn take_background_parts(&self, max_bytes: u64) -> Result<Vec<BackgroundPart>> {
        let _guard = self.upload_lock.lock().await;
        self.http.check_open()?;
        self.stop.set(false);
        self.check_pause()?;
        let authorization = self.http.authorization().ok_or(ClientError::Unauthorized)?;
        let waiting = self.due_uploads()?;
        let (mut parts, mut size) = (Vec::new(), 0);
        'files: for id in waiting {
            let Some(item) = self.db.read(|c| load_item(c, id))? else {
                continue;
            };
            let blobs = self.db.read(|c| load_blobs(c, id, &self.base))?;
            for mut blob in blobs.into_iter().filter(|blob| !blob.is_complete) {
                let missing = match self.missing_parts(id, &mut blob).await {
                    Err(error) => {
                        if self.postpone(id, &error)? && !error.is_for_everything() {
                            continue 'files;
                        }
                        return if parts.is_empty() {
                            Err(error)
                        } else {
                            Ok(parts)
                        };
                    }
                    Ok(missing) => missing,
                };
                for n in missing {
                    if !parts.is_empty() && size + part_len(&blob, n) > max_bytes {
                        return Ok(parts);
                    }
                    let part = match self.prepare_part(&item, &blob, n, &authorization).await {
                        Err(ClientError::SourceChanged) => {
                            self.set_state(id, "blocked", Some("source_changed"))?;
                            continue 'files;
                        }
                        Err(error @ ClientError::File { .. }) => {
                            match self.lost_source(id)? {
                                Some(Kind::Original) => {
                                    self.set_state(id, "missing", Some("source_missing"))?;
                                }
                                Some(Kind::VideoSmall) => {
                                    self.drop_small_video(id)?;
                                    break;
                                }
                                Some(_) => {
                                    self.set_state(id, "blocked", Some("picture_missing"))?;
                                }
                                // Otherwise the parts so far would never be handed out.
                                None if parts.is_empty() => return Err(error),
                                None => return Ok(parts),
                            }
                            continue 'files;
                        }
                        other => other?,
                    };
                    if let Some(part) = part {
                        size += part.size;
                        parts.push(part);
                    }
                }
            }
        }
        Ok(parts)
    }

    /// `None` if this part is already on its way.
    async fn prepare_part(
        &self,
        item: &Item,
        blob: &Blob,
        n: u64,
        authorization: &str,
    ) -> Result<Option<BackgroundPart>> {
        let id = item.file_id;
        let number = i64::try_from(n).map_err(|_| ClientError::input("size"))?;
        let is_handed = self.db.read(|c| {
            Ok(c.prepare_cached(
                "SELECT 1 FROM upload_parts WHERE file_id = ? AND kind = ? AND n = ?
                     AND handed_at >= ?",
            )?
            .exists(params![
                id,
                blob.kind.name(),
                number,
                now_ms() - HANDED_OUT_MS
            ])?)
        })?;
        if is_handed {
            return Ok(None);
        }
        let upload_id = blob.upload_id.ok_or(ClientError::NotFound)?;
        let part_id = Id::random()?;
        let folder = self.staging(id);
        let path = folder.join(format!("part-{part_id}"));
        let hash = {
            let (blob, path) = (blob.clone(), path.clone());
            let key = item.file_key.clone().ok_or(ClientError::Decrypt)?;
            tokio::task::spawn_blocking(move || {
                std::fs::create_dir_all(&folder)?;
                let part = make_part(&blob, &key, n)?;
                std::fs::write(&path, &part)?;
                Ok::<_, ClientError>(hex::encode(Sha256::digest(&part)))
            })
            .await??
        };
        self.db.write(|t| {
            t.execute(
                "INSERT OR REPLACE INTO upload_parts (part_id, file_id, kind, n, handed_at)
                 VALUES (?, ?, ?, ?, ?)",
                params![part_id, id, blob.kind.name(), number, now_ms()],
            )?;
            Ok(())
        })?;
        let header = |name: &str, value: &str| Header {
            name: name.to_owned(),
            value: value.to_owned(),
        };
        Ok(Some(BackgroundPart {
            part_id: part_id.to_string(),
            file_id: id.to_string(),
            method: "PUT".to_owned(),
            url: self
                .http
                .server()
                .join(&format!("/v1/uploads/{upload_id}/parts/{n}")),
            headers: vec![
                header("Authorization", authorization),
                header("X-Content-SHA256", &hash),
                header("Content-Type", "application/octet-stream"),
            ],
            path: path.to_string_lossy().into_owned(),
            size: part_len(blob, n),
        }))
    }

    /// `succeeded` means that the server answered with a status from 200 to 299. Afterwards
    /// `run_uploads` sends what is still missing and finishes the file.
    pub fn report_background_part(&self, part_id: &str, succeeded: bool) -> Result<()> {
        let part = Id::parse(part_id)?;
        let row: Option<(Id, String, i64)> = self.db.write(|t| {
            let row = t
                .prepare_cached("SELECT file_id, kind, n FROM upload_parts WHERE part_id = ?")?
                .query_row([part], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
                .optional()?;
            t.execute("DELETE FROM upload_parts WHERE part_id = ?", [part])?;
            Ok(row)
        })?;
        // Not known: the upload was finished or cancelled in the meantime.
        let Some((id, kind, n)) = row else {
            return Ok(());
        };
        let _ = std::fs::remove_file(self.staging(id).join(format!("part-{part}")));
        if succeeded {
            let blob = self
                .db
                .read(|c| load_blobs(c, id, &self.base))?
                .into_iter()
                .find(|blob| blob.kind.name() == kind);
            if let (Some(blob), Ok(n)) = (blob, u64::try_from(n)) {
                self.db
                    .write(|t| add_sent(t, id, blob.kind, part_len(&blob, n)))?;
            }
        }
        Ok(())
    }

    /// Takes all parts back, after the app has cancelled the requests of the system.
    pub fn recall_background_parts(&self) -> Result<()> {
        let parts: Vec<(Id, Id)> = self.db.write(|t| {
            let parts = t
                .prepare_cached("SELECT file_id, part_id FROM upload_parts")?
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?;
            t.execute("DELETE FROM upload_parts", [])?;
            Ok(parts)
        })?;
        for (id, part) in parts {
            let _ = std::fs::remove_file(self.staging(id).join(format!("part-{part}")));
        }
        Ok(())
    }

    /// For showing a photo that is still in the queue.
    pub fn queued_picture(&self, file_id: &str, kind: MediaKind) -> Result<Option<Vec<u8>>> {
        let (id, kind) = (Id::parse(file_id)?, Kind::from(kind));
        let Some(item) = self.db.read(|c| load_item(c, id))? else {
            return Ok(None);
        };
        let blob = self
            .db
            .read(|c| load_blobs(c, id, &self.base))?
            .into_iter()
            .find(|blob| blob.kind == kind && blob.digests.is_empty());
        let (Some(blob), Some(key)) = (blob, item.file_key) else {
            return Ok(None);
        };
        let stored = std::fs::read(&blob.path)?;
        let plain = photo_core::decrypt(&key, App::Photos, kind.stream(), &stored)?;
        Ok(Some(plain.to_vec()))
    }
}

impl Saved {
    fn empty() -> Self {
        Self {
            name: String::new(),
            mime: String::new(),
            is_video: true,
            taken_at: 0,
            tz_offset_min: None,
            width: 0,
            height: 0,
            duration_ms: None,
            camera: None,
            location: None,
            tiny: None,
            album_ids: Vec::new(),
            live_partner: None,
            is_location_removed: false,
            removed: None,
            more_local_ids: Vec::new(),
            caption: None,
            edit: None,
        }
    }
}

const ON_HOLD: &str = "album_on_hold";

/// Fixed names for the database, the app translates them.
const fn error_name(error: &ClientError) -> &'static str {
    match error {
        ClientError::QuotaExceeded => "quota_exceeded",
        ClientError::SourceChanged => "source_changed",
        ClientError::File { .. } => "file",
        ClientError::Network { .. } | ClientError::Closed => "network",
        ClientError::Unauthorized => "unauthorized",
        ClientError::RateLimited { .. } => "rate_limited",
        ClientError::Conflict => "conflict",
        _ => "server",
    }
}

fn new_blob(kind: Kind, path: PathBuf, delete_source: bool, scan: Scan, key: &Key) -> Result<Blob> {
    let (_, header) = StreamWriter::new(key, App::Photos, kind.stream(), ChunkSize::LARGE)?;
    Ok(Blob {
        kind,
        path,
        delete_source,
        plain_size: scan.plain_size,
        stored_size: photo_core::stored_len(scan.plain_size, ChunkSize::LARGE)?,
        header: header.to_vec(),
        digests: Arc::new(scan.digests),
        edits: Arc::new(scan.edits),
        upload_id: None,
        part_size: 0,
        is_complete: false,
    })
}

fn insert_upload(
    t: &Connection,
    id: Id,
    mode: &str,
    saved: &Saved,
    content_id: Option<&[u8; 32]>,
    key: Option<&Key>,
    local_id: Option<&str>,
) -> Result<()> {
    let request = serde_json::to_string(saved).map_err(|_| ClientError::input("request"))?;
    let changed = t.execute(
        "INSERT OR IGNORE INTO uploads
         (file_id, created_at, mode, request, content_id, file_key, local_id)
         VALUES (?, ?, ?, ?, ?, ?, ?)",
        params![
            id,
            now_ms(),
            mode,
            request,
            content_id.map(<[u8; 32]>::as_slice),
            key.map(|key| key.expose().as_slice()),
            local_id
        ],
    )?;
    if changed == 0 {
        return Err(ClientError::Conflict);
    }
    Ok(())
}

fn insert_blob(t: &Connection, id: Id, blob: &Blob, base: &Base) -> Result<()> {
    let size = |size: u64| i64::try_from(size).map_err(|_| ClientError::input("size"));
    t.execute(
        "INSERT OR REPLACE INTO upload_blobs
         (file_id, kind, path, delete_source, plain_size, stored_size, header, digests, patches)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        params![
            id,
            blob.kind.name(),
            base.store(&blob.path)?,
            blob.delete_source,
            size(blob.plain_size)?,
            size(blob.stored_size)?,
            blob.header,
            blob.digests.as_slice(),
            to_base64(&blob.edits.to_bytes())
        ],
    )?;
    Ok(())
}

fn load_item(c: &Connection, id: Id) -> Result<Option<Item>> {
    type Row = (
        String,
        String,
        Option<Vec<u8>>,
        Option<Vec<u8>>,
        Option<String>,
    );
    let row: Option<Row> = c
        .prepare_cached(
            "SELECT mode, request, content_id, file_key, local_id FROM uploads WHERE file_id = ?",
        )?
        .query_row([id], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
            ))
        })
        .optional()?;
    row.map(|(mode, request, content_id, key, local_id)| {
        Ok(Item {
            file_id: id,
            mode,
            saved: serde_json::from_str(&request).map_err(|_| ClientError::input("request"))?,
            content_id,
            file_key: key.map(|key| Key::from_slice(&key)).transpose()?,
            local_id,
        })
    })
    .transpose()
}

fn load_blobs(c: &Connection, id: Id, base: &Base) -> Result<Vec<Blob>> {
    let mut statement = c.prepare_cached(
        "SELECT kind, path, delete_source, plain_size, stored_size, header, digests, patches,
                upload_id, coalesce(part_size, 0), complete
         FROM upload_blobs WHERE file_id = ? ORDER BY kind = 'original', kind = 'video_small'",
    )?;
    let size = |row: &rusqlite::Row<'_>, index: usize| -> rusqlite::Result<u64> {
        Ok(u64::try_from(row.get::<_, i64>(index)?).unwrap_or(0))
    };
    let rows = statement.query_map([id], |row| {
        // Without them a location could get out.
        let edits = crate::encoding::from_base64(&row.get::<_, String>(7)?)
            .and_then(|bytes| Edits::from_bytes(&bytes))
            .ok_or(rusqlite::Error::InvalidQuery)?;
        let kind = Kind::from_name(&row.get::<_, String>(0)?);
        let stored: String = row.get(1)?;
        Ok(kind.map(|kind| -> rusqlite::Result<Blob> {
            Ok(Blob {
                kind,
                path: base.resolve(&stored).unwrap_or_default(),
                delete_source: row.get(2)?,
                plain_size: size(row, 3)?,
                stored_size: size(row, 4)?,
                header: row.get(5)?,
                digests: Arc::new(row.get(6)?),
                edits: Arc::new(edits),
                upload_id: row.get(8)?,
                part_size: size(row, 9)?,
                is_complete: row.get(10)?,
            })
        }))
    })?;
    let mut blobs = Vec::new();
    for row in rows {
        if let Some(blob) = row? {
            blobs.push(blob?);
        }
    }
    Ok(blobs)
}

fn own_sources(t: &Connection, id: Id, base: &Base) -> Result<Vec<PathBuf>> {
    let mut statement =
        t.prepare_cached("SELECT path FROM upload_blobs WHERE file_id = ? AND delete_source")?;
    let rows = statement.query_map([id], |row| row.get::<_, String>(0))?;
    let stored: Vec<String> = rows.collect::<rusqlite::Result<_>>()?;
    // Nothing outside of the data directory is deleted because of a strange path.
    Ok(stored
        .iter()
        .filter_map(|path| base.resolve(path).ok())
        .collect())
}

fn set_sent(t: &Connection, id: Id, kind: Kind, sent: u64) -> Result<()> {
    t.prepare_cached("UPDATE upload_blobs SET sent = ?3 WHERE file_id = ?1 AND kind = ?2")?
        .execute(params![id, kind.name(), i64::try_from(sent).unwrap_or(0)])?;
    Ok(())
}

fn add_sent(t: &Connection, id: Id, kind: Kind, bytes: u64) -> Result<()> {
    t.prepare_cached(
        "UPDATE upload_blobs SET sent = min(sent + ?3, stored_size)
         WHERE file_id = ?1 AND kind = ?2",
    )?
    .execute(params![id, kind.name(), i64::try_from(bytes).unwrap_or(0)])?;
    Ok(())
}

fn remember_local(t: &Connection, local_id: &str, file: Id) -> Result<()> {
    t.prepare_cached("INSERT OR REPLACE INTO local_files (local_id, file_id) VALUES (?, ?)")?
        .execute(params![local_id, file])?;
    Ok(())
}

fn has_entry(t: &Connection, album: Id, file: Id) -> Result<bool> {
    Ok(
        t.prepare_cached("SELECT 1 FROM entries WHERE album_id = ? AND file_id = ? AND usable")?
            .exists([album, file])?,
    )
}

/// Adds albums and a name on this device to something that is already queued.
fn join_queue(t: &Connection, id: Id, albums: &[Id], local_id: Option<&str>) -> Result<bool> {
    let Some(mut item) = load_item(t, id)? else {
        return Ok(false);
    };
    item.saved.album_ids.extend(albums);
    item.saved.album_ids.sort();
    item.saved.album_ids.dedup();
    item.saved
        .more_local_ids
        .extend(local_id.map(str::to_owned));
    let request = serde_json::to_string(&item.saved).map_err(|_| ClientError::input("request"))?;
    t.execute(
        "UPDATE uploads SET request = ?, state = CASE state WHEN 'held' THEN 'waiting' ELSE state END
         WHERE file_id = ?",
        params![request, id],
    )?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blob(directory: &Path, content: &[u8], key: &Key, part_size: u64) -> Blob {
        let path = directory.join("source");
        std::fs::write(&path, content).unwrap();
        let mut found = scan(&path, None).unwrap();
        found.edits.patches.push(location::Patch {
            offset: 262_140,
            bytes: vec![0; 10],
        });
        let mut blob = new_blob(Kind::Original, path, false, found, key).unwrap();
        blob.part_size = part_size;
        blob
    }

    #[test]
    fn parts_join_to_one_valid_file_without_the_location() {
        let directory = tempfile::tempdir().unwrap();
        let key = Key::generate().unwrap();
        for (size, part_size) in [
            (1_000_000, 300_000),
            (1_000_000, 70_000),
            (524_288, 262_160),
            (600_000, 8 << 20),
        ] {
            let content: Vec<u8> = (0..size).map(|i| (i % 251) as u8 + 1).collect();
            let blob = blob(directory.path(), &content, &key, part_size);
            let mut stored = Vec::new();
            for n in 0..part_count(&blob) {
                let part = make_part(&blob, &key, n).unwrap();
                assert_eq!(part, make_part(&blob, &key, n).unwrap());
                stored.extend(part);
            }
            assert_eq!(stored.len() as u64, blob.stored_size);
            let kind = Kind::Original.stream();
            let plain = photo_core::decrypt(&key, App::Photos, kind, &stored).unwrap();
            let mut expected = content.clone();
            expected[262_140..262_150].fill(0);
            assert!(plain.as_slice() == expected);
        }
    }

    #[test]
    fn a_changed_source_is_never_encrypted_again() {
        let directory = tempfile::tempdir().unwrap();
        let key = Key::generate().unwrap();
        let content = vec![7; 600_000];
        let blob = blob(directory.path(), &content, &key, 300_000);
        let mut changed = content.clone();
        changed[599_999] = 8;
        std::fs::write(&blob.path, &changed).unwrap();
        assert!(make_part(&blob, &key, 0).is_ok());
        assert_eq!(make_part(&blob, &key, 2), Err(ClientError::SourceChanged));
        std::fs::write(&blob.path, &content[..599_999]).unwrap();
        assert_eq!(make_part(&blob, &key, 2), Err(ClientError::SourceChanged));
    }
}
