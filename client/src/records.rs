//! Favourites, archive, stacks, people, settings, comments and likes. Every change is
//! written locally first, so it also works offline. `Session::sync` sends it later.

use std::collections::{HashMap, HashSet};

use photo_core::Context;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Map, Value, json};

use crate::{
    ClientError, Result, Session,
    albums::parse_ids,
    encoding::{Id, now_ms},
    faces,
    model::{self, Document},
    sync::{PRIVATE, store_record},
    timeline,
    types::{AutoShare, Comment, Like, Setting, Stack, StackSource},
};

pub(crate) fn flag(value: &Value, field: &str) -> bool {
    inner(value, field)
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

pub(crate) fn inner<'a>(value: &'a Value, field: &str) -> Option<&'a Value> {
    value.get(field)?.get("value")
}

pub(crate) fn inner_str<'a>(value: &'a Value, field: &str) -> Option<&'a str> {
    inner(value, field)?.as_str()
}

/// Later than all of these `{value, at}`, even if this device's clock is behind.
pub(crate) fn after<'a>(old: impl IntoIterator<Item = Option<&'a Value>>) -> i64 {
    let now = now_ms();
    old.into_iter()
        .filter_map(|old| old?.get("at")?.as_i64())
        .filter(|at| *at < now + 24 * 60 * 60 * 1000)
        .fold(now, |now, before| now.max(before + 1))
}

fn stamped(old: Option<&Value>, value: impl Into<Value>) -> Value {
    json!({"value": value.into(), "at": after([old])})
}

pub(crate) fn set_stamped(map: &mut Map<String, Value>, field: &str, value: impl Into<Value>) {
    let new = stamped(map.get(field), value);
    map.insert(field.to_owned(), new);
}

pub(crate) fn object<'a>(
    map: &'a mut Map<String, Value>,
    field: &str,
) -> Result<&'a mut Map<String, Value>> {
    map.entry(field)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| ClientError::invalid(field))
}

pub(crate) fn find(c: &Connection, album: Id, id: Id) -> Result<Option<Value>> {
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

pub(crate) fn of_kind(c: &Connection, kind: &str) -> Result<Vec<(Id, Value)>> {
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
        if album == PRIVATE && faces::KINDS.contains(&kind) {
            document.set("generation", faces::generation(t)?);
        }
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
