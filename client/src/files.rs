use std::collections::{HashMap, HashSet};

use photo_core::{Context, Key, Purpose};
use reqwest::Method;
use rusqlite::params;
use serde_json::json;

use crate::{
    ClientError, Result, Session,
    albums::{MAX_ROUNDS, parse_ids},
    db,
    encoding::{Bytes, Id, SealedMetadata, now_ms},
    model::{self, Document, FileMeta, Private},
    sync::PRIVATE,
    types::{
        FileDetails, FileEdit, FileKind, FileLocation, LocalFile, LocalFileState, Location,
        LocationEdit,
    },
    wire::{self, Kind, MAX_LIST},
};

pub(crate) const fn media_name(kind: FileKind) -> &'static str {
    match kind {
        FileKind::Photo => "photo",
        FileKind::Video => "video",
    }
}

pub(crate) fn seal_file_meta(id: Id, key: &Key, document: &Document) -> Result<SealedMetadata> {
    let context = Context::new([b"file", id.bytes()]);
    let text = document.text();
    Bytes::checked(photo_core::seal(
        key,
        Purpose::Metadata,
        &context,
        text.as_bytes(),
    )?)
}

impl Session {
    pub fn file(&self, id: &str) -> Result<FileDetails> {
        type Row = (Id, bool, Option<String>, Option<String>, i64, Option<i64>);
        let id = Id::parse(id)?;
        self.db.read(|c| {
            let row: Row = c
                .prepare_cached(
                    "SELECT owner, own, meta, private, created_at, trashed_at
                     FROM files JOIN file_data USING (id) WHERE id = ?",
                )?
                .query_row([id], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                    ))
                })
                .map_err(|error| match error {
                    rusqlite::Error::QueryReturnedNoRows => ClientError::NotFound,
                    other => other.into(),
                })?;
            let (owner, is_own, meta, private, uploaded_at, trashed_at) = row;
            let document = Document::parse(meta.ok_or(ClientError::Decrypt)?.as_bytes())?;
            let meta = FileMeta::read(&document)?;
            let location = private
                .map(|private| Document::parse(private.as_bytes()))
                .transpose()?
                .and_then(|private| Private::read(&private).location);
            let mut statement = c.prepare_cached("SELECT kind FROM blobs WHERE file_id = ?")?;
            let available = statement
                .query_map([id], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .iter()
                .filter_map(|name| Kind::from_name(name))
                .map(Into::into)
                .collect();
            Ok(FileDetails {
                id: id.to_string(),
                owner_id: owner.to_string(),
                is_own,
                name: meta.name,
                mime: meta.mime,
                kind: meta.kind,
                taken_at: meta.taken_at,
                tz_offset_min: meta.tz_offset_min,
                width: meta.width,
                height: meta.height,
                duration_ms: meta.duration_ms,
                caption: meta.caption,
                camera: meta.camera,
                location,
                is_location_removed: meta.is_location_removed,
                original_bytes: FileMeta::plaintext_len(&document, Kind::Original),
                available,
                live_partner_id: meta.live.map(|(_, partner)| partner.to_string()),
                uploaded_at,
                trashed_at,
                is_favorite: crate::records::is_on(c, "favorite", id)?,
                is_archived: crate::records::is_on(c, "archive", id)?,
                album_ids: db::ids(
                    c,
                    "SELECT album_id FROM entries WHERE file_id = ? AND usable",
                    [id],
                )?
                .iter()
                .map(Id::to_string)
                .collect(),
            })
        })
    }

    /// For the map. Only own files have a location.
    pub fn locations(&self) -> Result<Vec<FileLocation>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT id, lat, lon FROM files
                 WHERE lat IS NOT NULL AND trashed_at IS NULL AND own AND live_role IS NOT 1",
            )?;
            let rows = statement.query_map([], |row| {
                Ok(FileLocation {
                    file_id: row.get::<_, Id>(0)?.to_string(),
                    location: Location {
                        lat: row.get(1)?,
                        lon: row.get(2)?,
                        alt: None,
                        place: None,
                    },
                })
            })?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// Changes one or more own files in the same way.
    pub async fn edit_files(&self, file_ids: &[String], edit: FileEdit) -> Result<()> {
        let ids = parse_ids(file_ids)?;
        let name = edit.name.as_deref().map(model::file_name);
        let caption = edit
            .caption
            .map(|text| model::check_text("caption", &text, 4000))
            .transpose()?;
        if edit.taken_at.is_some_and(|taken| {
            !model::is_sane_time(taken.taken_at)
                || taken
                    .tz_offset_min
                    .is_some_and(|offset| !(-1080..=1080).contains(&offset))
        }) {
            return Err(ClientError::input("taken_at"));
        }
        if let Some(LocationEdit::Set { location }) = &edit.location
            && !location.is_valid()
        {
            return Err(ClientError::input("location"));
        }
        for id in ids {
            self.change_file(id, |session, document| {
                if let Some(name) = &name {
                    document.set("name", name.clone());
                }
                if let Some(text) = &caption {
                    document.set_or_remove("caption", (!text.is_empty()).then(|| text.clone()));
                }
                if let Some(taken) = edit.taken_at {
                    document.set("taken_at", taken.taken_at);
                    document.set_or_remove("tz_offset_min", taken.tz_offset_min);
                }
                if let Some(location) = &edit.location {
                    let mut private = session
                        .open_private(id, document)?
                        .unwrap_or_else(Document::new);
                    private.check_writable()?;
                    let location = match location {
                        LocationEdit::Set { location } => Some(location),
                        LocationEdit::Remove => None,
                    };
                    Private::write(&mut private, location);
                    document.set("private", session.seal_private(id, &private)?);
                }
                Ok(())
            })
            .await?;
        }
        Ok(())
    }

    pub(crate) async fn change_file(
        &self,
        id: Id,
        change: impl Fn(&Self, &mut Document) -> Result<()> + Send + Sync,
    ) -> Result<()> {
        for _ in 0..MAX_ROUNDS {
            let key = self.file_key(id, true)?;
            let (revision, meta): (i64, Option<String>) = self.db.read(|c| {
                Ok(c.prepare_cached(
                    "SELECT revision, meta FROM files JOIN file_data USING (id) WHERE id = ?",
                )?
                .query_row([id], |row| Ok((row.get(0)?, row.get(1)?)))?)
            })?;
            let mut document = Document::parse(meta.ok_or(ClientError::Decrypt)?.as_bytes())?;
            document.check_writable()?;
            change(self, &mut document)?;
            let sealed = seal_file_meta(id, &key, &document)?;
            let body = json!({"revision": revision, "sealed_metadata": sealed});
            let path = format!("/v1/files/{id}");
            match self.http.send(Method::PATCH, &path, &body).await {
                Err(ClientError::Conflict) => {
                    let _guard = self.sync_lock.lock().await;
                    self.refresh().await?;
                }
                Err(error) => return Err(error),
                Ok(wire::Revision { revision }) => {
                    return self.db.write(|t| {
                        let changed = t.execute(
                            "UPDATE files SET revision = ?2 WHERE id = ?1 AND revision < ?2",
                            params![id, revision],
                        )?;
                        if changed == 1 {
                            t.execute(
                                "UPDATE file_data SET sealed_metadata = ? WHERE id = ?",
                                params![sealed.0, id],
                            )?;
                            self.store_meta(t, id, true, &key, &document)?;
                        }
                        Ok(())
                    });
                }
            }
        }
        Err(ClientError::Conflict)
    }

    /// Own files only. The server deletes them after 30 days. The videos of Live Photos go
    /// along with their photos.
    pub async fn trash(&self, file_ids: &[String]) -> Result<()> {
        for chunk in self
            .with_live_videos(parse_ids(file_ids)?)?
            .chunks(MAX_LIST)
        {
            self.http
                .send_only(Method::POST, "/v1/files/trash", &json!({"ids": chunk}))
                .await?;
            self.set_trashed(chunk, Some(now_ms()))?;
        }
        Ok(())
    }

    /// Returns the files that stay in the trash because the same content was uploaded
    /// again in the meantime.
    pub async fn restore_from_trash(&self, file_ids: &[String]) -> Result<Vec<String>> {
        let mut kept = Vec::new();
        for chunk in self
            .with_live_videos(parse_ids(file_ids)?)?
            .chunks(MAX_LIST)
        {
            let answer: wire::Restored = self
                .http
                .send(Method::POST, "/v1/files/restore", &json!({"ids": chunk}))
                .await?;
            let (stays, restored): (Vec<Id>, Vec<Id>) = chunk
                .iter()
                .partition(|id| answer.conflicts.iter().any(|kept| kept.id == **id));
            self.set_trashed(&restored, None)?;
            kept.extend(stays.iter().map(Id::to_string));
        }
        Ok(kept)
    }

    fn set_trashed(&self, ids: &[Id], at: Option<i64>) -> Result<()> {
        self.db.write(|t| {
            for id in ids {
                t.prepare_cached("UPDATE files SET trashed_at = ? WHERE id = ? AND own")?
                    .execute(params![at, id])?;
            }
            Ok(())
        })
    }

    pub(crate) fn with_live_videos(&self, mut ids: Vec<Id>) -> Result<Vec<Id>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT v.id FROM files p JOIN files v ON v.id = p.live_file
                 WHERE p.id = ? AND p.live_role = 0 AND v.live_role = 1 AND v.own = p.own",
            )?;
            for index in 0..ids.len() {
                if let Some(id) = ids.get(index).copied() {
                    let partners = statement
                        .query_map([id], |row| row.get::<_, Id>(0))?
                        .collect::<rusqlite::Result<Vec<_>>>()?;
                    ids.extend(partners);
                }
            }
            ids.sort();
            ids.dedup();
            debug_assert!(!ids.contains(&PRIVATE));
            Ok(ids)
        })
    }

    /// Which photos of this device are already in the library.
    pub fn known_local_ids(&self) -> Result<Vec<String>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached("SELECT local_id FROM local_files")?;
            let rows = statement.query_map([], |row| row.get(0))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    pub fn file_for_local_id(&self, local_id: &str) -> Result<Option<String>> {
        self.db.read(|c| {
            Ok(db::ids(
                c,
                "SELECT file_id FROM local_files WHERE local_id = ?",
                [local_id],
            )?
            .first()
            .map(Id::to_string))
        })
    }

    /// All photos of this device that are in the library or in the queue, at once. Those whose
    /// original the server has lost are missing, so that they are saved again.
    pub fn local_files(&self) -> Result<Vec<LocalFile>> {
        self.db.read(|c| {
            let mut files = HashMap::new();
            let mut statement = c.prepare_cached(
                "SELECT l.local_id, l.file_id,
                        coalesce(f.own AND f.trashed_at IS NULL AND f.taken_at IS NOT NULL, 0)
                        AND EXISTS (SELECT 1 FROM blobs b
                                    WHERE b.file_id = l.file_id AND b.kind = 'original')
                 FROM local_files l LEFT JOIN files f ON f.id = l.file_id
                 WHERE f.own IS NOT 1 OR f.trashed_at IS NOT NULL OR f.taken_at IS NULL
                     OR EXISTS (SELECT 1 FROM blobs b
                                WHERE b.file_id = l.file_id AND b.kind = 'original')",
            )?;
            let mut rows = statement.query([])?;
            while let Some(row) = rows.next()? {
                let state = if row.get(2)? {
                    LocalFileState::Saved
                } else {
                    LocalFileState::Gone
                };
                files.insert(row.get::<_, String>(0)?, (row.get::<_, Id>(1)?, state));
            }
            let mut statement = c.prepare_cached(
                "SELECT local_id, file_id FROM uploads WHERE local_id IS NOT NULL
                 UNION ALL
                 SELECT more.value, u.file_id
                 FROM uploads u, json_each(u.request, '$.more_local_ids') more
                 WHERE u.mode = 'new'",
            )?;
            let mut rows = statement.query([])?;
            while let Some(row) = rows.next()? {
                files.insert(row.get(0)?, (row.get(1)?, LocalFileState::Waiting));
            }
            Ok(files
                .into_iter()
                .map(|(local_id, (file_id, state))| LocalFile {
                    local_id,
                    file_id: file_id.to_string(),
                    state,
                })
                .collect())
        })
    }

    /// Photos whose copy on this device can be removed. A name is only in the list if all
    /// files that belong to it are completely on the server: both halves of a Live Photo, all
    /// photos of a burst, and everything with the same name in front of a `#`, see
    /// `UploadRequest::local_id`. What was never queued is only known to the app.
    pub fn safe_to_remove_local_ids(&self) -> Result<Vec<String>> {
        self.db.read(|c| {
            // The small video only makes playing easier.
            let mut safe: HashMap<Id, Option<Id>> = c
                .prepare_cached(
                    "SELECT f.id, f.live_file FROM files f JOIN file_data d ON d.id = f.id
                     JOIN blobs b ON b.file_id = f.id AND b.kind = 'original'
                     WHERE f.own AND f.trashed_at IS NULL AND f.taken_at IS NOT NULL
                       AND d.content_id IS NOT NULL
                       AND b.size > json_extract(d.meta, '$.blobs.original')
                       AND NOT EXISTS (SELECT 1 FROM unconfirmed WHERE kind = 'file' AND a = f.id)
                       AND NOT EXISTS (SELECT 1 FROM upload_blobs u
                                       WHERE u.file_id = f.id AND u.kind <> 'video_small')",
                )?
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?;
            let alone: Vec<Id> = safe
                .iter()
                .filter(|(_, partner)| partner.is_some_and(|other| !safe.contains_key(&other)))
                .map(|(file, _)| *file)
                .collect();
            for file in alone {
                safe.remove(&file);
            }
            let mut exists = c.prepare_cached("SELECT 1 FROM files WHERE id = ?")?;
            for burst in crate::records::bursts(c)? {
                let mut is_whole = true;
                for file in &burst {
                    is_whole &= safe.contains_key(file) || !exists.exists([file])?;
                }
                if !is_whole {
                    burst.iter().for_each(|file| {
                        safe.remove(file);
                    });
                }
            }

            let names: Vec<(String, Option<Id>)> = c
                .prepare_cached(
                    "SELECT local_id, file_id FROM local_files
                     UNION ALL SELECT local_id, NULL FROM uploads WHERE local_id IS NOT NULL
                     UNION ALL SELECT more.value, NULL
                         FROM uploads u, json_each(u.request, '$.more_local_ids') more
                         WHERE u.mode = 'new'",
                )?
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?;
            let is_safe = |file: &Option<Id>| file.is_some_and(|file| safe.contains_key(&file));
            let open: HashSet<&str> = names
                .iter()
                .filter(|(_, file)| !is_safe(file))
                .map(|(name, _)| photo_of(name))
                .collect();
            Ok(names
                .iter()
                .filter(|(name, _)| !open.contains(photo_of(name)))
                .map(|(name, _)| name.clone())
                .collect())
        })
    }
}

fn photo_of(local_id: &str) -> &str {
    local_id
        .split_once('#')
        .map_or(local_id, |(photo, _)| photo)
}
