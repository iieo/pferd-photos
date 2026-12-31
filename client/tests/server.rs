//! Against the real server, see `run-with-server.sh`.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicU32, Ordering},
    time::Duration,
};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use photo_client::*;
use photo_core::{App, ChunkSize, Context, Key, LinkSecret, PublicIdentity, Purpose};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tempfile::TempDir;

const PASSWORD: &str = "correct horse battery";

struct Device {
    session: Session,
    config: ClientConfig,
    directory: TempDir,
}

impl std::ops::Deref for Device {
    type Target = Session;

    fn deref(&self) -> &Session {
        &self.session
    }
}

impl Device {
    fn write(&self, name: &str, content: &[u8]) -> PathBuf {
        let path = self.directory.path().join(name);
        std::fs::write(&path, content).unwrap();
        path
    }

    async fn upload(&self, name: &str, content: &[u8], albums: &[&str]) -> String {
        let path = self.write(name, content);
        let queued = self.queue_upload(request(&path, albums)).await.unwrap();
        let Queued::Upload { file_id, .. } = queued else {
            panic!("already there")
        };
        let summary = self.run_uploads(None).await.unwrap();
        assert_eq!(
            (summary.failed, summary.blocked),
            (0, 0),
            "{:?}",
            self.uploads()
        );
        file_id
    }

    fn library(&self) -> Vec<TimelineItem> {
        self.timeline(&TimelineScope::Library)
            .unwrap()
            .items(0, 1000)
    }

    fn album_files(&self, album: &str) -> Vec<TimelineItem> {
        let scope = TimelineScope::Album {
            album_id: album.to_owned(),
        };
        self.timeline(&scope).unwrap().items(0, 1000)
    }
}

fn url() -> String {
    std::env::var("PHOTOS_TEST_URL").expect("start run-with-server.sh")
}

fn configuration() -> (TempDir, ClientConfig) {
    let directory = tempfile::tempdir().unwrap();
    let path = |name: &str| directory.path().join(name).to_str().unwrap().to_owned();
    let config = ClientConfig {
        server_url: url(),
        data_dir: path("data"),
        cache_dir: path("cache"),
        device_name: "Test".to_owned(),
        app_version: "1.0".to_owned(),
        allow_http: true,
    };
    (directory, config)
}

fn new_email() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    format!("person-{}-{n}@example.org", std::process::id())
}

async fn code_from_log(email: &str) -> String {
    let path = std::env::var("PHOTOS_TEST_LOG").unwrap();
    for _ in 0..50 {
        let log = std::fs::read_to_string(&path).unwrap();
        if let Some(at) = log.rfind(email) {
            let digits = log[at + email.len()..]
                .split(|c: char| !c.is_ascii_digit())
                .find(|part| part.len() == 6);
            if let Some(code) = digits {
                return code.to_owned();
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("no code for {email}")
}

async fn register() -> (Device, String) {
    let (directory, config) = configuration();
    let connection = Connection::new(&config).unwrap();
    let email = new_email();
    connection
        .request_email_code(&email, CodePurpose::Register)
        .await
        .unwrap();
    let proof = RegistrationProof::EmailCode {
        code: code_from_log(&email).await,
    };
    let new = connection
        .register(&email, proof, None, PASSWORD.to_owned())
        .await
        .unwrap();
    let device = Device {
        session: new.session,
        config,
        directory,
    };
    (device, new.recovery_words.to_string())
}

#[tokio::test]
#[ignore = "needs a server"]
async fn a_wrong_code_is_named() {
    let (_directory, config) = configuration();
    let connection = Connection::new(&config).unwrap();
    let email = new_email();
    let purpose = CodePurpose::Register;
    connection
        .request_email_code(&email, purpose)
        .await
        .unwrap();
    let right = code_from_log(&email).await;
    let wrong = if right == "000000" {
        "000001"
    } else {
        "000000"
    };
    let register = async |code: &str| {
        let proof = RegistrationProof::EmailCode {
            code: code.to_owned(),
        };
        let password = PASSWORD.to_owned();
        connection.register(&email, proof, None, password).await
    };
    assert_eq!(register(wrong).await.err(), Some(ClientError::WrongCode));
    assert!(register(&right).await.is_ok());
}

/// Runs alone, against a server that takes only invited people.
#[tokio::test]
#[ignore = "needs a server"]
async fn only_with_an_invitation() {
    let (_directory, config) = configuration();
    let connection = Connection::new(&config).unwrap();
    let email = std::env::var("PHOTOS_TEST_INVITED").unwrap();
    let invite = std::env::var("PHOTOS_TEST_INVITE").unwrap();
    let purpose = CodePurpose::Register;
    connection
        .request_email_code(&email, purpose)
        .await
        .unwrap();
    let code = code_from_log(&email).await;
    let register = async |invite: Option<&str>| {
        let proof = RegistrationProof::EmailCode { code: code.clone() };
        let password = PASSWORD.to_owned();
        connection.register(&email, proof, invite, password).await
    };
    for wrong in [None, Some("wrong")] {
        let result = register(wrong).await;
        assert_eq!(result.err(), Some(ClientError::WrongInvite));
    }
    assert!(register(Some(&invite)).await.is_ok());
}

async fn sign_in(email: &str, password: &str) -> Result<Device> {
    let (directory, config) = configuration();
    let connection = Connection::new(&config)?;
    match connection.login(email, password.to_owned()).await? {
        LoginOutcome::SignedIn(session) => {
            session.sync().await?;
            Ok(Device {
                session: *session,
                config,
                directory,
            })
        }
        LoginOutcome::PasskeyNeeded(_) => panic!("no passkey expected"),
    }
}

/// A JPEG with a GPS directory whose latitude is `LATITUDE`.
fn photo(seed: &str) -> Vec<u8> {
    let entry = |tag: u16, kind: u16, count: u32, value: u32| {
        [
            tag.to_be_bytes().as_slice(),
            &kind.to_be_bytes(),
            &count.to_be_bytes(),
            &value.to_be_bytes(),
        ]
        .concat()
    };
    let exif = [
        b"Exif\0\0MM\0*\0\0\0\x08".as_slice(),
        &[0, 1],
        &entry(0x8825, 4, 1, 26),
        &[0; 4],
        &[0, 1],
        &entry(2, 5, 3, 44),
        &[0; 4],
        LATITUDE,
    ]
    .concat();
    let length = u16::try_from(exif.len() + 2).unwrap().to_be_bytes();
    let pixels = seed.as_bytes();
    [
        b"\xFF\xD8\xFF\xE1".as_slice(),
        &length,
        &exif,
        b"\xFF\xDA\0\x02",
        pixels,
        b"\xFF\xD9",
    ]
    .concat()
}

/// A film without tracks, but larger than one chunk.
fn small_video() -> Vec<u8> {
    let part = |kind: &[u8; 4], body: &[u8]| {
        let length = u32::try_from(body.len() + 8).unwrap().to_be_bytes();
        [length.as_slice(), kind, body].concat()
    };
    [
        part(b"ftyp", b"mp42\0\0\0\0"),
        part(b"free", &vec![0; 700_000]),
        part(b"moov", &part(b"mvhd", &[1; 100])),
    ]
    .concat()
}

/// What a guest's browser sends.
fn plain_photo(seed: &str) -> Vec<u8> {
    [b"\xFF\xD8\xFF\xDA\0\x02", seed.as_bytes(), b"\xFF\xD9"].concat()
}

const LATITUDE: &[u8; 24] = b"LATITUDE_IS_SECRET_12345";

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

fn request(path: &Path, albums: &[&str]) -> UploadRequest {
    let name = path.file_name().unwrap().to_str().unwrap();
    UploadRequest {
        path: path.to_str().unwrap().to_owned(),
        delete_when_done: false,
        name: name.to_owned(),
        mime: "image/jpeg".to_owned(),
        kind: FileKind::Photo,
        taken_at: 1_760_000_000_000,
        tz_offset_min: Some(120),
        width: 40,
        height: 30,
        duration_ms: None,
        camera: None,
        location: Some(Location {
            lat: 48.1,
            lon: 11.5,
            alt: None,
            place: Some("München".to_owned()),
        }),
        tiny: Some(vec![1, 2, 3]),
        thumbnail: photo("thumbnail"),
        preview: Some(photo("preview")),
        small_video_path: None,
        album_ids: albums.iter().map(|id| (*id).to_owned()).collect(),
        file_id: None,
        live_partner_id: None,
        local_id: Some(format!("local-{name}")),
        caption: None,
        saved_edit: None,
    }
}

#[tokio::test]
#[ignore = "needs a server"]
async fn account_from_registration_to_deletion() {
    let (device, words) = register().await;
    let email = device.email();
    assert_eq!(device.recovery_words().await.unwrap().as_str(), words);
    assert_eq!(
        sign_in(&email, "wrong password").await.err(),
        Some(ClientError::WrongPassword)
    );
    let second = sign_in(&email, PASSWORD).await.unwrap();
    let devices = device.devices().await.unwrap();
    assert_eq!(devices.len(), 2);
    assert_eq!(devices.iter().filter(|device| device.is_current).count(), 1);

    // The session survives a restart of the app, and works without the server.
    let secret = second.keychain_secret().unwrap().to_vec();
    let resumed = Session::resume(&second.config, secret).unwrap();
    assert_eq!(resumed.account_id(), device.account_id());
    assert_eq!(resumed.account().await.unwrap().email, email);

    assert_eq!(
        device.confirm("wrong password".to_owned()).await,
        Err(ClientError::WrongPassword)
    );
    assert_eq!(device.confirm(PASSWORD.to_owned()).await, Ok(None));
    let new_password = "a new long password";
    device
        .change_password(new_password.to_owned())
        .await
        .unwrap();
    assert_eq!(resumed.sync().await, Err(ClientError::Unauthorized));
    assert!(sign_in(&email, PASSWORD).await.is_err());
    sign_in(&email, new_password).await.unwrap();

    let (_directory, config) = configuration();
    let connection = Connection::new(&config).unwrap();
    let other_words = register().await.1;
    let wrong = connection
        .recover(&email, other_words, PASSWORD.to_owned())
        .await;
    assert_eq!(wrong.err(), Some(ClientError::WrongRecoveryKey));
    let recovered = connection
        .recover(&email, words, PASSWORD.to_owned())
        .await
        .unwrap();
    assert_eq!(recovered.account_id(), device.account_id());
    assert_eq!(device.sync().await, Err(ClientError::Unauthorized));

    recovered.confirm(PASSWORD.to_owned()).await.unwrap();
    recovered.delete_account().await.unwrap();
    assert!(
        !Path::new(&config.data_dir)
            .join(recovered.account_id())
            .exists()
    );
    assert!(sign_in(&email, PASSWORD).await.is_err());
}

#[tokio::test]
#[ignore = "needs a server"]
async fn a_device_that_was_signed_out_goes_on_after_signing_in_again() {
    let (device, words) = register().await;
    let saved = device.upload("saved.jpg", &photo("saved"), &[]).await;
    let account = device.account_id();
    let email = device.email();
    let waiting = device.write("waiting.jpg", &photo("waiting"));
    let waiting = device.queue_upload(request(&waiting, &[])).await.unwrap();
    assert!(matches!(waiting, Queued::Upload { .. }));
    // The upload has begun on the server, and the system would send this part.
    let parts = device.take_background_parts(1).await.unwrap();
    assert_eq!(parts.len(), 1);

    let other = sign_in(&email, PASSWORD).await.unwrap();
    let current = device.devices().await.unwrap();
    let current = current.iter().find(|session| session.is_current).unwrap();
    other.sign_out_device(&current.id).await.unwrap();
    assert_eq!(device.sync().await, Err(ClientError::Unauthorized));
    device.close().await.unwrap();

    let connection = Connection::new(&device.config).unwrap();
    let wrong = connection.login(&email, "not my password".to_owned()).await;
    assert_eq!(wrong.err(), Some(ClientError::WrongPassword));
    let outcome = connection.login(&email, PASSWORD.to_owned()).await.unwrap();
    let LoginOutcome::SignedIn(again) = outcome else {
        panic!()
    };
    assert!(again.kept_local_data());
    assert!(again.file(&saved).is_ok(), "visible before the first sync");
    let summary = again.sync().await.unwrap();
    assert!(!summary.is_history_missing);
    assert_eq!((summary.missing_files, summary.lost_files), (0, 0));
    assert_eq!(again.run_uploads(None).await.unwrap().finished, 1);
    again.sync().await.unwrap();
    other.sync().await.unwrap();
    assert_eq!(other.library().len(), 2);

    // The words also lead back to the same data.
    again.close().await.unwrap();
    let recovered = connection
        .recover(&email, words, PASSWORD.to_owned())
        .await
        .unwrap();
    assert!(recovered.kept_local_data());
    assert_eq!(recovered.account_id(), account);
    recovered.sync().await.unwrap();
    assert_eq!(recovered.known_local_ids().unwrap().len(), 2);
}

#[tokio::test]
#[ignore = "needs a server"]
async fn photos_arrive_on_a_second_device_without_changes() {
    let (device, _) = register().await;
    let original = photo("first");
    let id = device.upload("IMG_1.JPG", &original, &[]).await;
    assert_eq!(device.library().len(), 1);
    assert_eq!(device.known_local_ids().unwrap(), ["local-IMG_1.JPG"]);
    assert_eq!(device.safe_to_remove_local_ids().unwrap().len(), 1);
    assert!(device.uploads().unwrap().is_empty());

    let again = request(&device.write("copy.jpg", &original), &[]);
    assert_eq!(
        device.queue_upload(again).await.unwrap(),
        Queued::AlreadyThere {
            file_id: id.clone(),
            is_left_out: false,
        }
    );

    let second = sign_in(&device.email(), PASSWORD).await.unwrap();
    let file = second.file(&id).unwrap();
    assert_eq!((file.name.as_str(), file.width), ("IMG_1.JPG", 40));
    assert_eq!(file.location.unwrap().place.unwrap(), "München");
    assert_eq!(second.locations().unwrap().len(), 1);

    let target = second.directory.path().join("export.jpg");
    let target_text = target.to_str().unwrap();
    second
        .download_original(&id, target_text, false, None)
        .await
        .unwrap();
    let exported = std::fs::read(&target).unwrap();
    assert!(!contains(&exported, LATITUDE) && contains(&exported, b"first"));
    second
        .download_original(&id, target_text, true, None)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&target).unwrap(), original);

    for kind in [MediaKind::Thumbnail, MediaKind::Preview] {
        let picture = second.picture(&id, kind).await.unwrap();
        assert!(!contains(&picture, LATITUDE) && picture.starts_with(b"\xFF\xD8"));
        assert!(second.is_picture_cached(&id, kind).unwrap());
        assert_eq!(second.picture(&id, kind).await.unwrap(), picture);
    }
    second.set_cache_limit(0).unwrap();
    assert!(!second.is_picture_cached(&id, MediaKind::Preview).unwrap());

    // Both change the same photo. The later write is applied on top of the earlier one.
    let caption = |text: &str| FileEdit {
        caption: Some(text.to_owned()),
        ..FileEdit::default()
    };
    device
        .edit_files(std::slice::from_ref(&id), caption("Am See"))
        .await
        .unwrap();
    let edit = FileEdit {
        name: Some("See.jpg".to_owned()),
        location: Some(LocationEdit::Remove),
        ..FileEdit::default()
    };
    second
        .edit_files(std::slice::from_ref(&id), edit)
        .await
        .unwrap();
    device.sync().await.unwrap();
    let file = device.file(&id).unwrap();
    assert_eq!(file.name, "See.jpg");
    assert_eq!(file.caption.as_deref(), Some("Am See"));
    assert_eq!(file.location, None);

    let small = device.write("small.mp4", &small_video());
    device
        .add_small_video(&id, small.to_str().unwrap())
        .await
        .unwrap();
    assert_eq!(device.run_uploads(None).await.unwrap().finished, 1);
    assert!(!small.exists());
    second.sync().await.unwrap();
    let video = second.open_media(&id, MediaKind::SmallVideo).await.unwrap();
    assert_eq!(video.read(0, 1 << 20).await.unwrap(), small_video());

    device.trash(std::slice::from_ref(&id)).await.unwrap();
    assert!(device.library().is_empty());
    second.sync().await.unwrap();
    assert!(second.library().is_empty());
    assert_eq!(second.timeline(&TimelineScope::Trash).unwrap().count(), 1);
    assert!(
        second
            .restore_from_trash(std::slice::from_ref(&id))
            .await
            .unwrap()
            .is_empty()
    );
    second.trash(std::slice::from_ref(&id)).await.unwrap();
    second.empty_trash().await.unwrap();
    device.sync().await.unwrap();
    assert_eq!(device.timeline(&TimelineScope::Trash).unwrap().count(), 0);
    assert_eq!(device.file(&id), Err(ClientError::NotFound));
}

#[tokio::test]
#[ignore = "needs a server"]
async fn large_uploads_continue_and_play_from_any_position() {
    let (device, _) = register().await;
    let content: Vec<u8> = (0..21_000_000_u32)
        .map(|i| (i.wrapping_mul(2_654_435_761) >> 24) as u8)
        .collect();
    let path = device.write("clip.bin", &content);
    let mut request = request(&path, &[]);
    request.delete_when_done = true;
    let queued = device.queue_upload(request).await.unwrap();
    let Queued::Upload { file_id: id, .. } = queued else {
        panic!()
    };

    // The system sends one part, the app is stopped, and the rest goes the normal way.
    let parts = device.take_background_parts(9 << 20).await.unwrap();
    assert!(parts.len() >= 3);
    let again = device.take_background_parts(1).await.unwrap();
    assert_eq!(again.len(), 1);
    assert!(parts.iter().all(|part| part.part_id != again[0].part_id));
    let http = reqwest_client();
    for (index, part) in parts.iter().chain(&again).enumerate() {
        let body = std::fs::read(&part.path).unwrap();
        assert_eq!(body.len() as u64, part.size);
        let mut send = http.put(&part.url).body(body);
        for header in &part.headers {
            send = send.header(&header.name, &header.value);
        }
        // One of them got lost.
        let is_sent = index != 1;
        if is_sent {
            assert!(send.send().await.unwrap().status().is_success());
        }
        if index == 0 {
            continue;
        }
        device
            .report_background_part(&part.part_id, is_sent)
            .unwrap();
        assert!(!Path::new(&part.path).exists());
    }
    let config = device.config.clone();
    let secret = device.keychain_secret().unwrap().to_vec();
    let resumed = Session::resume(&config, secret).unwrap();
    let status = &resumed.uploads().unwrap()[0];
    assert!(status.sent_bytes > 8 << 20 && status.sent_bytes < status.total_bytes);
    resumed.recall_background_parts().unwrap();
    let summary = resumed.run_uploads(None).await.unwrap();
    assert_eq!(
        (summary.finished, summary.waiting),
        (1, 0),
        "{:?}",
        resumed.uploads()
    );
    assert!(!path.exists());

    let video = resumed.open_media(&id, MediaKind::Original).await.unwrap();
    assert_eq!(video.size(), content.len() as u64);
    for (offset, length) in [
        (0, 2),
        (20_999_990, 100),
        (262_140, 10),
        (5_000_000, 3_000_000),
        (5_000_001, 1),
        (21_000_000, 5),
    ] {
        let end = (offset + length).min(content.len());
        let bytes = video.read(offset as u64, length as u64).await.unwrap();
        assert!(bytes == content[offset.min(end)..end], "{offset}");
    }
}

fn reqwest_client() -> reqwest::Client {
    let config = rustls::ClientConfig::builder_with_provider(std::sync::Arc::new(
        #[allow(deprecated)]
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(rustls::RootCertStore::empty())
    .with_no_client_auth();
    reqwest::Client::builder()
        .tls_backend_preconfigured(config)
        .build()
        .unwrap()
}

#[tokio::test]
#[ignore = "needs a server"]
async fn sharing_an_album_and_taking_it_back() {
    let (anna, _) = register().await;
    let (ben, _) = register().await;
    let (cora, _) = register().await;
    let album = anna.create_album("Sommer").await.unwrap();
    let first = anna.upload("a.jpg", &photo("a"), &[&album]).await;

    let to_ben = anna.find_contact(&ben.email()).await.unwrap();
    let to_cora = anna.find_contact(&cora.email()).await.unwrap();
    assert_eq!(to_ben.trust, Trust::Unverified);
    for (contact, role) in [
        (&to_ben, AlbumRole::Contributor),
        (&to_cora, AlbumRole::Viewer),
    ] {
        anna.invite(&album, &contact.account_id, role, false)
            .await
            .unwrap();
    }
    assert_eq!(anna.album(&album).unwrap().members.len(), 2);

    for guest in [&ben, &cora] {
        guest.sync().await.unwrap();
        let shared = guest.album(&album).unwrap();
        assert_eq!((shared.name.as_str(), shared.count), ("Sommer", 1));
        let file = guest.file(&first).unwrap();
        assert_eq!((file.location, file.is_own), (None, false));
        assert!(guest.library().is_empty());
        let picture = guest.picture(&first, MediaKind::Thumbnail).await.unwrap();
        assert!(contains(&picture, b"thumbnail"));
        // Not even the owner's sealed copy is of use to them.
        let target = guest.directory.path().join("x.jpg");
        guest
            .download_original(&first, target.to_str().unwrap(), true, None)
            .await
            .unwrap();
        assert!(!contains(&std::fs::read(target).unwrap(), LATITUDE));
    }

    // Both sides compute the same safety code.
    let to_anna = ben.contact(&anna.account_id()).unwrap();
    assert_eq!(to_anna.safety_code, to_ben.safety_code);
    assert!(ben.verify_contact(&to_anna.account_id, "1234").is_err());
    ben.verify_contact(&to_anna.account_id, &to_anna.safety_code)
        .unwrap();
    assert_eq!(
        ben.contact(&to_anna.account_id).unwrap().trust,
        Trust::Verified
    );

    let from_ben = ben.upload("b.jpg", &photo("b"), &[&album]).await;
    let refused = cora
        .add_to_album(&album, std::slice::from_ref(&first), false)
        .await;
    assert_eq!(refused, Err(ClientError::Forbidden));
    let comment = ben
        .add_comment(&album, Some(&first), "Schön!", None)
        .unwrap();
    ben.set_like(&album, &first, true).unwrap();
    ben.sync().await.unwrap();
    anna.sync().await.unwrap();
    assert_eq!(anna.album_files(&album).len(), 2);
    let comments = anna.comments(&album, Some(&first)).unwrap();
    assert_eq!(comments[0].text, "Schön!");
    assert_eq!(
        comments[0].author_email.as_deref(),
        Some(ben.email().as_str())
    );
    assert_eq!(anna.likes(&album, &first).unwrap().len(), 1);
    assert!(anna.edit_comment(&album, &comment, "Hässlich!").is_err());

    // A link has to keep working after the key was renewed.
    let link = anna
        .create_link(
            &album,
            NewLink {
                label: "Für Oma".to_owned(),
                password: Some("geheim".to_owned()),
                expires_at: None,
                allow_upload: true,
                upload_limit: Some(3),
            },
            false,
        )
        .await
        .unwrap();
    let before = Visitor::open(&link).await;

    let key_of = |device: &Device| device.album(&album).unwrap().owner_id;
    assert_eq!(key_of(&ben), anna.account_id());
    anna.remove_member(&album, &cora.account_id(), false)
        .await
        .unwrap();
    cora.sync().await.unwrap();
    assert_eq!(cora.album(&album), Err(ClientError::NotFound));
    assert_eq!(cora.file(&first), Err(ClientError::NotFound));

    // Ben does not know about the new key yet. The upload has to notice.
    let late = ben.upload("late.jpg", &photo("late"), &[&album]).await;
    anna.sync().await.unwrap();
    ben.sync().await.unwrap();
    for device in [&anna, &ben] {
        let files = device.album_files(&album);
        assert_eq!(files.len(), 3);
        for file in &files {
            device
                .picture(&file.id, MediaKind::Thumbnail)
                .await
                .unwrap();
        }
        assert_eq!(device.comments(&album, Some(&first)).unwrap().len(), 1);
    }
    let after = Visitor::open(&link).await;
    assert!(before.album_key.expose() != after.album_key.expose());
    assert_eq!(after.files().await.len(), 3);
    let mut links = anna.links().await.unwrap();
    let shown = links.pop().unwrap();
    assert!(links.is_empty());
    assert_eq!(
        (shown.url, shown.password),
        (link.url.clone(), link.password.clone())
    );
    assert_eq!((shown.label.as_str(), shown.views), ("Für Oma", 2));

    // Leaving takes one's own photos along, and is also followed by a new key.
    ben.leave_album(&album).await.unwrap();
    assert_eq!(ben.album(&album), Err(ClientError::NotFound));
    assert!(ben.file(&from_ben).is_ok() && ben.file(&late).is_ok());
    anna.sync().await.unwrap();
    assert_eq!(anna.album_files(&album).len(), 1);
    let last = Visitor::open(&link).await;
    assert!(last.album_key.expose() != after.album_key.expose());

    let guest_file = last.send("guest").await;
    let inbox = anna.inbox().await.unwrap();
    assert_eq!((inbox.len(), inbox[0].name.as_str()), (1, "_guest.jpg"));
    let reader = anna
        .open_inbox_media(&guest_file, MediaKind::Original)
        .await
        .unwrap();
    assert!(contains(&reader.read(0, 1000).await.unwrap(), b"guest"));
    let accepted = anna.accept_inbox_file(&guest_file).await.unwrap();
    assert_eq!(
        anna.file(&accepted).unwrap().album_ids,
        std::slice::from_ref(&album)
    );
    assert!(anna.inbox().await.unwrap().is_empty());
    let duplicate = last.send("guest").await;
    assert_eq!(anna.accept_inbox_file(&duplicate).await.unwrap(), accepted);
    let unwanted = last.send("unwanted").await;
    anna.reject_inbox_file(&unwanted).await.unwrap();
    assert!(anna.inbox().await.unwrap().is_empty());

    anna.delete_link(&link.id).await.unwrap();
    assert!(anna.links().await.unwrap().is_empty());
    anna.delete_album(&album).await.unwrap();
    assert!(anna.albums().unwrap().is_empty());
    assert_eq!(anna.library().len(), 2);
}

/// A browser with a link, written with nothing but `photo-core`.
struct Visitor {
    link_id: String,
    token: String,
    album_id: Vec<u8>,
    album_key: Key,
    owner: PublicIdentity,
}

fn hex_id(id: &str) -> Vec<u8> {
    hex::decode(id).unwrap()
}

fn binary(value: &Value) -> Vec<u8> {
    B64.decode(value.as_str().unwrap()).unwrap()
}

impl Visitor {
    async fn open(link: &SharedLink) -> Self {
        let (address, secret) = link.url.split_once('#').unwrap();
        assert_eq!(address, format!("{}/s/{}", url(), link.id));
        let secret = LinkSecret::from_slice(&B64.decode(secret).unwrap()).unwrap();
        let http = reqwest_client();
        let base = format!("{}/v1/public/links/{}", url(), link.id);
        let info: Value = http.get(&base).send().await.unwrap().json().await.unwrap();
        let password = &info["password"];
        let keys = secret
            .unlock_with_password(
                link.password.as_deref().unwrap(),
                &binary(&password["salt"]).try_into().unwrap(),
                photo_core::KdfParams::new(
                    password["memory_kib"].as_u64().unwrap() as u32,
                    password["iterations"].as_u64().unwrap() as u32,
                )
                .unwrap(),
            )
            .unwrap();
        let body = json!({"access_key": B64.encode(keys.access.expose())});
        let answer = http.post(format!("{base}/open")).json(&body).send().await;
        let answer: Value = answer
            .unwrap()
            .error_for_status()
            .unwrap()
            .json()
            .await
            .unwrap();
        let sealed = binary(&answer["sealed_album_key"]);
        Self {
            link_id: link.id.clone(),
            token: answer["token"].as_str().unwrap().to_owned(),
            album_id: hex_id(answer["album_id"].as_str().unwrap()),
            album_key: keys.open_album_key(&hex_id(&link.id), &sealed).unwrap(),
            owner: PublicIdentity::from_bytes(&binary(&answer["owner_public_identity"])).unwrap(),
        }
    }

    async fn call(&self, method: reqwest::Method, path: &str, body: Value) -> Value {
        let request = reqwest_client()
            .request(method, format!("{}{path}", url()))
            .bearer_auth(&self.token);
        let request = if body.is_null() {
            request
        } else {
            request.json(&body)
        };
        let answer = request.send().await.unwrap().error_for_status().unwrap();
        serde_json::from_slice(&answer.bytes().await.unwrap()).unwrap_or_default()
    }

    /// Decrypted metadata of all files, which proves that every key fits.
    async fn files(&self) -> Vec<Value> {
        let page = self
            .call(reqwest::Method::GET, "/v1/public/album", Value::Null)
            .await;
        page["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| {
                let id = hex_id(entry["file_id"].as_str().unwrap());
                let key = photo_core::open_key(
                    &self.album_key,
                    Purpose::FileKeyInAlbum,
                    &Context::new([self.album_id.as_slice(), &id]),
                    &binary(&entry["sealed_file_key"]),
                )
                .unwrap();
                let plain = photo_core::open(
                    &key,
                    Purpose::Metadata,
                    &Context::new([b"file".as_slice(), &id]),
                    &binary(&entry["sealed_metadata"]),
                )
                .unwrap();
                assert!(
                    !contains(&plain, b"\"location\"") && !contains(&plain, "München".as_bytes())
                );
                serde_json::from_slice(&plain).unwrap()
            })
            .collect()
    }

    async fn send(&self, seed: &str) -> String {
        let content = plain_photo(seed);
        let id = Key::generate().unwrap().expose()[..16].to_vec();
        let key = Key::generate().unwrap();
        let link = hex_id(&self.link_id);
        let kind = photo_core::Kind::Original;
        let stored =
            photo_core::encrypt(&key, App::Photos, kind, ChunkSize::LARGE, &content).unwrap();
        let post = reqwest::Method::POST;
        let upload = self
            .call(
                post.clone(),
                "/v1/public/uploads",
                json!({"size": stored.len()}),
            )
            .await["upload_id"]
            .as_str()
            .unwrap()
            .to_owned();
        reqwest_client()
            .put(format!("{}/v1/public/uploads/{upload}/parts/0", url()))
            .bearer_auth(&self.token)
            .header("X-Content-SHA256", hex::encode(Sha256::digest(&stored)))
            .body(stored)
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap();
        let path = format!("/v1/public/uploads/{upload}/complete");
        self.call(post.clone(), &path, Value::Null).await;
        let metadata = json!({
            "v": 1, "name": format!("../{seed}.jpg"), "mime": "image/jpeg", "media": "photo",
            "taken_at": 1, "width": 1, "height": 1, "blobs": {"original": content.len()},
        });
        let context = Context::new([b"guest-file".as_slice(), &link, &id]);
        let sealed = photo_core::seal(
            &key,
            Purpose::Metadata,
            &context,
            metadata.to_string().as_bytes(),
        );
        let body = json!({
            "id": hex::encode(&id),
            "guest_key": B64.encode(self.owner.seal_guest_key(&link, &key).unwrap()),
            "sealed_metadata": B64.encode(sealed.unwrap()),
            "blobs": [{"kind": "original", "upload_id": upload}],
        });
        self.call(post, "/v1/public/inbox", body).await;
        hex::encode(id)
    }
}

#[tokio::test]
#[ignore = "needs a server"]
async fn two_devices_agree_after_working_offline() {
    let (phone, _) = register().await;
    let mut files = Vec::new();
    for name in ["1", "2", "3", "4"] {
        files.push(
            phone
                .upload(&format!("{name}.jpg"), &photo(name), &[])
                .await,
        );
    }
    let tablet = sign_in(&phone.email(), PASSWORD).await.unwrap();

    phone.set_favorite(&files[..2], true).unwrap();
    phone.set_archived(&files[3..], true).unwrap();
    let stack = phone
        .create_stack(&files[1..3], &files[2], StackSource::Similar)
        .unwrap();
    let face = |x: f64| DetectedFace {
        area: FaceBox {
            x,
            y: 0.1,
            width: 0.2,
            height: 0.2,
        },
        score: 0.9,
        embedding: vec![0.5, -0.25],
    };
    for device in [&phone, &tablet] {
        device.set_face_search(true).unwrap();
        device
            .save_faces(&files[0], "model-1", &[face(0.1), face(0.5)])
            .unwrap();
    }
    let faces = tablet.faces_in_file(&files[0]).unwrap();
    assert_eq!(faces, phone.faces_in_file(&files[0]).unwrap());
    let vectors = tablet.face_vectors("model-1", None, 100).unwrap();
    assert_eq!((&vectors.faces, vectors.dimensions), (&faces, 2));
    let face_ref = |index: usize| FaceRef {
        file_id: files[0].clone(),
        face_id: faces[index].id.clone(),
    };
    let anna = phone.create_person(Some("Anna")).unwrap();
    phone
        .change_faces(&[FaceEdit {
            face: face_ref(0),
            change: FaceChange::Assign {
                person_id: anna.clone(),
            },
        }])
        .unwrap();
    let grouping = FaceGrouping {
        person_id: None,
        faces: vec![face_ref(1)],
    };
    let guess = phone.group_faces(&[grouping]).unwrap().remove(0).unwrap();
    phone.set_setting("theme", "\"dark\"").unwrap();
    tablet.set_setting("wifi_only", "true").unwrap();
    tablet.set_favorite(&files[2..3], true).unwrap();

    phone.sync().await.unwrap();
    tablet.sync().await.unwrap();
    phone.sync().await.unwrap();
    for device in [&phone, &tablet] {
        let count = |scope| device.timeline(&scope).unwrap().count();
        assert_eq!(count(TimelineScope::Favorites), 3);
        assert_eq!(count(TimelineScope::Archive), 1);
        let shown = device.library();
        assert_eq!(shown.len(), 2);
        let stacked = shown.iter().find(|item| item.stack_count == 2).unwrap();
        assert_eq!(
            (&stacked.id, stacked.stack_id.as_ref()),
            (&files[2], Some(&stack))
        );
        assert_eq!(device.settings().unwrap().len(), 2);
        let people = device.people().unwrap();
        assert_eq!(people.len(), 2);
        assert!(people.iter().all(|person| person.file_count == 1));
    }
    let answer = FaceAnswer {
        group_id: guess.clone(),
        left_out: Vec::new(),
        action: FaceAction::Existing { person_id: anna },
    };
    tablet.answer_faces(&answer).unwrap();
    tablet.dissolve_stack(&stack).unwrap();
    tablet.sync().await.unwrap();
    phone.sync().await.unwrap();
    assert_eq!(phone.people().unwrap().len(), 1);
    assert_eq!(phone.library().len(), 3);
    let scope = TimelineScope::Person { person_id: guess };
    assert_eq!(phone.timeline(&scope).unwrap().count(), 1);
    phone.delete_face_data().unwrap();
    phone.sync().await.unwrap();
    tablet.sync().await.unwrap();
    assert!(tablet.people().unwrap().is_empty());
    assert!(tablet.all_faces().unwrap().is_empty());
    assert!(!tablet.is_face_search_on().unwrap());
}

#[tokio::test]
#[ignore = "needs a server"]
async fn trusted_contact_and_television() {
    let (anna, _) = register().await;
    let (ben, _) = register().await;
    let contact = anna.find_contact(&ben.email()).await.unwrap();
    anna.confirm(PASSWORD.to_owned()).await.unwrap();
    anna.verify_contact(&contact.account_id, &contact.safety_code)
        .unwrap();
    anna.sync().await.unwrap();
    // The decision also counts on a device that signs in later.
    let tablet = sign_in(&anna.email(), PASSWORD).await.unwrap();
    tablet.sync().await.unwrap();
    let known = tablet.contact(&contact.account_id).unwrap();
    assert_eq!(
        (known.trust, known.safety_code),
        (Trust::Verified, contact.safety_code)
    );
    anna.set_trusted_contact(&contact.account_id, 7)
        .await
        .unwrap();
    let accounts = ben.trusted_accounts().await.unwrap();
    assert_eq!(accounts[0].email, anna.email());
    ben.request_trusted_access(&accounts[0].account_id)
        .await
        .unwrap();
    let early = ben.claim_trusted_access(&accounts[0].account_id).await;
    assert_eq!(early.err(), Some(ClientError::Forbidden));
    let info = anna.account().await.unwrap().trusted_contact.unwrap();
    assert!(info.available_at.unwrap() - info.requested_at.unwrap() >= 7 * 86_400_000);
    anna.reject_trusted_contact().await.unwrap();
    let old = anna.recovery_words().await.unwrap().to_string();
    let (cora, _) = register().await;
    let other = anna.find_contact(&cora.email()).await.unwrap();
    anna.verify_contact(&other.account_id, &other.safety_code)
        .unwrap();
    assert_eq!(
        anna.set_trusted_contact(&other.account_id, 7).await,
        Err(ClientError::Conflict)
    );
    let replace = TrustedContactChange::Replace {
        account_id: other.account_id.clone(),
        wait_days: 30,
    };
    let keep = TrustedContactChange::Keep {
        account_id: ben.account_id(),
    };
    for (change, has_ben, has_cora) in [
        (keep, true, false),
        (replace, false, true),
        (TrustedContactChange::Remove, false, false),
    ] {
        let words = anna.prepare_new_recovery_key().unwrap().to_string();
        anna.confirm_new_recovery_key(words.clone(), change)
            .await
            .unwrap();
        for (person, has_access) in [(&ben, has_ben), (&cora, has_cora)] {
            let accounts = person.trusted_accounts().await.unwrap();
            assert_eq!(!accounts.is_empty(), has_access);
        }
        assert_eq!(tablet.recovery_words().await.unwrap().as_str(), words);
    }
    anna.set_trusted_contact(&other.account_id, 7)
        .await
        .unwrap();
    cora.resign_trusted_access(&anna.account_id())
        .await
        .unwrap();
    assert!(cora.trusted_accounts().await.unwrap().is_empty());
    assert_ne!(tablet.recovery_words().await.unwrap().as_str(), old);

    let album = anna.create_album("TV").await.unwrap();
    anna.upload("tv.jpg", &photo("tv"), &[&album]).await;
    let seed = Key::generate().unwrap();
    let screen = photo_core::Identity::ephemeral(&seed).unwrap();
    let http = reqwest_client();
    let body = json!({"public_key": B64.encode(screen.public().to_bytes())});
    let answer: Value = http
        .post(format!("{}/v1/tv", url()))
        .json(&body)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let code = answer["code"].as_str().unwrap();
    let number = screen.public().tv_code();
    let digits = number.replace(' ', "");
    let wrong = format!("{}/tv#{code}.{}", url(), "1".repeat(digits.len()));
    assert_eq!(
        anna.find_television(&wrong).await,
        Err(ClientError::TvCodeMismatch)
    );
    let found = anna
        .find_television(&format!("{}/tv#{code}.{digits}", url()))
        .await
        .unwrap();
    assert_eq!(
        anna.find_television(&code.to_lowercase()).await.unwrap(),
        found
    );
    assert_eq!(found.safety_code, number);
    anna.show_on_television(&found, &album).await.unwrap();
    let session: Value = http
        .get(format!("{}/v1/tv/session", url()))
        .bearer_auth(answer["tv_token"].as_str().unwrap())
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(session["album_id"], album.as_str());
    let sealed = binary(&session["sealed_album_key"]);
    assert!(screen.open_tv_key(&hex_id(&album), &sealed).is_ok());
    anna.stop_television(&found).await.unwrap();
}

#[tokio::test]
#[ignore = "needs a server"]
async fn uploads_continue_after_the_data_folder_has_moved() {
    let (device, _) = register().await;
    let folder = device.directory.path().to_path_buf();
    let content = |seed: u32| -> Vec<u8> {
        (0..12_000_000_u32)
            .map(|i| (i.wrapping_mul(2_654_435_761 + 2 * seed) >> 24) as u8)
            .collect()
    };
    let (inside, outside) = (content(1), content(2));
    std::fs::create_dir_all(folder.join("data/exports")).unwrap();
    device.write("data/exports/inside.bin", &inside);
    let outside_path = device.write("outside.bin", &outside);
    let mut ids = Vec::new();
    for (name, local_id) in [("data/exports/inside.bin", "a"), ("outside.bin", "b")] {
        let mut request = request(&folder.join(name), &[]);
        request.delete_when_done = true;
        request.local_id = Some(local_id.to_owned());
        let Queued::Upload { file_id, .. } = device.queue_upload(request).await.unwrap() else {
            panic!()
        };
        ids.push(file_id);
    }
    let states = |session: &Session| {
        let mut files = session.local_files().unwrap();
        files.sort_by(|a, b| a.local_id.cmp(&b.local_id));
        files
            .into_iter()
            .map(|file| (file.local_id, file.file_id, file.state))
            .collect::<Vec<_>>()
    };
    let state = |n: usize, state| (["a", "b"][n].to_owned(), ids[n].clone(), state);
    assert_eq!(
        states(&device),
        [
            state(0, LocalFileState::Waiting),
            state(1, LocalFileState::Waiting)
        ]
    );

    let mut parts = device.take_background_parts(u64::MAX).await.unwrap();
    let mut last = Vec::new();
    for id in &ids {
        let at = parts.iter().rposition(|part| part.file_id == *id).unwrap();
        last.push(parts.remove(at));
    }
    let http = reqwest_client();
    for part in &parts {
        let mut send = http.put(&part.url).body(std::fs::read(&part.path).unwrap());
        for header in &part.headers {
            send = send.header(&header.name, &header.value);
        }
        assert!(send.send().await.unwrap().status().is_success());
        device.report_background_part(&part.part_id, true).unwrap();
    }
    let secret = device.keychain_secret().unwrap().to_vec();
    let mut config = device.config.clone();
    let Device { session, .. } = device;
    drop(session);

    let moved = folder.with_extension("moved");
    std::fs::create_dir(&moved).unwrap();
    std::fs::rename(folder.join("data"), moved.join("data")).unwrap();
    std::fs::remove_file(&outside_path).unwrap();
    config.data_dir = moved.join("data").to_str().unwrap().to_owned();
    let resumed = Session::resume(&config, secret).unwrap();
    for part in &last {
        resumed
            .report_background_part(&part.part_id, false)
            .unwrap();
    }
    let sent = |session: &Session, id: &str| {
        let uploads = session.uploads().unwrap();
        let upload = uploads.iter().find(|upload| upload.file_id == id);
        upload.map(|upload| (upload.state, upload.sent_bytes))
    };
    let before = sent(&resumed, &ids[1]).unwrap().1;
    assert!(before > 4 << 20);
    let summary = resumed.run_uploads(None).await.unwrap();
    assert_eq!(
        (summary.finished, summary.blocked),
        (1, 1),
        "{:?}",
        resumed.uploads()
    );
    assert!(!moved.join("data/exports/inside.bin").exists());
    assert_eq!(
        sent(&resumed, &ids[1]),
        Some((UploadState::SourceMissing, before))
    );
    assert!(
        resumed
            .take_background_parts(u64::MAX)
            .await
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        states(&resumed),
        [
            state(0, LocalFileState::Saved),
            state(1, LocalFileState::Waiting)
        ]
    );

    let path = moved.join("data/again.bin");
    let text = path.to_str().unwrap();
    std::fs::write(&path, &inside).unwrap();
    assert_eq!(
        resumed.replace_upload_source(&ids[1], text, true).await,
        Err(ClientError::SourceChanged)
    );
    std::fs::write(&path, &outside).unwrap();
    resumed
        .replace_upload_source(&ids[1], text, true)
        .await
        .unwrap();
    assert_eq!(
        sent(&resumed, &ids[1]),
        Some((UploadState::Waiting, before))
    );
    assert_eq!(resumed.run_uploads(None).await.unwrap().finished, 1);
    assert!(!path.exists());
    assert_eq!(states(&resumed)[1], state(1, LocalFileState::Saved));
    for (id, content) in ids.iter().zip([&inside, &outside]) {
        let reader = resumed.open_media(id, MediaKind::Original).await.unwrap();
        let mut seen = Vec::new();
        while (seen.len() as u64) < reader.size() {
            seen.extend(reader.read(seen.len() as u64, 4 << 20).await.unwrap());
        }
        assert!(seen == **content);
    }
    resumed.trash(std::slice::from_ref(&ids[0])).await.unwrap();
    assert_eq!(states(&resumed)[0], state(0, LocalFileState::Gone));
    std::fs::remove_dir_all(&moved).unwrap();
}

/// The WebAssembly module in Node, as the web page uses it.
#[tokio::test]
#[ignore = "needs a server"]
async fn the_web_module_opens_links_and_televisions_and_sends_photos() {
    use std::process::Stdio;

    use tokio::io::{AsyncBufReadExt, BufReader};

    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/visitor.mjs");
    let run = |arguments: Vec<String>| {
        tokio::process::Command::new("node")
            .arg(&script)
            .arg(url())
            .args(arguments)
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap()
    };
    let (anna, _) = register().await;
    let album = anna.create_album("Web").await.unwrap();
    let pixels: String = (0..600_000_u32)
        .map(|i| char::from((i % 101) as u8))
        .collect();
    let large = photo(&pixels);
    anna.upload("large.jpg", &large, &[&album]).await;

    for password in [None, Some("geheim".to_owned())] {
        let link = NewLink {
            label: "Web".to_owned(),
            password: password.clone(),
            expires_at: None,
            allow_upload: true,
            upload_limit: None,
        };
        let link = anna.create_link(&album, link, false).await.unwrap();
        let target = anna.directory.path().join("from-link.jpg");
        let arguments = vec![
            "link".to_owned(),
            link.url,
            password.unwrap_or_default(),
            target.to_str().unwrap().to_owned(),
        ];
        let output = run(arguments).wait_with_output().await.unwrap();
        assert!(output.status.success());
        let seen = std::fs::read(&target).unwrap();
        assert_eq!(seen.len(), large.len());
        assert!(!contains(&seen, LATITUDE) && seen[200..] == large[200..]);

        let inbox = anna.inbox().await.unwrap();
        assert_eq!((inbox.len(), inbox[0].name.as_str()), (1, "gast.jpg"));
        let id = anna.accept_inbox_file(&inbox[0].id).await.unwrap();
        let reader = anna.open_media(&id, MediaKind::Original).await.unwrap();
        let sent = reader.read(0, 1 << 20).await.unwrap();
        assert_eq!(sent.len(), 700_000);
        assert!(!contains(&sent, LATITUDE) && sent[699_000] == 7);
        let small = anna.picture(&id, MediaKind::Thumbnail).await.unwrap();
        assert!(!contains(&small, LATITUDE) && small.starts_with(b"\xFF\xD8"));
        anna.trash(&[id]).await.unwrap();
    }

    let mut screen = run(vec!["tv".to_owned()]);
    let mut lines = BufReader::new(screen.stdout.take().unwrap()).lines();
    let code = lines.next_line().await.unwrap().unwrap();
    let found = anna.find_television(&code).await.unwrap();
    anna.show_on_television(&found, &album).await.unwrap();
    assert_eq!(lines.next_line().await.unwrap().unwrap(), "Web 1");
    assert!(screen.wait().await.unwrap().success());
}

/// In the database of the test server, for what would take days or a hundred thousand photos.
fn sql(statement: &str) {
    let container = std::env::var("PHOTOS_TEST_DB").unwrap();
    let done = std::process::Command::new("docker")
        .args([
            "exec", &container, "psql", "-q", "-U", "photos", "-d", "photos",
        ])
        .args(["-v", "ON_ERROR_STOP=1", "-c", statement])
        .status()
        .unwrap();
    assert!(done.success());
}

#[tokio::test]
#[ignore = "needs a server"]
async fn a_full_album_does_not_keep_photos_from_being_saved() {
    let (anna, _) = register().await;
    let album = anna.create_album("Voll").await.unwrap();
    let account = anna.account_id();
    let one_by_one = anna.upload("before.jpg", &photo("before"), &[]).await;
    // All but one place taken.
    sql(&format!(
        "WITH new AS (
             INSERT INTO files (id, owner_id, revision, sealed_key, sealed_metadata, created_at)
             SELECT decode(md5('{account}' || n), 'hex'), decode('{account}', 'hex'), 1, 'x', 'x', 1
             FROM generate_series(1, 99999) n RETURNING id)
         INSERT INTO album_entries SELECT decode('{album}', 'hex'), id, 'x', 1 FROM new"
    ));
    let last = anna.upload("last.jpg", &photo("last"), &[&album]).await;
    assert!(!anna.album(&album).unwrap().is_full);
    assert_eq!(anna.file(&last).unwrap().album_ids, [album.as_str()]);

    let path = anna.directory.path().join("late.jpg");
    std::fs::write(&path, photo("late")).unwrap();
    let queued = anna.queue_upload(request(&path, &[&album])).await.unwrap();
    let Queued::Upload { file_id, .. } = queued else {
        panic!()
    };
    let run = anna.run_uploads(None).await.unwrap();
    assert_eq!((run.finished, run.failed, run.waiting), (1, 0, 0));
    assert_eq!(run.full_album_ids, [album.as_str()]);
    assert!(anna.uploads().unwrap().is_empty());
    anna.sync().await.unwrap();
    assert!(anna.file(&file_id).unwrap().album_ids.is_empty());
    assert!(anna.album(&album).unwrap().is_full);

    let full = Err(ClientError::AlbumFull {
        album_id: album.clone(),
    });
    let files = [one_by_one];
    assert_eq!(anna.add_to_album(&album, &files, false).await, full);
    // The same photo again, this time only for the album: not a second try either.
    anna.queue_upload(request(&path, &[&album])).await.unwrap();
    let run = anna.run_uploads(None).await.unwrap();
    assert_eq!((run.finished, run.waiting, run.failed), (1, 0, 0));
    assert_eq!(run.full_album_ids, [album.as_str()]);

    anna.remove_from_album(&album, &[last]).await.unwrap();
    assert!(!anna.album(&album).unwrap().is_full);
    let added = anna.add_to_album(&album, &files, false).await;
    assert_eq!(added, Ok(Added::Now));
    // They have no files in storage. The server would make all of those at its next start.
    sql(&format!(
        "DELETE FROM files WHERE owner_id = decode('{account}', 'hex') AND sealed_key = 'x'"
    ));
}

#[tokio::test]
#[ignore = "needs a server"]
async fn comments_of_removed_people_and_too_many_comments() {
    let (anna, _) = register().await;
    let (ben, _) = register().await;
    let album = anna.create_album("Sommer").await.unwrap();
    let to_ben = anna.find_contact(&ben.email()).await.unwrap();
    let invite = || anna.invite(&album, &to_ben.account_id, AlbumRole::Contributor, false);
    invite().await.unwrap();
    ben.sync().await.unwrap();
    ben.add_comment(&album, None, "bleibt", None).unwrap();
    ben.sync().await.unwrap();
    anna.sync().await.unwrap();
    anna.remove_member(&album, &ben.account_id(), false)
        .await
        .unwrap();
    assert_eq!(anna.comments(&album, None).unwrap().len(), 1);

    invite().await.unwrap();
    ben.sync().await.unwrap();
    // One person can use up 4 MiB.
    let text = "ä".repeat(3900);
    for _ in 0..500 {
        ben.add_comment(&album, None, &text, None).unwrap();
    }
    assert!(ben.sync().await.unwrap().unsent_album_ids.is_empty());
    let small = ben.add_comment(&album, None, "noch einer", None).unwrap();
    let comments = ben.comments(&album, None).unwrap();
    let large: Vec<&Comment> = comments.iter().filter(|c| c.text == text).collect();
    assert_eq!(large.len(), 500);
    ben.delete_comment(&album, &large[0].id).unwrap();
    for _ in 0..40 {
        ben.add_comment(&album, None, &text, None).unwrap();
    }
    // Everything else goes on: the deletion, and a new album.
    let own = ben.create_album("Eigenes").await.unwrap();
    ben.add_comment(&own, None, "hier", None).unwrap();
    let summary = ben.sync().await.unwrap();
    assert_eq!(summary.unsent_album_ids, [album.as_str()]);
    assert!(
        ben.comments(&album, None)
            .unwrap()
            .iter()
            .any(|c| c.id == small)
    );
    let tablet = sign_in(&ben.email(), PASSWORD).await.unwrap();
    tablet.sync().await.unwrap();
    assert_eq!(tablet.comments(&own, None).unwrap().len(), 1);
    let arrived = tablet.comments(&album, None).unwrap();
    assert_eq!(arrived.iter().filter(|c| c.text == text).count(), 499);
    assert!(!arrived.iter().any(|c| c.id == small));

    anna.sync().await.unwrap();
    anna.remove_member(&album, &ben.account_id(), true)
        .await
        .unwrap();
    assert!(anna.comments(&album, None).unwrap().is_empty());
}

#[tokio::test]
#[ignore = "needs a server"]
async fn a_claimed_recovery_key_and_changes_after_the_session_has_ended() {
    let (anna, _) = register().await;
    let (ben, _) = register().await;
    assert_eq!(anna.account().await.unwrap().sso, None);
    let contact = anna.find_contact(&ben.email()).await.unwrap();
    anna.verify_contact(&contact.account_id, &contact.safety_code)
        .unwrap();
    anna.confirm(PASSWORD.to_owned()).await.unwrap();
    anna.set_trusted_contact(&contact.account_id, 7)
        .await
        .unwrap();
    let id = anna.account_id();
    ben.trusted_accounts().await.unwrap();
    ben.request_trusted_access(&id).await.unwrap();
    sql(&format!(
        "UPDATE trusted_contacts SET requested_at = requested_at - 8 * 86400000::bigint
         WHERE owner_id = decode('{id}', 'hex')"
    ));
    let shown = anna.account().await.unwrap().trusted_contact.unwrap();
    assert_eq!(shown.claimed_at, None);
    ben.claim_trusted_access(&id).await.unwrap();
    let shown = anna.account().await.unwrap().trusted_contact.unwrap();
    assert!(shown.claimed_at.is_some());
    let rejected = anna.reject_trusted_contact().await;
    assert_eq!(rejected, Err(ClientError::AlreadyClaimed));
    let words = anna.prepare_new_recovery_key().unwrap().to_string();
    anna.confirm_new_recovery_key(words, TrustedContactChange::Remove)
        .await
        .unwrap();
    assert_eq!(anna.account().await.unwrap().trusted_contact, None);

    let tablet = sign_in(&anna.email(), PASSWORD).await.unwrap();
    let words = anna.prepare_new_recovery_key().unwrap().to_string();
    for device in tablet.devices().await.unwrap() {
        if !device.is_current {
            tablet.sign_out_device(&device.id).await.unwrap();
        }
    }
    let ended = Err(ClientError::NotChangedSignedOut);
    let new = "a completely new password".to_owned();
    assert_eq!(anna.change_password(new).await, ended);
    assert_eq!(anna.set_sso_allowed(false).await, ended);
    // This one has to look at the account first.
    let recovery = anna
        .confirm_new_recovery_key(words, TrustedContactChange::Remove)
        .await;
    assert_eq!(recovery, ended);
    assert_eq!(anna.sync().await.err(), Some(ClientError::Unauthorized));
}

#[tokio::test]
#[ignore = "needs a server"]
async fn a_photo_from_the_trash_gets_the_new_album_key() {
    let (anna, _) = register().await;
    let (ben, _) = register().await;
    let (cora, _) = register().await;
    let album = anna.create_album("Sommer").await.unwrap();
    let invite = async |who: &Device, role| {
        let contact = anna.find_contact(&who.email()).await.unwrap();
        anna.invite(&album, &contact.account_id, role, false)
            .await
            .unwrap();
    };
    invite(&ben, AlbumRole::Contributor).await;
    ben.sync().await.unwrap();
    let id = ben.upload("b.jpg", &photo("b"), &[&album]).await;
    let file = std::slice::from_ref(&id);
    ben.trash(file).await.unwrap();
    // Without what is in Ben's trash.
    invite(&cora, AlbumRole::Viewer).await;
    assert!(ben.restore_from_trash(file).await.unwrap().is_empty());
    cora.sync().await.unwrap();
    assert!(cora.album_files(&album).is_empty());

    ben.sync().await.unwrap();
    for device in [&anna, &cora] {
        device.sync().await.unwrap();
        assert_eq!(device.album_files(&album).len(), 1);
        let picture = device.picture(&id, MediaKind::Thumbnail).await.unwrap();
        assert!(contains(&picture, b"thumbnail"));
    }
}
