use std::collections::{HashMap, HashSet};

use rusqlite::Connection;
use serde_json::Value;

use crate::{
    ClientError, Result, Session, db,
    encoding::Id,
    records,
    sync::PRIVATE,
    types::{FileKind, SectionBy, TimelineItem, TimelineScope, TimelineSection},
};

/// A fixed view of the library at one moment. Reading from it needs neither the database
/// nor the network. The app opens a new one after a sync that changed something.
pub struct Timeline {
    rows: Vec<Row>,
}

struct Row {
    id: Id,
    taken_at: i64,
    tz: Option<i32>,
    width: u32,
    height: u32,
    duration_ms: Option<u32>,
    tiny: Option<Box<[u8]>>,
    live_file: Option<Id>,
    stack: Option<(Id, u32)>,
    is_video: bool,
    is_own: bool,
    is_live_video: bool,
    is_favorite: bool,
}

pub(crate) struct Stacks {
    /// Stack of each file.
    of_file: HashMap<Id, Id>,
    pub all: HashMap<Id, StackView>,
}

pub(crate) struct StackView {
    pub files: Vec<Id>,
    pub best: Id,
}

impl Timeline {
    pub fn count(&self) -> u32 {
        u32::try_from(self.rows.len()).unwrap_or(u32::MAX)
    }

    pub fn items(&self, offset: u32, limit: u32) -> Vec<TimelineItem> {
        self.rows
            .iter()
            .skip(offset as usize)
            .take(limit as usize)
            .map(|row| TimelineItem {
                id: row.id.to_string(),
                kind: if row.is_video {
                    FileKind::Video
                } else {
                    FileKind::Photo
                },
                taken_at: row.taken_at,
                tz_offset_min: row.tz,
                width: row.width,
                height: row.height,
                duration_ms: row.duration_ms,
                is_own: row.is_own,
                is_favorite: row.is_favorite,
                live_video_id: row.live_file.map(|id| id.to_string()),
                stack_id: row.stack.map(|(id, _)| id.to_string()),
                stack_count: row.stack.map_or(0, |(_, count)| count),
                tiny: row.tiny.as_ref().map(|tiny| tiny.to_vec()),
            })
            .collect()
    }

    pub fn position(&self, file_id: &str) -> Option<u32> {
        let id = Id::parse(file_id).ok()?;
        let at = self.rows.iter().position(|row| row.id == id)?;
        u32::try_from(at).ok()
    }

    /// Groups by the local date where the photo was taken. Without a known offset it is
    /// `device_offset_min`.
    pub fn sections(&self, by: SectionBy, device_offset_min: i32) -> Vec<TimelineSection> {
        let mut sections: Vec<TimelineSection> = Vec::new();
        for (start, row) in (0_u32..).zip(&self.rows) {
            let offset = i64::from(row.tz.unwrap_or(device_offset_min)) * 60_000;
            let (year, month, day) = date(row.taken_at.saturating_add(offset));
            let (month, day) = match by {
                SectionBy::Day => (month, day),
                SectionBy::Month => (month, 1),
                SectionBy::Year => (1, 1),
            };
            match sections.last_mut() {
                Some(last) if (last.year, last.month, last.day) == (year, month, day) => {
                    last.count += 1;
                }
                _ => sections.push(TimelineSection {
                    year,
                    month,
                    day,
                    start,
                    count: 1,
                }),
            }
        }
        sections
    }
}

/// Days since 1970 to a date of the Gregorian calendar.
fn date(ms: i64) -> (i32, u32, u32) {
    // Counts from 1 March of year 0, so that leap days come last in a year.
    let days = ms.div_euclid(86_400_000) + 719_468;
    let era = days.div_euclid(146_097);
    let day_of_era = days.rem_euclid(146_097);
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted_month = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * shifted_month + 2) / 5 + 1;
    let month = if shifted_month < 10 {
        shifted_month + 3
    } else {
        shifted_month - 9
    };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    (
        i32::try_from(year).unwrap_or(0),
        u32::try_from(month).unwrap_or(1),
        u32::try_from(day).unwrap_or(1),
    )
}

/// Stacks that count: not dissolved and with at least two existing photos.
pub(crate) fn stacks(c: &Connection) -> Result<Stacks> {
    let mut statement = c.prepare_cached(
        "SELECT id, json FROM records WHERE album_id = ? AND kind = 'stack' AND deleted = 0
             AND json IS NOT NULL ORDER BY id",
    )?;
    let rows = statement.query_map([PRIVATE], |row| {
        Ok((row.get::<_, Id>(0)?, row.get::<_, String>(1)?))
    })?;
    let mut exists = c.prepare_cached(
        "SELECT 1 FROM files WHERE id = ? AND own AND trashed_at IS NULL AND taken_at IS NOT NULL",
    )?;
    let mut result = Stacks {
        of_file: HashMap::new(),
        all: HashMap::new(),
    };
    for row in rows {
        let (id, json) = row?;
        let Ok(value) = serde_json::from_str::<Value>(&json) else {
            continue;
        };
        if records::flag(&value, "dissolved") {
            continue;
        }
        let mut files = Vec::new();
        for (file, state) in value
            .get("members")
            .and_then(Value::as_object)
            .into_iter()
            .flatten()
        {
            let is_member = state.get("value").and_then(Value::as_bool) == Some(true);
            if let Ok(file) = file.parse::<Id>()
                && is_member
                && !result.of_file.contains_key(&file)
                && exists.exists([file])?
            {
                files.push(file);
            }
        }
        let Some(first) = files.first().copied().filter(|_| files.len() > 1) else {
            continue;
        };
        let best = value
            .get("best")
            .and_then(|best| best.get("value"))
            .and_then(Value::as_str)
            .and_then(|best| best.parse().ok())
            .filter(|best| files.contains(best))
            .unwrap_or(first);
        for file in &files {
            result.of_file.insert(*file, id);
        }
        result.all.insert(id, StackView { files, best });
    }
    Ok(result)
}

impl Session {
    /// Newest first, except in albums sorted the other way.
    pub fn timeline(&self, scope: &TimelineScope) -> Result<Timeline> {
        self.db.read(|c| {
            let favorites = records::switched_on(c, "favorite")?;
            let archived = records::switched_on(c, "archive")?;
            let rows = match scope {
                TimelineScope::Library => {
                    let stacks = stacks(c)?;
                    let mut rows = select(c, "own AND trashed_at IS NULL", [])?;
                    rows.retain_mut(|row| {
                        if archived.contains(&row.id) {
                            return false;
                        }
                        let Some(id) = stacks.of_file.get(&row.id) else {
                            return true;
                        };
                        let Some(stack) = stacks.all.get(id) else {
                            return true;
                        };
                        row.stack = Some((*id, u32::try_from(stack.files.len()).unwrap_or(0)));
                        // An archived best photo must not hide the others.
                        let shown = if archived.contains(&stack.best) {
                            stack.files.iter().find(|file| !archived.contains(file))
                        } else {
                            Some(&stack.best)
                        };
                        shown == Some(&row.id)
                    });
                    rows
                }
                TimelineScope::Favorites => {
                    let mut rows = select(c, "own AND trashed_at IS NULL", [])?;
                    rows.retain(|row| favorites.contains(&row.id));
                    rows
                }
                TimelineScope::Archive => {
                    let mut rows = select(c, "own AND trashed_at IS NULL", [])?;
                    rows.retain(|row| archived.contains(&row.id));
                    rows
                }
                TimelineScope::Trash => select(c, "own AND trashed_at IS NOT NULL", [])?,
                TimelineScope::Album { album_id } => {
                    let id = Id::parse(album_id)?;
                    let mut rows = select(
                        c,
                        "trashed_at IS NULL
                         AND id IN (SELECT file_id FROM entries WHERE album_id = ? AND usable)",
                        [id],
                    )?;
                    let is_oldest_first: Option<String> = c
                        .prepare_cached("SELECT meta FROM albums WHERE id = ?")?
                        .query_row([id], |row| row.get(0))
                        .map_err(|error| match error {
                            rusqlite::Error::QueryReturnedNoRows => ClientError::NotFound,
                            other => other.into(),
                        })?;
                    let sort = is_oldest_first
                        .and_then(|meta| serde_json::from_str::<Value>(&meta).ok())
                        .and_then(|meta| Some(meta.get("sort")?.as_str()? == "oldest_first"));
                    if sort == Some(true) {
                        rows.reverse();
                    }
                    rows
                }
                TimelineScope::Person { person_id } => {
                    let people = records::merged_ids(c, Id::parse(person_id)?)?;
                    let mut files = HashSet::new();
                    for person in people {
                        files.extend(db::ids(
                            c,
                            "SELECT DISTINCT file_id FROM faces WHERE person = ? AND bad = 0",
                            [person],
                        )?);
                    }
                    let mut rows = select(c, "own AND trashed_at IS NULL", [])?;
                    rows.retain(|row| files.contains(&row.id));
                    rows
                }
                TimelineScope::Stack { stack_id } => {
                    let id = Id::parse(stack_id)?;
                    let stacks = stacks(c)?;
                    let stack = stacks.all.get(&id).ok_or(ClientError::NotFound)?;
                    let mut rows = select(c, "own AND trashed_at IS NULL", [])?;
                    rows.retain(|row| stack.files.contains(&row.id));
                    rows.sort_by_key(|row| row.id != stack.best);
                    rows
                }
            };
            Ok(Timeline {
                rows: finish(rows, &favorites),
            })
        })
    }
}

fn select(c: &Connection, filter: &str, bind: impl rusqlite::Params) -> Result<Vec<Row>> {
    let sql = format!(
        "SELECT id, taken_at, tz, width, height, duration_ms, tiny, live_file, video, own,
                live_role
         FROM files WHERE taken_at IS NOT NULL AND {filter} ORDER BY taken_at DESC, id"
    );
    let mut statement = c.prepare_cached(&sql)?;
    let mut rows = statement.query(bind)?;
    let mut result = Vec::new();
    while let Some(row) = rows.next()? {
        result.push(Row {
            id: row.get(0)?,
            taken_at: row.get(1)?,
            tz: row.get(2)?,
            width: row.get(3)?,
            height: row.get(4)?,
            duration_ms: row.get(5)?,
            tiny: row.get::<_, Option<Vec<u8>>>(6)?.map(Vec::into_boxed_slice),
            live_file: row.get(7)?,
            stack: None,
            is_video: row.get(8)?,
            is_own: row.get(9)?,
            is_live_video: row.get::<_, Option<bool>>(10)?.unwrap_or(false),
            is_favorite: false,
        });
    }
    Ok(result)
}

/// Shows a Live Photo once. A half whose partner is missing stands for itself.
fn finish(mut rows: Vec<Row>, favorites: &HashSet<Id>) -> Vec<Row> {
    let (mut photos, mut videos) = (HashMap::new(), HashSet::new());
    for row in &rows {
        if let Some(partner) = row.live_file {
            if row.is_live_video {
                videos.insert(row.id);
            } else {
                photos.insert(row.id, partner);
            }
        }
    }
    rows.retain_mut(|row| {
        row.is_favorite = favorites.contains(&row.id);
        let Some(partner) = row.live_file else {
            return true;
        };
        if row.is_live_video {
            row.live_file = None;
            return photos.get(&partner) != Some(&row.id);
        }
        if !videos.contains(&partner) {
            row.live_file = None;
        }
        true
    });
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_match_the_calendar() {
        let day = 86_400_000;
        assert_eq!(date(0), (1970, 1, 1));
        assert_eq!(date(-1), (1969, 12, 31));
        assert_eq!(date(day * 11_016), (2000, 2, 29));
        assert_eq!(date(1_767_000_000_000), (2025, 12, 29));
        assert_eq!(date(-62_135_596_800_000), (1, 1, 1));
        assert_eq!(date(253_402_300_799_000), (9999, 12, 31));
    }

    /// Only meaningful with `--release -- --ignored --nocapture`.
    #[test]
    #[ignore = "measurement"]
    fn lists_100_000_files_in_under_300_ms() {
        use photo_core::{KdfParams, NewAccount};
        use rusqlite::params;

        use crate::{
            http::{Http, ServerUrl},
            session::{Directories, Start},
            types::LocalFileState,
        };

        let directory = tempfile::tempdir().unwrap();
        let new = NewAccount::create("x", KdfParams::new(65_536, 3).unwrap()).unwrap();
        let server = ServerUrl::parse("https://example.org", false).unwrap();
        let session = Session::start(
            &Directories {
                data: directory.path().join("data"),
                cache: directory.path().join("cache"),
            },
            Start {
                http: Http::new(server, "test").unwrap(),
                token: "token-token-token-token".to_owned().into(),
                email: String::new(),
                unlocked: new.unlocked,
                storage: new.record.storage,
                allow_http: false,
                is_new: true,
            },
        )
        .unwrap();
        session
            .db
            .write(|t| {
                let mut insert = t.prepare(
                    "INSERT INTO files (id, owner, own, revision, created_at, taken_at, tz, video,
                         width, height, tiny) VALUES (?, ?, 1, 1, 0, ?, 60, 0, 4032, 3024, ?)",
                )?;
                let mut record = t.prepare(
                    "INSERT INTO records (id, album_id, revision, kind, target, json)
                     VALUES (?, ?, 1, 'favorite', ?, '{\"on\":{\"value\":true,\"at\":1}}')",
                )?;
                let mut blob =
                    t.prepare("INSERT INTO blobs (file_id, kind, size) VALUES (?, 'original', 1)")?;
                let mut local =
                    t.prepare("INSERT INTO local_files (local_id, file_id) VALUES (?, ?)")?;
                for n in 0..100_000_i64 {
                    let id = Id::random()?;
                    let taken_at = 1_500_000_000_000 + (n * 7919 % 100_000) * 2_500_000;
                    insert.execute(params![id, session.account, taken_at, [7_u8; 25]])?;
                    if n % 2 == 0 {
                        blob.execute(params![id])?;
                        local.execute(params![format!("{n}/L0/001"), id])?;
                    }
                    if n % 50 == 0 {
                        record.execute(params![id, PRIVATE, id])?;
                    }
                }
                Ok(())
            })
            .unwrap();
        for _ in 0..5 {
            let start = std::time::Instant::now();
            let timeline = session.timeline(&TimelineScope::Library).unwrap();
            let sections = timeline.sections(SectionBy::Month, 60);
            let list = start.elapsed();
            let items = timeline.items(0, 100_000);
            let all = start.elapsed();
            println!("list and sections {list:?}, with all items as values {all:?}");
            assert_eq!((items.len(), sections.len() > 12), (100_000, true));
            assert!(all.as_millis() < 300);
            let start = std::time::Instant::now();
            let local = session.local_files().unwrap();
            println!("50,000 local files {:?}", start.elapsed());
            assert_eq!(local.len(), 50_000);
            assert!(local.iter().all(|file| file.state == LocalFileState::Saved));
        }
    }
}
