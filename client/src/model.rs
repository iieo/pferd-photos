//! Content of the encrypted metadata, see `docs/datenmodell.md`. It is kept as JSON, so
//! that fields of newer versions survive a change made here.

use serde_json::{Map, Value, json};

use crate::{
    ClientError, Result,
    encoding::from_base64,
    saved_edit::Edit,
    types::{Camera, FileKind, Location},
    wire::Kind,
};

pub const VERSION: i64 = 1;
const MAX_TEXT: usize = 4000;
const MAX_DIMENSION: u64 = 1_000_000;

/// A JSON object from an encrypted package.
#[derive(Clone, Debug, PartialEq)]
pub struct Document(pub Map<String, Value>);

impl Document {
    pub fn new() -> Self {
        let mut map = Map::new();
        map.insert("v".to_owned(), VERSION.into());
        Self(map)
    }

    pub fn parse(bytes: &[u8]) -> Result<Self> {
        match serde_json::from_slice(bytes) {
            Ok(Value::Object(map)) => Ok(Self(map)),
            _ => Err(ClientError::invalid("metadata")),
        }
    }

    pub fn text(&self) -> String {
        Value::from(self.0.clone()).to_string()
    }

    pub fn get(&self, field: &str) -> Option<&Value> {
        self.0.get(field)
    }

    pub fn str(&self, field: &str) -> Option<&str> {
        self.get(field)?.as_str()
    }

    pub fn int(&self, field: &str) -> Option<i64> {
        self.get(field)?.as_i64()
    }

    pub fn set(&mut self, field: &str, value: impl Into<Value>) {
        self.0.insert(field.to_owned(), value.into());
    }

    /// Absent fields are left out, never `null`.
    pub fn set_or_remove(&mut self, field: &str, value: Option<impl Into<Value>>) {
        match value {
            Some(value) => self.set(field, value),
            None => {
                self.0.remove(field);
            }
        }
    }

    /// Writing would drop what a newer version means by its fields.
    pub fn check_writable(&self) -> Result<()> {
        if self.int("v").unwrap_or(0) > VERSION {
            Err(ClientError::NewerVersion)
        } else {
            Ok(())
        }
    }
}

/// The parts of a file's metadata that the timeline needs, checked.
#[derive(Clone, Debug, PartialEq)]
pub struct FileMeta {
    pub name: String,
    pub mime: String,
    pub kind: FileKind,
    pub taken_at: i64,
    pub tz_offset_min: Option<i32>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u32>,
    pub caption: Option<String>,
    pub camera: Option<Camera>,
    pub tiny: Option<Vec<u8>>,
    pub live: Option<(LiveRole, crate::encoding::Id)>,
    /// Set by the device that encrypted the file, after it understood all of it.
    pub is_location_removed: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveRole {
    Photo,
    Video,
}

impl FileMeta {
    pub fn read(document: &Document) -> Result<Self> {
        let invalid = |field: &str| ClientError::invalid(format!("metadata {field}"));
        let dimension = |field: &str| {
            document
                .get(field)
                .and_then(Value::as_u64)
                .filter(|value| *value <= MAX_DIMENSION)
                .and_then(|value| u32::try_from(value).ok())
                .ok_or_else(|| invalid(field))
        };
        let short = |value: Option<&Value>| {
            value
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
                .map(|text| clean(text, 100))
        };
        Ok(Self {
            name: file_name(document.str("name").ok_or_else(|| invalid("name"))?),
            mime: document
                .str("mime")
                .filter(|mime| is_mime(mime))
                .unwrap_or("application/octet-stream")
                .to_owned(),
            kind: match document.str("media") {
                Some("photo") => FileKind::Photo,
                Some("video") => FileKind::Video,
                _ => return Err(invalid("media")),
            },
            taken_at: document
                .int("taken_at")
                .filter(|at| is_sane_time(*at))
                .ok_or_else(|| invalid("taken_at"))?,
            tz_offset_min: document
                .int("tz_offset_min")
                .and_then(|offset| i32::try_from(offset).ok())
                .filter(|offset| (-1080..=1080).contains(offset)),
            width: dimension("width")?,
            height: dimension("height")?,
            duration_ms: document
                .get("duration_ms")
                .and_then(Value::as_u64)
                .and_then(|value| u32::try_from(value).ok()),
            caption: document
                .str("caption")
                .filter(|text| !text.is_empty())
                .map(|text| clean_lines(text, MAX_TEXT)),
            camera: document.get("camera").map(|camera| Camera {
                make: short(camera.get("make")),
                model: short(camera.get("model")),
                lens: short(camera.get("lens")),
            }),
            tiny: document
                .str("tiny")
                .filter(|text| text.len() <= 88)
                .and_then(from_base64)
                .filter(|bytes| bytes.len() <= 64),
            live: document.get("live").and_then(|live| {
                let role = match live.get("role")?.as_str()? {
                    "photo" => LiveRole::Photo,
                    "video" => LiveRole::Video,
                    _ => return None,
                };
                Some((role, live.get("file_id")?.as_str()?.parse().ok()?))
            }),
            is_location_removed: document
                .get("location_removed")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        })
    }

    pub fn plaintext_len(document: &Document, kind: Kind) -> Option<u64> {
        document.get("blobs")?.get(kind.name())?.as_u64()
    }
}

/// Year 1 to 9999. Older photos are scans, their dates are negative.
pub fn is_sane_time(at: i64) -> bool {
    (-62_135_596_800_000..=253_402_300_799_000).contains(&at)
}

fn is_mime(mime: &str) -> bool {
    mime.len() <= 100
        && mime.split_once('/').is_some_and(|(kind, name)| {
            !kind.is_empty()
                && !name.is_empty()
                && (kind.bytes().chain(name.bytes()))
                    .all(|b| b.is_ascii_alphanumeric() || b"-.+".contains(&b))
        })
}

pub fn clean(text: &str, max: usize) -> String {
    text.chars()
        .filter(|c| !is_unsafe(*c))
        .take(max)
        .collect::<String>()
        .trim()
        .to_owned()
}

pub fn clean_lines(text: &str, max: usize) -> String {
    text.chars()
        .filter(|c| *c == '\n' || !is_unsafe(*c))
        .take(max)
        .collect::<String>()
        .trim()
        .to_owned()
}

/// Control characters, and marks that reverse the reading direction to disguise a name.
fn is_unsafe(c: char) -> bool {
    c.is_control() || matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// Names come from other people and end up as real files.
pub fn file_name(text: &str) -> String {
    let safe: String = clean(text, 255)
        .chars()
        .map(|c| if "/\\:*?\"<>|".contains(c) { '_' } else { c })
        .collect();
    let trimmed = safe.trim_start_matches('.').trim();
    if trimmed.is_empty() {
        "Foto".to_owned()
    } else {
        trimmed.to_owned()
    }
}

/// Text a person typed, refused rather than cut.
pub fn check_text(field: &str, text: &str, max: usize) -> Result<String> {
    let cleaned = clean_lines(text, usize::MAX);
    if cleaned.chars().count() > max {
        return Err(ClientError::input(field));
    }
    Ok(cleaned)
}

/// The part only the owner can read.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Private {
    /// Of the unchanged original. The one the server knows proves nothing.
    pub content_id: Option<[u8; 32]>,
    pub location: Option<Location>,
    /// For the exact original, see `photo_core::location::Removed`.
    pub removed: Option<String>,
    pub edit: Option<Edit>,
}

impl Private {
    pub fn read(document: &Document) -> Self {
        let location = document.get("location").and_then(|value| {
            let location = Location {
                lat: value.get("lat")?.as_f64()?,
                lon: value.get("lon")?.as_f64()?,
                alt: value.get("alt").and_then(Value::as_f64),
                place: value
                    .get("place")
                    .and_then(Value::as_str)
                    .map(|place| clean(place, 200)),
            };
            location.is_valid().then_some(location)
        });
        let removed = document.str("removed").map(str::to_owned);
        let content_id = document
            .str("content_id")
            .and_then(from_base64)
            .and_then(|bytes| bytes.try_into().ok());
        Self {
            content_id,
            location,
            removed,
            edit: Edit::read(document),
        }
    }

    pub fn write(document: &mut Document, location: Option<&Location>) {
        document.set_or_remove(
            "location",
            location.map(|location| {
                let mut value = json!({"lat": location.lat, "lon": location.lon});
                if let Some(map) = value.as_object_mut() {
                    if let Some(alt) = location.alt {
                        map.insert("alt".to_owned(), alt.into());
                    }
                    if let Some(place) = &location.place {
                        map.insert("place".to_owned(), clean(place, 200).into());
                    }
                }
                value
            }),
        );
    }
}

impl Location {
    pub fn is_valid(&self) -> bool {
        (-90.0..=90.0).contains(&self.lat)
            && (-180.0..=180.0).contains(&self.lon)
            && self.alt.is_none_or(f64::is_finite)
    }
}

pub struct AlbumMeta {
    pub name: String,
    pub description: Option<String>,
    pub cover: Option<crate::encoding::Id>,
    pub oldest_first: bool,
}

impl AlbumMeta {
    pub fn read(document: &Document) -> Self {
        Self {
            name: clean(document.str("name").unwrap_or_default(), 200),
            description: document
                .str("description")
                .filter(|text| !text.is_empty())
                .map(|text| clean_lines(text, MAX_TEXT)),
            cover: document.str("cover_file_id").and_then(|id| id.parse().ok()),
            oldest_first: document.str("sort") == Some("oldest_first"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(changes: &[(&str, Value)]) -> Document {
        let mut document = Document::new();
        for (field, value) in [
            ("name", json!("a.jpg")),
            ("mime", json!("image/jpeg")),
            ("media", json!("photo")),
            ("taken_at", json!(1)),
            ("width", json!(4)),
            ("height", json!(3)),
        ] {
            document.set(field, value);
        }
        for (field, value) in changes {
            document.set(field, value.clone());
        }
        document
    }

    #[test]
    fn hostile_metadata_is_rejected_or_cleaned() {
        assert!(FileMeta::read(&file(&[])).is_ok());
        for bad in [
            ("width", json!(-1)),
            ("width", json!(2_000_000)),
            ("taken_at", json!(i64::MAX)),
            ("media", json!("script")),
            ("name", json!(7)),
        ] {
            assert!(
                FileMeta::read(&file(std::slice::from_ref(&bad))).is_err(),
                "{bad:?}"
            );
        }
        let meta = FileMeta::read(&file(&[
            ("name", json!("../../etc/pass\u{202e}wd\n")),
            ("mime", json!("text/html;<script>")),
            ("tz_offset_min", json!(99_999)),
            ("tiny", json!("A".repeat(5000))),
        ]))
        .unwrap();
        assert_eq!(meta.name, "_.._etc_passwd");
        assert_eq!(meta.mime, "application/octet-stream");
        assert_eq!((meta.tz_offset_min, meta.tiny), (None, None));
    }

    #[test]
    fn unknown_fields_survive_and_newer_versions_are_read_only() {
        let mut document = Document::parse(br#"{"v":1,"name":"a","future":{"x":1}}"#).unwrap();
        document.set("name", "b");
        let expected = json!({"v": 1, "name": "b", "future": {"x": 1}});
        assert_eq!(Value::from(document.0.clone()), expected);
        assert!(document.check_writable().is_ok());
        document.set("v", 2);
        assert_eq!(document.check_writable(), Err(ClientError::NewerVersion));
    }
}
