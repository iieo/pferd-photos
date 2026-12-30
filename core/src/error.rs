/// Deliberately coarse: messages never contain key material or say which byte was wrong.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Error {
    #[error("wrong key, or the data was modified")]
    Decrypt,
    #[error("the data is malformed")]
    Malformed,
    #[error("the data was written by a newer version")]
    UnsupportedVersion,
    #[error("the password parameters are outside the allowed range")]
    KdfParams,
    #[error("the password is empty")]
    EmptyPassword,
    #[error("the recovery key is not valid")]
    RecoveryKey,
    #[error("the signature is not valid")]
    Signature,
    #[error("the operation is not valid in this state")]
    State,
    #[error("no secure randomness is available")]
    Random,
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
