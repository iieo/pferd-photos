use std::collections::BTreeSet;

use futures_util::{StreamExt, stream};
use photo_core::{Key, location};
use rusqlite::params;
use tokio::runtime::Handle;

use crate::{ClientError, Result, Session, db, encoding::Id, media::MediaReader, types::MediaKind};

/// Goes up whenever `photo_core::location` understands more files than before.
const VERSION: i64 = 1;
const PER_RUN: i64 = 200;

pub(crate) fn note_checked(c: &rusqlite::Connection, id: Id) -> Result<()> {
    c.prepare_cached("INSERT OR REPLACE INTO location_checks VALUES (?, ?)")?
        .execute(params![id, VERSION])?;
    Ok(())
}

struct Remote {
    reader: MediaReader,
    runtime: Handle,
}

impl location::Source for Remote {
    fn len(&self) -> u64 {
        self.reader.size()
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> std::io::Result<()> {
        let bytes = self
            .runtime
            .block_on(self.reader.read(offset, buffer.len() as u64))
            .map_err(std::io::Error::other)?;
        if bytes.len() != buffer.len() {
            return Err(std::io::ErrorKind::UnexpectedEof.into());
        }
        buffer.copy_from_slice(&bytes);
        Ok(())
    }
}

impl Session {
    /// Looks again at own originals that an older version could not check and therefore never
    /// shared. Those that contain nothing private can be shared from then on. The others stay
    /// private: whoever got their key could open the first upload, if the server kept it.
    pub(crate) async fn check_locations_again(&self) -> Result<()> {
        let open = self.db.read(|c| {
            db::ids(
                c,
                "SELECT id FROM files JOIN file_data USING (id)
                 LEFT JOIN location_checks ON file_id = id
                 WHERE own AND NOT location_removed AND trashed_at IS NULL AND meta IS NOT NULL
                     AND coalesce(version, 0) < ?1
                     AND EXISTS (SELECT 1 FROM blobs b WHERE b.file_id = id AND kind = 'original')
                 ORDER BY taken_at DESC LIMIT ?2",
                [VERSION, PER_RUN],
            )
        })?;
        let checks = stream::iter(open)
            .map(|id| self.check_location_again(id))
            .buffer_unordered(2);
        futures_util::pin_mut!(checks);
        while let Some(result) = checks.next().await {
            // One file must not keep the others waiting.
            if let Err(error @ (ClientError::Network { .. } | ClientError::RateLimited { .. })) =
                result
            {
                return Err(error);
            }
            if self.stop.is_set() || self.check_pause().is_err() {
                break;
            }
        }
        Ok(())
    }

    async fn check_location_again(&self, id: Id) -> Result<()> {
        // The smaller versions too: those of a guest were made in the guest's browser.
        let (stored, sealed): (String, String) = self.db.read(|c| {
            Ok(c.query_row(
                "SELECT (SELECT json_group_array(kind) FROM blobs WHERE file_id = ?1),
                        (SELECT json_group_array(key) FROM json_each(meta, '$.blobs'))
                 FROM file_data WHERE id = ?1",
                [id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?)
        })?;
        let read = |text: &str| serde_json::from_str::<BTreeSet<String>>(text).unwrap_or_default();
        let kinds = read(&sealed);
        // The server could hide one that is not clean.
        if kinds != read(&stored) || !kinds.contains("original") {
            return self.db.write(|t| note_checked(t, id));
        }
        for kind in kinds {
            let kind = match kind.as_str() {
                "original" => MediaKind::Original,
                "thumbnail" => MediaKind::Thumbnail,
                "preview" => MediaKind::Preview,
                "video_small" => MediaKind::SmallVideo,
                _ => return self.db.write(|t| note_checked(t, id)),
            };
            match self.is_plain(id, kind).await {
                Ok(true) => {}
                Ok(false) | Err(ClientError::Decrypt) => {
                    return self.db.write(|t| note_checked(t, id));
                }
                Err(error) => return Err(error),
            }
        }
        self.change_file(id, |_, document| {
            document.set("location_removed", true);
            Ok(())
        })
        .await
    }

    async fn is_plain(&self, id: Id, kind: MediaKind) -> Result<bool> {
        let mut source = Remote {
            reader: self.open_media(&id.to_string(), kind).await?,
            runtime: Handle::current(),
        };
        let key = Key::generate()?;
        let found = tokio::task::spawn_blocking(move || location::find(&mut source, key)).await?;
        match found {
            Ok(found) => Ok(found.is_clean && found.edits.is_empty()),
            Err(error) => Err(error
                .downcast::<ClientError>()
                .unwrap_or_else(ClientError::from)),
        }
    }
}
