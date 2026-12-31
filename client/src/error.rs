/// What the apps can react to. Messages never contain keys, tokens or addresses of files.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ClientError {
    #[error("no connection to the server: {detail}")]
    Network { detail: String },
    #[error("only https addresses are allowed")]
    InsecureUrl,
    #[error("the session has ended, sign in again")]
    Unauthorized,
    /// The session ended in the middle of a change to the account. Sign in again and repeat it.
    #[error("the session has ended, nothing was changed")]
    NotChangedSignedOut,
    #[error("confirm your password first")]
    RecentLoginRequired,
    #[error("not allowed")]
    Forbidden,
    #[error("not found")]
    NotFound,
    #[error("changed on another device in the meantime")]
    Conflict,
    #[error("the storage is full")]
    QuotaExceeded,
    #[error("too many attempts, try again in {retry_after_secs} seconds")]
    RateLimited {
        retry_after_secs: u64,
        /// Everything else can go on. Otherwise the account or the address has to wait.
        is_only_this: bool,
    },
    #[error("the server reported an error: {code}")]
    Server { code: String },
    #[error("the server sent an answer that makes no sense: {detail}")]
    InvalidResponse { detail: String },
    #[error("wrong e-mail address or password")]
    WrongPassword,
    #[error("wrong recovery key")]
    WrongRecoveryKey,
    /// The code from the e-mail is wrong, too old or was tried too often.
    #[error("the code is wrong or no longer valid")]
    WrongCode,
    /// The invitation is wrong, too old or meant for another address.
    #[error("the invitation is not valid for this address")]
    WrongInvite,
    #[error("{field} is not valid")]
    InvalidInput { field: String },
    #[error("wrong key, or the data was modified")]
    Decrypt,
    #[error("written by a newer version of the app")]
    NewerVersion,
    /// The server presents another key for a person this device already knows.
    #[error("the safety code of this person has changed")]
    IdentityChanged { account_id: String },
    /// The safety code has to be compared first.
    #[error("the safety code of this person was not compared yet")]
    NotVerified { account_id: String },
    /// The server names people in this album that the owner never added, or still names one
    /// who was removed. They do not get the new key.
    #[error("the server lists people in this album whom the owner did not add")]
    UnexpectedMembers { album_id: String },
    /// Nothing new may be encrypted for this album until its key is renewed or its state is
    /// clear, see `AlbumInfo::hold`.
    #[error("the album has to wait for a new key")]
    AlbumOnHold { album_id: String },
    /// The album, or all albums of its owner together, have no room for these photos. They stay
    /// in the library. Trying again helps only after others were removed from the album.
    #[error("the album is full")]
    AlbumFull { album_id: String },
    /// The trusted contact already has the recovery key, so rejecting comes too late. Only a
    /// new recovery key helps, see `Session::prepare_new_recovery_key`.
    #[error("the trusted contact already has the recovery key")]
    AlreadyClaimed,
    /// These files are damaged or of a kind this app does not know completely, so they could
    /// still tell a location. They stay private.
    #[error("{count} files could contain a location")]
    LocationNotRemoved { count: u32 },
    #[error("the file changed while it was being uploaded")]
    SourceChanged,
    #[error("the television shows a different number")]
    TvCodeMismatch,
    #[error("the file could not be read or written: {detail}")]
    File { detail: String },
    /// Something with the local database that may pass, such as no space or a device that was
    /// not unlocked since it was started.
    #[error("the local database failed: {detail}")]
    Database { detail: String },
    /// The local database cannot be read anymore. Nothing was deleted. Signing in again replaces
    /// it, and everything the server has comes back.
    #[error("the local database is damaged")]
    DatabaseDamaged,
    /// `Session::set_face_search` was not called, or all face data was deleted on any device.
    #[error("looking for faces is switched off")]
    FaceSearchOff,
    /// After `Session::close` or `Session::sign_out`. The account may still be signed in.
    #[error("this session was closed on this device")]
    Closed,
}

const NOT_REACHED: &str = "connection failed";

pub type Result<T> = std::result::Result<T, ClientError>;

impl ClientError {
    pub(crate) fn invalid(detail: impl Into<String>) -> Self {
        Self::InvalidResponse {
            detail: detail.into(),
        }
    }

    pub(crate) fn input(field: &str) -> Self {
        Self::InvalidInput {
            field: field.to_owned(),
        }
    }

    /// Whether trying the same again later can help.
    pub fn is_temporary(&self) -> bool {
        match self {
            Self::Network { .. } | Self::RateLimited { .. } => true,
            Self::Server { code } => ["internal", "unavailable"].contains(&code.as_str()),
            _ => false,
        }
    }

    /// For changes to the account that the server makes completely or not at all.
    pub(crate) fn of_change(self) -> Self {
        match self {
            Self::Unauthorized => Self::NotChangedSignedOut,
            other => other,
        }
    }

    /// The server was not reached at all, so it cannot have done anything.
    pub(crate) fn is_offline(&self) -> bool {
        matches!(self, Self::Network { detail } if detail == NOT_REACHED)
    }
}

impl From<photo_core::Error> for ClientError {
    fn from(error: photo_core::Error) -> Self {
        use photo_core::Error as E;
        match error {
            E::UnsupportedVersion => Self::NewerVersion,
            E::KdfParams => Self::invalid("password parameters"),
            E::EmptyPassword => Self::input("password"),
            E::RecoveryKey => Self::WrongRecoveryKey,
            E::Io(error) => error.into(),
            _ => Self::Decrypt,
        }
    }
}

impl From<std::io::Error> for ClientError {
    fn from(error: std::io::Error) -> Self {
        // `kind` leaves out the path.
        Self::File {
            detail: error.kind().to_string(),
        }
    }
}

impl From<rusqlite::Error> for ClientError {
    fn from(error: rusqlite::Error) -> Self {
        use rusqlite::ErrorCode::{DatabaseCorrupt, NotADatabase};
        let detail = match error {
            rusqlite::Error::SqliteFailure(code, _)
                if matches!(code.code, NotADatabase | DatabaseCorrupt) =>
            {
                return Self::DatabaseDamaged;
            }
            rusqlite::Error::SqliteFailure(code, _) => format!("{:?}", code.code),
            other => other.to_string(),
        };
        Self::Database { detail }
    }
}

impl From<reqwest::Error> for ClientError {
    fn from(error: reqwest::Error) -> Self {
        let detail = if error.is_connect() {
            NOT_REACHED
        } else if error.is_timeout() {
            "timeout"
        } else {
            "connection interrupted"
        };
        Self::Network {
            detail: detail.to_owned(),
        }
    }
}

impl From<tokio::task::JoinError> for ClientError {
    fn from(_: tokio::task::JoinError) -> Self {
        Self::File {
            detail: "background work stopped".to_owned(),
        }
    }
}
