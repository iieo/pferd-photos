//! The JSON of `docs/schnittstelle.md`. Unknown fields are ignored, sizes are bounded.

use photo_core::{AccountId, KdfParams, PublicIdentity, SALT_LEN};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    ClientError, Result,
    encoding::{Bytes, Id, SealedKey, SealedMetadata, SealedRecord},
};

pub const MAX_LIST: usize = 500;

pub type IdentityBytes = Bytes<1248>;
pub type Secret = Bytes<64>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Original,
    Thumbnail,
    Preview,
    VideoSmall,
}

impl Kind {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Original => "original",
            Self::Thumbnail => "thumbnail",
            Self::Preview => "preview",
            Self::VideoSmall => "video_small",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        [
            Self::Original,
            Self::Thumbnail,
            Self::Preview,
            Self::VideoSmall,
        ]
        .into_iter()
        .find(|kind| kind.name() == name)
    }

    pub const fn stream(self) -> photo_core::Kind {
        match self {
            Self::Original => photo_core::Kind::Original,
            Self::Thumbnail => photo_core::Kind::Thumbnail,
            Self::Preview => photo_core::Kind::Preview,
            Self::VideoSmall => photo_core::Kind::VideoPreview,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PasswordSlot {
    pub salt: Bytes<SALT_LEN>,
    pub memory_kib: u32,
    pub iterations: u32,
    pub master_key: SealedKey,
}

impl From<&photo_core::PasswordSlot> for PasswordSlot {
    fn from(slot: &photo_core::PasswordSlot) -> Self {
        Self {
            salt: Bytes(slot.salt.to_vec()),
            memory_kib: slot.params.memory_kib(),
            iterations: slot.params.iterations(),
            master_key: Bytes(slot.master_key.clone()),
        }
    }
}

impl TryFrom<PasswordSlot> for photo_core::PasswordSlot {
    type Error = ClientError;

    fn try_from(slot: PasswordSlot) -> Result<Self> {
        Ok(Self {
            salt: salt(&slot.salt)?,
            params: account_params(slot.memory_kib, slot.iterations)?,
            master_key: slot.master_key.0,
        })
    }
}

/// The app never creates weaker ones, so weaker ones are an attempt to get a hash that is
/// easier to crack.
fn account_params(memory_kib: u32, iterations: u32) -> Result<KdfParams> {
    let least = KdfParams::ACCOUNT;
    if memory_kib < least.memory_kib() || iterations < least.iterations() {
        return Err(ClientError::invalid("password parameters"));
    }
    Ok(KdfParams::new(memory_kib, iterations)?)
}

fn salt(bytes: &Bytes<SALT_LEN>) -> Result<[u8; SALT_LEN]> {
    bytes
        .0
        .as_slice()
        .try_into()
        .map_err(|_| ClientError::invalid("salt"))
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StorageRecord {
    pub account_id: Id,
    pub master_key_by_recovery: SealedKey,
    pub recovery_key_by_master: SealedKey,
    pub identity_by_master: SealedKey,
    pub public_identity: IdentityBytes,
}

impl From<&photo_core::StorageRecord> for StorageRecord {
    fn from(record: &photo_core::StorageRecord) -> Self {
        Self {
            account_id: Id(record.account_id.0),
            master_key_by_recovery: Bytes(record.master_key_by_recovery.clone()),
            recovery_key_by_master: Bytes(record.recovery_key_by_master.clone()),
            identity_by_master: Bytes(record.identity_by_master.clone()),
            public_identity: Bytes(record.public_identity.to_bytes()),
        }
    }
}

impl TryFrom<StorageRecord> for photo_core::StorageRecord {
    type Error = ClientError;

    fn try_from(record: StorageRecord) -> Result<Self> {
        Ok(Self {
            account_id: AccountId(record.account_id.0),
            master_key_by_recovery: record.master_key_by_recovery.0,
            recovery_key_by_master: record.recovery_key_by_master.0,
            identity_by_master: record.identity_by_master.0,
            public_identity: PublicIdentity::from_bytes(&record.public_identity.0)
                .map_err(|_| ClientError::invalid("public_identity"))?,
        })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PasswordParams {
    pub salt: Bytes<SALT_LEN>,
    pub memory_kib: u32,
    pub iterations: u32,
}

impl PasswordParams {
    pub fn checked(&self) -> Result<([u8; SALT_LEN], KdfParams)> {
        Ok((
            salt(&self.salt)?,
            account_params(self.memory_kib, self.iterations)?,
        ))
    }
}

#[derive(Deserialize)]
pub struct ServerInfo {
    pub name: String,
    pub version: String,
    pub api: u32,
    pub registration: String,
    #[serde(default)]
    pub sso: bool,
    pub source_url: Option<String>,
    pub imprint_url: Option<String>,
    pub privacy_url: Option<String>,
    pub max_file_bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(untagged)]
pub enum LoginAnswer {
    SecondFactor { second_factor: SecondFactor },
    Done(LoginDone),
}

#[derive(Deserialize)]
pub struct SecondFactor {
    pub challenge_id: String,
    pub options: Value,
}

#[derive(Deserialize)]
pub struct LoginDone {
    pub token: String,
    pub account_id: Id,
    pub password_slot: PasswordSlot,
    pub storage_record: StorageRecord,
}

/// The account of a finished SSO sign-in, or a ticket to create one.
#[derive(Deserialize)]
#[serde(untagged)]
pub enum SsoAnswer {
    Registration { registration: SsoRegistration },
    SecondFactor { second_factor: SecondFactor },
    Done(LoginDone),
}

#[derive(Deserialize)]
pub struct SsoRegistration {
    pub sso_ticket: String,
    pub email: String,
}

#[derive(Deserialize)]
pub struct NewSession {
    pub token: String,
    pub account_id: Id,
}

#[derive(Deserialize)]
pub struct Sessions {
    pub sessions: Vec<SessionInfo>,
}

#[derive(Deserialize)]
pub struct SessionInfo {
    pub id: String,
    pub device_name: String,
    pub created_at: i64,
    pub last_used_at: i64,
    #[serde(default)]
    pub current: bool,
}

#[derive(Deserialize)]
pub struct Account {
    pub account_id: Id,
    pub email: String,
    pub used_bytes: u64,
    pub quota_bytes: Option<u64>,
    #[serde(default)]
    pub passkeys: Vec<Passkey>,
    pub trusted_contact: Option<TrustedContact>,
    pub storage_record: StorageRecord,
    pub sso: Option<Sso>,
}

#[derive(Deserialize)]
pub struct Sso {
    pub linked: bool,
    pub allowed: bool,
}

#[derive(Deserialize)]
pub struct Passkey {
    pub id: String,
    pub name: String,
    pub created_at: i64,
}

#[derive(Deserialize)]
pub struct TrustedContact {
    pub account_id: Id,
    pub wait_days: u32,
    pub requested_at: Option<i64>,
    pub available_at: Option<i64>,
    pub claimed_at: Option<i64>,
}

#[derive(Deserialize)]
pub struct TrustedFor {
    pub accounts: Vec<TrustedOwner>,
}

#[derive(Deserialize)]
pub struct TrustedOwner {
    pub account_id: Id,
    pub email: String,
    pub public_identity: IdentityBytes,
    pub wait_days: u32,
    pub requested_at: Option<i64>,
    pub available_at: Option<i64>,
}

#[derive(Deserialize)]
pub struct Claimed {
    pub shared_recovery_key: SealedKey,
    pub storage_record: StorageRecord,
}

#[derive(Deserialize)]
pub struct Person {
    pub account_id: Id,
    pub public_identity: IdentityBytes,
}

#[derive(Deserialize)]
pub struct Changes {
    /// Parsed one by one, so that a broken object does not stop the whole sync.
    pub changes: Vec<Value>,
    pub cursor: Value,
    #[serde(default)]
    pub more: bool,
    /// The server starts again from the beginning. What was known before no longer counts.
    #[serde(default)]
    pub reset: bool,
}

#[derive(Deserialize)]
pub struct Blob {
    pub kind: Kind,
    pub size: u64,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Change {
    File(FileChange),
    Album(AlbumChange),
    Entry(EntryChange),
    Record(RecordChange),
}

#[derive(Deserialize)]
pub struct FileChange {
    pub id: Id,
    #[serde(default)]
    pub deleted: bool,
    pub owner_id: Option<Id>,
    #[serde(default)]
    pub revision: i64,
    pub sealed_key: Option<SealedKey>,
    pub sealed_metadata: Option<SealedMetadata>,
    #[serde(default)]
    pub blobs: Vec<Blob>,
    #[serde(default)]
    pub created_at: i64,
    pub trashed_at: Option<i64>,
}

/// The answer to a new file.
#[derive(Deserialize)]
pub struct SavedFile {
    #[serde(flatten)]
    pub file: FileChange,
    /// Had no room for it.
    #[serde(default)]
    pub full_albums: Vec<Id>,
}

#[derive(Deserialize)]
pub struct AlbumChange {
    pub id: Id,
    #[serde(default)]
    pub deleted: bool,
    pub owner_id: Option<Id>,
    pub role: Option<String>,
    #[serde(default)]
    pub revision: i64,
    /// The revision that introduced the current album key.
    #[serde(default)]
    pub key_revision: i64,
    pub sealed_key: Option<SealedKey>,
    pub shared_key: Option<SealedKey>,
    pub sealed_metadata: Option<SealedMetadata>,
    pub owner_public_identity: Option<IdentityBytes>,
    pub owner_email: Option<String>,
    #[serde(default)]
    pub members: Vec<Member>,
}

#[derive(Deserialize)]
pub struct Member {
    pub account_id: Id,
    pub email: Option<String>,
    pub role: String,
    pub public_identity: IdentityBytes,
}

#[derive(Deserialize)]
pub struct EntryChange {
    pub album_id: Id,
    pub file_id: Id,
    #[serde(default)]
    pub deleted: bool,
    pub sealed_file_key: Option<SealedKey>,
    #[serde(default)]
    pub added_at: i64,
}

#[derive(Deserialize)]
pub struct RecordChange {
    pub id: Id,
    #[serde(default)]
    pub deleted: bool,
    pub album_id: Option<Id>,
    pub author_id: Option<Id>,
    #[serde(default)]
    pub revision: i64,
    pub sealed: Option<SealedRecord>,
}

#[derive(Serialize)]
pub struct Records {
    pub records: Vec<RecordWrite>,
}

#[derive(Serialize)]
pub struct RecordWrite {
    pub id: Id,
    pub revision: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sealed: Option<SealedRecord>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub deleted: bool,
}

#[derive(Deserialize)]
pub struct RecordResults {
    pub results: Vec<RecordResult>,
}

#[derive(Deserialize)]
pub struct RecordResult {
    pub id: Id,
    pub revision: Option<i64>,
    #[serde(default)]
    pub conflict: bool,
    pub current: Option<RecordChange>,
}

#[derive(Deserialize)]
pub struct Revision {
    pub revision: i64,
}

#[derive(Deserialize)]
pub struct Restored {
    #[serde(default)]
    pub conflicts: Vec<RestoreConflict>,
}

#[derive(Deserialize)]
pub struct RestoreConflict {
    pub id: Id,
}

#[derive(Deserialize)]
pub struct AlbumRevision {
    pub revision: i64,
    pub key_revision: i64,
}

#[derive(Deserialize)]
pub struct UploadStart {
    pub upload_id: Id,
    pub part_size: u64,
}

#[derive(Deserialize)]
pub struct UploadState {
    pub size: u64,
    pub part_size: u64,
    pub parts: Vec<u64>,
}

#[derive(Serialize)]
pub struct Entry {
    pub album_id: Id,
    pub key_revision: i64,
    pub sealed_file_key: SealedKey,
}

#[derive(Serialize)]
pub struct FileEntry {
    pub file_id: Id,
    pub sealed_file_key: SealedKey,
}

#[derive(Serialize)]
pub struct BlobRef {
    pub kind: Kind,
    pub upload_id: Id,
}

#[derive(Serialize)]
pub struct NewFile {
    pub content_id: Bytes<32>,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub blobs: Vec<BlobRef>,
    pub album_entries: Vec<Entry>,
}

#[derive(Deserialize)]
pub struct ConflictBody {
    pub error: ConflictDetail,
}

#[derive(Default, Deserialize)]
pub struct ConflictDetail {
    pub existing_file_id: Option<Id>,
    reason: Option<String>,
}

impl ConflictDetail {
    /// For new entries. Every other conflict means an outdated key.
    pub fn is_full_album(&self) -> bool {
        self.reason.as_deref() == Some("album_full")
    }
}

#[derive(Serialize)]
pub struct AlbumWrite {
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<i64>,
}

#[derive(Serialize)]
pub struct Rekey {
    pub revision: i64,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub members: Vec<MemberKey>,
    pub entries: Vec<FileEntry>,
}

#[derive(Serialize)]
pub struct MemberKey {
    pub account_id: Id,
    pub shared_key: SealedKey,
}

#[derive(Serialize)]
pub struct LinkWrite {
    pub album_id: Id,
    pub key_revision: i64,
    pub sealed_label: SealedKey,
    pub sealed_secret: SealedKey,
    pub sealed_album_key: SealedKey,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub password: Option<PasswordParams>,
    pub access_key: Bytes<32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<i64>,
    pub allow_upload: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upload_limit: Option<u32>,
}

#[derive(Deserialize)]
pub struct Links {
    pub links: Vec<LinkInfo>,
}

#[derive(Deserialize)]
pub struct LinkInfo {
    pub id: Id,
    pub album_id: Id,
    pub sealed_label: SealedKey,
    pub sealed_secret: SealedKey,
    pub expires_at: Option<i64>,
    #[serde(default)]
    pub allow_upload: bool,
    pub upload_limit: Option<u32>,
    #[serde(default)]
    pub views: u64,
    #[serde(default)]
    pub created_at: i64,
}

#[derive(Deserialize)]
pub struct Inbox {
    pub items: Vec<InboxItem>,
    /// Where the next page starts.
    #[serde(default)]
    pub next: Option<String>,
}

#[derive(Deserialize)]
pub struct InboxItem {
    pub id: Id,
    pub link_id: Id,
    pub album_id: Id,
    pub guest_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    #[serde(default)]
    pub blobs: Vec<Blob>,
    #[serde(default)]
    pub created_at: i64,
}

#[derive(Deserialize)]
pub struct Television {
    pub public_key: IdentityBytes,
}
