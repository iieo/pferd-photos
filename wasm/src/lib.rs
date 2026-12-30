//! What the page for shared links and televisions needs from `photo-core`: opening a link,
//! decrypting an album piece by piece and encrypting uploads by guests.
//!
//! IDs are hex text, other binary values from the server are base64url, contents are
//! `Uint8Array`. Errors have one of these messages: `decrypt` (wrong key or modified data),
//! `newer_version`, `invalid` (a value that makes no sense), `owner_mismatch` and `failed`.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use js_sys::{Function, Uint8Array};
use photo_core::{
    App, ChunkSize, Context, HEADER_LEN, Identity, KdfParams, Key, Kind, Length, LinkKeys,
    LinkSecret, PublicIdentity, Purpose, StreamReader, StreamWriter,
    location::{self, Edits, Source},
};
use serde_json::{Map, Value};
use wasm_bindgen::prelude::*;
use zeroize::Zeroizing;

type Result<T> = std::result::Result<T, JsError>;

const FIELDS: [&str; 13] = [
    "name",
    "mime",
    "media",
    "taken_at",
    "tz_offset_min",
    "width",
    "height",
    "duration_ms",
    "caption",
    "camera",
    "tiny",
    "live",
    "blobs",
];
const MAX_PICTURE: usize = 32 << 20;

fn failed(error: photo_core::Error) -> JsError {
    use photo_core::Error as E;
    JsError::new(match error {
        E::Decrypt | E::Malformed => "decrypt",
        E::UnsupportedVersion => "newer_version",
        E::KdfParams | E::EmptyPassword => "invalid",
        _ => "failed",
    })
}

fn invalid() -> JsError {
    JsError::new("invalid")
}

fn decode(text: &str) -> Result<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(text).map_err(|_| invalid())
}

fn id(text: &str) -> Result<[u8; 16]> {
    let mut bytes = [0; 16];
    hex::decode_to_slice(text, &mut bytes).map_err(|_| invalid())?;
    Ok(bytes)
}

fn kind(name: &str) -> Result<Kind> {
    Ok(match name {
        "original" => Kind::Original,
        "thumbnail" => Kind::Thumbnail,
        "preview" => Kind::Preview,
        "video_small" => Kind::VideoPreview,
        _ => return Err(invalid()),
    })
}

/// JavaScript numbers are exact up to 2^53.
fn whole(number: f64) -> Result<u64> {
    if number.fract() == 0.0 && (0.0..=9_007_199_254_740_991.0).contains(&number) {
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        return Ok(number as u64);
    }
    Err(invalid())
}

#[allow(clippy::cast_precision_loss)]
const fn number(value: u64) -> f64 {
    value as f64
}

fn object(plain: &[u8]) -> Result<Map<String, Value>> {
    match serde_json::from_slice(plain) {
        Ok(Value::Object(map)) => Ok(map),
        _ => Err(invalid()),
    }
}

/// SHA-256 in hex, for the header `X-Content-SHA256`.
#[wasm_bindgen(js_name = sha256Hex)]
pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest;
    hex::encode(sha2::Sha256::digest(bytes))
}

#[wasm_bindgen]
pub struct Link {
    keys: LinkKeys,
    link_id: [u8; 16],
}

#[wasm_bindgen]
impl Link {
    /// `secret` is the part of the address behind `#`. It must never be sent anywhere.
    pub fn open(link_id: &str, secret: &str) -> Result<Link> {
        let secret = LinkSecret::from_slice(&Zeroizing::new(decode(secret)?)).map_err(failed)?;
        Ok(Self {
            keys: secret.unlock().map_err(failed)?,
            link_id: id(link_id)?,
        })
    }

    /// Takes about a second and 64 MiB, so it belongs into a worker.
    #[wasm_bindgen(js_name = openWithPassword)]
    pub fn open_with_password(
        link_id: &str,
        secret: &str,
        password: String,
        salt: &str,
        memory_kib: u32,
        iterations: u32,
    ) -> Result<Link> {
        let password = Zeroizing::new(password);
        let secret = LinkSecret::from_slice(&Zeroizing::new(decode(secret)?)).map_err(failed)?;
        let salt = decode(salt)?.try_into().map_err(|_| invalid())?;
        let params = KdfParams::new(memory_kib, iterations).map_err(failed)?;
        Ok(Self {
            keys: secret
                .unlock_with_password(&password, &salt, params)
                .map_err(failed)?,
            link_id: id(link_id)?,
        })
    }

    /// Goes to the server as `access_key`. It refuses it if the password was wrong.
    #[wasm_bindgen(js_name = accessKey)]
    pub fn access_key(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.keys.access.expose())
    }

    #[wasm_bindgen(js_name = openAlbum)]
    pub fn open_album(&self, album_id: &str, sealed_album_key: &str) -> Result<Album> {
        let sealed = decode(sealed_album_key)?;
        let key = self
            .keys
            .open_album_key(&self.link_id, &sealed)
            .map_err(failed)?;
        Ok(Album::new(id(album_id)?, key))
    }
}

#[wasm_bindgen]
pub struct Album {
    id: [u8; 16],
    key: Key,
    owner: Option<Vec<u8>>,
}

impl Album {
    fn new(id: [u8; 16], key: Key) -> Self {
        Self {
            id,
            key,
            owner: None,
        }
    }
}

#[wasm_bindgen]
impl Album {
    /// Returns `{name, description?, sort?, cover_file_id?}` as JSON.
    #[wasm_bindgen(js_name = openMetadata)]
    pub fn open_metadata(&mut self, sealed_metadata: &str) -> Result<String> {
        let context = Context::new([b"album".as_slice(), &self.id]);
        let sealed = decode(sealed_metadata)?;
        let plain =
            photo_core::open(&self.key, Purpose::Metadata, &context, &sealed).map_err(failed)?;
        let mut document = object(&plain)?;
        let owner = document.get("owner_identity").and_then(Value::as_str);
        self.owner = owner.map(decode).transpose()?;
        document.retain(|field, _| {
            ["name", "description", "sort", "cover_file_id"].contains(&field.as_str())
        });
        Ok(Value::from(document).to_string())
    }

    /// Fails with `owner_mismatch` unless `owner_public_identity` belongs to the person who
    /// made this album. The server supplies it, and photos of guests are encrypted for it.
    /// Call it after `openMetadata` and before `new GuestFile`.
    #[wasm_bindgen(js_name = checkOwner)]
    pub fn check_owner(&self, owner_public_identity: &str) -> Result<()> {
        let claimed = decode(owner_public_identity)
            .ok()
            .and_then(|bytes| PublicIdentity::from_bytes(&bytes).ok());
        match (&self.owner, claimed) {
            (Some(owner), Some(claimed)) if *owner == claimed.fingerprint() => Ok(()),
            _ => Err(JsError::new("owner_mismatch")),
        }
    }

    #[wasm_bindgen(js_name = openFile)]
    pub fn open_file(
        &self,
        file_id: &str,
        sealed_file_key: &str,
        sealed_metadata: &str,
    ) -> Result<AlbumFile> {
        let file_id = id(file_id)?;
        let entry = Context::new([self.id.as_slice(), &file_id]);
        let sealed = decode(sealed_file_key)?;
        let key = photo_core::open_key(&self.key, Purpose::FileKeyInAlbum, &entry, &sealed)
            .map_err(|_| JsError::new("decrypt"))?;
        let context = Context::new([b"file".as_slice(), &file_id]);
        let sealed = decode(sealed_metadata)?;
        let plain = photo_core::open(&key, Purpose::Metadata, &context, &sealed).map_err(failed)?;
        let mut metadata = object(&plain)?;
        metadata.retain(|field, _| FIELDS.contains(&field.as_str()));
        Ok(AlbumFile { key, metadata })
    }
}

#[wasm_bindgen]
pub struct AlbumFile {
    key: Key,
    metadata: Map<String, Value>,
}

#[wasm_bindgen]
impl AlbumFile {
    /// JSON as in `docs/datenmodell.md`, without the part for the owner. The text in it was
    /// written by other people: only show it as text, never as HTML.
    #[wasm_bindgen(getter)]
    pub fn metadata(&self) -> String {
        Value::from(self.metadata.clone()).to_string()
    }

    /// For thumbnails and previews, which are loaded as a whole.
    pub fn decrypt(&self, kind_name: &str, stored: &[u8]) -> Result<Vec<u8>> {
        let plain = photo_core::decrypt(&self.key, App::Photos, kind(kind_name)?, stored)
            .map_err(failed)?;
        Ok(plain.to_vec())
    }

    /// For reading a large file piece by piece. `header` are its first `headerLength()`
    /// bytes, `stored_size` is the size the server states.
    #[wasm_bindgen(js_name = openBlob)]
    pub fn open_blob(
        &self,
        kind_name: &str,
        header: &[u8],
        stored_size: f64,
    ) -> Result<BlobReader> {
        let header: &[u8; HEADER_LEN] = header.try_into().map_err(|_| invalid())?;
        // Without the authenticated length a shortened file would go unnoticed.
        let length = self
            .metadata
            .get("blobs")
            .and_then(|blobs| blobs.get(kind_name)?.as_u64())
            .ok_or_else(invalid)?;
        StreamReader::open(
            &self.key,
            App::Photos,
            kind(kind_name)?,
            header,
            whole(stored_size)?,
            Length::Trusted(length),
        )
        .map(BlobReader)
        .map_err(failed)
    }
}

#[wasm_bindgen(js_name = headerLength)]
pub fn header_length() -> usize {
    HEADER_LEN
}

#[wasm_bindgen]
pub struct BlobReader(StreamReader);

#[wasm_bindgen]
impl BlobReader {
    /// Size of the decrypted file.
    #[wasm_bindgen(getter)]
    pub fn size(&self) -> f64 {
        number(self.0.plaintext_len())
    }

    #[wasm_bindgen(getter, js_name = chunkCount)]
    pub fn chunk_count(&self) -> f64 {
        number(self.0.chunk_count())
    }

    /// First chunk and the one after the last that contain the bytes `start` to `end`.
    #[wasm_bindgen(js_name = chunksFor)]
    pub fn chunks_for(&self, start: f64, end: f64) -> Result<Vec<f64>> {
        let chunks = self
            .0
            .chunks_for(whole(start)?..whole(end)?)
            .map_err(failed)?;
        Ok(vec![number(chunks.start), number(chunks.end)])
    }

    /// `[start, end)` of a chunk in the encrypted file, for the header `Range`.
    #[wasm_bindgen(js_name = storedRange)]
    pub fn stored_range(&self, index: f64) -> Result<Vec<f64>> {
        let range = self.0.stored_range(whole(index)?).map_err(failed)?;
        Ok(vec![number(range.start), number(range.end)])
    }

    /// `[start, end)` of a chunk in the decrypted file.
    #[wasm_bindgen(js_name = plainRange)]
    pub fn plain_range(&self, index: f64) -> Result<Vec<f64>> {
        let range = self.0.plaintext_range(whole(index)?).map_err(failed)?;
        Ok(vec![number(range.start), number(range.end)])
    }

    #[wasm_bindgen(js_name = decryptChunk)]
    pub fn decrypt_chunk(&self, index: f64, stored: &[u8]) -> Result<Vec<u8>> {
        self.0.read(whole(index)?, stored).map_err(failed)
    }
}

/// One file a guest sends to the owner of a link.
#[wasm_bindgen]
pub struct GuestFile {
    key: Key,
    link_id: [u8; 16],
    file_id: [u8; 16],
    guest_key: Vec<u8>,
    has_location_track: bool,
    sizes: Map<String, Value>,
}

#[wasm_bindgen]
impl GuestFile {
    /// `owner_public_identity` comes from the answer to `open`.
    #[wasm_bindgen(constructor)]
    pub fn new(link_id: &str, owner_public_identity: &str) -> Result<GuestFile> {
        let link_id = id(link_id)?;
        let owner = PublicIdentity::from_bytes(&decode(owner_public_identity)?).map_err(failed)?;
        let key = Key::generate().map_err(failed)?;
        let mut file_id = [0; 16];
        getrandom::fill(&mut file_id).map_err(|_| JsError::new("failed"))?;
        Ok(Self {
            guest_key: owner.seal_guest_key(&link_id, &key).map_err(failed)?,
            key,
            link_id,
            file_id,
            has_location_track: false,
            sizes: Map::new(),
        })
    }

    #[wasm_bindgen(getter)]
    pub fn id(&self) -> String {
        hex::encode(self.file_id)
    }

    #[wasm_bindgen(getter, js_name = guestKey)]
    pub fn guest_key(&self) -> String {
        URL_SAFE_NO_PAD.encode(&self.guest_key)
    }

    /// The file is damaged or of a kind that is not known completely, so it could tell a
    /// location. It cannot be sent.
    #[wasm_bindgen(getter, js_name = hasLocationTrack)]
    pub fn has_location_track(&self) -> bool {
        self.has_location_track
    }

    /// Encrypts a thumbnail or preview as a whole, without its location.
    #[wasm_bindgen(js_name = encryptPicture)]
    pub fn encrypt_picture(&mut self, kind_name: &str, mut picture: Vec<u8>) -> Result<Vec<u8>> {
        if picture.is_empty() || picture.len() > MAX_PICTURE || kind_name == "original" {
            return Err(invalid());
        }
        let mut source = location::FileSource::new(std::io::Cursor::new(picture.clone()))
            .map_err(|_| invalid())?;
        let found = location::find_to_erase(&mut source).map_err(|_| invalid())?;
        if !found.is_clean {
            return Err(invalid());
        }
        let edits = found.edits;
        edits.apply(0, &mut picture).map_err(|_| invalid())?;
        let kind = kind(kind_name)?;
        self.sizes
            .insert(kind_name.to_owned(), picture.len().into());
        photo_core::encrypt(&self.key, App::Photos, kind, ChunkSize::SMALL, &picture)
            .map_err(failed)
    }

    /// Prepares the original. `read(offset, length)` has to return exactly these bytes as a
    /// `Uint8Array` at once, which works in a worker with `FileReaderSync`.
    #[wasm_bindgen(js_name = startOriginal)]
    pub fn start_original(&mut self, size: f64, read: Function) -> Result<GuestWriter> {
        let size = whole(size)?;
        if size == 0 {
            return Err(invalid());
        }
        let found = location::find_to_erase(&mut Callback { size, read })
            .map_err(|_| JsError::new("failed"))?;
        let (writer, header) =
            StreamWriter::new(&self.key, App::Photos, Kind::Original, ChunkSize::LARGE)
                .map_err(failed)?;
        self.has_location_track = !found.is_clean;
        self.sizes.insert("original".to_owned(), size.into());
        Ok(GuestWriter {
            writer,
            header: header.to_vec(),
            edits: found.edits,
            is_allowed: found.is_clean,
            size,
            offset: 0,
            stored_size: photo_core::stored_len(size, ChunkSize::LARGE).map_err(failed)?,
        })
    }

    /// `json` has at least `name`, `mime`, `media`, `taken_at`, `width` and `height`, see
    /// `docs/datenmodell.md`. Call it last: the sizes of the encrypted parts are added here.
    #[wasm_bindgen(js_name = sealMetadata)]
    pub fn seal_metadata(&self, json: &str) -> Result<String> {
        let mut metadata = object(json.as_bytes())?;
        metadata.retain(|field, _| {
            FIELDS.contains(&field.as_str()) && !["live", "blobs"].contains(&field.as_str())
        });
        let has_text = |field: &str| metadata.get(field).is_some_and(Value::is_string);
        let has_number = |field: &str| metadata.get(field).is_some_and(Value::is_i64);
        if !["name", "mime", "media"]
            .iter()
            .all(|field| has_text(field))
            || !["taken_at", "width", "height"]
                .iter()
                .all(|field| has_number(field))
            || !self.sizes.contains_key("original")
            || self.has_location_track
        {
            return Err(invalid());
        }
        metadata.insert("v".to_owned(), 1.into());
        metadata.insert("blobs".to_owned(), self.sizes.clone().into());
        let context = Context::new([b"guest-file".as_slice(), &self.link_id, &self.file_id]);
        let plain = Value::from(metadata).to_string();
        photo_core::seal(&self.key, Purpose::Metadata, &context, plain.as_bytes())
            .map(|sealed| URL_SAFE_NO_PAD.encode(sealed))
            .map_err(failed)
    }
}

struct Callback {
    size: u64,
    read: Function,
}

impl Source for Callback {
    fn len(&self) -> u64 {
        self.size
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> std::io::Result<()> {
        let failed = || std::io::Error::from(std::io::ErrorKind::UnexpectedEof);
        #[allow(clippy::cast_precision_loss)]
        let length = buffer.len() as f64;
        let bytes = self
            .read
            .call2(&JsValue::NULL, &number(offset).into(), &length.into())
            .ok()
            .and_then(|bytes| bytes.dyn_into::<Uint8Array>().ok())
            .filter(|bytes| bytes.length() as usize == buffer.len())
            .ok_or_else(failed)?;
        bytes.copy_to(buffer);
        Ok(())
    }
}

/// Encrypts the original from front to back. The server gets the header, followed by all
/// chunks, cut into parts of the size it asks for.
#[wasm_bindgen]
pub struct GuestWriter {
    writer: StreamWriter,
    header: Vec<u8>,
    edits: Edits,
    is_allowed: bool,
    size: u64,
    offset: u64,
    stored_size: u64,
}

#[wasm_bindgen]
impl GuestWriter {
    #[wasm_bindgen(getter)]
    pub fn header(&self) -> Vec<u8> {
        self.header.clone()
    }

    /// Size to start the upload with.
    #[wasm_bindgen(getter, js_name = storedSize)]
    pub fn stored_size(&self) -> f64 {
        number(self.stored_size)
    }

    /// Where and how much to read for the next call of `encrypt`: `[start, end)`. Both are
    /// equal when everything is done.
    #[wasm_bindgen(js_name = nextRange)]
    pub fn next_range(&self) -> Vec<f64> {
        let end = (self.offset + self.writer.chunk_len() as u64).min(self.size);
        vec![number(self.offset), number(end)]
    }

    pub fn encrypt(&mut self, mut plain: Vec<u8>) -> Result<Vec<u8>> {
        let end = (self.offset + self.writer.chunk_len() as u64).min(self.size);
        if !self.is_allowed || plain.is_empty() || plain.len() as u64 != end - self.offset {
            return Err(invalid());
        }
        let edits = &self.edits;
        edits
            .apply(self.offset, &mut plain)
            .map_err(|_| invalid())?;
        let stored = self
            .writer
            .write(&plain, end == self.size)
            .map_err(failed)?;
        self.offset = end;
        Ok(stored)
    }
}

/// The keys of a television. They only live as long as its page.
#[wasm_bindgen]
pub struct Television {
    seed: Key,
    identity: Identity,
}

#[wasm_bindgen]
impl Television {
    #[wasm_bindgen(constructor)]
    pub fn new() -> Result<Television> {
        Self::from_key(Key::generate().map_err(failed)?)
    }

    /// Continues after the page was loaded again.
    #[wasm_bindgen(js_name = fromSeed)]
    pub fn from_seed(seed: &str) -> Result<Television> {
        Self::from_key(Key::from_slice(&Zeroizing::new(decode(seed)?)).map_err(failed)?)
    }

    fn from_key(seed: Key) -> Result<Television> {
        Ok(Self {
            identity: Identity::ephemeral(&seed).map_err(failed)?,
            seed,
        })
    }

    /// Secret. At most for `sessionStorage`.
    #[wasm_bindgen(getter)]
    pub fn seed(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.seed.expose())
    }

    #[wasm_bindgen(getter, js_name = publicKey)]
    pub fn public_key(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.identity.public().to_bytes())
    }

    /// 20 digits in groups, shown next to the code. In the QR code without spaces.
    #[wasm_bindgen(getter, js_name = safetyCode)]
    pub fn safety_code(&self) -> String {
        self.identity.public().tv_code()
    }

    #[wasm_bindgen(js_name = openAlbum)]
    pub fn open_album(&self, album_id: &str, sealed_album_key: &str) -> Result<Album> {
        let album_id = id(album_id)?;
        let key = self
            .identity
            .open_tv_key(&album_id, &decode(sealed_album_key)?)
            .map_err(failed)?;
        Ok(Album::new(album_id, key))
    }
}
