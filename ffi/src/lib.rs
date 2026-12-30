//! `photo-client` for Swift and Kotlin. Nothing happens here but passing on: every method is
//! described and tested in `client/`.

uniffi::setup_scaffolding!();

mod connection;
mod media;
mod runtime;
mod session;
mod types;

pub use connection::{NewRegistration, PendingPasskey, PendingSso, PhotoServer, SignIn, SsoSignIn};
pub use media::{PhotoReader, PhotoTimeline};
pub use runtime::ProgressListener;
pub use session::PhotoSession;
