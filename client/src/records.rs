//! Favourites, archive, stacks, people, settings, comments and likes. Every change is
//! written locally first, so it also works offline. `Session::sync` sends it later.

use std::collections::{BTreeMap, HashMap, HashSet};

use photo_core::Context;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use crate::{
    ClientError, Result, Session,
    albums::parse_ids,
    db,
    encoding::{Id, from_base64, now_ms, to_base64},
    model::{self, Document},
    sync::{PRIVATE, store_record},
    timeline,
    types::{
        AutoShare, Comment, DetectedFace, Face, FaceBox, FaceChange, FaceRef, Like, Person,
        Setting, Stack, StackSource,
    },
};

const MAX_FACES: usize = 500;
const MAX_EMBEDDING: usize = 2048;

pub(crate) fn flag(value: &Value, field: &str) -> bool {
    inner(value, field)
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

fn inner<'a>(value: &'a Value, field: &str) -> Option<&'a Value> {
    value.get(field)?.get("value")
}

fn inner_str<'a>(value: &'a Value, field: &str) -> Option<&'a str> {
    inner(value, field)?.as_str()
}

/// `{value, at}` that is newer than the one it replaces, even if this device's clock is behind.
fn stamped(old: Option<&Value>, value: impl Into<Value>) -> Value {
    let now = now_ms();
    let before = old
        .and_then(|old| old.get("at"))
        .and_then(Value::as_i64)
        .filter(|at| *at < now + 24 * 60 * 60 * 1000);
    let at = before.map_or(now, |before| now.max(before + 1));
    json!({"value": value.into(), "at": at})
}

fn set_stamped(map: &mut Map<String, Value>, field: &str, value: impl Into<Value>) {
    let new = stamped(map.get(field), value);
    map.insert(field.to_owned(), new);
}

fn object<'a>(map: &'a mut Map<String, Value>, field: &str) -> Result<&'a mut Map<String, Value>> {
    map.entry(field)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| ClientError::invalid(field))
}

fn find(c: &Connection, album: Id, id: Id) -> Result<Option<Value>> {
    let json: Option<Option<String>> = c
        .prepare_cached("SELECT json FROM records WHERE album_id = ? AND id = ? AND deleted = 0")?
        .query_row([album, id], |row| row.get(0))
        .optional()?;
    match json {
        None => Ok(None),
        // It exists but could not be decrypted. Replacing it would lose its content.
        Some(None) => Err(ClientError::Decrypt),
        Some(Some(json)) => serde_json::from_str(&json)
            .map(Some)
            .map_err(|_| ClientError::invalid("record")),
    }
}

fn of_kind(c: &Connection, kind: &str) -> Result<Vec<(Id, Value)>> {
    let mut statement = c.prepare_cached(
        "SELECT id, json FROM records WHERE album_id = ? AND kind = ? AND deleted = 0
             AND json IS NOT NULL ORDER BY id",
    )?;
    let rows = statement.query_map(params![PRIVATE, kind], |row| {
        Ok((row.get::<_, Id>(0)?, row.get::<_, String>(1)?))
    })?;
    let mut result = Vec::new();
    for row in rows {
        let (id, json) = row?;
        if let Ok(value) = serde_json::from_str(&json) {
            result.push((id, value));
        }
    }
    Ok(result)
}

/// Everything that was ever put into each burst and not taken out again.
pub(crate) fn bursts(c: &Connection) -> Result<Vec<Vec<Id>>> {
    let is_burst = |value: &Value| value.get("source").and_then(Value::as_str) == Some("burst");
    let of = |value: &Value| {
        let members = value.get("members").and_then(Value::as_object);
        let members = members.into_iter().flatten();
        members
            .filter(|(_, state)| state.get("value").and_then(Value::as_bool) == Some(true))
            .filter_map(|(file, _)| file.parse().ok())
            .collect()
    };
    Ok(of_kind(c, "stack")?
        .iter()
        .filter(|(_, value)| is_burst(value) && !flag(value, "dissolved"))
        .map(|(_, value)| of(value))
        .collect())
}

pub(crate) fn is_on(c: &Connection, kind: &str, file: Id) -> Result<bool> {
    let json: Option<String> = c
        .prepare_cached(
            "SELECT json FROM records WHERE album_id = ? AND kind = ? AND target = ?
                 AND deleted = 0",
        )?
        .query_row(params![PRIVATE, kind, file], |row| row.get(0))
        .optional()?
        .flatten();
    Ok(json
        .and_then(|json| serde_json::from_str::<Value>(&json).ok())
        .is_some_and(|value| flag(&value, "on")))
}

pub(crate) fn switched_on(c: &Connection, kind: &str) -> Result<HashSet<Id>> {
    let mut statement = c.prepare_cached(
        "SELECT target FROM records WHERE album_id = ? AND kind = ? AND deleted = 0
             AND target IS NOT NULL AND json_extract(json, '$.on.value') = 1",
    )?;
    let rows = statement.query_map(params![PRIVATE, kind], |row| row.get(0))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

struct People {
    all: BTreeMap<Id, Value>,
}

impl People {
    fn load(c: &Connection) -> Result<Self> {
        Ok(Self {
            all: of_kind(c, "person")?.into_iter().collect(),
        })
    }

    /// Follows merges. Two devices may have merged in a circle, then the smallest id wins.
    fn root(&self, id: Id) -> Id {
        let mut seen = vec![id];
        let mut current = id;
        while let Some(next) = self
            .all
            .get(&current)
            .and_then(|person| inner_str(person, "merged_into"))
            .and_then(|next| next.parse::<Id>().ok())
            .filter(|next| self.all.contains_key(next))
        {
            if let Some(start) = seen.iter().position(|known| *known == next) {
                return seen.iter().skip(start).min().copied().unwrap_or(next);
            }
            seen.push(next);
            current = next;
        }
        current
    }
}

/// The person and everyone merged into it.
pub(crate) fn merged_ids(c: &Connection, person: Id) -> Result<Vec<Id>> {
    let people = People::load(c)?;
    let root = people.root(person);
    let mut ids: Vec<Id> = people
        .all
        .keys()
        .copied()
        .filter(|id| people.root(*id) == root)
        .collect();
    if ids.is_empty() {
        ids.push(person);
    }
    Ok(ids)
}

impl Session {
    pub(crate) fn derived_id(&self, kind: &str, targets: &[&[u8]]) -> Result<Id> {
        let context = match targets {
            [one] => Context::new([kind.as_bytes(), one]),
            [one, two] => Context::new([kind.as_bytes(), one, two]),
            _ => return Err(ClientError::input("target")),
        };
        Ok(Id(self.unlocked.record_id(&context)?))
    }

    /// Creates the record if it does not exist yet.
    pub(crate) fn edit_record(
        &self,
        t: &Transaction<'_>,
        album: Id,
        id: Id,
        kind: &str,
        edit: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<()> {
        let mut document = match find(t, album, id)? {
            Some(Value::Object(map)) => Document(map),
            Some(_) => return Err(ClientError::invalid("record")),
            None => {
                let mut new = Document::new();
                new.set("kind", kind);
                new
            }
        };
        document.check_writable()?;
        edit(&mut document.0)?;
        let value = Value::from(document.0);
        // The box around it and base64 must also fit into the limit of 256 KiB.
        if value.to_string().len() > 250 * 1024 {
            return Err(ClientError::input("size"));
        }
        let author = (album != PRIVATE).then_some(self.account);
        t.prepare_cached(
            "INSERT INTO records (id, album_id, author, revision, dirty) VALUES (?, ?, ?, 0, 1)
             ON CONFLICT (album_id, id) DO UPDATE SET dirty = dirty + 1, deleted = 0",
        )?
        .execute(params![id, album, author])?;
        store_record(t, album, id, &value)
    }

    pub(crate) fn delete_record(t: &Transaction<'_>, album: Id, id: Id) -> Result<()> {
        let changed = t
            .prepare_cached(
                "UPDATE records SET deleted = 1, dirty = dirty + 1 WHERE album_id = ? AND id = ?",
            )?
            .execute([album, id])?;
        if changed == 0 {
            return Err(ClientError::NotFound);
        }
        Ok(())
    }

    fn switch(&self, kind: &str, file_ids: &[String], on: bool) -> Result<()> {
        let ids = parse_ids(file_ids)?;
        self.db.write(|t| {
            for file in ids {
                if is_on(t, kind, file)? == on {
                    continue;
                }
                let id = self.derived_id(kind, &[file.bytes()])?;
                self.edit_record(t, PRIVATE, id, kind, |map| {
                    map.insert("file_id".to_owned(), file.to_string().into());
                    set_stamped(map, "on", on);
                    Ok(())
                })?;
            }
            Ok(())
        })
    }

    pub fn set_favorite(&self, file_ids: &[String], is_favorite: bool) -> Result<()> {
        self.switch("favorite", file_ids, is_favorite)
    }

    pub fn set_archived(&self, file_ids: &[String], is_archived: bool) -> Result<()> {
        self.switch("archive", file_ids, is_archived)
    }

    pub fn stacks(&self) -> Result<Vec<Stack>> {
        self.db.read(|c| {
            let sources: HashMap<Id, Value> = of_kind(c, "stack")?.into_iter().collect();
            let mut stacks: Vec<Stack> = timeline::stacks(c)?
                .all
                .into_iter()
                .map(|(id, stack)| Stack {
                    id: id.to_string(),
                    file_ids: stack.files.iter().map(Id::to_string).collect(),
                    best_file_id: stack.best.to_string(),
                    source: match sources
                        .get(&id)
                        .and_then(|value| value.get("source")?.as_str())
                    {
                        Some("similar") => StackSource::Similar,
                        Some("burst") => StackSource::Burst,
                        _ => StackSource::Manual,
                    },
                })
                .collect();
            stacks.sort_by(|a, b| a.id.cmp(&b.id));
            Ok(stacks)
        })
    }

    pub fn create_stack(
        &self,
        file_ids: &[String],
        best_file_id: &str,
        source: StackSource,
    ) -> Result<String> {
        let files = parse_ids(file_ids)?;
        let best = Id::parse(best_file_id)?;
        if files.len() < 2 || files.len() > 500 || !files.contains(&best) {
            return Err(ClientError::input("file_ids"));
        }
        let id = Id::random()?;
        self.db.write(|t| {
            // A photo belongs to one stack. Without this the older one would win.
            for (other, value) in of_kind(t, "stack")? {
                let members = value.get("members");
                let shared: Vec<&Id> = files
                    .iter()
                    .filter(|file| members.is_some_and(|members| flag(members, &file.to_string())))
                    .collect();
                if !shared.is_empty() && !flag(&value, "dissolved") {
                    self.edit_record(t, PRIVATE, other, "stack", |map| {
                        let members = object(map, "members")?;
                        for file in shared {
                            set_stamped(members, &file.to_string(), false);
                        }
                        Ok(())
                    })?;
                }
            }
            self.edit_record(t, PRIVATE, id, "stack", |map| {
                let members = object(map, "members")?;
                for file in &files {
                    set_stamped(members, &file.to_string(), true);
                }
                set_stamped(map, "best", best.to_string());
                let source = match source {
                    StackSource::Similar => "similar",
                    StackSource::Burst => "burst",
                    StackSource::Manual => "manual",
                };
                map.insert("source".to_owned(), source.into());
                Ok(())
            })
        })?;
        Ok(id.to_string())
    }

    fn edit_existing(
        &self,
        id: &str,
        kind: &str,
        edit: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<()> {
        let id = Id::parse(id)?;
        self.db.write(|t| {
            let known = find(t, PRIVATE, id)?.ok_or(ClientError::NotFound)?;
            if known.get("kind").and_then(Value::as_str) != Some(kind) {
                return Err(ClientError::NotFound);
            }
            self.edit_record(t, PRIVATE, id, kind, edit)
        })
    }

    pub fn set_best_in_stack(&self, stack_id: &str, file_id: &str) -> Result<()> {
        let file = Id::parse(file_id)?;
        self.edit_existing(stack_id, "stack", |map| {
            set_stamped(map, "best", file.to_string());
            Ok(())
        })
    }

    pub fn remove_from_stack(&self, stack_id: &str, file_ids: &[String]) -> Result<()> {
        let files = parse_ids(file_ids)?;
        self.edit_existing(stack_id, "stack", |map| {
            let members = object(map, "members")?;
            for file in files {
                set_stamped(members, &file.to_string(), false);
            }
            Ok(())
        })
    }

    /// The photos stay, each one on its own again.
    pub fn dissolve_stack(&self, stack_id: &str) -> Result<()> {
        self.edit_existing(stack_id, "stack", |map| {
            set_stamped(map, "dissolved", true);
            Ok(())
        })
    }

    pub fn restore_stack(&self, stack_id: &str) -> Result<()> {
        self.edit_existing(stack_id, "stack", |map| {
            set_stamped(map, "dissolved", false);
            Ok(())
        })
    }

    /// Without those that were merged into others. Most photos first.
    pub fn people(&self) -> Result<Vec<Person>> {
        self.db.read(|c| {
            let people = People::load(c)?;
            let mut files: HashMap<Id, HashSet<Id>> = HashMap::new();
            let mut statement = c.prepare_cached(
                "SELECT DISTINCT person, file_id FROM faces JOIN files ON id = file_id
                 WHERE person IS NOT NULL AND bad = 0 AND trashed_at IS NULL",
            )?;
            let rows =
                statement.query_map([], |row| Ok((row.get::<_, Id>(0)?, row.get::<_, Id>(1)?)))?;
            for row in rows {
                let (person, file) = row?;
                files.entry(people.root(person)).or_default().insert(file);
            }
            let mut result: Vec<Person> = people
                .all
                .iter()
                .filter(|(id, _)| people.root(**id) == **id)
                .map(|(id, value)| Person {
                    id: id.to_string(),
                    name: inner_str(value, "name")
                        .map(|name| model::clean(name, 200))
                        .filter(|name| !name.is_empty()),
                    is_ignored: inner_str(value, "state") == Some("ignored"),
                    cover: inner(value, "cover").and_then(|cover| {
                        Some(FaceRef {
                            file_id: cover
                                .get("file_id")?
                                .as_str()?
                                .parse::<Id>()
                                .ok()?
                                .to_string(),
                            face_id: model::clean(cover.get("face_id")?.as_str()?, 64),
                        })
                    }),
                    file_count: files
                        .get(id)
                        .and_then(|files| u32::try_from(files.len()).ok())
                        .unwrap_or(0),
                })
                .collect();
            result.sort_by(|a, b| b.file_count.cmp(&a.file_count).then(a.id.cmp(&b.id)));
            Ok(result)
        })
    }

    pub fn create_person(&self, name: Option<&str>) -> Result<String> {
        let name = name
            .map(|name| model::check_text("name", name, 200))
            .transpose()?;
        let id = Id::random()?;
        self.db.write(|t| {
            self.edit_record(t, PRIVATE, id, "person", |map| {
                set_stamped(map, "state", "visible");
                if let Some(name) = name {
                    set_stamped(map, "name", name);
                }
                Ok(())
            })
        })?;
        Ok(id.to_string())
    }

    /// An empty name makes the person unnamed again.
    pub fn rename_person(&self, person_id: &str, name: &str) -> Result<()> {
        let name = model::check_text("name", name, 200)?;
        self.edit_existing(person_id, "person", |map| {
            set_stamped(map, "name", name);
            Ok(())
        })
    }

    pub fn set_person_ignored(&self, person_id: &str, is_ignored: bool) -> Result<()> {
        let state = if is_ignored { "ignored" } else { "visible" };
        self.edit_existing(person_id, "person", |map| {
            set_stamped(map, "state", state);
            Ok(())
        })
    }

    pub fn set_person_cover(&self, person_id: &str, cover: &FaceRef) -> Result<()> {
        let file = Id::parse(&cover.file_id)?;
        let value = json!({"file_id": file.to_string(), "face_id": cover.face_id});
        self.edit_existing(person_id, "person", |map| {
            set_stamped(map, "cover", value);
            Ok(())
        })
    }

    /// Can be undone with `split_person`, because the faces keep their own person.
    pub fn merge_people(&self, from_id: &str, into_id: &str) -> Result<()> {
        let (from, into) = (Id::parse(from_id)?, Id::parse(into_id)?);
        let root = self.db.read(|c| {
            let people = People::load(c)?;
            if !people.all.contains_key(&from) || !people.all.contains_key(&into) {
                return Err(ClientError::NotFound);
            }
            Ok(people.root(into))
        })?;
        if from == root {
            return Err(ClientError::input("into_id"));
        }
        self.edit_existing(from_id, "person", |map| {
            set_stamped(map, "merged_into", root.to_string());
            Ok(())
        })
    }

    pub fn split_person(&self, person_id: &str) -> Result<()> {
        self.edit_existing(person_id, "person", |map| {
            set_stamped(map, "merged_into", Value::Null);
            Ok(())
        })
    }

    /// Result of the recognition on this device. Faces found before keep their person.
    pub fn save_faces(
        &self,
        file_id: &str,
        model_name: &str,
        faces: &[DetectedFace],
    ) -> Result<()> {
        let file = Id::parse(file_id)?;
        let model_name = model::check_text("model", model_name, 100)?;
        if faces.len() > MAX_FACES
            || faces.iter().any(|face| {
                face.embedding.len() > MAX_EMBEDDING
                    || !face.score.is_finite()
                    || face.embedding.iter().any(|number| !number.is_finite())
                    || !is_box(&face.area)
            })
        {
            return Err(ClientError::input("faces"));
        }
        let id = self.derived_id("faces", &[file.bytes()])?;
        let mut found = Map::new();
        for face in faces {
            let area = &face.area;
            let embedding: Vec<u8> = face
                .embedding
                .iter()
                .flat_map(|number| number.to_le_bytes())
                .collect();
            found.insert(
                face_id(&model_name, area),
                json!({
                    "box": [area.x, area.y, area.width, area.height],
                    "score": face.score,
                    "embedding": to_base64(&embedding),
                }),
            );
        }
        let mut new = json!({
            "v": model::VERSION,
            "kind": "faces",
            "file_id": file.to_string(),
            "model": model_name,
            "scanned_at": now_ms(),
        });
        if let Some(map) = new.as_object_mut() {
            map.insert("faces".to_owned(), found.clone().into());
        }
        self.db.write(|t| {
            self.edit_record(t, PRIVATE, id, "faces", |map| {
                if map.contains_key("faces") {
                    let old = Value::from(map.clone());
                    new = crate::merge::merge(&old, &new, now_ms());
                }
                if let Value::Object(mut merged) = new {
                    // Faces the same model no longer finds are gone.
                    if let Some(faces) = merged.get_mut("faces").and_then(Value::as_object_mut) {
                        faces.retain(|id, _| found.contains_key(id));
                    }
                    *map = merged;
                }
                Ok(())
            })
        })
    }

    /// Which own photos still have to be scanned with this model, newest first.
    pub fn files_without_faces(&self, model_name: &str, limit: u32) -> Result<Vec<String>> {
        self.db.read(|c| {
            Ok(db::ids(
                c,
                "SELECT f.id FROM files f WHERE f.own AND f.video = 0 AND f.trashed_at IS NULL
                     AND NOT EXISTS (SELECT 1 FROM records r WHERE r.album_id = ?1
                         AND r.kind = 'faces' AND r.target = f.id AND r.deleted = 0
                         AND json_extract(r.json, '$.model') = ?2)
                 ORDER BY f.taken_at DESC LIMIT ?3",
                params![PRIVATE, model_name, limit],
            )?
            .iter()
            .map(Id::to_string)
            .collect())
        })
    }

    pub fn faces_in_file(&self, file_id: &str) -> Result<Vec<Face>> {
        let file = Id::parse(file_id)?;
        self.db.read(|c| {
            let people = People::load(c)?;
            let id = self.derived_id("faces", &[file.bytes()])?;
            Ok(find(c, PRIVATE, id)?
                .map(|value| read_faces(&value, file, &people))
                .unwrap_or_default())
        })
    }

    /// All faces with their embeddings, for grouping and suggestions on this device.
    pub fn all_faces(&self) -> Result<Vec<Face>> {
        self.db.read(|c| {
            let people = People::load(c)?;
            let mut statement = c.prepare_cached(
                "SELECT target, json FROM records JOIN files f ON f.id = target
                 WHERE album_id = ? AND kind = 'faces' AND deleted = 0 AND f.trashed_at IS NULL",
            )?;
            let rows = statement.query_map([PRIVATE], |row| {
                Ok((row.get::<_, Id>(0)?, row.get::<_, String>(1)?))
            })?;
            let mut faces = Vec::new();
            for row in rows {
                let (file, json) = row?;
                if let Ok(value) = serde_json::from_str(&json) {
                    faces.extend(read_faces(&value, file, &people));
                }
            }
            Ok(faces)
        })
    }

    pub fn change_face(&self, face: &FaceRef, change: &FaceChange) -> Result<()> {
        let file = Id::parse(&face.file_id)?;
        let id = self.derived_id("faces", &[file.bytes()])?;
        self.db.write(|t| {
            if find(t, PRIVATE, id)?.is_none() {
                return Err(ClientError::NotFound);
            }
            self.edit_record(t, PRIVATE, id, "faces", |map| {
                let entry = object(map, "faces")?
                    .get_mut(&face.face_id)
                    .and_then(Value::as_object_mut)
                    .ok_or(ClientError::NotFound)?;
                match change {
                    FaceChange::Assign { person_id, by_user } => {
                        let person = Id::parse(person_id)?.to_string();
                        let decided = entry
                            .get("by_user")
                            .and_then(|by| by.get("value"))
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        // The grouping must not overrule a person.
                        if decided && !by_user {
                            return Ok(());
                        }
                        set_stamped(entry, "person", person.clone());
                        set_stamped(entry, "by_user", *by_user);
                        if *by_user {
                            let rejected = object(entry, "rejected")?;
                            if rejected.contains_key(&person) {
                                set_stamped(rejected, &person, false);
                            }
                        }
                    }
                    FaceChange::Reject { person_id } => {
                        let person = Id::parse(person_id)?.to_string();
                        set_stamped(object(entry, "rejected")?, &person, true);
                        set_stamped(entry, "person", Value::Null);
                        set_stamped(entry, "by_user", false);
                    }
                    FaceChange::AllowAgain { person_id } => {
                        let person = Id::parse(person_id)?.to_string();
                        set_stamped(object(entry, "rejected")?, &person, false);
                    }
                    FaceChange::Unassign => {
                        set_stamped(entry, "person", Value::Null);
                        set_stamped(entry, "by_user", false);
                    }
                    FaceChange::SetBad { is_bad } => set_stamped(entry, "bad", *is_bad),
                }
                Ok(())
            })
        })
    }

    /// Deletes everything about faces and people, on all devices after the next sync.
    pub fn delete_face_data(&self) -> Result<()> {
        self.db.write(|t| {
            t.execute(
                "UPDATE records SET deleted = 1, dirty = dirty + 1, json = NULL, sealed = NULL
                 WHERE album_id = ? AND kind IN ('faces', 'person', 'auto_share')",
                [PRIVATE],
            )?;
            t.execute("DELETE FROM faces", [])?;
            Ok(())
        })
    }

    pub fn auto_shares(&self) -> Result<Vec<AutoShare>> {
        self.db.read(|c| {
            Ok(of_kind(c, "auto_share")?
                .iter()
                .filter_map(|(_, value)| {
                    let id = |text: &str| text.parse::<Id>().ok().map(|id| id.to_string());
                    Some(AutoShare {
                        person_id: id(value.get("person_id")?.as_str()?)?,
                        album_id: id(inner_str(value, "album_id")?)?,
                        enabled: flag(value, "enabled"),
                        withdrawn_file_ids: value
                            .get("withdrawn")
                            .and_then(Value::as_object)
                            .into_iter()
                            .flatten()
                            .filter(|(_, state)| {
                                state.get("value").and_then(Value::as_bool) == Some(true)
                            })
                            .filter_map(|(file, _)| id(file))
                            .collect(),
                    })
                })
                .collect())
        })
    }

    /// Stores the wish. The app adds the photos to the album with `add_to_album`.
    pub fn set_auto_share(&self, share: &AutoShare) -> Result<()> {
        let person = Id::parse(&share.person_id)?;
        let album = Id::parse(&share.album_id)?;
        let withdrawn = parse_ids(&share.withdrawn_file_ids)?;
        let id = self.derived_id("auto_share", &[person.bytes()])?;
        self.db.write(|t| {
            self.edit_record(t, PRIVATE, id, "auto_share", |map| {
                map.insert("person_id".to_owned(), person.to_string().into());
                set_stamped(map, "album_id", album.to_string());
                set_stamped(map, "enabled", share.enabled);
                let known = object(map, "withdrawn")?;
                let names: HashSet<String> = withdrawn.iter().map(Id::to_string).collect();
                let all: HashSet<String> = known.keys().chain(&names).cloned().collect();
                for name in all {
                    let is_withdrawn = names.contains(&name);
                    let before = known
                        .get(&name)
                        .and_then(|state| state.get("value"))
                        .and_then(Value::as_bool);
                    if before != Some(is_withdrawn) {
                        set_stamped(known, &name, is_withdrawn);
                    }
                }
                Ok(())
            })
        })
    }

    /// Settings that follow the account, not the device.
    pub fn settings(&self) -> Result<Vec<Setting>> {
        let id = self.derived_id("settings", &[b"settings"])?;
        self.db.read(|c| {
            Ok(find(c, PRIVATE, id)?
                .as_ref()
                .and_then(|value| value.get("values")?.as_object())
                .into_iter()
                .flatten()
                .filter_map(|(name, value)| {
                    Some(Setting {
                        name: name.clone(),
                        value_json: value.get("value")?.to_string(),
                    })
                })
                .collect())
        })
    }

    pub fn set_setting(&self, name: &str, value_json: &str) -> Result<()> {
        let name = model::check_text("name", name, 100)?;
        let value: Value =
            serde_json::from_str(value_json).map_err(|_| ClientError::input("value_json"))?;
        let id = self.derived_id("settings", &[b"settings"])?;
        self.db.write(|t| {
            self.edit_record(t, PRIVATE, id, "settings", |map| {
                set_stamped(object(map, "values")?, &name, value);
                Ok(())
            })
        })
    }

    /// Oldest first. Without `file_id` all comments of the album.
    pub fn comments(&self, album_id: &str, file_id: Option<&str>) -> Result<Vec<Comment>> {
        let album = Id::parse(album_id)?;
        let file = file_id.map(Id::parse).transpose()?;
        let mut comments: Vec<Comment> = self
            .album_records(album, "comment", file)?
            .into_iter()
            .filter_map(|record| {
                let value = &record.value;
                Some(Comment {
                    id: record.id.to_string(),
                    album_id: album.to_string(),
                    file_id: record.target.map(|file| file.to_string()),
                    is_own: record.author == self.account,
                    author_id: record.author.to_string(),
                    author_email: record.email,
                    text: Some(model::clean_lines(value.get("text")?.as_str()?, 4000))
                        .filter(|text| !text.is_empty())?,
                    created_at: value.get("at")?.as_i64()?,
                    edited_at: value.get("edited_at").and_then(Value::as_i64),
                    reply_to: value
                        .get("reply_to")
                        .and_then(Value::as_str)
                        .and_then(|id| id.parse::<Id>().ok())
                        .map(|id| id.to_string()),
                })
            })
            .collect();
        comments.sort_by(|a, b| a.created_at.cmp(&b.created_at).then(a.id.cmp(&b.id)));
        Ok(comments)
    }

    pub fn add_comment(
        &self,
        album_id: &str,
        file_id: Option<&str>,
        text: &str,
        reply_to: Option<&str>,
    ) -> Result<String> {
        let album = Id::parse(album_id)?;
        let file = file_id.map(Id::parse).transpose()?;
        let reply_to = reply_to.map(Id::parse).transpose()?;
        let text = comment_text(text)?;
        self.album_state(album)?;
        let id = Id::random()?;
        self.db.write(|t| {
            self.edit_record(t, album, id, "comment", |map| {
                if let Some(file) = file {
                    map.insert("file_id".to_owned(), file.to_string().into());
                }
                if let Some(reply_to) = reply_to {
                    map.insert("reply_to".to_owned(), reply_to.to_string().into());
                }
                map.insert("text".to_owned(), text.into());
                map.insert("at".to_owned(), now_ms().into());
                Ok(())
            })
        })?;
        Ok(id.to_string())
    }

    pub fn edit_comment(&self, album_id: &str, comment_id: &str, text: &str) -> Result<()> {
        let (album, id) = (Id::parse(album_id)?, Id::parse(comment_id)?);
        let text = comment_text(text)?;
        self.db.write(|t| {
            if author(t, album, id)? != self.account {
                return Err(ClientError::Forbidden);
            }
            self.edit_record(t, album, id, "comment", |map| {
                map.insert("text".to_owned(), text.into());
                map.insert("edited_at".to_owned(), now_ms().into());
                Ok(())
            })
        })
    }

    /// Own comments, and as the owner of the album also those of others.
    pub fn delete_comment(&self, album_id: &str, comment_id: &str) -> Result<()> {
        let (album, id) = (Id::parse(album_id)?, Id::parse(comment_id)?);
        let is_owner = self.album_state(album)?.role == crate::types::AlbumRole::Owner;
        self.db.write(|t| {
            if author(t, album, id)? != self.account && !is_owner {
                return Err(ClientError::Forbidden);
            }
            Self::delete_record(t, album, id)
        })
    }

    /// One per person, oldest first.
    pub fn likes(&self, album_id: &str, file_id: &str) -> Result<Vec<Like>> {
        let (album, file) = (Id::parse(album_id)?, Id::parse(file_id)?);
        let mut likes: Vec<Like> = self
            .album_records(album, "like", Some(file))?
            .into_iter()
            .filter_map(|record| {
                Some(Like {
                    is_own: record.author == self.account,
                    author_id: record.author.to_string(),
                    author_email: record.email,
                    at: record.value.get("at")?.as_i64()?,
                })
            })
            .collect();
        likes.sort_by(|a, b| a.at.cmp(&b.at).then(a.author_id.cmp(&b.author_id)));
        let mut seen = HashSet::new();
        likes.retain(|like| seen.insert(like.author_id.clone()));
        Ok(likes)
    }

    pub fn set_like(&self, album_id: &str, file_id: &str, is_liked: bool) -> Result<()> {
        let (album, file) = (Id::parse(album_id)?, Id::parse(file_id)?);
        self.album_state(album)?;
        let id = self.derived_id("like", &[album.bytes(), file.bytes()])?;
        self.db.write(|t| {
            let is_there = find(t, album, id)?.is_some();
            if is_there == is_liked {
                return Ok(());
            }
            if !is_liked {
                return Self::delete_record(t, album, id);
            }
            self.edit_record(t, album, id, "like", |map| {
                map.insert("file_id".to_owned(), file.to_string().into());
                map.insert("at".to_owned(), now_ms().into());
                Ok(())
            })
        })
    }

    fn album_records(&self, album: Id, kind: &str, file: Option<Id>) -> Result<Vec<AlbumRecord>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT r.id, r.target, r.author, r.json, p.email FROM records r
                 LEFT JOIN people p ON p.account_id = r.author
                 WHERE r.album_id = ?1 AND r.kind = ?2 AND r.deleted = 0 AND r.json IS NOT NULL
                   AND r.author IS NOT NULL AND (?3 IS NULL OR r.target = ?3)",
            )?;
            let rows = statement.query_map(params![album, kind, file], |row| {
                Ok((
                    row.get::<_, Id>(0)?,
                    row.get::<_, Option<Id>>(1)?,
                    row.get::<_, Id>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, Option<String>>(4)?,
                ))
            })?;
            let mut records = Vec::new();
            for row in rows {
                let (id, target, author, json, email) = row?;
                if let Ok(value) = serde_json::from_str(&json) {
                    records.push(AlbumRecord {
                        id,
                        target,
                        author,
                        email: if author == self.account {
                            Some(self.email.clone())
                        } else {
                            email.filter(|email| !email.is_empty())
                        },
                        value,
                    });
                }
            }
            Ok(records)
        })
    }
}

struct AlbumRecord {
    id: Id,
    target: Option<Id>,
    author: Id,
    email: Option<String>,
    value: Value,
}

fn author(c: &Connection, album: Id, id: Id) -> Result<Id> {
    c.prepare_cached("SELECT author FROM records WHERE album_id = ? AND id = ?")?
        .query_row([album, id], |row| row.get(0))
        .optional()?
        .ok_or(ClientError::NotFound)
}

fn comment_text(text: &str) -> Result<String> {
    let text = model::check_text("text", text, 4000)?;
    if text.is_empty() {
        return Err(ClientError::input("text"));
    }
    Ok(text)
}

fn is_box(area: &FaceBox) -> bool {
    [area.x, area.y, area.width, area.height]
        .iter()
        .all(|number| (0.0..=1.0).contains(number))
}

/// The same face gets the same id on two devices.
fn face_id(model_name: &str, area: &FaceBox) -> String {
    let parts: Vec<String> = [area.x, area.y, area.width, area.height]
        .iter()
        .map(|number| format!("{:.0}", number * 1000.0))
        .collect();
    let digest = Sha256::new()
        .chain_update(model_name)
        .chain_update([0])
        .chain_update(parts.join(","))
        .finalize();
    hex::encode(digest.first_chunk::<8>().map_or(&[][..], |bytes| bytes))
}

fn read_faces(value: &Value, file: Id, people: &People) -> Vec<Face> {
    value
        .get("faces")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .take(MAX_FACES)
        .filter_map(|(id, face)| {
            let numbers: Vec<f64> = face
                .get("box")?
                .as_array()?
                .iter()
                .filter_map(Value::as_f64)
                .collect();
            let [x, y, width, height] = <[f64; 4]>::try_from(numbers).ok()?;
            let area = FaceBox {
                x,
                y,
                width,
                height,
            };
            let embedding = from_base64(face.get("embedding")?.as_str()?)?;
            let (numbers, rest) = embedding.as_chunks::<4>();
            if !is_box(&area) || !rest.is_empty() || numbers.len() > MAX_EMBEDDING {
                return None;
            }
            Some(Face {
                id: id.clone(),
                file_id: file.to_string(),
                area,
                score: face.get("score")?.as_f64()?,
                embedding: numbers.iter().map(|n| f32::from_le_bytes(*n)).collect(),
                person_id: inner_str(face, "person")
                    .and_then(|person| person.parse().ok())
                    .map(|person| people.root(person).to_string()),
                by_user: flag(face, "by_user"),
                rejected_person_ids: face
                    .get("rejected")
                    .and_then(Value::as_object)
                    .into_iter()
                    .flatten()
                    .filter(|(_, state)| state.get("value").and_then(Value::as_bool) == Some(true))
                    .filter_map(|(person, _)| person.parse::<Id>().ok())
                    .map(|person| people.root(person).to_string())
                    .collect(),
                is_bad: flag(face, "bad"),
            })
        })
        .collect()
}
