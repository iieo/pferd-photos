//! Faces and the people they belong to. A group is a person without a name, so naming one
//! changes a single record, however many photos it has. What a person decided always beats
//! the grouping on a device, see `merge` for how two devices agree.

use std::collections::{BTreeMap, HashMap, HashSet};

use rusqlite::{Connection, Transaction, params};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use crate::{
    ClientError, Result, Session,
    db::{self, meta, set_meta},
    encoding::{Id, from_base64, now_ms, to_base64},
    model,
    records::{after, find, flag, inner, inner_str, object, set_stamped},
    sync::{COMPLETE, PRIVATE},
    types::{
        DetectedFace, Face, FaceAction, FaceAnswer, FaceBox, FaceChange, FaceEdit, FaceGrouping,
        FaceProgress, FaceRef, FaceUndo, FaceVectors, Person,
    },
};

const MAX_FACES: usize = 500;
const MAX_EMBEDDING: usize = 2048;
/// All embeddings of a photo as text. The whole record has to stay below 250 KiB.
const MAX_EMBEDDINGS: usize = 150 * 1024;
const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// They carry the generation in which they were written.
pub(crate) const KINDS: [&str; 3] = ["faces", "person", "auto_share"];
/// Says which generation is valid. Everything from before was deleted, also what a device
/// without a connection still holds or changes.
pub(crate) const DATA: &str = "face_data";
const GENERATION: &str = "face_generation";
const SEARCH: &str = "face_search";

pub(crate) fn generation(c: &Connection) -> Result<i64> {
    let known = meta(c, GENERATION)?;
    Ok(known.and_then(|known| known.parse().ok()).unwrap_or(0))
}

fn generation_of(value: &Value) -> i64 {
    let generation = value.get("generation").and_then(Value::as_i64);
    generation.unwrap_or(0)
}

pub(crate) fn adopt_generation(t: &Connection, value: &Value) -> Result<()> {
    let new = generation_of(value);
    if new <= generation(t)? {
        return Ok(());
    }
    set_meta(t, GENERATION, &new.to_string())?;
    // Otherwise this device would soon have found everyone again.
    t.execute("DELETE FROM meta WHERE name = ?", [SEARCH])?;
    t.execute(
        "UPDATE records SET deleted = 1, dirty = dirty + 1, json = NULL, sealed = NULL
         WHERE album_id = ? AND kind IN ('faces', 'person', 'auto_share') AND NOT deleted
             AND coalesce(json_extract(json, '$.generation'), 0) < ?",
        params![PRIVATE, new],
    )?;
    for table in ["faces", "face_scans"] {
        t.execute(
            &format!(
                "DELETE FROM {table} WHERE file_id NOT IN (SELECT target FROM records
                 WHERE album_id = ? AND kind = 'faces' AND NOT deleted AND target IS NOT NULL)"
            ),
            [PRIVATE],
        )?;
    }
    Ok(())
}

/// What is looked up quickly from a record that was just stored.
pub(crate) fn adopt(t: &Connection, id: Id, target: Option<Id>, value: &Value) -> Result<()> {
    if generation_of(value) < generation(t)? {
        t.prepare_cached(
            "UPDATE records SET deleted = 1, dirty = dirty + 1, json = NULL
             WHERE album_id = ? AND id = ?",
        )?
        .execute([PRIVATE, id])?;
        return Ok(());
    }
    let (Some("faces"), Some(file)) = (value.get("kind").and_then(Value::as_str), target) else {
        return Ok(());
    };
    let model = value.get("model").and_then(Value::as_str);
    t.prepare_cached("INSERT OR REPLACE INTO face_scans (file_id, model) VALUES (?, ?)")?
        .execute(params![file, model.unwrap_or_default()])?;
    t.prepare_cached("DELETE FROM faces WHERE file_id = ?")?
        .execute([file])?;
    let faces = value.get("faces").and_then(Value::as_object);
    for (face_id, face) in faces.into_iter().flatten().take(MAX_FACES) {
        let score = face.get("score").and_then(Value::as_f64);
        let (Some(area), Some(score)) = (read_box(face), score) else {
            continue;
        };
        let person: Option<Id> = inner_str(face, "person").and_then(|id| id.parse().ok());
        let rejected = rejected_by(face)
            .iter()
            .map(Id::to_string)
            .collect::<Vec<_>>()
            .join(" ");
        t.prepare_cached(
            "INSERT INTO faces (file_id, face_id, person, by_user, bad, score, x, y, width,
                 height, rejected) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        )?
        .execute(params![
            file,
            face_id,
            person,
            flag(face, "by_user"),
            flag(face, "bad"),
            score,
            area.x,
            area.y,
            area.width,
            area.height,
            (!rejected.is_empty()).then_some(rejected),
        ])?;
    }
    Ok(())
}

/// The caller has seen the end of all changes, so a photo that is not here is gone.
pub(crate) fn forget_with_files(t: &Connection) -> Result<()> {
    let gone = "SELECT file_id FROM forgotten_files WHERE file_id NOT IN (SELECT id FROM files)";
    t.execute(
        &format!(
            "UPDATE records SET deleted = 1, dirty = dirty + 1, json = NULL, sealed = NULL
             WHERE album_id = ? AND kind = 'faces' AND NOT deleted AND target IN ({gone})"
        ),
        [PRIVATE],
    )?;
    for table in ["faces", "face_scans"] {
        t.execute(
            &format!("DELETE FROM {table} WHERE file_id IN ({gone})"),
            [],
        )?;
    }
    t.execute("DELETE FROM forgotten_files", [])?;
    Ok(())
}

/// The photos of a person and of everyone merged into them.
pub(crate) fn files_of(c: &Connection, person: Id) -> Result<HashSet<Id>> {
    let people = People::load(c)?;
    let root = people.root(person);
    let mut files = HashSet::new();
    for id in people.merged(root) {
        let rows = rows(c, "person = ?", [id])?;
        let faces = rows.iter().filter(|row| people.of(row) == Some(root));
        files.extend(faces.map(|row| row.file));
    }
    Ok(files)
}

struct Row {
    file: Id,
    id: String,
    person: Option<Id>,
    by_user: bool,
    is_bad: bool,
    score: f64,
    area: FaceBox,
    rejected: Vec<Id>,
}

fn rows(c: &Connection, filter: &str, bind: impl rusqlite::Params) -> Result<Vec<Row>> {
    let mut statement = c.prepare_cached(&format!(
        "SELECT file_id, face_id, person, by_user, bad, score, x, y, width, height, rejected
         FROM faces WHERE {filter} ORDER BY file_id, face_id"
    ))?;
    let rows = statement.query_map(bind, |row| {
        let rejected: Option<String> = row.get(10)?;
        Ok(Row {
            file: row.get(0)?,
            id: row.get(1)?,
            person: row.get(2)?,
            by_user: row.get(3)?,
            is_bad: row.get(4)?,
            score: row.get(5)?,
            area: FaceBox {
                x: row.get(6)?,
                y: row.get(7)?,
                width: row.get(8)?,
                height: row.get(9)?,
            },
            rejected: rejected
                .iter()
                .flat_map(|ids| ids.split(' '))
                .filter_map(|id| id.parse().ok())
                .collect(),
        })
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

const SHOWN: &str = "file_id IN (SELECT id FROM files WHERE trashed_at IS NULL)";

struct People {
    all: BTreeMap<Id, Value>,
    roots: HashMap<Id, Id>,
    /// Everyone who is the same as a root, including itself.
    merged: HashMap<Id, Vec<Id>>,
}

impl People {
    fn load(c: &Connection) -> Result<Self> {
        let mut statement = c.prepare_cached(
            "SELECT id, json FROM records INDEXED BY records_person
             WHERE album_id = ? AND kind = 'person' AND deleted = 0",
        )?;
        let rows = statement.query_map([PRIVATE], |row| {
            Ok((row.get::<_, Id>(0)?, row.get::<_, Option<String>>(1)?))
        })?;
        let mut all = BTreeMap::new();
        for row in rows {
            let (id, json) = row?;
            if let Some(value) = json.and_then(|json| serde_json::from_str(&json).ok()) {
                all.insert(id, value);
            }
        }
        let mut people = Self {
            all,
            roots: HashMap::new(),
            merged: HashMap::new(),
        };
        for id in people.all.keys() {
            let root = people.find_root(*id);
            people.roots.insert(*id, root);
            people.merged.entry(root).or_default().push(*id);
        }
        Ok(people)
    }

    /// Someone who is not merged into anyone.
    fn insert(&mut self, id: Id, value: Value) {
        if self.all.insert(id, value).is_none() {
            self.roots.insert(id, id);
            self.merged.insert(id, vec![id]);
        }
    }

    /// Two devices may have merged in a circle, then the smallest id wins.
    fn find_root(&self, id: Id) -> Id {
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

    /// Follows merges.
    fn root(&self, id: Id) -> Id {
        self.roots.get(&id).copied().unwrap_or(id)
    }

    fn known_root(&self, id: Id) -> Result<Id> {
        if self.all.contains_key(&id) {
            return Ok(self.root(id));
        }
        Err(ClientError::NotFound)
    }

    fn merged(&self, root: Id) -> Vec<Id> {
        self.merged.get(&root).cloned().unwrap_or_default()
    }

    /// Two devices may have named a group and turned the same name down at once. Then the
    /// face belongs to nobody until someone looks at it again.
    fn of(&self, row: &Row) -> Option<Id> {
        let root = self.known_root(row.person?).ok()?;
        (!row.rejected.iter().any(|id| self.root(*id) == root)).then_some(root)
    }

    /// Whether nobody has decided anything about where the face belongs since it was left out,
    /// with `rejected` as everybody it was not. A group with a new name counts as a decision
    /// about all of its faces.
    fn is_only_sorted(&self, face: &Value, rejected: &[Id]) -> bool {
        if flag(face, "by_user") || rejected_by(face).iter().any(|id| !rejected.contains(id)) {
            return false;
        }
        let at = |value: &Value, field: &str| value.get(field)?.get("at")?.as_i64();
        let since = at(face, "person").unwrap_or(0);
        let mut seen = HashSet::new();
        let mut next = inner_str(face, "person").and_then(|id| id.parse::<Id>().ok());
        while let Some(id) = next.filter(|id| seen.insert(*id)) {
            let Some(person) = self.all.get(&id) else {
                break;
            };
            next = inner_str(person, "merged_into").and_then(|id| id.parse().ok());
            let is_later = |field| at(person, field).is_some_and(|at| at >= since);
            if self.name(id).is_some() && is_later("name")
                || self.is_ignored(id) && is_later("state")
                || next.is_some() && is_later("merged_into")
            {
                return false;
            }
        }
        true
    }

    fn name(&self, id: Id) -> Option<String> {
        let name = model::clean(inner_str(self.all.get(&id)?, "name")?, 200);
        Some(name).filter(|name| !name.is_empty())
    }

    fn is_ignored(&self, id: Id) -> bool {
        let person = self.all.get(&id);
        person.and_then(|person| inner_str(person, "state")) == Some("ignored")
    }

    /// Neither named nor put aside.
    fn is_open(&self, id: Id) -> bool {
        self.all.contains_key(&id) && self.name(id).is_none() && !self.is_ignored(id)
    }

    /// Somebody has taken the name away, so what was put together under it counts no longer.
    fn lost_its_name(&self, id: Id) -> bool {
        let name = self.all.get(&id).and_then(|person| person.get("name"));
        name.and_then(|name| name.get("value"))
            .and_then(Value::as_str)
            == Some("")
    }

    fn rejected(&self, root: Id) -> HashSet<Id> {
        self.merged(root)
            .iter()
            .filter_map(|id| self.all.get(id))
            .flat_map(rejected_by)
            .map(|id| self.root(id))
            .filter(|id| *id != root)
            .collect()
    }

    fn face(&self, row: &Row) -> Face {
        let rejected: HashSet<Id> = row.rejected.iter().map(|id| self.root(*id)).collect();
        Face {
            id: row.id.clone(),
            file_id: row.file.to_string(),
            area: row.area,
            score: row.score,
            person_id: self.of(row).map(|person| person.to_string()),
            by_user: row.by_user,
            rejected_person_ids: names(rejected),
            is_bad: row.is_bad,
        }
    }
}

fn names(ids: HashSet<Id>) -> Vec<String> {
    let mut names: Vec<String> = ids.iter().map(Id::to_string).collect();
    names.sort_unstable();
    names
}

fn rejected_by(value: &Value) -> Vec<Id> {
    let rejected = value.get("rejected").and_then(Value::as_object);
    rejected
        .into_iter()
        .flatten()
        .filter(|(_, state)| state.get("value").and_then(Value::as_bool) == Some(true))
        .filter_map(|(id, _)| id.parse().ok())
        .collect()
}

fn read_box(face: &Value) -> Option<FaceBox> {
    let numbers = face.get("box")?.as_array()?;
    let numbers: Vec<f64> = numbers.iter().filter_map(Value::as_f64).collect();
    let [x, y, width, height] = <[f64; 4]>::try_from(numbers).ok()?;
    let area = FaceBox {
        x,
        y,
        width,
        height,
    };
    is_box(&area).then_some(area)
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

/// Puts a face somewhere else. `is_decision` also takes back what a person decided before,
/// on this device or on one that does not know about it yet.
fn put(face: &mut Map<String, Value>, person: Option<Id>, by_user: bool, is_decision: bool) {
    let mut at = after([face.get("person"), face.get("by_user"), face.get("cleared")]);
    if is_decision && !by_user {
        face.insert("cleared".to_owned(), json!({"value": true, "at": at}));
        at += 1;
    }
    let person = person.map(|person| person.to_string());
    face.insert("person".to_owned(), json!({"value": person, "at": at}));
    face.insert("by_user".to_owned(), json!({"value": by_user, "at": at}));
}

fn set_rejected(map: &mut Map<String, Value>, person: Id, is_rejected: bool) -> Result<()> {
    set_stamped(object(map, "rejected")?, &person.to_string(), is_rejected);
    Ok(())
}

/// Lifts every rejection that means `root`, also through a merge.
fn allow(map: &mut Map<String, Value>, people: &People, root: Id) -> Result<()> {
    for id in rejected_by(&Value::from(map.clone())) {
        if people.root(id) == root {
            set_rejected(map, id, false)?;
        }
    }
    Ok(())
}

/// One value that a person can change, before and after. Compared without the time, so that
/// several steps can be taken back one after the other.
#[derive(Serialize, Deserialize)]
struct Step {
    record: Id,
    kind: String,
    /// Only for faces.
    face: Option<String>,
    field: String,
    /// Whom the rejection is about.
    about: Option<Id>,
    before: Value,
    after: Value,
    /// Everybody the face was not after this change. Only for `person` and `by_user`.
    #[serde(default)]
    rejected: Vec<Id>,
}

/// These two only make sense together.
const PLACE: [&str; 2] = ["person", "by_user"];

type Place = (Option<String>, String, Option<Id>);

#[derive(Default)]
struct Log {
    steps: Vec<Step>,
    new_group: Option<Id>,
}

impl Log {
    fn finish(self) -> Result<FaceUndo> {
        Ok(FaceUndo {
            new_group_id: self.new_group.map(|id| id.to_string()),
            steps_json: serde_json::to_string(&self.steps)
                .map_err(|_| ClientError::input("undo"))?,
        })
    }
}

fn decisions(value: &Value) -> BTreeMap<Place, Value> {
    let mut found = BTreeMap::new();
    let mut read = |face: Option<&String>, value: &Value, fields: &[&str]| {
        for field in fields {
            if let Some(value) = inner(value, field) {
                let place = (face.cloned(), (*field).to_owned(), None);
                found.insert(place, value.clone());
            }
        }
        for id in rejected_by(value) {
            let place = (face.cloned(), "rejected".to_owned(), Some(id));
            found.insert(place, true.into());
        }
    };
    match value.get("faces").and_then(Value::as_object) {
        Some(faces) => {
            for (id, face) in faces {
                read(Some(id), face, &["person", "by_user", "bad"]);
            }
        }
        None => read(None, value, &["name", "state", "cover", "merged_into"]),
    }
    found
}

/// What it means if nothing was ever decided.
fn default_of(field: &str) -> Value {
    match field {
        "state" => "visible".into(),
        "by_user" | "bad" | "rejected" => false.into(),
        _ => Value::Null,
    }
}

impl Session {
    fn change(
        &self,
        t: &Transaction<'_>,
        log: &mut Log,
        id: Id,
        kind: &str,
        edit: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<()> {
        let mut before = BTreeMap::new();
        let mut now = BTreeMap::new();
        self.edit_record(t, PRIVATE, id, kind, |map| {
            before = decisions(&Value::from(map.clone()));
            edit(map)?;
            now = decisions(&Value::from(map.clone()));
            Ok(())
        })?;
        let places: HashSet<&Place> = before.keys().chain(now.keys()).collect();
        for place in places {
            let (face, field, about) = place;
            let of = |all: &BTreeMap<Place, Value>| {
                let value = all.get(place).cloned();
                value.unwrap_or_else(|| default_of(field))
            };
            let (before, after) = (of(&before), of(&now));
            if before != after {
                let is_place = PLACE.contains(&field.as_str());
                let of_face = now.keys().filter(|(other, _, _)| is_place && other == face);
                log.steps.push(Step {
                    rejected: of_face.filter_map(|(_, _, about)| *about).collect(),
                    record: id,
                    kind: kind.to_owned(),
                    face: face.clone(),
                    field: field.clone(),
                    about: *about,
                    before,
                    after,
                });
            }
        }
        Ok(())
    }

    /// Restores exactly what was there before, for all faces and people of that change. What
    /// has been decided differently since, here or on another device, stays. Returns whether
    /// everything could be restored. That the grouping has moved a face since is no decision.
    /// Several changes are taken back in reverse order.
    pub fn undo_faces(&self, undo: &FaceUndo) -> Result<bool> {
        let steps: Vec<Step> =
            serde_json::from_str(&undo.steps_json).map_err(|_| ClientError::input("undo"))?;
        let mut by_record: BTreeMap<Id, Vec<Step>> = BTreeMap::new();
        for step in steps {
            if !["faces", "person"].contains(&step.kind.as_str()) {
                return Err(ClientError::input("undo"));
            }
            by_record.entry(step.record).or_default().push(step);
        }
        self.db.write(|t| {
            let mut people = People::load(t)?;
            let mut is_complete = true;
            for (record, steps) in by_record {
                let kind = steps.first().map_or("", |step| step.kind.as_str());
                let known = find(t, PRIVATE, record)?
                    .filter(|known| known.get("kind").and_then(Value::as_str) == Some(kind));
                let Some(known) = known else {
                    is_complete = false;
                    continue;
                };
                let now = decisions(&known);
                let is_there = |face: &str| {
                    let faces = known.get("faces");
                    faces.is_some_and(|faces| faces.get(face).is_some())
                };
                let is_same = |step: &Step| {
                    let place = (step.face.clone(), step.field.clone(), step.about);
                    let now = now.get(&place).cloned();
                    now.unwrap_or_else(|| default_of(&step.field)) == step.after
                };
                let is_place = |step: &Step| PLACE.contains(&step.field.as_str());
                let moved: HashSet<Option<String>> = steps
                    .iter()
                    .filter(|step| is_place(step) && !is_same(step))
                    .filter(|step| {
                        let faces = known.get("faces").zip(step.face.as_ref());
                        let face = faces.and_then(|(faces, id)| faces.get(id));
                        !face.is_some_and(|face| people.is_only_sorted(face, &step.rejected))
                    })
                    .map(|step| step.face.clone())
                    .collect();
                let (open, lost): (Vec<Step>, Vec<Step>) = steps.into_iter().partition(|step| {
                    // Another model has not found it or gave it another id.
                    step.face.as_ref().is_none_or(|face| is_there(face))
                        && if is_place(step) {
                            !moved.contains(&step.face)
                        } else {
                            is_same(step)
                        }
                });
                is_complete &= lost.is_empty();
                if open.is_empty() {
                    continue;
                }
                let kind = kind_of(&open);
                self.edit_record(t, PRIVATE, record, kind, |map| restore(map, &open))?;
                // The sorting may have emptied a group without a name, which is then removed.
                for step in open.iter().filter(|step| step.field == "person") {
                    let group = step.before.as_str().map(Id::parse).transpose()?;
                    if let Some(group) = group.filter(|group| !people.all.contains_key(group)) {
                        self.edit_record(t, PRIVATE, group, "person", |map| {
                            set_stamped(map, "state", "visible");
                            people.insert(group, Value::from(map.clone()));
                            Ok(())
                        })?;
                    }
                }
            }
            Ok(is_complete)
        })
    }

    /// Whether this device may look for faces. Off at first and again after
    /// `delete_face_data` on any device.
    pub fn is_face_search_on(&self) -> Result<bool> {
        self.db.read(|c| Ok(meta(c, SEARCH)?.is_some()))
    }

    /// Only for this device. Names and groups stay when it is switched off.
    pub fn set_face_search(&self, is_on: bool) -> Result<()> {
        self.db.write(|t| {
            if is_on {
                return set_meta(t, SEARCH, "1");
            }
            t.execute("DELETE FROM meta WHERE name = ?", [SEARCH])?;
            Ok(())
        })
    }

    /// Result of the recognition on this device. What was decided about a face stays, also when
    /// another model puts its box a little differently or does not find it anymore. Fails with
    /// `FaceSearchOff` or, if the photo was deleted meanwhile, with `NotFound`.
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
        // A crowd does not fit completely. Small faces in the back are the least useful.
        let mut by_size: Vec<&DetectedFace> = faces.iter().collect();
        let size = |face: &DetectedFace| face.area.width * face.area.height;
        by_size.sort_by(|a, b| size(b).total_cmp(&size(a)));
        let mut room = MAX_EMBEDDINGS;
        let mut found = Map::new();
        for face in by_size {
            let area = &face.area;
            let mut entry = json!({
                "box": [area.x, area.y, area.width, area.height],
                "score": face.score,
            });
            let bytes: Vec<u8> = face
                .embedding
                .iter()
                .flat_map(|number| number.to_le_bytes())
                .collect();
            let embedding = to_base64(&bytes);
            if let (Some(left), Some(map)) =
                (room.checked_sub(embedding.len()), entry.as_object_mut())
            {
                room = left;
                map.insert("embedding".to_owned(), embedding.into());
            }
            found.insert(face_id(&model_name, area), entry);
        }
        self.db.write(|t| {
            if meta(t, SEARCH)?.is_none() {
                return Err(ClientError::FaceSearchOff);
            }
            let is_there = t
                .prepare_cached("SELECT 1 FROM files WHERE id = ?")?
                .exists([file])?;
            if !is_there {
                return Err(ClientError::NotFound);
            }
            let generation = generation(t)?;
            let people = People::load(t)?;
            self.edit_record(t, PRIVATE, id, "faces", |map| {
                // Groups nobody has decided about come from numbers that count no longer.
                if map.get("model").and_then(Value::as_str) != Some(model_name.as_str()) {
                    let old = map.get_mut("faces").and_then(Value::as_object_mut);
                    for face in old.into_iter().flat_map(|faces| faces.values_mut()) {
                        let Some(face) = face.as_object_mut() else {
                            continue;
                        };
                        let value = |field| face.get(field).and_then(|state| state.get("value"));
                        let by_user = value("by_user").and_then(Value::as_bool) == Some(true);
                        let person = value("person").and_then(Value::as_str);
                        let root = person
                            .and_then(|id| id.parse().ok())
                            .and_then(|id| people.known_root(id).ok());
                        let is_guess = |root| {
                            people.is_open(root)
                                && (people.merged(root).len() < 2 || people.lost_its_name(root))
                        };
                        if !by_user && root.is_some_and(is_guess) {
                            face.insert("person".to_owned(), unsorted(Value::Null));
                            face.insert("by_user".to_owned(), unsorted(false.into()));
                        }
                    }
                }
                let before = map.get("scanned_at").and_then(Value::as_i64);
                let new = json!({
                    "v": model::VERSION,
                    "kind": "faces",
                    "file_id": file.to_string(),
                    "model": model_name,
                    "generation": generation,
                    // The newest scan says which faces there are, even if a clock is behind.
                    "scanned_at": now_ms().max(before.map_or(0, |before| before.saturating_add(1))),
                    "faces": found,
                });
                let mut merged = if map.contains_key("faces") {
                    crate::merge::merge(&Value::from(map.clone()), &new, now_ms())
                } else {
                    new
                };
                let faces = merged.get_mut("faces").and_then(Value::as_object_mut);
                for face in faces.into_iter().flat_map(|faces| faces.values_mut()) {
                    if let Some(face) = face.as_object_mut() {
                        face.entry("person")
                            .or_insert_with(|| unsorted(Value::Null));
                    }
                }
                if let Value::Object(merged) = merged {
                    *map = merged;
                }
                Ok(())
            })
        })
    }

    /// Which photos still have to be scanned with this model, newest first. With
    /// `include_shared` also those of other people in shared albums. What is found there stays
    /// private too.
    pub fn files_without_faces(
        &self,
        model_name: &str,
        limit: u32,
        include_shared: bool,
    ) -> Result<Vec<String>> {
        self.db.read(|c| {
            let ids = db::ids(
                c,
                "SELECT f.id FROM files f WHERE (f.own OR ?2) AND f.video = 0
                     AND f.trashed_at IS NULL AND f.taken_at IS NOT NULL
                     AND NOT EXISTS (SELECT 1 FROM face_scans s
                         WHERE s.file_id = f.id AND s.model = ?1)
                 ORDER BY f.taken_at DESC, f.id LIMIT ?3",
                params![model_name, include_shared, limit],
            )?;
            Ok(ids.iter().map(Id::to_string).collect())
        })
    }

    /// For the same photos as `files_without_faces`.
    pub fn face_progress(&self, model_name: &str, include_shared: bool) -> Result<FaceProgress> {
        self.db.read(|c| {
            let (total, scanned) = c.query_row(
                "SELECT count(*), count(s.file_id) FROM files f
                 LEFT JOIN face_scans s ON s.file_id = f.id AND s.model = ?1
                 WHERE (f.own OR ?2) AND f.video = 0 AND f.trashed_at IS NULL
                     AND f.taken_at IS NOT NULL",
                params![model_name, include_shared],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            Ok(FaceProgress { scanned, total })
        })
    }

    pub fn faces_in_file(&self, file_id: &str) -> Result<Vec<Face>> {
        let file = Id::parse(file_id)?;
        self.db.read(|c| {
            let people = People::load(c)?;
            let rows = rows(c, "file_id = ?", [file])?;
            Ok(rows.iter().map(|row| people.face(row)).collect())
        })
    }

    /// Faces of a person or group, without photos in the trash.
    pub fn person_faces(&self, person_id: &str) -> Result<Vec<Face>> {
        let id = Id::parse(person_id)?;
        self.db.read(|c| {
            let people = People::load(c)?;
            let root = people.known_root(id)?;
            let mut faces = Vec::new();
            for id in people.merged(root) {
                let rows = rows(c, &format!("person = ? AND {SHOWN}"), [id])?;
                let own = rows.iter().filter(|row| people.of(row) == Some(root));
                faces.extend(own.map(|row| people.face(row)));
            }
            Ok(faces)
        })
    }

    /// All faces without what they are compared by, without photos in the trash.
    pub fn all_faces(&self) -> Result<Vec<Face>> {
        self.db.read(|c| {
            let people = People::load(c)?;
            let rows = rows(c, SHOWN, [])?;
            Ok(rows.iter().map(|row| people.face(row)).collect())
        })
    }

    /// Faces of this model with what they are compared by, in parts of about `limit` faces.
    /// Start without `after`, then pass on `FaceVectors::next_after`.
    pub fn face_vectors(
        &self,
        model_name: &str,
        after: Option<&str>,
        limit: u32,
    ) -> Result<FaceVectors> {
        #[derive(Deserialize)]
        struct Scan {
            faces: HashMap<String, Numbers>,
        }

        #[derive(Deserialize)]
        struct Numbers {
            embedding: Option<String>,
        }

        // Nothing sorts before it.
        let after = after.map_or(Ok(PRIVATE), Id::parse)?;
        self.db.read(|c| {
            let people = People::load(c)?;
            let mut result = FaceVectors {
                faces: Vec::new(),
                dimensions: 0,
                values: Vec::new(),
                next_after: None,
            };
            // In the order in which they are stored. By file, every record would be somewhere else.
            let mut statement = c.prepare_cached(
                "SELECT r.id, r.target, r.json FROM records r NOT INDEXED
                 WHERE r.album_id = ?1 AND r.id > ?2 AND r.kind = 'faces' AND NOT r.deleted
                     AND r.json IS NOT NULL
                     AND (SELECT s.model FROM face_scans s WHERE s.file_id = r.target) = ?3
                     AND (SELECT f.trashed_at IS NULL FROM files f WHERE f.id = r.target)
                 ORDER BY r.id",
            )?;
            let mut scans = statement.query(params![PRIVATE, after, model_name])?;
            while let Some(scan) = scans.next()? {
                let id: Id = scan.get(0)?;
                let file: Id = scan.get(1)?;
                let json = scan.get_ref(2)?;
                let Some(scan) = json
                    .as_str()
                    .ok()
                    .and_then(|json| serde_json::from_str::<Scan>(json).ok())
                else {
                    continue;
                };
                for row in rows(c, "file_id = ?", [file])? {
                    let numbers = scan.faces.get(&row.id);
                    let numbers = numbers.and_then(|face| from_base64(face.embedding.as_deref()?));
                    let Some(numbers) = numbers else { continue };
                    let count = u32::try_from(numbers.len() / 4).unwrap_or(0);
                    if count == 0
                        || numbers.len() % 4 != 0
                        || numbers.len() / 4 > MAX_EMBEDDING
                        || (result.dimensions != 0 && result.dimensions != count)
                    {
                        continue;
                    }
                    result.dimensions = count;
                    result.faces.push(people.face(&row));
                    result.values.extend_from_slice(&numbers);
                }
                if result.faces.len() >= limit.max(1) as usize {
                    result.next_after = Some(id.to_string());
                    break;
                }
            }
            Ok(result)
        })
    }

    /// Without those that were merged into others, and without empty groups. Most photos first.
    pub fn people(&self) -> Result<Vec<Person>> {
        self.db.read(|c| {
            let people = People::load(c)?;
            // Another model gives the same face another id.
            let chosen = |id: Id| {
                let cover = inner(people.all.get(&id)?, "cover")?;
                let file: Id = cover.get("file_id")?.as_str()?.parse().ok()?;
                Some((file, cover.get("face_id")?.as_str()?))
            };
            let mut covers: HashMap<Id, (bool, FaceRef)> = HashMap::new();
            let mut files: HashMap<Id, (HashSet<Id>, u32)> = HashMap::new();
            // Whoever none of the faces is, the whole group is not.
            let mut shared: HashMap<Id, HashSet<Id>> = HashMap::new();
            for row in rows(c, &format!("person IS NOT NULL AND {SHOWN}"), [])? {
                if let Some(root) = people.of(&row) {
                    if people.is_open(root) {
                        let not: HashSet<Id> =
                            row.rejected.iter().map(|id| people.root(*id)).collect();
                        shared
                            .entry(root)
                            .and_modify(|all| all.retain(|id| not.contains(id)))
                            .or_insert(not);
                    }
                    let (files, faces) = files.entry(root).or_default();
                    files.insert(row.file);
                    *faces += 1;
                    if let Some((file, face)) = chosen(root)
                        && file == row.file
                        && !row.is_bad
                    {
                        let is_exact = face == row.id;
                        if is_exact || !covers.get(&root).is_some_and(|(is_exact, _)| *is_exact) {
                            let cover = FaceRef {
                                file_id: file.to_string(),
                                face_id: row.id,
                            };
                            covers.insert(root, (is_exact, cover));
                        }
                    }
                }
            }
            let mut rejected = shared;
            for (id, value) in &people.all {
                let root = people.root(*id);
                let others = rejected_by(value).into_iter().map(|id| people.root(id));
                rejected
                    .entry(root)
                    .or_default()
                    .extend(others.filter(|other| *other != root));
            }
            let mut result: Vec<Person> = people
                .all
                .iter()
                .filter(|(id, _)| people.root(**id) == **id)
                .filter(|(id, _)| files.contains_key(*id) || !people.is_open(**id))
                .map(|(id, _)| Person {
                    id: id.to_string(),
                    name: people.name(*id),
                    is_ignored: people.is_ignored(*id),
                    cover: covers.remove(id).map(|(_, cover)| cover),
                    file_count: files
                        .get(id)
                        .and_then(|(files, _)| u32::try_from(files.len()).ok())
                        .unwrap_or(0),
                    face_count: files.get(id).map_or(0, |(_, faces)| *faces),
                    rejected_person_ids: names(rejected.remove(id).unwrap_or_default()),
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

    fn change_person(
        &self,
        person_id: &str,
        edit: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<FaceUndo> {
        let id = Id::parse(person_id)?;
        self.db.write(|t| {
            People::load(t)?.known_root(id)?;
            let mut log = Log::default();
            self.change(t, &mut log, id, "person", edit)?;
            log.finish()
        })
    }

    /// An empty name makes the person unnamed again.
    pub fn rename_person(&self, person_id: &str, name: &str) -> Result<FaceUndo> {
        let name = model::check_text("name", name, 200)?;
        self.change_person(person_id, |map| {
            set_stamped(map, "name", name);
            Ok(())
        })
    }

    pub fn set_person_ignored(&self, person_id: &str, is_ignored: bool) -> Result<FaceUndo> {
        let state = if is_ignored { "ignored" } else { "visible" };
        self.change_person(person_id, |map| {
            set_stamped(map, "state", state);
            Ok(())
        })
    }

    pub fn set_person_cover(&self, person_id: &str, cover: &FaceRef) -> Result<FaceUndo> {
        let file = Id::parse(&cover.file_id)?;
        let value = json!({"file_id": file.to_string(), "face_id": cover.face_id});
        self.change_person(person_id, |map| {
            set_stamped(map, "cover", value);
            Ok(())
        })
    }

    /// Both are the same from now on, under the name of `into_id` or under `name`. Faces keep
    /// their own person, so `split_person` separates them again later.
    pub fn merge_people(
        &self,
        from_id: &str,
        into_id: &str,
        name: Option<&str>,
    ) -> Result<FaceUndo> {
        let (from, into) = (Id::parse(from_id)?, Id::parse(into_id)?);
        let name = name
            .map(|name| model::check_text("name", name, 200))
            .transpose()?;
        self.db.write(|t| {
            let people = People::load(t)?;
            let (from, into) = (people.known_root(from)?, people.known_root(into)?);
            let mut log = Log::default();
            self.join(t, &mut log, &people, from, into)?;
            if let Some(name) = name {
                self.change(t, &mut log, into, "person", |map| {
                    set_stamped(map, "name", name);
                    Ok(())
                })?;
            }
            log.finish()
        })
    }

    /// `from` and `into` are roots. Whoever says that they are the same also takes back that
    /// one is not the other.
    fn join(
        &self,
        t: &Transaction<'_>,
        log: &mut Log,
        people: &People,
        from: Id,
        into: Id,
    ) -> Result<()> {
        if from == into {
            return Err(ClientError::input("into_id"));
        }
        for (root, other) in [(from, into), (into, from)] {
            for id in people.merged(root) {
                let person = people.all.get(&id);
                let is_rejected = |ids: Vec<Id>| ids.into_iter().any(|id| people.root(id) == other);
                if person.is_some_and(|person| is_rejected(rejected_by(person))) {
                    self.change(t, log, id, "person", |map| allow(map, people, other))?;
                }
                for row in rows(t, "person = ? AND rejected IS NOT NULL", [id])? {
                    if is_rejected(row.rejected) {
                        self.change_faces_of(t, log, row.file, |faces| {
                            allow(face_in(faces, &row.id)?, people, other)
                        })?;
                    }
                }
            }
        }
        self.change(t, log, from, "person", |map| {
            set_stamped(map, "merged_into", into.to_string());
            Ok(())
        })
    }

    pub fn split_person(&self, person_id: &str) -> Result<FaceUndo> {
        self.change_person(person_id, |map| {
            set_stamped(map, "merged_into", Value::Null);
            Ok(())
        })
    }

    fn change_faces_of(
        &self,
        t: &Transaction<'_>,
        log: &mut Log,
        file: Id,
        edit: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<()> {
        let id = self.derived_id("faces", &[file.bytes()])?;
        if find(t, PRIVATE, id)?.is_none() {
            return Err(ClientError::NotFound);
        }
        self.change(t, log, id, "faces", |map| edit(object(map, "faces")?))
    }

    /// Every face gets a group of its own and is never put to `other` again. They may show
    /// different people, the grouping then sorts them. All must be with `from`, else something
    /// has changed since they were shown, and this fails with `Conflict`.
    fn separate(
        &self,
        t: &Transaction<'_>,
        log: &mut Log,
        people: &People,
        faces: &[FaceRef],
        from: Id,
        other: Id,
    ) -> Result<()> {
        let by_file = by_file(faces.iter().map(|face| (face, ())))?;
        for (file, faces) in by_file {
            let rows = rows(t, "file_id = ?", [file])?;
            let is_there = |id: &str| {
                let row = rows.iter().find(|row| row.id == id);
                row.and_then(|row| people.of(row)) == Some(from)
            };
            if !faces.iter().all(|(id, ())| is_there(id)) {
                return Err(ClientError::Conflict);
            }
            let mut groups = Vec::new();
            for _ in &faces {
                let group = Id::random()?;
                self.edit_record(t, PRIVATE, group, "person", |map| {
                    set_stamped(map, "state", "visible");
                    Ok(())
                })?;
                log.new_group.get_or_insert(group);
                groups.push(group);
            }
            self.change_faces_of(t, log, file, |map| {
                for ((id, ()), group) in faces.iter().zip(groups) {
                    let face = face_in(map, id)?;
                    put(face, Some(group), false, true);
                    set_rejected(face, other, true)?;
                }
                Ok(())
            })?;
        }
        Ok(())
    }

    /// The answer for a whole group, in one step. `Conflict` if it was answered on another
    /// device in the meantime, or if a face that was left out is no longer in it.
    pub fn answer_faces(&self, answer: &FaceAnswer) -> Result<FaceUndo> {
        let group = Id::parse(&answer.group_id)?;
        self.db.write(|t| {
            let people = People::load(t)?;
            if !people.all.contains_key(&group)
                || people.root(group) != group
                || people.name(group).is_some()
            {
                return Err(ClientError::Conflict);
            }
            let left_out: HashSet<&FaceRef> = answer.left_out.iter().collect();
            let mut count = 0;
            for id in people.merged(group) {
                let rows = rows(t, "person = ?", [id])?;
                count += rows
                    .iter()
                    .filter(|row| people.of(row) == Some(group))
                    .count();
            }
            if count <= left_out.len() {
                return Err(ClientError::input("left_out"));
            }
            let mut log = Log::default();
            match &answer.action {
                FaceAction::Existing { person_id } => {
                    let person = people.known_root(Id::parse(person_id)?)?;
                    if person == group {
                        return Err(ClientError::input("person_id"));
                    }
                    self.separate(t, &mut log, &people, &answer.left_out, group, person)?;
                    if people.is_ignored(group) {
                        self.show(t, &mut log, group)?;
                    }
                    self.join(t, &mut log, &people, group, person)?;
                }
                FaceAction::New { name } => {
                    let name = model::check_text("name", name, 200)?;
                    if name.is_empty() {
                        return Err(ClientError::input("name"));
                    }
                    self.separate(t, &mut log, &people, &answer.left_out, group, group)?;
                    self.change(t, &mut log, group, "person", |map| {
                        set_stamped(map, "name", name);
                        set_stamped(map, "state", "visible");
                        Ok(())
                    })?;
                }
                FaceAction::Ignore => {
                    self.separate(t, &mut log, &people, &answer.left_out, group, group)?;
                    self.change(t, &mut log, group, "person", |map| {
                        set_stamped(map, "state", "ignored");
                        Ok(())
                    })?;
                }
            }
            log.finish()
        })
    }

    fn show(&self, t: &Transaction<'_>, log: &mut Log, person: Id) -> Result<()> {
        self.change(t, log, person, "person", |map| {
            set_stamped(map, "state", "visible");
            Ok(())
        })
    }

    /// "Not Mia" for a group. It stays together, see `Person::rejected_person_ids`.
    pub fn reject_suggestion(&self, group_id: &str, person_id: &str) -> Result<FaceUndo> {
        let (group, person) = (Id::parse(group_id)?, Id::parse(person_id)?);
        self.db.write(|t| {
            let people = People::load(t)?;
            let (group, person) = (people.known_root(group)?, people.known_root(person)?);
            if group == person {
                return Err(ClientError::input("person_id"));
            }
            let mut log = Log::default();
            self.change(t, &mut log, group, "person", |map| {
                set_rejected(map, person, true)
            })?;
            log.finish()
        })
    }

    /// Takes faces out of a person, also those that were put there on purpose. Each gets a group
    /// of its own until the grouping sorts them. `Conflict` if one of them is no longer with this person.
    pub fn remove_from_person(&self, person_id: &str, faces: &[FaceRef]) -> Result<FaceUndo> {
        let person = Id::parse(person_id)?;
        self.db.write(|t| {
            let people = People::load(t)?;
            let person = people.known_root(person)?;
            let mut log = Log::default();
            self.separate(t, &mut log, &people, faces, person, person)?;
            log.finish()
        })
    }

    /// Decisions about single faces, all or none.
    pub fn change_faces(&self, edits: &[FaceEdit]) -> Result<FaceUndo> {
        let edits = by_file(edits.iter().map(|edit| (&edit.face, &edit.change)))?;
        self.db.write(|t| {
            let people = People::load(t)?;
            let mut log = Log::default();
            for (file, edits) in edits {
                self.change_faces_of(t, &mut log, file, |faces| {
                    for (id, change) in edits {
                        change_face(face_in(faces, &id)?, change, &people)?;
                    }
                    Ok(())
                })?;
            }
            log.finish()
        })
    }

    /// What the grouping on this device has found, in one step. It never overrules a person:
    /// faces that were decided, rejected for this person, marked as bad or are gone are left
    /// out, and so are those of named and ignored people. Only faces without a person or in an
    /// unnamed group move, so groups that two devices have made can be put together. A group is
    /// only taken apart by faces that somebody has left out before, and not at all if a person
    /// has put it together.
    ///
    /// Every photo is written anew, so pass on a few hundred groupings at a time.
    ///
    /// Returns the person of each grouping, `None` if nothing was left of it. Two devices that
    /// put the same faces together get the same new group.
    pub fn group_faces(&self, groupings: &[FaceGrouping]) -> Result<Vec<Option<String>>> {
        self.db.write(|t| {
            if meta(t, SEARCH)?.is_none() {
                return Err(ClientError::FaceSearchOff);
            }
            let mut people = People::load(t)?;
            let mut result = Vec::new();
            for grouping in groupings {
                let group = self.group(t, &mut people, grouping)?;
                result.push(group.map(|id| id.to_string()));
            }
            self.remove_empty_groups(t, &people)?;
            Ok(result)
        })
    }

    fn group(
        &self,
        t: &Transaction<'_>,
        people: &mut People,
        grouping: &FaceGrouping,
    ) -> Result<Option<Id>> {
        let wanted = match &grouping.person_id {
            Some(id) => match people.known_root(Id::parse(id)?) {
                Ok(root) => Some(root),
                Err(_) => return Ok(None),
            },
            None => None,
        };
        let mut rejections: HashMap<Id, HashSet<Id>> = HashMap::new();
        let mut faces: Vec<(Row, Option<Id>)> = Vec::new();
        for face in &grouping.faces {
            let file = Id::parse(&face.file_id)?;
            let row = rows(
                t,
                "file_id = ? AND face_id = ?",
                params![file, face.face_id],
            )?
            .pop();
            let Some(row) = row.filter(|row| !row.by_user && !row.is_bad) else {
                continue;
            };
            let before = people.of(&row);
            if let Some(before) = before {
                let rejected = rejections
                    .entry(before)
                    .or_insert_with(|| people.rejected(before));
                let is_free = wanted == Some(before)
                    || people.is_open(before)
                        && wanted.is_none_or(|wanted| !rejected.contains(&wanted));
                if !is_free {
                    continue;
                }
            }
            let is_rejected = |wanted| row.rejected.iter().any(|id| people.root(*id) == wanted);
            if wanted.is_none_or(|wanted| !is_rejected(wanted)) {
                faces.push((row, before));
            }
        }
        let befores: HashSet<Id> = faces.iter().filter_map(|(_, before)| *before).collect();
        let mut torn = HashSet::new();
        for before in befores {
            if wanted != Some(before)
                && people.merged(before).len() > 1
                && Self::has_others(t, people, before, &faces)?
            {
                torn.insert(before);
            }
        }
        faces.retain(|(_, before)| before.is_none_or(|before| !torn.contains(&before)));
        let is_left_out =
            !faces.is_empty() && faces.iter().all(|(row, _)| !row.rejected.is_empty());
        let Some((first, before)) = faces
            .iter()
            .min_by(|(a, _), (b, _)| (a.file, &a.id).cmp(&(b.file, &b.id)))
        else {
            return Ok(None);
        };
        let target = match (wanted, before) {
            (Some(wanted), _) => wanted,
            (None, Some(all))
                if faces.iter().all(|(_, before)| before == &Some(*all))
                    && !(is_left_out && Self::has_others(t, people, *all, &faces)?) =>
            {
                *all
            }
            _ => {
                // The first id may belong to the group these faces were left out of. The next one
                // must not be random, else two devices make different groups.
                let mut same =
                    self.derived_id("face_group", &[first.file.bytes(), first.id.as_bytes()])?;
                while people.all.contains_key(&same) {
                    let is_usable = people.is_open(same)
                        && people.root(same) == same
                        && !(is_left_out && Self::has_others(t, people, same, &faces)?);
                    if is_usable {
                        break;
                    }
                    same = self.derived_id("face_group", &[same.bytes()])?;
                }
                same
            }
        };
        // Whoever was turned down for a group is not suggested again because it has grown.
        let inherited: HashSet<Id> = if wanted.is_none_or(|wanted| people.is_open(wanted)) {
            let known = people.rejected(target);
            let moved = faces.iter().filter_map(|(_, before)| *before);
            moved
                .filter(|before| *before != target)
                .collect::<HashSet<_>>()
                .iter()
                .filter_map(|before| rejections.get(before))
                .flatten()
                .copied()
                .filter(|id| *id != target && !known.contains(id))
                .collect()
        } else {
            HashSet::new()
        };
        if !people.all.contains_key(&target) || !inherited.is_empty() {
            self.edit_record(t, PRIVATE, target, "person", |map| {
                if !map.contains_key("state") {
                    set_stamped(map, "state", "visible");
                }
                for id in inherited {
                    set_rejected(map, id, true)?;
                }
                people.insert(target, Value::from(map.clone()));
                Ok(())
            })?;
        }
        let mut by_file: BTreeMap<Id, Vec<String>> = BTreeMap::new();
        for (row, before) in faces {
            if before != Some(target) {
                by_file.entry(row.file).or_default().push(row.id);
            }
        }
        for (file, ids) in by_file {
            let id = self.derived_id("faces", &[file.bytes()])?;
            self.edit_record(t, PRIVATE, id, "faces", |map| {
                let faces = object(map, "faces")?;
                for id in &ids {
                    put(face_in(faces, id)?, Some(target), false, false);
                }
                Ok(())
            })?;
        }
        Ok(Some(target))
    }

    /// Whether more faces are with `root` than these.
    fn has_others(
        t: &Transaction<'_>,
        people: &People,
        root: Id,
        faces: &[(Row, Option<Id>)],
    ) -> Result<bool> {
        let these: HashSet<(Id, &str)> = faces
            .iter()
            .map(|(row, _)| (row.file, row.id.as_str()))
            .collect();
        for id in people.merged(root) {
            let rows = rows(t, "person = ?", [id])?;
            let mut others = rows.iter().filter(|row| people.of(row) == Some(root));
            if others.any(|row| !these.contains(&(row.file, row.id.as_str()))) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Only groups that are a day old: the faces of a new one from another device may still be
    /// on their way.
    fn remove_empty_groups(&self, t: &Transaction<'_>, people: &People) -> Result<()> {
        let is_busy: bool = t.query_row(
            "SELECT EXISTS (SELECT 1 FROM unconfirmed)
                 OR NOT EXISTS (SELECT 1 FROM meta WHERE name = ?)",
            [COMPLETE],
            |row| row.get(0),
        )?;
        if is_busy {
            return Ok(());
        }
        let used: HashSet<Id> = db::ids(
            t,
            "SELECT DISTINCT person FROM faces WHERE person IS NOT NULL",
            [],
        )?
        .into_iter()
        .collect();
        let merged = people.all.values();
        let targets: HashSet<Id> = merged
            .filter_map(|person| inner_str(person, "merged_into")?.parse().ok())
            .collect();
        for (id, person) in &people.all {
            let at = person.get("state").and_then(|state| state.get("at"));
            let is_old = at.and_then(Value::as_i64).unwrap_or(0) < now_ms() - DAY_MS;
            if is_old
                && people.is_open(*id)
                && people.root(*id) == *id
                && !used.contains(id)
                && !targets.contains(id)
            {
                Self::delete_record(t, PRIVATE, *id)?;
            }
        }
        Ok(())
    }

    /// Deletes everything about faces and people, on all devices after the next sync, also what
    /// they have not sent yet. Looking for faces is then off everywhere.
    pub fn delete_face_data(&self) -> Result<()> {
        let id = self.derived_id(DATA, &[DATA.as_bytes()])?;
        self.db.write(|t| {
            let next = generation(t)?.saturating_add(1);
            self.edit_record(t, PRIVATE, id, DATA, |map| {
                map.insert("generation".to_owned(), next.into());
                Ok(())
            })
        })
    }
}

/// Says that this scan knows of no person. It loses against every other value, but keeps out
/// what another device has guessed with another model, see `merge_faces`.
fn unsorted(value: Value) -> Value {
    json!({"value": value, "at": 0})
}

fn kind_of(steps: &[Step]) -> &str {
    steps.first().map_or("person", |step| step.kind.as_str())
}

fn restore(map: &mut Map<String, Value>, steps: &[Step]) -> Result<()> {
    let mut places: BTreeMap<&String, (Option<&Value>, Option<&Value>)> = BTreeMap::new();
    for step in steps {
        let target = match &step.face {
            Some(face) => face_in(object(map, "faces")?, face)?,
            None => &mut *map,
        };
        match (step.field.as_str(), step.about, &step.face) {
            ("rejected", Some(id), _) => {
                set_rejected(target, id, step.before.as_bool() == Some(true))?;
            }
            ("person", _, Some(face)) => places.entry(face).or_default().0 = Some(&step.before),
            ("by_user", _, Some(face)) => places.entry(face).or_default().1 = Some(&step.before),
            ("bad", _, Some(_)) | ("name" | "state" | "cover" | "merged_into", _, None) => {
                set_stamped(target, &step.field, step.before.clone());
            }
            _ => return Err(ClientError::input("undo")),
        }
    }
    for (face, (person, by_user)) in places {
        let face = face_in(object(map, "faces")?, face)?;
        let current = Value::from(face.clone());
        let person = match person {
            Some(before) => before.as_str(),
            None => inner_str(&current, "person"),
        };
        let person = person.map(Id::parse).transpose()?;
        let by_user = match by_user {
            Some(before) => before.as_bool() == Some(true),
            None => flag(&current, "by_user"),
        };
        put(face, person, by_user, true);
    }
    Ok(())
}

fn change_face(face: &mut Map<String, Value>, change: &FaceChange, people: &People) -> Result<()> {
    match change {
        FaceChange::Assign { person_id } => {
            let person = Id::parse(person_id)?;
            allow(face, people, people.known_root(person)?)?;
            put(face, Some(person), true, true);
        }
        FaceChange::Reject { person_id } => {
            let root = people.root(Id::parse(person_id)?);
            set_rejected(face, root, true)?;
            let current: Option<Id> =
                inner_str(&Value::from(face.clone()), "person").and_then(|id| id.parse().ok());
            if current.is_some_and(|current| people.root(current) == root) {
                put(face, None, false, true);
            }
        }
        FaceChange::AllowAgain { person_id } => {
            allow(face, people, people.root(Id::parse(person_id)?))?;
        }
        FaceChange::Unassign => put(face, None, false, true),
        FaceChange::SetBad { is_bad } => set_stamped(face, "bad", *is_bad),
    }
    Ok(())
}

fn face_in<'a>(faces: &'a mut Map<String, Value>, id: &str) -> Result<&'a mut Map<String, Value>> {
    faces
        .get_mut(id)
        .and_then(Value::as_object_mut)
        .ok_or(ClientError::NotFound)
}

/// So that every record is only written once.
fn by_file<'a, T>(
    faces: impl Iterator<Item = (&'a FaceRef, T)>,
) -> Result<BTreeMap<Id, Vec<(String, T)>>> {
    let mut files: BTreeMap<Id, Vec<(String, T)>> = BTreeMap::new();
    for (face, value) in faces {
        let file = Id::parse(&face.file_id)?;
        let entry = files.entry(file).or_default();
        entry.push((face.face_id.clone(), value));
    }
    Ok(files)
}

#[cfg(test)]
mod tests {
    use photo_core::{KdfParams, NewAccount};

    use super::*;
    use crate::{
        http::{Http, ServerUrl},
        session::{Directories, Start},
        sync::store_record,
    };

    #[test]
    #[ignore = "measurement"]
    fn eighty_thousand_faces() {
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
        session.set_face_search(true).unwrap();
        let dimensions: u16 = std::env::var("DIMENSIONS").map_or(512, |n| n.parse().unwrap());
        let numbers: Vec<u8> = (0..dimensions)
            .flat_map(|n| (f32::from(n) / 7.0).to_le_bytes())
            .collect();
        let numbers = to_base64(&numbers);
        let mut faces = Vec::new();
        session
            .db
            .write(|t| {
                for n in 0..50_000_i64 {
                    let file = Id::random()?;
                    t.prepare_cached(
                        "INSERT INTO files (id, owner, own, revision, created_at, taken_at, video)
                         VALUES (?, ?, 1, 1, 0, ?, 0)",
                    )?
                    .execute(params![file, session.account, n])?;
                    let count = [1, 1, 1, 1, 1, 1, 2, 2, 3, 3][(n % 10) as usize];
                    let mut found = Map::new();
                    for face in 0..count {
                        let area = [0.1 * f64::from(face), 0.1, 0.1, 0.1];
                        let id = format!("{n:x}-{face}");
                        faces.push(FaceRef {
                            file_id: file.to_string(),
                            face_id: id.clone(),
                        });
                        found.insert(id, json!({"box": area, "score": 0.9, "embedding": numbers}));
                    }
                    let id = session.derived_id("faces", &[file.bytes()])?;
                    t.prepare_cached(
                        "INSERT INTO records (id, album_id, revision) VALUES (?, ?, 1)",
                    )?
                    .execute(params![id, PRIVATE])?;
                    let value = json!({"v": 1, "kind": "faces", "file_id": file.to_string(),
                        "model": "m", "scanned_at": 1, "faces": found});
                    store_record(t, PRIVATE, id, &value)?;
                }
                Ok(())
            })
            .unwrap();
        println!("{} faces, {dimensions} numbers each", faces.len());
        let time = |name: &str, start: std::time::Instant| {
            println!("{name}: {:?}", start.elapsed());
        };
        let size = std::fs::metadata(session.data_dir.join("library.db")).unwrap();
        println!("database {} MB", size.len() >> 20);

        let start = std::time::Instant::now();
        let groupings: Vec<FaceGrouping> = faces
            .chunks(20)
            .map(|faces| FaceGrouping {
                person_id: None,
                faces: faces.to_vec(),
            })
            .collect();
        let group_all = || -> Vec<Option<String>> {
            let parts = groupings.chunks(200);
            parts
                .flat_map(|part| session.group_faces(part).unwrap())
                .collect()
        };
        let groups = group_all();
        time("grouping everything, 200 at a time", start);
        let start = std::time::Instant::now();
        assert_eq!(group_all(), groups);
        time("grouping again without a change", start);
        let start = std::time::Instant::now();
        assert_eq!(session.all_faces().unwrap().len(), faces.len());
        time("all faces without numbers", start);
        let start = std::time::Instant::now();
        assert_eq!(session.people().unwrap().len(), groups.len());
        time("people", start);
        let group = groups[0].clone().unwrap();
        let start = std::time::Instant::now();
        assert_eq!(session.person_faces(&group).unwrap().len(), 20);
        time("one person", start);
        let start = std::time::Instant::now();
        let mut after = None;
        let mut count = 0;
        loop {
            let page = std::time::Instant::now();
            let part = session.face_vectors("m", after.as_deref(), 5000).unwrap();
            if count == 0 {
                time("first 5,000 with numbers", page);
            }
            count += part.faces.len();
            after = part.next_after;
            if after.is_none() {
                break;
            }
        }
        assert_eq!(count, faces.len());
        time("all with numbers, in parts", start);
        let start = std::time::Instant::now();
        assert!(
            session
                .files_without_faces("m", 100, false)
                .unwrap()
                .is_empty()
        );
        time("what is left to scan", start);

        let big: Vec<FaceEdit> = faces
            .iter()
            .step_by(20)
            .take(400)
            .map(|face| FaceEdit {
                face: face.clone(),
                change: FaceChange::Assign {
                    person_id: group.clone(),
                },
            })
            .collect();
        let start = std::time::Instant::now();
        let undo = session.change_faces(&big).unwrap();
        time("400 faces moved", start);
        let start = std::time::Instant::now();
        assert!(session.undo_faces(&undo).unwrap());
        time("and back", start);
        let start = std::time::Instant::now();
        session
            .answer_faces(&FaceAnswer {
                group_id: group,
                left_out: Vec::new(),
                action: FaceAction::New {
                    name: "Anna".to_owned(),
                },
            })
            .unwrap();
        time("an answer", start);
    }
}
