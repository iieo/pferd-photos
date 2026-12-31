//! How a photo was edited, kept with the edited photo so that the edit can be opened again.
//! Only the owner can read it: it also tells what was covered up and where.

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    ClientError, Result, Session,
    encoding::Id,
    files::seal_file_meta,
    model::{Document, Private},
    sync::PRIVATE,
    types::{Location, SavedEdit},
};

const MAX_DATA: usize = 16 * 1024;
const FIELD: &str = "edit";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Edit {
    pub data: String,
    pub original: Option<Id>,
}

impl Edit {
    /// What the app wants to keep with `file`. Checks everything but whether it fits.
    pub fn check(file: Id, edit: &SavedEdit) -> Result<Self> {
        if edit.data.is_empty() || edit.data.len() > MAX_DATA {
            return Err(ClientError::input("saved_edit"));
        }
        let original = edit.original_file_id.as_deref();
        let original = original.map(Id::parse).transpose()?;
        if original == Some(file) {
            return Err(ClientError::input("original_file_id"));
        }
        Ok(Self {
            data: edit.data.clone(),
            original,
        })
    }

    /// Damaged means missing, the photo itself is fine.
    pub fn read(private: &Document) -> Option<Self> {
        let edit = private.get(FIELD)?;
        let original = edit.get("original").and_then(Value::as_str);
        Some(Self {
            data: edit.get("data")?.as_str()?.to_owned(),
            original: original.and_then(|id| id.parse().ok()),
        })
    }

    /// Keeps what a newer version has added to it.
    pub fn write(private: &mut Document, edit: Option<&Self>) {
        let mut value = match private.get(FIELD) {
            Some(Value::Object(known)) => known.clone(),
            _ => serde_json::Map::new(),
        };
        let value = edit.map(|edit| {
            value.insert("data".to_owned(), edit.data.clone().into());
            match edit.original {
                Some(original) => value.insert("original".to_owned(), original.to_string().into()),
                None => value.remove("original"),
            };
            value
        });
        private.set_or_remove(FIELD, value);
    }

    /// The original can be on its way, on this or another device. Then it is not named yet.
    pub fn shown(self, c: &Connection) -> Result<SavedEdit> {
        let original = match self.original {
            Some(original) if is_there(c, original)? => Some(original.to_string()),
            _ => None,
        };
        Ok(SavedEdit {
            data: self.data,
            original_file_id: original,
        })
    }
}

fn is_there(c: &Connection, file: Id) -> Result<bool> {
    Ok(c.prepare_cached(
        "SELECT 1 FROM files WHERE id = ?1 AND own
         UNION ALL SELECT 1 FROM uploads WHERE file_id = ?1 AND mode = 'new'",
    )?
    .exists([file])?)
}

/// For a file that got its metadata before the app changed its mind. `None` removes the edit.
pub(crate) fn note_late(t: &Transaction<'_>, file: Id, edit: Option<&Edit>) -> Result<()> {
    let edit = serde_json::to_string(&edit).map_err(|_| ClientError::input("saved_edit"))?;
    t.prepare_cached("INSERT OR REPLACE INTO late_edits VALUES (?, ?)")?
        .execute(params![file, edit])?;
    Ok(())
}

impl Session {
    /// The most bytes `SavedEdit::data` may have as UTF-8.
    pub const fn max_saved_edit_bytes(&self) -> u32 {
        MAX_DATA as u32
    }

    /// Keeps, replaces or removes how an own photo was edited, also while it still waits for
    /// its upload. Otherwise this needs a connection. `InvalidInput` names `saved_edit` if it
    /// is too large, and `original_file_id` if that is not an own photo in the library or in
    /// the queue.
    pub async fn set_saved_edit(&self, file_id: &str, edit: Option<&SavedEdit>) -> Result<()> {
        let id = Id::parse(file_id)?;
        let edit = edit.map(|edit| Edit::check(id, edit)).transpose()?;
        let is_queued = self.db.write(|t| {
            if let Some(original) = edit.as_ref().and_then(|edit| edit.original)
                && !is_there(t, original)?
            {
                return Err(ClientError::input("original_file_id"));
            }
            let is_queued = self.set_queued_edit(t, id, edit.as_ref())?;
            if is_queued {
                t.execute("DELETE FROM late_edits WHERE file_id = ?", [id])?;
            }
            Ok(is_queued)
        })?;
        if is_queued {
            return Ok(());
        }
        self.write_edit(id, edit.as_ref()).await?;
        self.db.write(|t| {
            t.execute("DELETE FROM late_edits WHERE file_id = ?", [id])?;
            Ok(())
        })
    }

    async fn write_edit(&self, id: Id, edit: Option<&Edit>) -> Result<()> {
        let key = self.file_key(id, true)?;
        self.change_file(id, |session, document| {
            session.change_private(id, document, |private| {
                Edit::write(private, edit);
                Ok(())
            })?;
            match edit {
                Some(_) => session.check_room(id, &key, document),
                None => Ok(()),
            }
        })
        .await
    }

    pub(crate) fn change_private(
        &self,
        id: Id,
        document: &mut Document,
        change: impl FnOnce(&mut Document) -> Result<()>,
    ) -> Result<()> {
        let known = self.open_private(id, document)?;
        let mut private = known.unwrap_or_else(Document::new);
        private.check_writable()?;
        change(&mut private)?;
        document.set("private", self.seal_private(id, &private)?);
        Ok(())
    }

    /// Name, description and place can still become as long as they are allowed to be.
    pub(crate) fn check_room(
        &self,
        id: Id,
        key: &photo_core::Key,
        document: &Document,
    ) -> Result<()> {
        let longest = |count: usize| "\u{1F40E}".repeat(count);
        let mut full = document.clone();
        full.set("name", longest(255));
        full.set("caption", longest(4000));
        full.set("tz_offset_min", -1080);
        full.set("taken_at", -62_135_596_800_000_i64);
        full.set("location_removed", true);
        let sizes = ["original", "thumbnail", "preview", "video_small"];
        let sizes = sizes.map(|kind| (kind.to_owned(), Value::from(u64::MAX)));
        full.set("blobs", serde_json::Map::from_iter(sizes));
        let fits = self
            .change_private(id, &mut full, |private| {
                let place = Location {
                    lat: -12.345_678_901_234_567,
                    lon: -123.456_789_012_345_67,
                    alt: Some(-1_234.567_890_123_456_7),
                    place: Some(longest(200)),
                };
                Private::write(private, Some(&place));
                Ok(())
            })
            .and_then(|()| seal_file_meta(id, key, &full));
        fits.map(|_| ())
            .map_err(|_| ClientError::input("saved_edit"))
    }

    /// Edits that came too late for the upload, and originals that were deleted for good, here
    /// or on another device. One that is only unknown may still be on its way.
    pub(crate) async fn tidy_edits(&self) -> Result<()> {
        let late: Vec<(Id, String)> = self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT file_id, edit FROM late_edits
                 WHERE file_id NOT IN (SELECT file_id FROM uploads WHERE mode = 'new')",
            )?;
            let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        for (id, text) in late {
            let result = match serde_json::from_str::<Option<Edit>>(&text) {
                Ok(edit) => self.write_edit(id, edit.as_ref()).await,
                Err(_) => Ok(()),
            };
            match result {
                Ok(())
                | Err(
                    ClientError::NotFound
                    | ClientError::NewerVersion
                    | ClientError::InvalidInput { .. },
                ) => {}
                Err(error) => return Err(error),
            }
            // Unless the app has changed it again in the meantime.
            self.db.write(|t| {
                t.execute(
                    "DELETE FROM late_edits WHERE file_id = ? AND edit = ?",
                    params![id, text],
                )?;
                Ok(())
            })?;
        }
        let lost: Vec<(Id, Id)> = self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT f.id, f.edited_from FROM files f
                 WHERE f.edited_from IS NOT NULL AND f.own AND f.trashed_at IS NULL
                     AND EXISTS (SELECT 1 FROM gone g
                         WHERE g.a = ?1 AND g.b = f.edited_from AND g.revision > 0)
                     AND NOT EXISTS (SELECT 1 FROM files o WHERE o.id = f.edited_from)",
            )?;
            let rows = statement.query_map([PRIVATE], |row| Ok((row.get(0)?, row.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        for (id, original) in lost {
            let result = self
                .change_file(id, |session, document| {
                    session.change_private(id, document, |private| {
                        if let Some(mut edit) = Edit::read(private)
                            && edit.original == Some(original)
                        {
                            edit.original = None;
                            Edit::write(private, Some(&edit));
                        }
                        Ok(())
                    })
                })
                .await;
            match result {
                Ok(()) | Err(ClientError::NotFound | ClientError::NewerVersion) => {}
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    /// Of a file in the library, for what is noted with its upload.
    pub(crate) fn stored_edit(&self, c: &Connection, id: Id) -> Result<Option<Edit>> {
        let text: Option<Option<String>> = c
            .prepare_cached("SELECT private FROM file_data WHERE id = ?")?
            .query_row([id], |row| row.get(0))
            .optional()?;
        let private = text.flatten();
        let private = private.map(|text| Document::parse(text.as_bytes()));
        Ok(private.transpose()?.as_ref().and_then(Edit::read))
    }
}
