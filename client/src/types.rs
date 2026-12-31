//! Plain values passed to the apps. IDs are 32 hex digits, times are Unix milliseconds.

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClientConfig {
    pub server_url: String,
    /// Kept across starts. On iOS it should be excluded from the device backup.
    pub data_dir: String,
    /// Encrypted thumbnails. The system may empty it at any time.
    pub cache_dir: String,
    pub device_name: String,
    pub app_version: String,
    /// Only for development: allows http to this machine and to private networks.
    pub allow_http: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Registration {
    Open,
    Invite,
    Closed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CodePurpose {
    Register,
    /// For an account whose server has lost its database.
    RecoverFromStorage,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServerDetails {
    pub name: String,
    pub version: String,
    pub registration: Registration,
    pub sso: bool,
    pub source_url: Option<String>,
    pub imprint_url: Option<String>,
    pub privacy_url: Option<String>,
    pub max_file_bytes: Option<u64>,
}

/// A question for the system's passkey dialog. `options_json` is the WebAuthn object
/// `{"publicKey": {…}}`, for signing in or for creating a passkey.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PasskeyRequest {
    pub challenge_id: String,
    pub options_json: String,
}

/// Open `url` in the system's sign-in window. It ends at the app's own address with a
/// `code`, which belongs together with `verifier`.
#[derive(Clone, PartialEq, Eq)]
pub struct SsoRequest {
    pub url: String,
    pub verifier: String,
}

#[derive(Clone, PartialEq, Eq)]
pub enum RegistrationProof {
    /// From the e-mail that `request_email_code` sends.
    EmailCode { code: String },
    /// From a finished SSO sign-in.
    Sso { ticket: String },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccountInfo {
    /// Shown next to the recovery words. After a loss of the database it is needed to find
    /// the account again.
    pub account_id: String,
    pub email: String,
    pub used_bytes: u64,
    pub quota_bytes: Option<u64>,
    pub passkeys: Vec<PasskeyInfo>,
    pub trusted_contact: Option<TrustedContactInfo>,
    /// `None` if the server does not offer single sign-on.
    pub sso: Option<SsoStatus>,
}

/// Signing in with an account elsewhere. It replaces the password only as a proof of who
/// someone is, never as the key to the photos.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SsoStatus {
    /// It was used for this account at least once and still belongs to it.
    pub is_linked: bool,
    /// Changed with `Session::set_sso_allowed`.
    pub is_allowed: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PasskeyInfo {
    pub id: String,
    pub name: String,
    pub created_at: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrustedContactInfo {
    pub account_id: String,
    /// The one this account knows for the person, not what the server says. Empty if it knows
    /// none.
    pub email: String,
    pub wait_days: u32,
    /// The contact has asked for access. It can be rejected until `available_at`.
    pub requested_at: Option<i64>,
    pub available_at: Option<i64>,
    /// Since then the contact has the recovery key and can open everything. Rejecting comes too
    /// late, only a new recovery key helps.
    pub claimed_at: Option<i64>,
}

/// An account that has named this one as its trusted contact.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrustedAccount {
    pub account_id: String,
    pub email: String,
    pub wait_days: u32,
    pub requested_at: Option<i64>,
    pub available_at: Option<i64>,
}

/// What a trusted contact needs to set a new password for the other account.
#[derive(Clone, PartialEq, Eq)]
pub struct ClaimedAccount {
    pub account_id: String,
    pub email: String,
    pub recovery_words: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceSession {
    pub id: String,
    pub device_name: String,
    pub created_at: i64,
    pub last_used_at: i64,
    pub is_current: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FileKind {
    Photo,
    Video,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MediaKind {
    Original,
    Thumbnail,
    Preview,
    SmallVideo,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Camera {
    pub make: Option<String>,
    pub model: Option<String>,
    pub lens: Option<String>,
}

/// Never leaves the account: other people do not see it, not even in shared albums.
#[derive(Clone, Debug, PartialEq)]
pub struct Location {
    pub lat: f64,
    pub lon: f64,
    pub alt: Option<f64>,
    pub place: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct FileLocation {
    pub file_id: String,
    pub location: Location,
}

#[derive(Clone, Debug, PartialEq)]
pub struct FileDetails {
    pub id: String,
    pub owner_id: String,
    pub is_own: bool,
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
    /// Only for own files.
    pub location: Option<Location>,
    /// Only for own files.
    pub saved_edit: Option<SavedEdit>,
    /// Otherwise it could tell a location and cannot be put into shared albums or links.
    /// Its kind is not known completely, or it is damaged.
    pub is_location_removed: bool,
    pub original_bytes: Option<u64>,
    pub available: Vec<MediaKind>,
    pub live_partner_id: Option<String>,
    pub uploaded_at: i64,
    pub trashed_at: Option<i64>,
    pub is_favorite: bool,
    pub is_archived: bool,
    pub album_ids: Vec<String>,
}

/// How a photo was edited, to open the edit again later. Nobody else gets it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SavedEdit {
    /// In the app's own format, which should name its version. At most
    /// `Session::max_saved_edit_bytes`.
    pub data: String,
    /// The unchanged photo, a file of its own. `None` if it was deleted for good, and as long
    /// as this device does not know it.
    pub original_file_id: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TakenAt {
    pub taken_at: i64,
    pub tz_offset_min: Option<i32>,
}

/// Fields that are `None` stay as they are.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct FileEdit {
    pub name: Option<String>,
    /// An empty text removes the caption.
    pub caption: Option<String>,
    pub taken_at: Option<TakenAt>,
    pub location: Option<LocationEdit>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum LocationEdit {
    Set { location: Location },
    Remove,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TimelineScope {
    /// Own photos without archive and trash. Stacks appear as their best photo.
    Library,
    Favorites,
    Archive,
    Trash,
    Album {
        album_id: String,
    },
    Person {
        person_id: String,
    },
    Stack {
        stack_id: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TimelineItem {
    pub id: String,
    pub kind: FileKind,
    pub taken_at: i64,
    pub tz_offset_min: Option<i32>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u32>,
    pub is_own: bool,
    pub is_favorite: bool,
    pub live_video_id: Option<String>,
    pub stack_id: Option<String>,
    pub stack_count: u32,
    /// A ThumbHash to show until the thumbnail is there.
    pub tiny: Option<Vec<u8>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SectionBy {
    Day,
    Month,
    Year,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TimelineSection {
    pub year: i32,
    /// 1 when grouped by year.
    pub month: u32,
    /// 1 when grouped by month or year.
    pub day: u32,
    pub start: u32,
    pub count: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlbumRole {
    Owner,
    Contributor,
    Viewer,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AlbumInfo {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    pub cover_file_id: Option<String>,
    pub oldest_first: bool,
    pub count: u32,
    pub newest_taken_at: Option<i64>,
    pub role: AlbumRole,
    pub owner_id: String,
    pub members: Vec<AlbumMember>,
    /// The owner's key does not match the one this device knows, or their address belongs to
    /// another account now. Nothing gets into the album until the safety code is accepted.
    pub owner_changed: bool,
    /// Why nothing new gets into the album at the moment. Photos and comments for it wait on
    /// this device and are added later.
    pub hold: Option<AlbumHold>,
    /// The last photo for this album found no room. It is safe in the library. Ends when
    /// something was removed from the album or a later photo has found room.
    pub is_full: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlbumHold {
    /// Someone who knows the current key must not see anything new. The next sync finishes
    /// this.
    RenewingKey,
    /// The server names people the owner never added, see `AlbumMember::is_unexpected`. It
    /// waits until `Session::remove_member` has removed them.
    UnexpectedMembers,
    /// The server only has an older or a damaged state, for example after it was restored from
    /// a backup. In own albums `Session::restore_album` writes the state of this device back.
    OlderState,
}

/// What happened to photos for an album.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Added {
    Now,
    /// The album is on hold. They are added as soon as that is over.
    Later,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AlbumMember {
    pub account_id: String,
    pub email: String,
    pub role: AlbumRole,
    pub trust: Trust,
    /// Only the server says that this person belongs to the own album.
    pub is_unexpected: bool,
}

/// Fields that are `None` stay as they are.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AlbumEdit {
    pub name: Option<String>,
    /// An empty text removes it.
    pub description: Option<String>,
    pub cover_file_id: Option<String>,
    pub oldest_first: Option<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Trust {
    /// First seen on this device, nobody has compared the code yet.
    Unverified,
    Verified,
    /// The server now shows another key. Nothing is shared until it is accepted.
    Changed,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Contact {
    pub account_id: String,
    pub email: String,
    pub safety_code: String,
    pub trust: Trust,
}

#[derive(Clone, PartialEq, Eq)]
pub struct NewLink {
    pub label: String,
    pub password: Option<String>,
    pub expires_at: Option<i64>,
    pub allow_upload: bool,
    pub upload_limit: Option<u32>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct SharedLink {
    pub id: String,
    pub album_id: String,
    pub label: String,
    /// Contains the key. Must not be logged or sent anywhere but to the recipient.
    pub url: String,
    pub password: Option<String>,
    pub expires_at: Option<i64>,
    pub allow_upload: bool,
    pub upload_limit: Option<u32>,
    pub views: u64,
    pub created_at: i64,
    /// Withdrawn, but the server has not carried it out yet. The next sync tries again.
    pub is_revoked: bool,
    /// The server has changed the album, the end or the rights of this link. It should be
    /// deleted.
    pub is_tampered: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InboxFile {
    pub id: String,
    pub album_id: String,
    pub link_id: String,
    pub name: String,
    pub kind: FileKind,
    pub taken_at: i64,
    pub width: u32,
    pub height: u32,
    pub original_bytes: u64,
    pub received_at: i64,
    /// Damaged or made by someone who only wants to use up storage. It can be rejected but not
    /// opened, and everything but the ids and `received_at` is a guess.
    pub is_unreadable: bool,
}

/// A television that waits for an album. Compare `safety_code` with the screen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Television {
    pub code: String,
    pub safety_code: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StackSource {
    Similar,
    Burst,
    Manual,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stack {
    pub id: String,
    pub file_ids: Vec<String>,
    pub best_file_id: String,
    pub source: StackSource,
}

/// Someone on photos. Without a name it is a group of similar faces.
#[derive(Clone, Debug, PartialEq)]
pub struct Person {
    pub id: String,
    pub name: Option<String>,
    pub is_ignored: bool,
    /// The chosen face. `None` if there is none, or if it is gone or bad.
    pub cover: Option<FaceRef>,
    pub file_count: u32,
    pub face_count: u32,
    /// Who this is not. For a group: suggestions that were turned down.
    pub rejected_person_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct FaceRef {
    pub file_id: String,
    pub face_id: String,
}

/// Shares of the picture's width and height.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FaceBox {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct DetectedFace {
    pub area: FaceBox,
    pub score: f64,
    pub embedding: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Face {
    pub id: String,
    pub file_id: String,
    pub area: FaceBox,
    pub score: f64,
    /// Already follows merged people.
    pub person_id: Option<String>,
    pub by_user: bool,
    /// Already follows merged people.
    pub rejected_person_ids: Vec<String>,
    /// Not to be used for comparing. The photo still belongs to the person.
    pub is_bad: bool,
}

/// Faces of one model with what they are compared by.
#[derive(Clone, Debug, PartialEq)]
pub struct FaceVectors {
    pub faces: Vec<Face>,
    /// Numbers per face.
    pub dimensions: u32,
    /// `dimensions` numbers for each of `faces` in the same order, as float32, little endian.
    pub values: Vec<u8>,
    /// Pass it on to get the next ones. `None` at the end.
    pub next_after: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FaceProgress {
    pub scanned: u32,
    pub total: u32,
}

/// What a person decides about one face. For the grouping see `Session::group_faces`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FaceChange {
    Assign {
        person_id: String,
    },
    /// Remembers that the face is not this person. Takes it out only if it is with them, a
    /// face in another group stays there.
    Reject {
        person_id: String,
    },
    /// Undoes `Reject`, but does not put the face back.
    AllowAgain {
        person_id: String,
    },
    Unassign,
    SetBad {
        is_bad: bool,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FaceEdit {
    pub face: FaceRef,
    pub change: FaceChange,
}

/// Faces the grouping on this device puts together.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FaceGrouping {
    /// `None` for a new group.
    pub person_id: Option<String>,
    pub faces: Vec<FaceRef>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FaceAction {
    /// The group is this person.
    Existing { person_id: String },
    /// The group is someone new.
    New { name: String },
    /// Nobody the person wants to name.
    Ignore,
}

/// The answer to "Who is this?".
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FaceAnswer {
    pub group_id: String,
    /// These get a group each, which is never the one from the answer. The grouping sorts them.
    pub left_out: Vec<FaceRef>,
    pub action: FaceAction,
}

/// Takes a change back, see `Session::undo_faces`. Only for as long as the app runs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FaceUndo {
    /// Set if faces were left out or removed: the group of the first one.
    pub new_group_id: Option<String>,
    pub steps_json: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AutoShare {
    pub person_id: String,
    pub album_id: String,
    pub enabled: bool,
    pub withdrawn_file_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Setting {
    pub name: String,
    pub value_json: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Comment {
    pub id: String,
    pub album_id: String,
    pub file_id: Option<String>,
    pub author_id: String,
    pub author_email: Option<String>,
    pub is_own: bool,
    pub text: String,
    pub created_at: i64,
    pub edited_at: Option<i64>,
    pub reply_to: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Like {
    pub author_id: String,
    pub author_email: Option<String>,
    pub is_own: bool,
    pub at: i64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct UploadRequest {
    /// The unchanged original. It has to stay readable until the upload is finished.
    pub path: String,
    /// Removes `path` once the server has everything, for exported copies.
    pub delete_when_done: bool,
    pub name: String,
    pub mime: String,
    pub kind: FileKind,
    pub taken_at: i64,
    pub tz_offset_min: Option<i32>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u32>,
    pub camera: Option<Camera>,
    pub location: Option<Location>,
    /// A ThumbHash.
    pub tiny: Option<Vec<u8>>,
    pub thumbnail: Vec<u8>,
    pub preview: Option<Vec<u8>>,
    pub small_video_path: Option<String>,
    pub album_ids: Vec<String>,
    /// The other half of a Live Photo. Queue both halves with `Session::new_id` as their ids.
    pub file_id: Option<String>,
    pub live_partner_id: Option<String>,
    /// The device's name for this photo, so that the backup knows what it already has. If a
    /// photo has several files, all of them start with its name, followed by `#` and the part.
    /// Then `Session::safe_to_remove_local_ids` only names it once all of them are saved.
    pub local_id: Option<String>,
    /// The description, at most 4000 characters. A photo that is already in the library keeps
    /// its own.
    pub caption: Option<String>,
    /// A photo that is already in the library keeps its own, see `Session::set_saved_edit`.
    pub saved_edit: Option<SavedEdit>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Queued {
    Upload {
        file_id: String,
        /// It could contain a location, see `FileInfo`. Shared albums do not get it.
        is_left_out: bool,
    },
    /// The library already contains exactly this file. It was added to the wanted albums.
    AlreadyThere { file_id: String, is_left_out: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UploadState {
    Waiting,
    Running,
    /// Will be tried again with the next run.
    Failed,
    /// Cannot succeed without the user, such as a full storage.
    Blocked,
    /// The original is gone. The app can provide it again with
    /// `Session::replace_upload_source`, everything already sent is kept.
    SourceMissing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LocalFileState {
    /// Confirmed by the server and readable here. Whether the copy on this device can be
    /// removed is what `Session::safe_to_remove_local_ids` says.
    Saved,
    /// Still in the queue of uploads.
    Waiting,
    /// Was uploaded once, but is now in the trash, deleted or not readable on this device.
    Gone,
}

/// A photo of this device that the library knows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalFile {
    pub local_id: String,
    pub file_id: String,
    pub state: LocalFileState,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UploadStatus {
    pub file_id: String,
    pub name: String,
    pub local_id: Option<String>,
    pub state: UploadState,
    pub sent_bytes: u64,
    pub total_bytes: u64,
    pub error: Option<String>,
    /// The file waits until then after repeated problems, in milliseconds since 1970.
    pub next_attempt_at: Option<i64>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UploadSummary {
    pub finished: u32,
    pub failed: u32,
    /// Includes those whose original is missing.
    pub blocked: u32,
    pub waiting: u32,
    /// These albums had no room for a photo of this run. The photo counts as finished and does
    /// not try again.
    pub full_album_ids: Vec<String>,
}

/// One request for the operating system to carry out while the app is not running. The
/// file is already encrypted. `headers` contain the session token.
#[derive(Clone, PartialEq, Eq)]
pub struct BackgroundPart {
    pub part_id: String,
    pub file_id: String,
    pub method: String,
    pub url: String,
    pub headers: Vec<Header>,
    pub path: String,
    pub size: u64,
}

#[derive(Clone, PartialEq, Eq)]
pub struct Header {
    pub name: String,
    pub value: String,
}

/// What happens to the trusted contact when the recovery key is replaced.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrustedContactChange {
    /// They get the new key. `Conflict` if the server names someone else or nobody, for
    /// example because another device has changed it.
    Keep {
        /// The person the app has shown, from `Session::account`.
        account_id: String,
    },
    /// The right choice if there is none, too.
    Remove,
    Replace {
        account_id: String,
        wait_days: u32,
    },
}

/// Which words are valid after a new recovery key was sent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecoveryKeyState {
    /// Nothing was open.
    Settled,
    NewIsValid,
    /// The new words were not saved. They must not be kept.
    OldIsValid,
    /// Another device has made its own in the meantime, see `Session::recovery_words`.
    ReplacedElsewhere,
    /// Before the last sign-in, or on another device, it stayed open whether new words were
    /// saved. The person should compare what is written down with `Session::recovery_words`.
    CheckWords,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SyncSummary {
    pub changed: bool,
    /// Objects the server sent that could not be used.
    pub rejected: u32,
    /// Files and albums that cannot be decrypted at the moment.
    pub unreadable: u32,
    /// Only after a new sign-in: the server did not send everything this account had decided
    /// before, such as compared safety codes. Compare them again before sharing.
    pub is_history_missing: bool,
    /// Own albums with a member whose safety code has changed. The others have the current key,
    /// this person gets it only after the new code was accepted.
    pub blocked_album_ids: Vec<String>,
    /// Own albums for which the server names people that the owner never added. Nobody gets a
    /// new key until they are gone, `Session::remove_member` works for them too. Also albums
    /// of which the server only has an older state than this account already knew.
    pub tampered_album_ids: Vec<String>,
    /// Taken out of shared albums, because they could contain a location. They are still in
    /// the library.
    pub left_out_file_ids: Vec<String>,
    /// The server no longer has this many photos and albums, although nobody has deleted them.
    /// They stay visible until they come back or `Session::forget_missing` accepts the loss.
    /// Both are 0 unless it is a large part of the library.
    pub missing_files: u32,
    pub missing_albums: u32,
    /// The same for a small part, but these have already left the library. Those still on this
    /// device are backed up again by the next backup. Reported once.
    pub lost_files: u32,
    pub lost_albums: u32,
    /// Photos and albums this account had deleted for good. The server was rebuilt and has
    /// them again. The photos are no longer in albums that others can see, and the albums are
    /// no longer shared. Reported once.
    pub returned_files: u32,
    pub returned_albums: u32,
    /// Comments and likes for these albums are not sent, because this person has written too
    /// much there or the owner's storage is full. They stay visible on this device, and every
    /// sync tries once more.
    pub unsent_album_ids: Vec<String>,
}

/// Can be shown while a download runs. Called from a background thread.
pub trait Progress: Send + Sync {
    fn on_progress(&self, done_bytes: u64, total_bytes: u64);
}
