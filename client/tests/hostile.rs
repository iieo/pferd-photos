//! A small server in this process that lies, loses data or starts over.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

use std::sync::{Arc, Mutex};

use axum::{
    Router,
    body::Bytes,
    extract::State,
    http::{HeaderMap, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use photo_client::*;
use photo_core::NewAccount;
use serde_json::{Value, json};
use tempfile::TempDir;

#[path = "hostile/edits.rs"]
mod edits;
#[path = "hostile/faces.rs"]
mod faces;

/// Answers one request (429 with the time to wait, and an error if it has a scope), or leaves it to the defaults below.
type Rule = Box<dyn Fn(&Request) -> Option<(u16, Value)> + Send>;

struct Request {
    line: String,
    query: String,
    body: Value,
}

#[derive(Default)]
struct World {
    rules: Vec<Rule>,
    /// Pages for `/v1/changes`, first one first. An empty list means that nothing changed.
    pages: Vec<Value>,
    requests: Vec<Request>,
    storage_record: Value,
    blob: Vec<u8>,
    /// Requests that are carried out, but whose answer gets lost.
    lost: Vec<String>,
    /// Requests that never get an answer.
    held: Vec<String>,
}

#[derive(Clone, Default)]
struct Mock(Arc<Mutex<World>>);

impl Mock {
    fn page(&self, changes: &[Value], cursor: &str, more: bool, reset: bool) {
        self.0
            .lock()
            .unwrap()
            .pages
            .push(json!({"changes": changes, "cursor": cursor, "more": more, "reset": reset}));
    }

    fn rule(&self, rule: impl Fn(&Request) -> Option<(u16, Value)> + Send + 'static) {
        self.0.lock().unwrap().rules.push(Box::new(rule));
    }

    fn body(&self, line: &str) -> Value {
        let world = self.0.lock().unwrap();
        let newest = || world.requests.iter().rev();
        let found = newest()
            .find(|r| r.line == line)
            .or_else(|| newest().find(|r| r.line.starts_with(line)));
        found
            .unwrap_or_else(|| panic!("no request {line}"))
            .body
            .clone()
    }

    fn count(&self, line: &str) -> usize {
        let world = self.0.lock().unwrap();
        world
            .requests
            .iter()
            .filter(|r| r.line.starts_with(line))
            .count()
    }
}

async fn answer(
    State(mock): State<Mock>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let request = Request {
        line: format!("{method} {}", uri.path()),
        query: uri.query().unwrap_or_default().to_owned(),
        body: serde_json::from_slice(&body).unwrap_or_default(),
    };
    let is_held = mock.0.lock().unwrap().held.contains(&request.line);
    if is_held {
        mock.0.lock().unwrap().requests.push(request);
        return std::future::pending().await;
    }
    let mut world = mock.0.lock().unwrap();
    let ruled = world.rules.iter().find_map(|rule| rule(&request));
    let line = request.line.clone();
    let (status, value) = ruled.unwrap_or_else(|| match line.as_str() {
        "GET /v1/account" => (
            200,
            json!({
                "account_id": world.storage_record["account_id"], "email": "anna@example.org",
                "used_bytes": 0, "quota_bytes": null, "trusted_contact": null,
                "storage_record": world.storage_record,
            }),
        ),
        "PUT /v1/account/recovery" => {
            let new = &request.body;
            let known = world.storage_record["master_key_by_recovery"].clone();
            if known == new["master_key_by_recovery"] {
                (204, Value::Null)
            } else if known == new["previous_master_key_by_recovery"] {
                for field in ["master_key_by_recovery", "recovery_key_by_master"] {
                    world.storage_record[field] = new[field].clone();
                }
                (204, Value::Null)
            } else {
                (409, Value::Null)
            }
        }
        "POST /v1/accounts" => {
            world.storage_record = request.body["storage_record"].clone();
            let id = request.body["account_id"].clone();
            (
                200,
                json!({"token": "token-token-token-token", "account_id": id}),
            )
        }
        "GET /v1/changes" if !world.pages.is_empty() => (200, world.pages.remove(0)),
        "GET /v1/changes" => (200, json!({"changes": [], "cursor": "end", "more": false})),
        "POST /v1/records" => {
            let results: Vec<Value> = request.body["records"]
                .as_array()
                .unwrap()
                .iter()
                .map(|record| json!({"id": record["id"], "revision": 1}))
                .collect();
            (200, json!({"results": results}))
        }
        "GET /v1/links" => (200, json!({"links": []})),
        line if line.starts_with("PUT /v1/albums/") => {
            let known = request.body["revision"].as_i64().unwrap_or(0);
            (200, json!({"revision": known + 1, "key_revision": 1}))
        }
        _ => (404, json!({"error": {"code": "not_found", "message": ""}})),
    });
    world.requests.push(request);
    if let Some(at) = world.lost.iter().position(|lost| line.starts_with(lost)) {
        world.lost.remove(at);
        let broken = futures_util::stream::iter([Err::<Bytes, _>(std::io::Error::other("lost"))]);
        return axum::body::Body::from_stream(broken).into_response();
    }
    if status == 429 {
        let (seconds, error) = match value {
            Value::Array(both) => (both[0].clone(), both[1].clone()),
            seconds => (seconds, Value::Null),
        };
        let headers = [("retry-after", seconds.to_string())];
        let body = axum::Json(json!({"error": error}));
        return (StatusCode::TOO_MANY_REQUESTS, headers, body).into_response();
    }
    if line.contains("/blobs/") {
        let range = headers["range"]
            .to_str()
            .unwrap()
            .strip_prefix("bytes=")
            .unwrap();
        let (start, end) = range.split_once('-').unwrap();
        let (start, end): (usize, usize) = (start.parse().unwrap(), end.parse().unwrap());
        let total = world.blob.len();
        let content = format!("bytes {start}-{end}/{total}");
        let bytes = world.blob[start..=end].to_vec();
        return (
            StatusCode::PARTIAL_CONTENT,
            [("content-range", content)],
            bytes,
        )
            .into_response();
    }
    (StatusCode::from_u16(status).unwrap(), axum::Json(value)).into_response()
}

struct Setup {
    mock: Mock,
    session: Session,
    config: ClientConfig,
    directory: TempDir,
}

async fn setup() -> Setup {
    let mock = Mock::default();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let app = Router::new().fallback(answer).with_state(mock.clone());
    tokio::spawn(async move { axum::serve(listener, app).await });
    let directory = tempfile::tempdir().unwrap();
    let path = |name: &str| directory.path().join(name).to_str().unwrap().to_owned();
    let config = ClientConfig {
        server_url: format!("http://localhost:{port}"),
        data_dir: path("data"),
        cache_dir: path("cache"),
        device_name: "Test".to_owned(),
        app_version: "1".to_owned(),
        allow_http: true,
    };
    let proof = RegistrationProof::EmailCode {
        code: "123456".to_owned(),
    };
    let session = Connection::new(&config)
        .unwrap()
        .register(
            "anna@example.org",
            proof,
            None,
            "a long password".to_owned(),
        )
        .await
        .unwrap()
        .session;
    Setup {
        mock,
        session,
        config,
        directory,
    }
}

impl Setup {
    /// What the server would report about an album created with this request.
    fn album(&self, id: &str, revision: i64, key_revision: i64, body: &Value) -> Value {
        json!({
            "type": "album", "id": id, "owner_id": self.session.account_id(), "role": "owner",
            "revision": revision, "key_revision": key_revision, "members": [],
            "sealed_key": body["sealed_key"], "sealed_metadata": body["sealed_metadata"],
        })
    }

    async fn new_album(&self, name: &str) -> (String, Value) {
        let id = self.session.create_album(name).await.unwrap();
        let body = self.mock.body(&format!("PUT /v1/albums/{id}"));
        (id.clone(), body)
    }
}

/// What a server without mistakes has after all own requests so far, except for the members.
fn newest(setup: &Setup, id: &str) -> Value {
    let (put, rekey) = (format!("PUT /v1/albums/{id}"), rekey(id));
    let world = setup.mock.0.lock().unwrap();
    let (mut revision, mut key_revision, mut body) = (0, 1, Value::Null);
    for request in world.requests.iter() {
        if request.line == put || request.line == rekey {
            revision = request.body["revision"].as_i64().unwrap_or(0) + 1;
            body = request.body.clone();
        }
        if request.line == rekey {
            key_revision = revision;
        }
    }
    drop(world);
    setup.album(id, revision, key_revision, &body)
}

fn with(album: &Value, fields: Value) -> Value {
    let mut album = album.clone();
    for (field, value) in fields.as_object().unwrap() {
        album[field] = value.clone();
    }
    album
}

fn person() -> NewAccount {
    NewAccount::create("x", photo_core::KdfParams::new(65536, 3).unwrap()).unwrap()
}

fn id_of(person: &NewAccount) -> String {
    hex::encode(person.unlocked.account_id().0)
}

fn identity_of(person: &NewAccount) -> Value {
    let identity = person.unlocked.identity().public();
    B64.encode(identity.to_bytes()).into()
}

fn other_identity() -> (String, Value) {
    let person = person();
    (id_of(&person), identity_of(&person))
}

#[tokio::test]
async fn a_rebuilt_server_does_not_empty_the_library_or_lose_changes() {
    let Setup {
        mock,
        session,
        directory,
        ..
    } = &setup().await;
    let setup = |id: &str, body: &Value| {
        json!({
            "type": "album", "id": id, "owner_id": session.account_id(), "role": "owner",
            "revision": 7, "key_revision": 1, "members": [],
            "sealed_key": body["sealed_key"], "sealed_metadata": body["sealed_metadata"],
        })
    };
    let mut albums = Vec::new();
    for name in ["stays", "gone"] {
        let id = session.create_album(name).await.unwrap();
        let body = mock.body(&format!("PUT /v1/albums/{id}"));
        albums.push((id, body));
    }
    let known: Vec<Value> = albums.iter().map(|(id, body)| setup(id, body)).collect();
    mock.page(&known, "a-2", false, true);
    session.sync().await.unwrap();
    assert_eq!(session.albums().unwrap().len(), 2);
    session.set_setting("theme", "1").unwrap();
    let photo = directory.path().join("a.jpg");
    std::fs::write(&photo, b"\xFF\xD8 photo").unwrap();
    session.queue_upload(upload(&photo)).await.unwrap();

    // The new history arrives in two pages, and the connection breaks in between.
    mock.page(&[], "b-1", true, true);
    mock.rule({
        let failed = Mutex::new(false);
        move |request| {
            let is_second = request.line == "GET /v1/changes" && {
                let mut failed = failed.lock().unwrap();
                let was = *failed;
                *failed = true;
                was
            };
            is_second.then(|| (503, json!({}))).filter(|_| {
                static ONCE: std::sync::atomic::AtomicBool =
                    std::sync::atomic::AtomicBool::new(false);
                !ONCE.swap(true, std::sync::atomic::Ordering::Relaxed)
            })
        }
    });
    assert!(session.sync().await.unwrap_err().is_temporary());
    assert_eq!(session.albums().unwrap().len(), 2, "still the old state");

    let mut again = known[0].clone();
    // The rebuilt database may count from the start.
    again["revision"] = 1.into();
    mock.page(&[again], "b-2", false, false);
    let summary = session.sync().await.unwrap();
    assert!(summary.changed && summary.rejected == 0);
    let names: Vec<String> = session
        .albums()
        .unwrap()
        .into_iter()
        .map(|a| a.name)
        .collect();
    assert_eq!(names, ["stays"]);
    assert_eq!(session.uploads().unwrap().len(), 1);
    assert_eq!(session.settings().unwrap().len(), 1);
    assert_eq!(mock.body("POST /v1/records")["records"][0]["revision"], 0);

    // A server that never stops starting over.
    for n in 0..20 {
        mock.page(&[], &format!("c-{n}"), true, true);
    }
    let before = mock.count("GET /v1/changes");
    assert!(matches!(
        session.sync().await,
        Err(ClientError::InvalidResponse { .. })
    ));
    assert!(mock.count("GET /v1/changes") - before <= 3);
    assert_eq!(session.albums().unwrap().len(), 1);
}

fn upload(path: &std::path::Path) -> UploadRequest {
    UploadRequest {
        path: path.to_str().unwrap().to_owned(),
        delete_when_done: true,
        name: "a.jpg".to_owned(),
        mime: "image/jpeg".to_owned(),
        kind: FileKind::Photo,
        taken_at: 1,
        tz_offset_min: None,
        width: 1,
        height: 1,
        duration_ms: None,
        camera: None,
        location: None,
        tiny: None,
        thumbnail: b"\xFF\xD8\xFF\xDA\0\x02small\xFF\xD9".to_vec(),
        preview: None,
        small_video_path: None,
        album_ids: Vec::new(),
        file_id: None,
        live_partner_id: None,
        local_id: Some("local".to_owned()),
        caption: None,
        saved_edit: None,
    }
}

#[tokio::test]
async fn a_replaced_album_key_never_comes_back() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (id, first) = setup.new_album("Sommer").await;
    let (person, identity) = other_identity();
    accept_albums(&setup, vec![("ben@example.org", person, identity)]);
    let contact = session.find_contact("ben@example.org").await.unwrap();
    session
        .invite(&id, &contact.account_id, AlbumRole::Viewer, false)
        .await
        .unwrap();
    let invited = newest(&setup, &id);
    let shared = mock.body(&format!("PUT /v1/albums/{id}/members/"));
    assert_eq!(shared["key_revision"], 2);
    assert_ne!(invited["sealed_key"], first["sealed_key"]);

    // The person has left on their own. The next sync notices and renews the key.
    mock.page(std::slice::from_ref(&invited), "x-1", false, true);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2);
    let renewed = newest(&setup, &id);
    assert_ne!(renewed["sealed_key"], invited["sealed_key"]);

    let mut refused = 0;
    for old in [
        // Honest about its age, and pretending to be new.
        with(&invited, json!({"revision": 9})),
        with(&invited, json!({"revision": 9, "key_revision": 9})),
    ] {
        for reset in [false, true] {
            mock.page(std::slice::from_ref(&old), "x-2", false, reset);
            refused += session.sync().await.unwrap().rejected;
        }
    }
    assert_eq!(refused, 4);
    let known = session.album(&id).unwrap();
    assert_eq!(known.name, "Sommer");
    assert_eq!(known.hold, Some(AlbumHold::OlderState));
    let rename = AlbumEdit {
        name: Some("Herbst".to_owned()),
        ..AlbumEdit::default()
    };
    let on_hold = Err(ClientError::AlbumOnHold {
        album_id: id.clone(),
    });
    assert_eq!(session.edit_album(&id, rename.clone()).await, on_hold);
    let healed = with(&renewed, json!({"revision": 9, "key_revision": 9}));
    mock.page(&[healed], "x-3", false, false);
    session.sync().await.unwrap();
    session.edit_album(&id, rename).await.unwrap();
    let sent = mock.body(&format!("PUT /v1/albums/{id}"));
    assert_eq!(sent["sealed_key"], renewed["sealed_key"]);
}

#[tokio::test]
async fn a_swapped_identity_is_noticed_before_anything_is_shared() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (id, _) = setup.new_album("Privat").await;
    let (person, identity) = other_identity();
    let (_, attacker) = other_identity();
    let current = Arc::new(Mutex::new(identity.clone()));
    mock.rule({
        let (person, current) = (person.clone(), Arc::clone(&current));
        move |request| {
            (request.line == "POST /v1/people/lookup").then(|| {
                let identity = current.lock().unwrap().clone();
                (
                    200,
                    json!({"account_id": person, "public_identity": identity}),
                )
            })
        }
    });
    let contact = session.find_contact("ben@example.org").await.unwrap();
    session
        .verify_contact(&person, &contact.safety_code)
        .unwrap();
    *current.lock().unwrap() = attacker;
    let changed = session.find_contact("ben@example.org").await.unwrap();
    assert_eq!(changed.trust, Trust::Changed);
    assert_ne!(changed.safety_code, contact.safety_code);
    let expected = Err(ClientError::IdentityChanged {
        account_id: person.clone(),
    });
    let invited = session.invite(&id, &person, AlbumRole::Viewer, false).await;
    assert_eq!(invited, expected);
    assert_eq!(mock.count(&format!("PUT /v1/albums/{id}/members/")), 0);
    assert_eq!(
        session.verify_contact(&person, &contact.safety_code),
        expected
    );

    *current.lock().unwrap() = identity;
    let back = session.find_contact("ben@example.org").await.unwrap();
    assert_eq!(back.trust, Trust::Verified);
}

#[tokio::test]
async fn a_claimed_duplicate_does_not_count_as_a_backup() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    mock.rule(|request| match request.line.as_str() {
        "POST /v1/uploads" => {
            Some((200, json!({"upload_id": "ab".repeat(16), "part_size": 8 << 20})))
        }
        line if line.starts_with("PUT /v1/uploads") || line.ends_with("/complete") => {
            Some((204, Value::Null))
        }
        line if line.starts_with("PUT /v1/files/") => Some((
            409,
            json!({"error": {"code": "conflict", "message": "", "existing_file_id": "cd".repeat(16)}}),
        )),
        _ => None,
    });
    let photo = setup.directory.path().join("a.jpg");
    std::fs::write(&photo, b"\xFF\xD8 photo").unwrap();
    session.queue_upload(upload(&photo)).await.unwrap();
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!((summary.finished, summary.blocked), (0, 1));
    assert!(photo.exists());
    assert!(session.known_local_ids().unwrap().is_empty());
}

#[tokio::test]
async fn broken_objects_and_contents_are_refused_one_by_one() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let account = session.account_id();
    let uploads = Arc::new(Mutex::new(Vec::new()));
    mock.rule({
        let (account, uploads) = (account.clone(), Arc::clone(&uploads));
        move |request| match request.line.as_str() {
            "POST /v1/uploads" => {
                let mut uploads = uploads.lock().unwrap();
                uploads.push(request.body["size"].clone());
                let id = format!("{:032x}", uploads.len());
                Some((200, json!({"upload_id": id, "part_size": 8 << 20})))
            }
            line if line.starts_with("PUT /v1/uploads") || line.ends_with("/complete") => {
                Some((204, Value::Null))
            }
            line if line.starts_with("PUT /v1/files/") => {
                let sizes = uploads.lock().unwrap().clone();
                Some((
                    200,
                    json!({
                        "type": "file", "id": line.rsplit('/').next(), "owner_id": account,
                        "revision": 1, "created_at": 1, "content_id": request.body["content_id"],
                        "sealed_key": request.body["sealed_key"],
                        "sealed_metadata": request.body["sealed_metadata"],
                        "blobs": [{"kind": "thumbnail", "size": sizes[0]},
                                  {"kind": "original", "size": sizes[1]}],
                    }),
                ))
            }
            _ => None,
        }
    });
    let photo = setup.directory.path().join("a.jpg");
    std::fs::write(&photo, vec![5; 600_000]).unwrap();
    let mut request = upload(&photo);
    request.delete_when_done = false;
    let Queued::Upload { file_id: id, .. } = session.queue_upload(request).await.unwrap() else {
        panic!()
    };
    let parts = session.take_background_parts(u64::MAX).await.unwrap();
    let stored: Vec<Vec<u8>> = parts
        .iter()
        .map(|p| std::fs::read(&p.path).unwrap())
        .collect();
    session.recall_background_parts().unwrap();
    mock.rule(|request| {
        request
            .line
            .starts_with("GET /v1/uploads/")
            .then_some((404, Value::Null))
    });
    uploads.lock().unwrap().clear();
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!(summary.finished, 1, "{:?}", session.uploads());

    let mut original = stored[1].clone();
    mock.0.lock().unwrap().blob = original.clone();
    let media = session.open_media(&id, MediaKind::Original).await.unwrap();
    assert_eq!(media.read(300_000, 10).await.unwrap(), [5; 10]);
    let media = session.open_media(&id, MediaKind::Original).await.unwrap();
    let (running, ()) = tokio::join!(media.read(300_000, 10), async { media.cancel() });
    for ended in [running, media.read(0, 10).await] {
        assert!(matches!(ended, Err(ClientError::Network { .. })));
    }
    original[400_000] ^= 1;
    mock.0.lock().unwrap().blob = original;
    let media = session.open_media(&id, MediaKind::Original).await.unwrap();
    assert_eq!(media.read(0, 10).await.unwrap(), [5; 10]);
    assert_eq!(media.read(300_000, 10).await, Err(ClientError::Decrypt));
    let target = setup.directory.path().join("out.jpg");
    let exported = session
        .download_original(&id, target.to_str().unwrap(), false, None)
        .await;
    assert_eq!(exported, Err(ClientError::Decrypt));
    assert!(!target.exists());
    // Another blob in the place of the thumbnail.
    mock.0.lock().unwrap().blob = vec![0; stored[0].len()];
    assert!(session.picture(&id, MediaKind::Thumbnail).await.is_err());

    let (good, body) = setup.new_album("gut").await;
    let mut swapped = setup.album(&"77".repeat(16), 1, 1, &body);
    swapped["members"] = json!([]);
    let foreign = json!({
        "type": "album", "id": good, "owner_id": "99".repeat(16), "role": "viewer",
        "revision": 50, "key_revision": 50, "members": [], "sealed_metadata": "AAAA",
        "owner_public_identity": other_identity().1,
    });
    mock.page(
        &[
            json!({"type": "file", "id": "zz"}),
            json!({"type": "nonsense"}),
            json!(7),
            foreign,
            swapped,
            setup.album(&good, 3, 1, &body),
        ],
        "x-1",
        false,
        false,
    );
    let summary = session.sync().await.unwrap();
    // The swapped one is stored but stays closed: its key belongs to another album.
    assert_eq!((summary.rejected, summary.unreadable), (4, 1));
    assert_eq!(session.albums().unwrap().len(), 1);
    assert_eq!(session.album(&good).unwrap().name, "gut");
}

#[tokio::test]
async fn weak_or_expensive_password_parameters_are_refused() {
    let setup = setup().await;
    let connection = Connection::new(&setup.config).unwrap();
    for (memory, iterations) in [(8, 1), (u32::MAX, 1), (131_072, 5000), (65_536, 3)] {
        setup.mock.0.lock().unwrap().rules.clear();
        setup.mock.rule(move |request| {
            (request.line == "POST /v1/login/start").then(|| {
                let salt = B64.encode([0; 16]);
                (
                    200,
                    json!({"salt": salt, "memory_kib": memory, "iterations": iterations}),
                )
            })
        });
        let result = connection
            .login("a@example.org", "password".to_owned())
            .await;
        assert!(result.is_err());
        assert_eq!(
            setup.mock.count("POST /v1/login/start"),
            setup.mock.count("POST /v1/login")
        );
    }
}

#[tokio::test]
async fn claiming_an_account_only_accepts_the_known_person() {
    let anna = setup().await;
    let ben = setup().await;
    let identity = |setup: &Setup| {
        setup.mock.body("POST /v1/accounts")["storage_record"]["public_identity"].clone()
    };
    let (ben_id, ben_identity) = (ben.session.account_id(), identity(&ben));
    anna.mock.rule(move |request| match request.line.as_str() {
        "POST /v1/people/lookup" => Some((
            200,
            json!({"account_id": ben_id, "public_identity": ben_identity}),
        )),
        "PUT /v1/trusted-contact" => Some((204, Value::Null)),
        _ => None,
    });
    let contact = anna.session.find_contact("ben@example.org").await.unwrap();
    let too_early = anna
        .session
        .set_trusted_contact(&contact.account_id, 7)
        .await;
    assert_eq!(
        too_early,
        Err(ClientError::NotVerified {
            account_id: contact.account_id.clone()
        })
    );
    assert_eq!(anna.mock.count("PUT /v1/trusted-contact"), 0);
    anna.session
        .verify_contact(&contact.account_id, &contact.safety_code)
        .unwrap();
    anna.session
        .set_trusted_contact(&contact.account_id, 7)
        .await
        .unwrap();
    let shared = anna.mock.body("PUT /v1/trusted-contact")["shared_recovery_key"].clone();
    let record = anna.mock.body("POST /v1/accounts")["storage_record"].clone();
    let owner = anna.session.account_id();
    let foreign = ben.mock.body("POST /v1/accounts")["storage_record"].clone();
    let is_swapped = Arc::new(Mutex::new(true));
    ben.mock.rule({
        let (owner, is_swapped) = (owner.clone(), Arc::clone(&is_swapped));
        let anna_identity = record["public_identity"].clone();
        move |request| match request.line.as_str() {
            "GET /v1/trusted-for" => Some((
                200,
                json!({"accounts": [{
                    "account_id": owner, "email": "anna@example.org", "wait_days": 7,
                    "public_identity": anna_identity,
                }]}),
            )),
            line if line.ends_with("/claim") => {
                let record = if *is_swapped.lock().unwrap() {
                    &foreign
                } else {
                    &record
                };
                Some((
                    200,
                    json!({"shared_recovery_key": shared, "storage_record": record}),
                ))
            }
            _ => None,
        }
    });
    ben.session.trusted_accounts().await.unwrap();
    assert!(ben.session.claim_trusted_access(&owner).await.is_err());
    *is_swapped.lock().unwrap() = false;
    let claimed = ben.session.claim_trusted_access(&owner).await.unwrap();
    assert_eq!(
        claimed.recovery_words,
        anna.session.recovery_words().await.unwrap().as_str()
    );
}

/// Accepts uploads and files. `rule` comes first. Every upload gets a new id and keeps it
/// for `GET`, like the real server.
fn accept_uploads(setup: &Setup, rule: impl Fn(&Request) -> Option<(u16, Value)> + Send + 'static) {
    let account = setup.session.account_id();
    let sizes = Mutex::new(Vec::new());
    let part = 8 << 20;
    setup.mock.rule(move |request| {
        if let Some(answer) = rule(request) {
            return Some(answer);
        }
        let line = request.line.as_str();
        let mut sizes = sizes.lock().unwrap();
        let of = |sizes: &[u64], id: &str| sizes[usize::from_str_radix(id, 16).unwrap() - 1];
        if line == "POST /v1/uploads" {
            sizes.push(request.body["size"].as_u64().unwrap());
            let id = format!("{:032x}", sizes.len());
            return Some((200, json!({"upload_id": id, "part_size": part})));
        }
        if let Some(id) = line.strip_prefix("GET /v1/uploads/") {
            let size = of(&sizes, id);
            return Some((200, json!({"size": size, "part_size": part, "parts": [0]})));
        }
        if line.starts_with("PUT /v1/uploads") || line.ends_with("/complete") {
            return Some((204, Value::Null));
        }
        let id = line.strip_prefix("PUT /v1/files/")?;
        let blobs: Vec<Value> = request.body["blobs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|blob| {
                let size = of(&sizes, blob["upload_id"].as_str().unwrap());
                json!({"kind": blob["kind"], "size": size})
            })
            .collect();
        let file = json!({
            "type": "file", "id": id, "owner_id": account, "revision": 1, "created_at": 1,
            "content_id": request.body["content_id"], "sealed_key": request.body["sealed_key"],
            "sealed_metadata": request.body["sealed_metadata"], "blobs": blobs,
        });
        Some((200, file))
    });
}

async fn queue(setup: &Setup, name: &str) -> String {
    let photo = setup.directory.path().join(name);
    let ending: &[u8] = if name == "damaged" { b"" } else { b"\xFF\xD9" };
    let content = [b"\xFF\xD8\xFF\xDA\0\x02", name.as_bytes(), ending].concat();
    std::fs::write(&photo, content).unwrap();
    let mut request = upload(&photo);
    request.local_id = Some(name.to_owned());
    let Queued::Upload { file_id, .. } = setup.session.queue_upload(request).await.unwrap() else {
        panic!()
    };
    file_id
}

fn now() -> i64 {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    i64::try_from(now.unwrap().as_millis()).unwrap()
}

#[tokio::test]
async fn a_busy_server_is_asked_again_and_lost_answers_do_no_harm() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let busy = Mutex::new(2);
    accept_uploads(&setup, move |request| {
        let mut busy = busy.lock().unwrap();
        if request.line.ends_with("/complete") && *busy > 0 {
            *busy -= 1;
            return Some((429, json!(1)));
        }
        None
    });
    mock.0.lock().unwrap().lost = [
        "PUT /v1/uploads/",
        "POST /v1/uploads/00000000000000000000000000000002/complete",
        "PUT /v1/files/",
    ]
    .map(str::to_owned)
    .to_vec();
    queue(&setup, "a").await;
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!(
        (summary.finished, summary.waiting),
        (1, 0),
        "{:?}",
        session.uploads()
    );
    assert_eq!(mock.count("POST /v1/uploads/"), 2 + 2 + 1);
    assert_eq!(mock.count("PUT /v1/uploads/"), 2 + 1);
    assert_eq!(mock.count("PUT /v1/files/"), 2);
    assert!(mock.0.lock().unwrap().lost.is_empty());
    assert_eq!(
        session.local_files().unwrap()[0].state,
        LocalFileState::Saved
    );
    assert_eq!(session.uploads_resume_at().unwrap(), None);
}

#[tokio::test]
async fn a_lost_answer_never_reserves_storage_twice_in_a_row() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    mock.0.lock().unwrap().lost = vec!["POST /v1/uploads".to_owned()];
    queue(&setup, "a").await;
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!((summary.finished, summary.waiting), (0, 1));
    assert_eq!(mock.count("POST /v1/uploads"), 1);
    let next = session.uploads().unwrap()[0].next_attempt_at.unwrap();
    assert!((now() + 10_000..now() + 60_000).contains(&next));
    assert_eq!(session.uploads_resume_at().unwrap(), Some(next));
    // Not before its time, except when the person asks for it.
    assert_eq!(session.run_uploads(None).await.unwrap().waiting, 1);
    assert_eq!(mock.count("POST /v1/uploads"), 1);
    session.retry_uploads().unwrap();
    assert_eq!(session.run_uploads(None).await.unwrap().finished, 1);
}

#[tokio::test]
async fn one_file_without_luck_does_not_hold_up_the_others() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let unlucky = Arc::new(Mutex::new(String::new()));
    accept_uploads(&setup, {
        let unlucky = Arc::clone(&unlucky);
        move |request| {
            let line = format!("PUT /v1/files/{}", unlucky.lock().unwrap());
            (request.line == line).then_some((503, Value::Null))
        }
    });
    let id = queue(&setup, "0").await;
    unlucky.lock().unwrap().clone_from(&id);
    for name in ["1", "2", "3", "4", "5", "6"] {
        queue(&setup, name).await;
    }
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!(
        (
            summary.finished,
            summary.waiting,
            summary.failed,
            summary.blocked
        ),
        (6, 1, 0, 0)
    );
    assert_eq!(mock.count(&format!("PUT /v1/files/{id}")), 4);
    let waiting = session.uploads().unwrap().remove(0);
    assert_eq!(
        (waiting.file_id, waiting.state),
        (id.clone(), UploadState::Waiting)
    );
    assert!(waiting.next_attempt_at.unwrap() > now());

    // Afterwards only the last step is missing.
    unlucky.lock().unwrap().clear();
    let sent = mock.count("PUT /v1/uploads/");
    session.retry_uploads().unwrap();
    assert_eq!(session.run_uploads(None).await.unwrap().finished, 1);
    assert_eq!(mock.count("PUT /v1/uploads/"), sent);
}

#[tokio::test]
async fn a_limit_for_the_account_pauses_everything() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |request| {
        (request.line == "POST /v1/uploads").then(|| (429, json!(300)))
    });
    for name in ["1", "2", "3", "4", "5"] {
        queue(&setup, name).await;
    }
    let limited = |result: Result<UploadSummary>| match result {
        Err(ClientError::RateLimited {
            retry_after_secs, ..
        }) => retry_after_secs,
        other => panic!("{other:?}"),
    };
    assert!((290..=300).contains(&limited(session.run_uploads(None).await)));
    let asked = mock.count("POST /v1/uploads");
    assert!(asked <= 3);
    let resume = session.uploads_resume_at().unwrap().unwrap();
    assert!((now() + 290_000..=now() + 300_000).contains(&resume));
    session.retry_uploads().unwrap();

    // Also after a restart, and for the parts of the system.
    let secret = session.keychain_secret().unwrap().to_vec();
    let resumed = Session::resume(&setup.config, secret).unwrap();
    assert!(limited(resumed.run_uploads(None).await) > 200);
    assert!(matches!(
        resumed.take_background_parts(u64::MAX).await,
        Err(ClientError::RateLimited { .. })
    ));
    assert_eq!(resumed.uploads_resume_at().unwrap(), Some(resume));
    assert_eq!(mock.count("POST /v1/uploads"), asked);
    assert!(
        resumed
            .uploads()
            .unwrap()
            .iter()
            .all(|u| u.state == UploadState::Waiting)
    );
}

#[tokio::test]
async fn a_limit_for_one_thing_lets_the_others_go_on() {
    let setup = setup().await;
    let is_first = Mutex::new(true);
    accept_uploads(&setup, move |request| {
        let limited =
            request.line == "POST /v1/uploads" && std::mem::take(&mut *is_first.lock().unwrap());
        limited.then(|| (429, json!([300, {"code": "rate_limited", "scope": "item"}])))
    });
    for name in ["1", "2", "3"] {
        queue(&setup, name).await;
    }
    let summary = setup.session.run_uploads(None).await.unwrap();
    assert_eq!(summary.finished, 2);
    let waiting = setup.session.uploads().unwrap();
    assert_eq!(waiting.len(), 1);
    assert!(waiting[0].next_attempt_at.unwrap() >= now() + 290_000);
}

#[tokio::test]
async fn stopping_does_not_wait_for_the_next_attempt() {
    let setup = setup().await;
    let session = &setup.session;
    accept_uploads(&setup, |request| {
        request
            .line
            .ends_with("/complete")
            .then(|| (429, json!(25)))
    });
    queue(&setup, "a").await;
    let start = std::time::Instant::now();
    let (summary, ()) = tokio::join!(session.run_uploads(None), async {
        tokio::time::sleep(std::time::Duration::from_millis(700)).await;
        session.stop_uploads();
    });
    assert_eq!(summary.unwrap().waiting, 1);
    assert!(start.elapsed() < std::time::Duration::from_secs(10));
    assert_eq!(session.uploads().unwrap()[0].next_attempt_at, None);
}

/// Otherwise a slow connection uses up the seconds in which parts go to the system.
#[tokio::test]
async fn stopping_breaks_off_a_part_that_is_on_its_way() {
    let setup = setup().await;
    let session = &setup.session;
    accept_uploads(&setup, |_| None);
    let part = format!("PUT /v1/uploads/{:032x}/parts/0", 1);
    setup.mock.0.lock().unwrap().held.push(part.clone());
    let id = queue(&setup, "a").await;
    let start = std::time::Instant::now();
    let (summary, ()) = tokio::join!(session.run_uploads(None), async {
        while setup.mock.count(&part) == 0 {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        session.stop_uploads();
    });
    let summary = summary.unwrap();
    assert_eq!((summary.finished, summary.waiting), (0, 1));
    assert!(start.elapsed() < std::time::Duration::from_secs(10));
    let waiting = session.uploads().unwrap();
    assert_eq!(waiting[0].file_id, id);
    assert_eq!(waiting[0].state, UploadState::Waiting);
    assert_eq!(waiting[0].next_attempt_at, None);

    // The queue is free at once, and nothing of the part counts as sent.
    setup.mock.rule(|request| {
        request
            .line
            .starts_with("GET /v1/uploads/")
            .then_some((404, Value::Null))
    });
    assert!(
        !session
            .take_background_parts(u64::MAX)
            .await
            .unwrap()
            .is_empty()
    );
}

/// The server as it should be for albums: knows people by address, takes members and keys.
fn accept_albums(setup: &Setup, people: Vec<(&'static str, String, Value)>) {
    setup.mock.rule(move |request| {
        let line = request.line.as_str();
        if line == "POST /v1/people/lookup" {
            let found = people
                .iter()
                .find(|(email, ..)| request.body["email"] == *email);
            return found.map(|(_, id, identity)| {
                (200, json!({"account_id": id, "public_identity": identity}))
            });
        }
        if line.ends_with("/rekey") {
            let revision = request.body["revision"].as_i64().unwrap() + 1;
            let answer = json!({"revision": revision, "key_revision": revision});
            return Some((200, answer));
        }
        let is_accepted = line.contains("/members/")
            || line.ends_with("/entries")
            || line.ends_with("/entries/remove")
            || line.starts_with("PUT /v1/links/")
            || line.starts_with("DELETE /v1/links/");
        is_accepted.then_some((204, Value::Null))
    });
}

fn member(id: &str, identity: &Value, role: &str) -> Value {
    json!({"account_id": id, "email": null, "role": role, "public_identity": identity})
}

/// An own album shared with Ben. Returns its id and what the server knows about it.
async fn shared_album(setup: &Setup, ben: &(String, Value)) -> (String, Value) {
    let (id, _) = setup.new_album("Sommer").await;
    let contact = setup.session.find_contact("ben@example.org").await.unwrap();
    setup
        .session
        .invite(&id, &contact.account_id, AlbumRole::Viewer, false)
        .await
        .unwrap();
    let members = json!([member(&ben.0, &ben.1, "viewer")]);
    let album = with(&newest(setup, &id), json!({"members": members}));
    (id, album)
}

fn rekey(id: &str) -> String {
    format!("POST /v1/albums/{id}/rekey")
}

#[tokio::test]
async fn an_invented_member_never_gets_a_key() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, eve) = (other_identity(), other_identity());
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    let (id, mut album) = shared_album(&setup, &ben).await;
    mock.page(std::slice::from_ref(&album), "x-1", false, false);
    session.sync().await.unwrap();
    assert_eq!(session.album(&id).unwrap().members.len(), 1);

    // Ben is gone, which calls for a new key, and Eve appears next to him.
    album["members"] = json!([member(&eve.0, &eve.1, "viewer")]);
    mock.page(std::slice::from_ref(&album), "x-2", false, false);
    let summary = session.sync().await.unwrap();
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    assert_eq!(mock.count(&rekey(&id)), 1);
    let members = session.album(&id).unwrap().members;
    assert!(members[0].is_unexpected && members[0].account_id == eve.0);
    assert_eq!(
        session
            .invite(&id, &ben.0, AlbumRole::Viewer, false)
            .await
            .unwrap_err(),
        ClientError::UnexpectedMembers {
            album_id: id.clone()
        }
    );

    // The person removes Eve, and the server gives in later.
    assert!(session.remove_member(&id, &eve.0, false).await.is_err());
    mock.page(&[newest(&setup, &id)], "x-3", false, false);
    let summary = session.sync().await.unwrap();
    assert!(summary.tampered_album_ids.is_empty());
    assert_eq!(mock.count(&rekey(&id)), 2);
    assert_eq!(mock.body(&rekey(&id))["members"], json!([]));
}

#[tokio::test]
async fn removing_someone_the_server_keeps_is_an_error() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    let (id, album) = shared_album(&setup, &ben).await;
    mock.page(std::slice::from_ref(&album), "x-1", false, false);
    session.sync().await.unwrap();
    let refused = Err(ClientError::UnexpectedMembers {
        album_id: id.clone(),
    });
    assert_eq!(session.remove_member(&id, &ben.0, false).await, refused);
    assert_eq!(mock.count(&rekey(&id)), 1);
    // The intention is not forgotten and also protects against an older state.
    mock.page(std::slice::from_ref(&album), "x-2", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!(summary.rejected, 1);
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    mock.page(&[newest(&setup, &id)], "x-3", false, false);
    let summary = session.sync().await.unwrap();
    assert!(summary.tampered_album_ids.is_empty());
    assert_eq!(mock.count(&rekey(&id)), 2);
}

#[tokio::test]
async fn an_entry_made_up_by_the_server_does_not_share_a_private_photo() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    let (secret, wanted) = (queue(&setup, "secret").await, queue(&setup, "wanted").await);
    session.run_uploads(None).await.unwrap();
    let (id, mut album) = shared_album(&setup, &ben).await;
    mock.page(std::slice::from_ref(&album), "x-0", false, false);
    session.sync().await.unwrap();
    session
        .add_to_album(&id, std::slice::from_ref(&wanted), false)
        .await
        .unwrap();
    let real = mock.body(&format!("POST /v1/albums/{id}/entries"));
    let real = real["entries"][0]["sealed_file_key"].clone();
    // The key of another photo is sealed correctly, but for that photo only.
    for sealed in [real, "AAAA".into()] {
        let entry = json!({
            "type": "entry", "album_id": id, "file_id": secret, "sealed_file_key": sealed,
            "added_at": 1,
        });
        mock.page(&[album.clone(), entry], "x-1", false, false);
        session.sync().await.unwrap();
        assert_eq!(session.album(&id).unwrap().count, 1);
        assert!(session.file(&secret).unwrap().album_ids.is_empty());
    }

    album["members"] = json!([]);
    mock.page(&[album], "x-2", false, false);
    session.sync().await.unwrap();
    let body = mock.body(&rekey(&id));
    let files: Vec<&Value> = body["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| &entry["file_id"])
        .collect();
    assert_eq!(files, [&json!(wanted)]);
    let removed = mock.body(&format!("POST /v1/albums/{id}/entries/remove"));
    assert_eq!(removed["file_ids"], json!([secret]));
}

#[tokio::test]
async fn what_could_tell_a_place_never_gets_into_a_shared_album() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    accept_albums(
        &setup,
        vec![("ben@example.org", ben.0.clone(), ben.1.clone())],
    );
    accept_uploads(&setup, |_| None);
    let (damaged, good) = (queue(&setup, "damaged").await, queue(&setup, "good").await);
    session.run_uploads(None).await.unwrap();
    assert!(!session.file(&damaged).unwrap().is_location_removed);
    assert!(session.file(&good).unwrap().is_location_removed);

    // Alone with it, everything is allowed.
    let (id, _) = setup.new_album("Sommer").await;
    session
        .add_to_album(&id, &[damaged.clone(), good.clone()], false)
        .await
        .unwrap();
    session.find_contact("ben@example.org").await.unwrap();
    let refused = Err(ClientError::LocationNotRemoved { count: 1 });
    let invite = |leave_out| session.invite(&id, &ben.0, AlbumRole::Viewer, leave_out);
    assert_eq!(invite(false).await, refused);
    let link = || NewLink {
        label: "alle".to_owned(),
        password: None,
        expires_at: None,
        allow_upload: false,
        upload_limit: None,
    };
    assert!(session.create_link(&id, link(), false).await.is_err());
    let put = format!("PUT /v1/albums/{id}/members/{}", ben.0);
    assert_eq!((mock.count(&put), mock.count(&rekey(&id))), (0, 0));

    // The key changes too: the server could have kept the entry.
    invite(true).await.unwrap();
    let removed = mock.body(&format!("POST /v1/albums/{id}/entries/remove"));
    assert_eq!(removed["file_ids"], json!([damaged]));
    let entries = mock.body(&rekey(&id))["entries"].clone();
    assert_eq!(entries.as_array().unwrap().len(), 1);
    assert_eq!(entries[0]["file_id"], json!(good));
    assert_eq!(mock.count(&put), 1);

    let add = format!("POST /v1/albums/{id}/entries");
    let before = mock.count(&add);
    let files = std::slice::from_ref(&damaged);
    assert_eq!(
        session.add_to_album(&id, files, false).await.map(|_| ()),
        refused
    );
    session.add_to_album(&id, files, true).await.unwrap();
    assert_eq!(mock.count(&add), before);
    session.create_link(&id, link(), false).await.unwrap();

    // Uploaded for a shared album, it is saved, but only in the own library.
    let path = setup.directory.path().join("unknown.bmp");
    std::fs::write(&path, b"BM unknown").unwrap();
    let mut request = upload(&path);
    request.album_ids = vec![id.clone()];
    let Queued::Upload {
        file_id,
        is_left_out,
    } = session.queue_upload(request).await.unwrap()
    else {
        panic!()
    };
    assert!(is_left_out);
    session.run_uploads(None).await.unwrap();
    let body = mock.body(&format!("PUT /v1/files/{file_id}"));
    assert_eq!(body["album_entries"], json!([]));

    // A preview the app made in a strange way is not accepted at all.
    let mut request = upload(&path);
    request.preview = Some(b"BM unknown".to_vec());
    std::fs::write(&path, b"BM another").unwrap();
    assert!(session.queue_upload(request).await.is_err());
}

#[tokio::test]
async fn a_known_file_counts_as_a_backup_only_with_its_own_proof() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    let other = Arc::new(Mutex::new(None::<String>));
    accept_uploads(&setup, {
        let other = Arc::clone(&other);
        move |request| {
            let other = other.lock().unwrap().clone()?;
            request.line.starts_with("PUT /v1/files/").then(|| {
                let error = json!({"code": "conflict", "message": "", "existing_file_id": other});
                (409, json!({"error": error}))
            })
        }
    });
    let secret = queue(&setup, "secret").await;
    session.run_uploads(None).await.unwrap();
    let stored = mock.body(&format!("PUT /v1/files/{secret}"));
    let (album, _) = setup.new_album("geteilt").await;

    // The server claims that the private photo has the content of the new one.
    *other.lock().unwrap() = Some(secret.clone());
    let photo = setup.directory.path().join("new");
    std::fs::write(&photo, b"\xFF\xD8 new").unwrap();
    let mut request = upload(&photo);
    request.album_ids = vec![album.clone()];
    session.queue_upload(request).await.unwrap();
    let claim = |request: &Request| request.body["content_id"].clone();
    session.run_uploads(None).await.unwrap();
    let content_id = {
        let world = mock.0.lock().unwrap();
        let sent = world.requests.iter().rev();
        let mut sent = sent.filter(|r| r.line.starts_with("PUT /v1/files/"));
        claim(sent.next().unwrap())
    };
    let sizes = [("thumbnail", 100), ("original", 100)];
    let blobs: Vec<Value> = sizes
        .iter()
        .map(|(kind, size)| json!({"kind": kind, "size": size}))
        .collect();
    let forged = json!({
        "type": "file", "id": secret, "owner_id": session.account_id(), "revision": 2,
        "created_at": 1, "content_id": content_id, "sealed_key": stored["sealed_key"],
        "sealed_metadata": stored["sealed_metadata"], "blobs": blobs,
    });
    mock.page(&[forged], "x-1", false, false);
    session.sync().await.unwrap();
    session.retry_uploads().unwrap();
    let summary = session.run_uploads(None).await.unwrap();
    assert_eq!((summary.finished, summary.blocked), (0, 1));
    assert!(photo.exists());
    assert_eq!(mock.count(&format!("POST /v1/albums/{album}/entries")), 0);
}

#[tokio::test]
async fn links_only_get_a_new_key_for_what_the_owner_sealed() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    let (harmless, _) = setup.new_album("harmlos").await;
    let (private, album) = shared_album(&setup, &ben).await;
    mock.page(&[album], "x-0", false, false);
    session.sync().await.unwrap();
    let new_link = |label: &str| NewLink {
        label: label.to_owned(),
        password: None,
        expires_at: Some(now() + 100_000),
        allow_upload: false,
        upload_limit: None,
    };
    let mut served = Vec::new();
    for (label, album) in [
        ("moved", &harmless),
        ("withdrawn", &private),
        ("more rights", &private),
        ("next to go", &private),
        ("good", &private),
    ] {
        let link = session
            .create_link(album, new_link(label), false)
            .await
            .unwrap();
        let sent = mock.body(&format!("PUT /v1/links/{}", link.id));
        served.push(json!({
            "id": link.id, "album_id": album, "sealed_label": sent["sealed_label"],
            "sealed_secret": sent["sealed_secret"], "expires_at": sent["expires_at"],
            "allow_upload": false, "views": 0, "created_at": 1,
        }));
    }
    let list = Arc::new(Mutex::new(served.clone()));
    mock.rule({
        let list = Arc::clone(&list);
        move |request| {
            (request.line == "GET /v1/links")
                .then(|| (200, json!({"links": *list.lock().unwrap()})))
        }
    });
    let id = |index: usize| served[index]["id"].as_str().unwrap().to_owned();
    let renewals = mock.count(&rekey(&private));
    assert_eq!(renewals, 5, "everyone who is new gets a new key");
    session.delete_link(&id(1)).await.unwrap();
    assert_eq!(mock.count(&rekey(&private)), 6, "visitors knew the old key");

    // The server moves the harmless link to the private album, brings back the withdrawn one
    // and gives the last one more rights.
    {
        let mut list = list.lock().unwrap();
        list[0]["album_id"] = private.clone().into();
        list[2]["allow_upload"] = true.into();
    }
    let puts = |index: usize| mock.count(&format!("PUT /v1/links/{}", id(index)));
    let before: Vec<usize> = (0..5).map(puts).collect();
    session.delete_link(&id(3)).await.unwrap();
    assert_eq!(mock.count(&rekey(&private)), 7);
    let after: Vec<usize> = (0..5).map(puts).collect();
    let new: Vec<usize> = after.iter().zip(&before).map(|(a, b)| a - b).collect();
    assert_eq!(new, [0, 0, 0, 0, 1]);
    let shown = session.links().await.unwrap();
    let find = |index: usize| shown.iter().find(|link| link.id == id(index)).unwrap();
    assert!(find(0).is_tampered && find(0).album_id == harmless);
    assert!(find(1).is_revoked);
    assert!(find(2).is_tampered && !find(2).allow_upload);
}

#[tokio::test]
async fn an_old_album_key_does_not_come_back_in_any_way() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let own = session.account_id();
    let owner = person();
    let me = {
        let record = mock.body("POST /v1/accounts")["storage_record"]["public_identity"].clone();
        let bytes = B64.decode(record.as_str().unwrap()).unwrap();
        photo_core::PublicIdentity::from_bytes(&bytes).unwrap()
    };
    let id = "ab".repeat(16);
    let id_bytes = hex::decode(&id).unwrap();
    let album = |revision: i64, epoch: u64, key: u8, name: &str| {
        let key = photo_core::Key::from_slice(&[key; 32]).unwrap();
        let shared = owner
            .unlocked
            .identity()
            .share_album_key_at(&me, &id_bytes, epoch, &key)
            .unwrap();
        let context = photo_core::Context::new([b"album", &id_bytes]);
        let text = json!({"v": 1, "name": name}).to_string();
        let purpose = photo_core::Purpose::Metadata;
        let sealed = photo_core::seal(&key, purpose, &context, text.as_bytes()).unwrap();
        json!({
            "type": "album", "id": id, "owner_id": id_of(&owner), "role": "viewer",
            "revision": revision, "key_revision": revision, "shared_key": B64.encode(shared),
            "sealed_metadata": B64.encode(sealed), "owner_public_identity": identity_of(&owner),
            "members": [{"account_id": own, "role": "viewer", "public_identity": identity_of(&owner)}],
        })
    };
    let name = || session.album(&id).map(|album| album.name);
    mock.page(&[album(1, 1, 1, "alt")], "x-1", false, false);
    session.sync().await.unwrap();
    mock.page(&[album(2, 2, 2, "neu")], "x-2", false, false);
    session.sync().await.unwrap();
    assert_eq!(name().unwrap(), "neu");

    // With a high number, after a reset, after a deletion, and as another key with the same
    // signed number.
    let gone = json!({"type": "album", "id": id, "deleted": true});
    for (page, reset) in [
        (vec![album(9, 1, 1, "alt")], false),
        (vec![album(9, 1, 1, "alt")], true),
        (vec![album(9, 2, 3, "alt")], false),
        (vec![gone, album(9, 1, 1, "alt")], false),
    ] {
        mock.page(&page, "x-3", false, reset);
        assert_eq!(session.sync().await.unwrap().rejected, 1);
        assert_ne!(name().unwrap_or_default(), "alt");
    }
    assert_eq!(name(), Err(ClientError::NotFound), "deleted, not replaced");

    mock.page(&[album(10, 2, 2, "neu")], "x-4", false, false);
    session.sync().await.unwrap();
    // Something unreadable takes nothing away.
    let mut broken = album(11, 3, 4, "kaputt");
    broken["shared_key"] = "AAAA".into();
    mock.page(&[broken], "x-5", false, false);
    assert_eq!(session.sync().await.unwrap().rejected, 1);
    assert_eq!(name().unwrap(), "neu");
}

#[tokio::test]
async fn an_address_that_moves_to_another_account_is_noticed() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, eve) = (other_identity(), other_identity());
    let answer = Arc::new(Mutex::new(ben.clone()));
    mock.rule({
        let answer = Arc::clone(&answer);
        move |request| {
            let (id, identity) = answer.lock().unwrap().clone();
            (request.line == "POST /v1/people/lookup")
                .then(|| (200, json!({"account_id": id, "public_identity": identity})))
        }
    });
    let contact = session.find_contact("ben@example.org").await.unwrap();
    session
        .verify_contact(&ben.0, &contact.safety_code)
        .unwrap();
    *answer.lock().unwrap() = eve.clone();
    let found = session.find_contact("ben@example.org").await.unwrap();
    assert_eq!(
        (found.account_id, found.trust),
        (eve.0.clone(), Trust::Changed)
    );
    assert_eq!(session.contact(&ben.0).unwrap().trust, Trust::Changed);
    let (id, _) = setup.new_album("Privat").await;
    let refused = session.invite(&id, &eve.0, AlbumRole::Viewer, false).await;
    assert_eq!(
        refused,
        Err(ClientError::IdentityChanged {
            account_id: eve.0.clone()
        })
    );

    // The other way around: another address for a person who was verified.
    let cora = other_identity();
    *answer.lock().unwrap() = cora.clone();
    let contact = session.find_contact("cora@example.org").await.unwrap();
    session
        .verify_contact(&cora.0, &contact.safety_code)
        .unwrap();
    let moved = session.find_contact("dora@example.org").await.unwrap();
    assert_eq!(moved.trust, Trust::Changed);
    session.verify_contact(&cora.0, &moved.safety_code).unwrap();
    let known = session.contact(&cora.0).unwrap();
    assert_eq!(
        (known.email.as_str(), known.trust),
        ("dora@example.org", Trust::Verified)
    );
}

/// The same account on a device that knows nothing yet.
fn new_device(setup: &Setup) -> Session {
    let path = |name: &str| {
        let path = setup.directory.path().join(name);
        path.to_str().unwrap().to_owned()
    };
    let config = ClientConfig {
        data_dir: path("data-2"),
        cache_dir: path("cache-2"),
        ..setup.config.clone()
    };
    let _ = std::fs::remove_dir_all(&config.data_dir);
    let secret = setup.session.keychain_secret().unwrap().to_vec();
    Session::resume(&config, secret).unwrap()
}

/// The newest private records the server has.
fn saved_records(mock: &Mock) -> Vec<Value> {
    let world = mock.0.lock().unwrap();
    let mut records = std::collections::BTreeMap::new();
    for request in world.requests.iter() {
        if request.line == "POST /v1/records" {
            for record in request.body["records"].as_array().unwrap() {
                let id = record["id"].as_str().unwrap().to_owned();
                let sealed = &record["sealed"];
                records.insert(
                    id.clone(),
                    json!({"type": "record", "id": id, "revision": 1, "sealed": sealed}),
                );
            }
        }
    }
    records.into_values().collect()
}

#[tokio::test]
async fn a_new_sign_in_does_not_forget_what_was_decided() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, eve) = (other_identity(), other_identity());
    accept_albums(
        &setup,
        vec![("ben@example.org", ben.0.clone(), ben.1.clone())],
    );
    let (id, old) = shared_album(&setup, &ben).await;
    // Removing Ben changes the key.
    mock.page(std::slice::from_ref(&old), "x-1", false, false);
    session.sync().await.unwrap();
    session.remove_member(&id, &ben.0, false).await.unwrap_err();
    mock.page(&[newest(&setup, &id)], "x-2", false, false);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2);
    let new = newest(&setup, &id);
    session.sync().await.unwrap();
    let records = saved_records(mock);

    // Everything is there.
    let second = new_device(&setup);
    mock.page(
        &[&records[..], std::slice::from_ref(&new)].concat(),
        "y-1",
        false,
        false,
    );
    let summary = second.sync().await.unwrap();
    assert!(!summary.is_history_missing && summary.tampered_album_ids.is_empty());
    assert_eq!(second.album(&id).unwrap().name, "Sommer");

    // The album from before the removal, in either order.
    for is_album_first in [true, false] {
        let mut changes = records.clone();
        changes.insert(if is_album_first { 0 } else { changes.len() }, old.clone());
        let second = new_device(&setup);
        mock.page(&changes, "y-1", false, false);
        let summary = second.sync().await.unwrap();
        assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
        let is_open = second.album(&id).is_ok_and(|album| album.name == "Sommer");
        assert!(!is_open);
        mock.page(std::slice::from_ref(&new), "y-2", false, false);
        assert!(second.sync().await.unwrap().tampered_album_ids.is_empty());
        assert_eq!(second.album(&id).unwrap().name, "Sommer");
    }

    // Another identity for Ben, whom the first device already knew.
    let second = new_device(&setup);
    let mut swapped = new.clone();
    swapped["members"] = json!([member(&ben.0, &eve.1, "viewer")]);
    mock.page(&[&records[..], &[swapped]].concat(), "y-1", false, false);
    second.sync().await.unwrap();
    let contacts = second.contacts().unwrap();
    assert_eq!(contacts[0].trust, Trust::Changed);

    // The server keeps the decisions to itself.
    let second = new_device(&setup);
    mock.page(&[new], "y-1", false, false);
    assert!(second.sync().await.unwrap().is_history_missing);
}

#[tokio::test]
async fn what_was_deleted_does_not_come_back() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    let file = queue(&setup, "a").await;
    session.run_uploads(None).await.unwrap();
    let body = mock.body(&format!("PUT /v1/files/{file}"));
    session.set_setting("theme", "1").unwrap();
    session.sync().await.unwrap();
    let mut record = saved_records(mock).remove(0);
    let file = json!({
        "type": "file", "id": file, "owner_id": session.account_id(), "revision": 90,
        "created_at": 1, "sealed_key": body["sealed_key"], "blobs": [],
        "sealed_metadata": body["sealed_metadata"],
    });
    let gone = |change: &Value| json!({"type": change["type"], "id": change["id"], "deleted": true, "revision": 50});
    record["revision"] = 50.into();
    let own = queue(&setup, "b").await;
    session.run_uploads(None).await.unwrap();
    mock.rule(|request| (request.line == "POST /v1/files/delete").then_some((204, Value::Null)));
    session
        .delete_forever(std::slice::from_ref(&own))
        .await
        .unwrap();
    let mut back = mock.body(&format!("PUT /v1/files/{own}"));
    for (field, value) in [
        ("type", json!("file")),
        ("id", json!(own)),
        ("owner_id", json!(session.account_id())),
        ("revision", json!(90)),
        ("created_at", json!(1)),
        ("blobs", json!([])),
    ] {
        back[field] = value;
    }
    mock.page(&[back], "x-0", false, false);
    assert_eq!(session.sync().await.unwrap().rejected, 1);
    mock.page(&[gone(&file), gone(&record)], "x-1", false, false);
    session.sync().await.unwrap();
    assert!(session.settings().unwrap().is_empty());
    mock.page(&[file.clone(), record.clone()], "x-2", false, false);
    assert_eq!(session.sync().await.unwrap().rejected, 2);
    // Written again by another device, a record is welcome. After the server was rebuilt a
    // file is, too, and it is reported once.
    record["revision"] = 51.into();
    mock.page(&[file.clone(), record], "x-3", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.rejected, summary.returned_files), (0, 1));
    assert_eq!(session.sync().await.unwrap().returned_files, 0);
    mock.page(&[gone(&file)], "x-4", false, false);
    session.sync().await.unwrap();
    mock.page(&[file], "x-5", false, false);
    assert_eq!(session.sync().await.unwrap().rejected, 1);
    assert_eq!(session.settings().unwrap().len(), 1);
}

#[tokio::test]
async fn half_written_originals_disappear() {
    let setup = setup().await;
    let account = setup
        .directory
        .path()
        .join("data")
        .join(setup.session.account_id());
    let partial = account.join("partial");
    std::fs::create_dir_all(&partial).unwrap();
    std::fs::write(partial.join("left"), b"plain").unwrap();
    let secret = setup.session.keychain_secret().unwrap().to_vec();
    let _resumed = Session::resume(&setup.config, secret).unwrap();
    assert!(!partial.exists());
}

#[tokio::test]
async fn a_new_recovery_key_counts_only_after_it_was_confirmed() {
    const ROUTE: &str = "PUT /v1/account/recovery";
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let valid = async || session.recovery_words().await.unwrap().to_string();
    let old = valid().await;

    // Left out, typed wrongly, or refused: the old words stay.
    let first = session.prepare_new_recovery_key().unwrap().to_string();
    let new = session.prepare_new_recovery_key().unwrap().to_string();
    assert!(old != new && first != new);
    for wrong in [&old, &first] {
        assert_eq!(
            session
                .confirm_new_recovery_key(wrong.clone(), TrustedContactChange::Remove)
                .await,
            Err(ClientError::WrongRecoveryKey)
        );
    }
    assert_eq!((mock.count(ROUTE), valid().await), (0, old.clone()));
    let answers = Arc::new(Mutex::new(vec![403, 503]));
    mock.rule(move |request| {
        let is_it = request.line == ROUTE;
        is_it
            .then(|| answers.lock().unwrap().pop())
            .flatten()
            .map(|status| {
                let code = if status == 403 {
                    "recent_login_required"
                } else {
                    "unavailable"
                };
                (status, json!({"error": {"code": code}}))
            })
    });
    // Not certain whether it was carried out. It was not.
    let failed = session
        .confirm_new_recovery_key(new.clone(), TrustedContactChange::Remove)
        .await;
    assert!(failed.unwrap_err().is_temporary());
    assert!(session.prepare_new_recovery_key().is_err());
    let state = session.recovery_key_state().await.unwrap();
    assert_eq!(state, RecoveryKeyState::OldIsValid);
    assert_eq!(valid().await, old);
    let new = session.prepare_new_recovery_key().unwrap().to_string();
    assert_eq!(
        session
            .confirm_new_recovery_key(new.clone(), TrustedContactChange::Remove)
            .await,
        Err(ClientError::RecentLoginRequired)
    );
    assert_eq!(
        session.recovery_key_state().await.unwrap(),
        RecoveryKeyState::Settled
    );

    // The answer gets lost, and the app ends.
    mock.0.lock().unwrap().lost.push(ROUTE.to_owned());
    let sent = session
        .confirm_new_recovery_key(new.clone(), TrustedContactChange::Remove)
        .await;
    if sent.is_err() {
        let secret = session.keychain_secret().unwrap().to_vec();
        let resumed = Session::resume(&setup.config, secret).unwrap();
        let state = resumed.recovery_key_state().await.unwrap();
        assert_eq!(state, RecoveryKeyState::NewIsValid);
    }
    assert_eq!(valid().await, new);

    // Also on a device that signed in before, and in what it keeps.
    let other = new_device(&setup);
    let newer = other.prepare_new_recovery_key().unwrap().to_string();
    other
        .confirm_new_recovery_key(newer.clone(), TrustedContactChange::Remove)
        .await
        .unwrap();
    assert_eq!(valid().await, newer);

    // Words that would open nothing are not shown.
    let mut broken = [1; 113];
    broken[1..].fill(7);
    mock.0.lock().unwrap().storage_record["master_key_by_recovery"] = B64.encode(broken).into();
    assert_eq!(session.recovery_words().await, Err(ClientError::Decrypt));
}

/// Queues a photo for an album. A bmp could contain a location.
async fn upload_to(setup: &Setup, session: &Session, name: &str, album: &str) -> (String, bool) {
    let photo = setup.directory.path().join(name);
    let content = if name.ends_with(".bmp") {
        [b"BM", name.as_bytes()].concat()
    } else {
        [b"\xFF\xD8\xFF\xDA\0\x02", name.as_bytes(), b"\xFF\xD9"].concat()
    };
    std::fs::write(&photo, content).unwrap();
    let mut request = upload(&photo);
    request.album_ids = vec![album.to_owned()];
    request.local_id = Some(name.to_owned());
    match session.queue_upload(request).await.unwrap() {
        Queued::Upload {
            file_id,
            is_left_out,
        } => (file_id, is_left_out),
        Queued::AlreadyThere { .. } => panic!(),
    }
}

fn link(label: &str) -> NewLink {
    NewLink {
        label: label.to_owned(),
        password: None,
        expires_at: None,
        allow_upload: false,
        upload_limit: None,
    }
}

#[tokio::test]
async fn nothing_new_gets_a_key_that_a_removed_person_knows() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    let (id, album) = shared_album(&setup, &ben).await;
    let (calm, _) = setup.new_album("ruhig").await;
    mock.page(&[album], "x-1", false, false);
    session.sync().await.unwrap();
    // The server keeps Ben, so there is no new key yet.
    session.remove_member(&id, &ben.0, false).await.unwrap_err();
    session.sync().await.unwrap();
    let members = json!([member(&ben.0, &ben.1, "viewer")]);
    let kept = with(&newest(&setup, &id), json!({"members": members}));
    let calm_state = newest(&setup, &calm);

    let second = new_device(&setup);
    let changes = [saved_records(mock), vec![kept, calm_state]].concat();
    mock.page(&changes, "y-1", false, false);
    let summary = second.sync().await.unwrap();
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    let hold = |session: &Session| session.album(&id).unwrap().hold;
    assert_eq!(hold(&second), Some(AlbumHold::UnexpectedMembers));

    let add = format!("POST /v1/albums/{id}/entries");
    let records = format!("POST /v1/albums/{id}/records");
    for device in [session, &second] {
        let name = if std::ptr::eq(device, session) {
            "one"
        } else {
            "two"
        };
        let (file, is_left_out) = upload_to(&setup, device, name, &id).await;
        assert!(!is_left_out);
        let run = device.run_uploads(None).await.unwrap();
        assert_eq!((run.failed, run.blocked, run.waiting), (0, 0, 1));
        let sent = mock.body(&format!("PUT /v1/files/{file}"));
        assert_eq!(sent["album_entries"], json!([]));
        assert_eq!(device.safe_to_remove_local_ids().unwrap(), [name]);
        let waiting = &device.uploads().unwrap()[0];
        assert_eq!(waiting.error.as_deref(), Some("album_on_hold"));
        let files = std::slice::from_ref(&file);
        let added = device.add_to_album(&id, files, true).await;
        assert_eq!(added, Ok(Added::Later));
        device.set_like(&id, &file, true).unwrap();
        device.set_like(&calm, &file, true).unwrap();
        assert!(device.sync().await.is_ok());
        let rename = AlbumEdit {
            name: Some("Geheim".to_owned()),
            ..AlbumEdit::default()
        };
        assert!(device.edit_album(&id, rename).await.is_err());
        assert!(device.create_link(&id, link("x"), true).await.is_err());
        let put = format!("PUT /v1/albums/{id}");
        assert_eq!(mock.count(&put), mock.count(&format!("{put}/members/")) + 2);
    }
    assert_eq!((mock.count(&add), mock.count(&records)), (0, 0));
    assert_eq!(mock.count("PUT /v1/links/"), 0);
    assert_eq!(mock.count(&format!("POST /v1/albums/{calm}/records")), 2);

    // The server lets go. The key is renewed, and what has waited is done.
    let gone = newest(&setup, &id);
    mock.rule({
        let records = records.clone();
        move |request| {
            let list = request.body["records"].as_array()?;
            let done = |record: &Value| json!({"id": record["id"], "revision": 1});
            let results: Vec<Value> = list.iter().map(done).collect();
            (request.line == records).then(|| (200, json!({"results": results})))
        }
    });
    mock.page(&[gone], "y-2", false, false);
    second.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2);
    assert_eq!(hold(&second), None);
    assert_eq!((mock.count(&add), mock.count(&records)), (1, 1));
    assert_eq!(mock.body(&add)["key_revision"], 4);
    assert!(second.uploads().unwrap().is_empty());

    let renewed = newest(&setup, &id);
    mock.page(&[renewed], "x-3", false, false);
    session.sync().await.unwrap();
    assert_eq!((mock.count(&add), mock.count(&records)), (2, 2));
    assert_eq!(mock.body(&add)["key_revision"], 4);
}

#[tokio::test]
async fn one_member_does_not_keep_the_new_key_from_the_others() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, cora, dora) = (person(), person(), person());
    let new_ben = person();
    let of = |person: &NewAccount| (id_of(person), identity_of(person));
    let known = vec![
        ("ben@example.org", of(&ben).0, of(&ben).1),
        ("cora@example.org", of(&cora).0, of(&cora).1),
        ("dora@example.org", of(&dora).0, of(&dora).1),
    ];
    accept_albums(&setup, known);
    let (id, _) = setup.new_album("Sommer").await;
    let mut members = Vec::new();
    for (n, person) in [&ben, &cora, &dora].into_iter().enumerate() {
        let email = ["ben", "cora", "dora"][n].to_owned() + "@example.org";
        let contact = session.find_contact(&email).await.unwrap();
        session
            .invite(&id, &contact.account_id, AlbumRole::Viewer, false)
            .await
            .unwrap();
        let mut entry = member(&of(person).0, &of(person).1, "viewer");
        entry["email"] = email.into();
        members.push(entry);
        let album = with(&newest(&setup, &id), json!({"members": members}));
        mock.page(&[album], "x", false, false);
        session.sync().await.unwrap();
    }
    assert_eq!(mock.count(&rekey(&id)), 3);

    // Dora is removed. Ben has another key now, Cora only another address.
    let anna: photo_core::PublicIdentity = {
        let record = mock.0.lock().unwrap().storage_record.clone();
        let bytes = B64.decode(record["public_identity"].as_str().unwrap());
        photo_core::PublicIdentity::from_bytes(&bytes.unwrap()).unwrap()
    };
    let album_id = hex::decode(&id).unwrap();
    let key_for = |person: &NewAccount| {
        let sent = mock.body(&rekey(&id))["members"].clone();
        let own = |entry: &&Value| entry["account_id"] == id_of(person);
        let shared = sent.as_array().unwrap().iter().find(own)?["shared_key"].clone();
        let shared = B64.decode(shared.as_str().unwrap()).unwrap();
        let identity = person.unlocked.identity();
        let opened = identity.open_album_key_at(&anna, &album_id, &shared).ok()?;
        Some(opened.1)
    };
    members[0]["public_identity"] = identity_of(&new_ben);
    members[1]["email"] = "cora.neu@example.org".into();
    members.pop();
    let album = with(&newest(&setup, &id), json!({"members": members}));
    mock.page(&[album], "x-9", false, false);
    let summary = session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 4);
    assert_eq!(summary.blocked_album_ids, std::slice::from_ref(&id));
    assert_eq!(session.album(&id).unwrap().hold, None);
    assert_eq!(key_for(&cora), Some(5));
    assert_eq!((key_for(&ben), key_for(&dora)), (None, None));

    // Nothing more happens until the person says that this is Ben.
    let album = with(&newest(&setup, &id), json!({"members": members}));
    mock.page(std::slice::from_ref(&album), "x-10", false, false);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 4);
    let contact = session.contact(&id_of(&ben)).unwrap();
    assert_eq!(contact.trust, Trust::Changed);
    session
        .verify_contact(&contact.account_id, &contact.safety_code)
        .unwrap();
    mock.page(&[album], "x-11", false, true);
    let summary = session.sync().await.unwrap();
    assert!(summary.blocked_album_ids.is_empty());
    assert_eq!(mock.count(&rekey(&id)), 5);
    let sent = mock.body(&rekey(&id))["members"].clone();
    let shared = |entry: &Value| B64.decode(entry["shared_key"].as_str().unwrap()).unwrap();
    let entries = sent.as_array().unwrap();
    let for_ben = entries.iter().find(|e| e["account_id"] == id_of(&ben));
    let identity = new_ben.unlocked.identity();
    let opened = identity.open_album_key_at(&anna, &album_id, &shared(for_ben.unwrap()));
    assert_eq!(opened.unwrap().1, 6);
    assert_eq!(key_for(&cora), Some(6));
}

#[tokio::test]
async fn another_device_knows_the_links_of_an_album() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    accept_uploads(&setup, |_| None);
    let (id, _) = setup.new_album("Sommer").await;
    session.sync().await.unwrap();
    let stays = session.create_link(&id, link("a"), false).await.unwrap();
    let goes = session.create_link(&id, link("b"), false).await.unwrap();
    session.sync().await.unwrap();
    let sent = mock.body(&format!("PUT /v1/links/{}", stays.id));
    mock.rule({
        let mut link = sent.clone();
        link["id"] = stays.id.clone().into();
        link["views"] = 0.into();
        link["created_at"] = 1.into();
        move |request| {
            (request.line == "GET /v1/links").then(|| (200, json!({"links": [link.clone()]})))
        }
    });

    let second = new_device(&setup);
    let album = newest(&setup, &id);
    // The records are still missing when the first photo is queued.
    mock.page(std::slice::from_ref(&album), "y-1", true, false);
    mock.rule({
        let count = Mutex::new(0);
        let is_done = std::sync::atomic::AtomicBool::new(false);
        move |request| {
            if request.line != "GET /v1/changes"
                || is_done.load(std::sync::atomic::Ordering::Relaxed)
            {
                return None;
            }
            let mut count = count.lock().unwrap();
            *count += 1;
            if *count < 2 {
                return None;
            }
            is_done.store(true, std::sync::atomic::Ordering::Relaxed);
            Some((503, json!({})))
        }
    });
    assert!(second.sync().await.is_err());
    assert!(upload_to(&setup, &second, "early.bmp", &id).await.1);
    mock.page(&saved_records(mock), "y-2", false, false);
    second.sync().await.unwrap();
    let (file, is_left_out) = upload_to(&setup, &second, "place.bmp", &id).await;
    assert!(is_left_out);
    second.run_uploads(None).await.unwrap();
    let sent = mock.body(&format!("PUT /v1/files/{file}"));
    assert_eq!(sent["album_entries"], json!([]));
    assert_eq!(mock.count(&format!("POST /v1/albums/{id}/entries")), 0);

    // The first device renews the key and is gone before it repairs the links.
    let put = format!("PUT /v1/links/{}", stays.id);
    let before = mock.count(&put);
    mock.0.lock().unwrap().lost = vec![rekey(&id)];
    assert!(session.delete_link(&goes.id).await.is_err());
    assert_eq!(mock.count(&put), before);
    let renewed = newest(&setup, &id);
    mock.page(std::slice::from_ref(&renewed), "y-3", false, false);
    second.sync().await.unwrap();
    assert_eq!(mock.count(&put), before + 1);
    assert_eq!(mock.body(&put)["key_revision"], renewed["key_revision"]);
}

#[tokio::test]
async fn the_recovery_key_only_goes_to_the_person_that_was_shown() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, eve) = (other_identity(), other_identity());
    let known = vec![
        ("ben@example.org", ben.0.clone(), ben.1.clone()),
        ("eve@example.org", eve.0.clone(), eve.1.clone()),
    ];
    accept_albums(&setup, known);
    for email in ["ben@example.org", "eve@example.org"] {
        let contact = session.find_contact(email).await.unwrap();
        session
            .verify_contact(&contact.account_id, &contact.safety_code)
            .unwrap();
    }
    let named = Arc::new(Mutex::new(eve.0.clone()));
    let storage = mock.0.lock().unwrap().storage_record.clone();
    mock.rule({
        let named = Arc::clone(&named);
        move |request| {
            (request.line == "GET /v1/account").then(|| {
                let contact = json!({
                    "account_id": *named.lock().unwrap(), "email": "ben@example.org",
                    "wait_days": 7, "requested_at": null, "available_at": null,
                });
                let account = json!({
                    "account_id": storage["account_id"], "email": "anna@example.org",
                    "used_bytes": 0, "quota_bytes": null, "trusted_contact": contact,
                    "storage_record": storage,
                });
                (200, account)
            })
        }
    });
    let shown = session.account().await.unwrap().trusted_contact.unwrap();
    assert_eq!(shown.email, "eve@example.org", "not what the server claims");
    let words = session.prepare_new_recovery_key().unwrap().to_string();
    let keep = || TrustedContactChange::Keep {
        account_id: ben.0.clone(),
    };
    let result = session
        .confirm_new_recovery_key(words.clone(), keep())
        .await;
    assert_eq!(result, Err(ClientError::Conflict));
    assert_eq!(mock.count("PUT /v1/account/recovery"), 0);
    *named.lock().unwrap() = ben.0.clone();
    session
        .confirm_new_recovery_key(words, keep())
        .await
        .unwrap();
    let sent = mock.body("PUT /v1/account/recovery");
    assert_eq!(sent["trusted_contact"]["account_id"], json!(ben.0));
}

#[tokio::test]
async fn an_album_can_be_written_back_to_a_restored_server() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let (ben, eve) = (other_identity(), other_identity());
    let people = vec![
        ("ben@example.org", ben.0.clone(), ben.1.clone()),
        ("eve@example.org", eve.0.clone(), eve.1.clone()),
    ];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    // The backup: shared with Eve. Afterwards she is removed and Ben joins.
    let (id, old) = {
        let (id, _) = setup.new_album("Sommer").await;
        session.find_contact("eve@example.org").await.unwrap();
        session
            .invite(&id, &eve.0, AlbumRole::Viewer, false)
            .await
            .unwrap();
        let members = json!([member(&eve.0, &eve.1, "viewer")]);
        let old = with(&newest(&setup, &id), json!({"members": members}));
        (id, old)
    };
    mock.page(std::slice::from_ref(&old), "x-1", false, false);
    session.sync().await.unwrap();
    let mut left = old.clone();
    left["members"] = json!([]);
    mock.page(&[left], "x-2", false, false);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2);
    session.find_contact("ben@example.org").await.unwrap();
    session
        .invite(&id, &ben.0, AlbumRole::Contributor, false)
        .await
        .unwrap();

    mock.page(std::slice::from_ref(&old), "z-1", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    let info = session.album(&id).unwrap();
    assert_eq!(info.hold, Some(AlbumHold::OlderState));
    let (file, _) = upload_to(&setup, session, "new", &id).await;
    let run = session.run_uploads(None).await.unwrap();
    assert_eq!((run.failed, run.blocked, run.waiting), (0, 0, 1));
    let sent = mock.body(&format!("PUT /v1/files/{file}"));
    assert_eq!(sent["album_entries"], json!([]));
    let invited = session.invite(&id, &ben.0, AlbumRole::Viewer, true).await;
    assert!(invited.is_err());
    assert_eq!(mock.count(&rekey(&id)), 3);

    // Nothing happens without the person. Then Eve goes, and Ben is back.
    let mut without = old.clone();
    without["members"] = json!([]);
    // One page for the start, the other for after Eve was removed.
    mock.page(std::slice::from_ref(&old), "z-2", false, false);
    mock.page(&[without], "z-3", false, false);
    session.restore_album(&id).await.unwrap();
    let removed = format!("DELETE /v1/albums/{id}/members/{}", eve.0);
    assert_eq!(mock.count(&removed), 1);
    assert_eq!(mock.count(&rekey(&id)), 4);
    let sent = mock.body(&rekey(&id));
    assert_eq!(
        (&sent["revision"], &sent["members"]),
        (&json!(2), &json!([]))
    );
    assert_eq!(
        mock.count(&format!("PUT /v1/albums/{id}/members/{}", ben.0)),
        2
    );
    let members = json!([member(&ben.0, &ben.1, "contributor")]);
    let album = with(&newest(&setup, &id), json!({"members": members}));
    mock.page(std::slice::from_ref(&album), "z-4", false, false);
    let summary = session.sync().await.unwrap();
    assert!(summary.tampered_album_ids.is_empty());
    let info = session.album(&id).unwrap();
    assert_eq!((info.hold, info.count, info.members.len()), (None, 1, 1));
    assert!(session.uploads().unwrap().is_empty());

    let second = new_device(&setup);
    session.sync().await.unwrap();
    let all = [saved_records(mock), vec![album]].concat();
    mock.page(&all, "y-1", false, false);
    let summary = second.sync().await.unwrap();
    assert!(summary.tampered_album_ids.is_empty());
    assert_eq!(second.album(&id).unwrap().hold, None);
}

#[tokio::test]
async fn one_album_with_a_problem_does_not_stop_the_others() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    let (first, mut one) = shared_album(&setup, &ben).await;
    let (second, mut two) = shared_album(&setup, &ben).await;
    mock.page(&[one.clone(), two.clone()], "x-1", false, false);
    session.sync().await.unwrap();
    {
        let line = rekey(&first);
        let refuse = move |request: &Request| (request.line == line).then(|| (409, json!({})));
        mock.0.lock().unwrap().rules.insert(0, Box::new(refuse));
    }
    one["members"] = json!([]);
    two["members"] = json!([]);
    mock.page(&[one, two], "x-2", false, false);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&second)), 2);
    let hold = |id: &str| session.album(id).unwrap().hold;
    assert_eq!(hold(&first), Some(AlbumHold::RenewingKey));
    assert_eq!(hold(&second), None);
    assert_eq!(
        session.create_link(&first, link("x"), true).await.err(),
        Some(ClientError::Conflict)
    );
}

#[tokio::test]
async fn a_new_sign_in_reports_words_that_are_still_open() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    session.sync().await.unwrap();
    let words = session.prepare_new_recovery_key().unwrap().to_string();
    mock.0.lock().unwrap().lost = vec!["PUT /v1/account/recovery".to_owned()];
    let result = session
        .confirm_new_recovery_key(words, TrustedContactChange::Remove)
        .await;
    assert!(result.unwrap_err().is_temporary());

    let second = new_device(&setup);
    let state = async || second.recovery_key_state().await.unwrap();
    assert_eq!(state().await, RecoveryKeyState::Settled);
    mock.page(&saved_records(mock), "y-1", false, false);
    second.sync().await.unwrap();
    assert_eq!(state().await, RecoveryKeyState::CheckWords);
    assert_eq!(state().await, RecoveryKeyState::Settled);
}

#[tokio::test]
async fn a_television_counts_as_sharing_on_every_device() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    let (id, _) = setup.new_album("Sommer").await;
    let screen = person();
    let identity = identity_of(&screen);
    mock.rule(move |request| match request.line.as_str() {
        "GET /v1/tv/ABCD2345" => Some((200, json!({"public_key": identity}))),
        "PUT /v1/tv/ABCD2345" | "DELETE /v1/tv/ABCD2345" => Some((204, Value::Null)),
        _ => None,
    });
    let (_, is_left_out) = upload_to(&setup, session, "before.bmp", &id).await;
    assert!(!is_left_out);
    let television = session.find_television("ABCD2345").await.unwrap();
    session.show_on_television(&television, &id).await.unwrap();
    let second = new_device(&setup);
    let album = newest(&setup, &id);
    let all = [saved_records(mock), vec![album]].concat();
    mock.page(&all, "y-1", false, false);
    second.sync().await.unwrap();
    for (device, name) in [(session, "a.bmp"), (&second, "b.bmp")] {
        assert!(upload_to(&setup, device, name, &id).await.1);
    }
    session.stop_television(&television).await.unwrap();
    assert!(!upload_to(&setup, session, "after.bmp", &id).await.1);
}

#[tokio::test]
async fn a_file_that_cannot_be_read_protects_no_other_place() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    accept_uploads(&setup, |_| None);
    let (id, body) = setup.new_album("Sommer").await;
    let (file, _) = upload_to(&setup, session, "place.bmp", &id).await;
    session.run_uploads(None).await.unwrap();
    assert_eq!(session.album(&id).unwrap().count, 1);
    let damaged = "ab".repeat(16);
    let changes = [
        json!({
            "type": "file", "id": damaged, "owner_id": session.account_id(), "revision": 1,
            "created_at": 1, "sealed_key": "AAAA", "sealed_metadata": "AAAA", "blobs": [],
        }),
        json!({
            "type": "entry", "album_id": id, "file_id": damaged, "sealed_file_key": "AAAA",
            "added_at": 1,
        }),
        {
            let eve = other_identity();
            let mut album = setup.album(&id, 1, 1, &body);
            album["members"] = json!([member(&eve.0, &eve.1, "viewer")]);
            album
        },
    ];
    mock.page(&changes, "x-1", false, false);
    let summary = session.sync().await.unwrap();
    assert_eq!(summary.left_out_file_ids, std::slice::from_ref(&file));
    let removed = mock.body(&format!("POST /v1/albums/{id}/entries/remove"));
    assert_eq!(removed["file_ids"], json!([file]));
}

#[tokio::test]
async fn the_reason_of_a_refused_registration_is_passed_on() {
    let setup = setup().await;
    let answers = Arc::new(Mutex::new(Value::Null));
    setup.mock.rule({
        let answers = Arc::clone(&answers);
        move |request| {
            let error = answers.lock().unwrap().clone();
            (request.line == "POST /v1/accounts").then(|| (400, json!({"error": error})))
        }
    });
    let connection = Connection::new(&setup.config).unwrap();
    let other = |code: &str| ClientError::Server {
        code: code.to_owned(),
    };
    for (code, reason, expected) in [
        (
            "invalid_request",
            json!("wrong_code"),
            ClientError::WrongCode,
        ),
        (
            "invalid_request",
            json!("wrong_invite"),
            ClientError::WrongInvite,
        ),
        (
            "invalid_request",
            json!("something new"),
            other("invalid_request"),
        ),
        ("invalid_request", Value::Null, other("invalid_request")),
        (
            "something_else",
            json!("wrong_code"),
            other("something_else"),
        ),
    ] {
        *answers.lock().unwrap() = json!({"code": code, "message": "", "reason": reason});
        let proof = RegistrationProof::EmailCode {
            code: "123456".to_owned(),
        };
        let password = "a long password".to_owned();
        let result = connection
            .register("ben@example.org", proof, None, password)
            .await;
        assert_eq!(result.err(), Some(expected));
    }
}

fn identity_of_session(mock: &Mock) -> photo_core::PublicIdentity {
    let world = mock.0.lock().unwrap();
    let identity = world.storage_record["public_identity"].as_str().unwrap();
    photo_core::PublicIdentity::from_bytes(&B64.decode(identity).unwrap()).unwrap()
}

/// An album someone else has shared with this account. `key` also counts the keys.
fn foreign(setup: &Setup, owner: &NewAccount, id: &str, revision: i64, key: u8) -> Value {
    let id_bytes = hex::decode(id).unwrap();
    let album_key = photo_core::Key::from_slice(&[key; 32]).unwrap();
    let me = identity_of_session(&setup.mock);
    let identity = owner.unlocked.identity();
    let shared = identity
        .share_album_key_at(&me, &id_bytes, key.into(), &album_key)
        .unwrap();
    let context = photo_core::Context::new([b"album", &id_bytes]);
    let text = br#"{"v":1,"name":"Familie"}"#;
    let purpose = photo_core::Purpose::Metadata;
    let sealed = photo_core::seal(&album_key, purpose, &context, text).unwrap();
    json!({
        "type": "album", "id": id, "owner_id": id_of(owner), "owner_email": "ben@example.org",
        "role": "contributor", "revision": revision, "key_revision": revision,
        "shared_key": B64.encode(shared), "sealed_metadata": B64.encode(sealed),
        "owner_public_identity": identity_of(owner), "members": [],
    })
}

fn comment(album: &str, author: &str, key: u8, text: &str) -> Value {
    let (id, album_bytes) = ("cd".repeat(16), hex::decode(album).unwrap());
    let context = photo_core::Context::new([
        album_bytes.as_slice(),
        &hex::decode(&id).unwrap(),
        &hex::decode(author).unwrap(),
    ]);
    let key = photo_core::Key::from_slice(&[key; 32]).unwrap();
    let text = json!({"v": 1, "kind": "comment", "text": text, "at": 1});
    let purpose = photo_core::Purpose::AlbumRecord;
    let sealed = photo_core::seal(&key, purpose, &context, text.to_string().as_bytes()).unwrap();
    json!({"type": "record", "id": id, "album_id": album, "author_id": author, "revision": 1,
        "sealed": B64.encode(sealed)})
}

#[tokio::test]
async fn whoever_joins_opens_nothing_from_before() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = person();
    let people = vec![("ben@example.org", id_of(&ben), identity_of(&ben))];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    let (damaged, good) = (queue(&setup, "damaged").await, queue(&setup, "good").await);
    session.run_uploads(None).await.unwrap();
    let (id, _) = setup.new_album("Sommer").await;
    let both = [damaged.clone(), good.clone()];
    session.add_to_album(&id, &both, false).await.unwrap();
    session.add_comment(&id, Some(&good), "a", None).unwrap();
    let kept = mock.body(&format!("POST /v1/albums/{id}/entries"))["entries"].clone();
    mock.rule({
        let records = format!("POST /v1/albums/{id}/records");
        move |request| {
            let list = request.body["records"].as_array()?;
            let done = |record: &Value| json!({"id": record["id"], "revision": 1});
            let results: Vec<Value> = list.iter().map(done).collect();
            (request.line == records).then(|| (200, json!({"results": results})))
        }
    });
    session.sync().await.unwrap();
    session.find_contact("ben@example.org").await.unwrap();
    session
        .invite(&id, &id_of(&ben), AlbumRole::Viewer, true)
        .await
        .unwrap();

    let album_id = hex::decode(&id).unwrap();
    let sent = mock.body(&format!("PUT /v1/albums/{id}/members/"));
    let shared = B64.decode(sent["shared_key"].as_str().unwrap()).unwrap();
    let me = identity_of_session(mock);
    let identity = ben.unlocked.identity();
    let (key, _) = identity.open_album_key_at(&me, &album_id, &shared).unwrap();
    let context = photo_core::Context::new([b"album", &album_id]);
    let metadata = newest(&setup, &id)["sealed_metadata"].clone();
    let metadata = B64.decode(metadata.as_str().unwrap()).unwrap();
    let purpose = photo_core::Purpose::Metadata;
    let metadata = photo_core::open(&key, purpose, &context, &metadata).unwrap();
    let metadata: Value = serde_json::from_slice(&metadata).unwrap();
    // Every key anywhere in it.
    let mut keys = vec![key.clone()];
    let mut open = vec![&metadata];
    while let Some(value) = open.pop() {
        match value {
            Value::Array(items) => open.extend(items),
            Value::Object(fields) => open.extend(fields.values()),
            Value::String(text) => keys.extend(
                B64.decode(text)
                    .ok()
                    .and_then(|bytes| photo_core::Key::from_slice(&bytes).ok()),
            ),
            _ => {}
        }
    }
    let opens = |entry: &Value| {
        let file = hex::decode(entry["file_id"].as_str().unwrap()).unwrap();
        let sealed = B64
            .decode(entry["sealed_file_key"].as_str().unwrap())
            .unwrap();
        let context = photo_core::Context::new([album_id.as_slice(), &file]);
        let purpose = photo_core::Purpose::FileKeyInAlbum;
        keys.iter()
            .any(|key| photo_core::open_key(key, purpose, &context, &sealed).is_ok())
    };
    for entry in kept.as_array().unwrap() {
        assert!(!opens(entry), "sealed before Ben joined");
    }
    let current = mock.body(&rekey(&id))["entries"].clone();
    assert_eq!(current.as_array().unwrap().len(), 1);
    assert!(opens(&current[0]) && current[0]["file_id"] == json!(good));

    // The owner's own comment is sealed again, so that Ben can read it.
    let members = json!([member(&id_of(&ben), &identity_of(&ben), "viewer")]);
    let album = with(&newest(&setup, &id), json!({"members": members}));
    mock.page(&[album], "x-1", false, false);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&format!("POST /v1/albums/{id}/records")), 2);
    let record = mock.body(&format!("POST /v1/albums/{id}/records"))["records"][0].clone();
    let context = photo_core::Context::new([
        album_id.as_slice(),
        &hex::decode(record["id"].as_str().unwrap()).unwrap(),
        &hex::decode(session.account_id()).unwrap(),
    ]);
    let sealed = B64.decode(record["sealed"].as_str().unwrap()).unwrap();
    let purpose = photo_core::Purpose::AlbumRecord;
    assert!(photo_core::open(&key, purpose, &context, &sealed).is_ok());
    session.sync().await.unwrap();
    assert_eq!(mock.count(&format!("POST /v1/albums/{id}/records")), 2);

    // A link gets a key of its own as well.
    session.create_link(&id, link("a"), false).await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2);
}

#[tokio::test]
async fn a_member_keeps_reading_what_it_could_read_before() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    accept_uploads(&setup, |_| None);
    let owner = person();
    let id = "ab".repeat(16);
    mock.page(&[foreign(&setup, &owner, &id, 1, 1)], "x-1", false, false);
    session.sync().await.unwrap();
    let file = queue(&setup, "one").await;
    session.run_uploads(None).await.unwrap();
    let files = std::slice::from_ref(&file);
    session.add_to_album(&id, files, false).await.unwrap();
    let add = format!("POST /v1/albums/{id}/entries");
    let old = mock.body(&add)["entries"][0].clone();

    // The owner has renewed the key without the photo, which was in this account's trash. A
    // comment of someone who is offline still has the old key.
    let changes = [
        foreign(&setup, &owner, &id, 2, 2),
        json!({
            "type": "entry", "album_id": id, "file_id": file, "added_at": 1,
            "sealed_file_key": old["sealed_file_key"],
        }),
        comment(&id, &id_of(&owner), 1, "alt"),
    ];
    mock.page(&changes, "x-2", false, false);
    session.sync().await.unwrap();
    let texts = |session: &Session| -> Vec<String> {
        let comments = session.comments(&id, None).unwrap();
        comments.into_iter().map(|comment| comment.text).collect()
    };
    assert_eq!(texts(session), ["alt"]);
    assert_eq!(session.album(&id).unwrap().count, 1);
    assert_eq!(mock.count(&add), 2, "sealed again");
    assert_eq!(mock.body(&add)["key_revision"], 2);
    session.sync().await.unwrap();
    assert_eq!(mock.count(&add), 2);

    // Also on the next device, whatever comes first.
    let second = new_device(&setup);
    mock.page(&[&changes[..1], &changes[2..]].concat(), "y-1", true, false);
    mock.page(&saved_records(mock), "y-2", false, false);
    second.sync().await.unwrap();
    assert_eq!(texts(&second), ["alt"]);
}

#[tokio::test]
async fn an_album_never_gets_another_owner() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    accept_uploads(&setup, |_| None);
    let (owner, mallory) = (person(), person());
    let id = "ab".repeat(16);
    mock.page(&[foreign(&setup, &owner, &id, 1, 1)], "x-1", false, false);
    session.sync().await.unwrap();
    let (file, _) = upload_to(&setup, session, "a.jpg", &id).await;
    let own = setup.new_album("Privat").await.0;

    let gone = |id: &str| json!({"type": "album", "id": id, "deleted": true});
    let changes = [
        gone(&id),
        foreign(&setup, &mallory, &id, 1, 7),
        gone(&own),
        foreign(&setup, &mallory, &own, 9, 7),
    ];
    mock.page(&changes, "x-2", false, false);
    let summary = session.sync().await.unwrap();
    assert_eq!(summary.rejected, 2);
    let mut tampered = summary.tampered_album_ids;
    tampered.sort();
    let mut expected = vec![id.clone(), own.clone()];
    expected.sort();
    assert_eq!(tampered, expected);
    assert!(session.album(&id).is_err() && session.album(&own).is_err());
    session.run_uploads(None).await.unwrap();
    let sent = mock.body(&format!("PUT /v1/files/{file}"));
    assert_eq!(sent["album_entries"], json!([]));

    // Another device of this account knows it too.
    let second = new_device(&setup);
    let all = [
        saved_records(mock),
        vec![foreign(&setup, &mallory, &id, 1, 7)],
    ];
    mock.page(&all.concat(), "y-1", false, false);
    assert_eq!(second.sync().await.unwrap().rejected, 1);
    assert!(second.album(&id).is_err());
}

#[tokio::test]
async fn a_decision_during_a_sync_does_not_empty_the_library() {
    let setup: &'static Setup = Box::leak(Box::new(setup().await));
    let (mock, session) = (&setup.mock, &setup.session);
    let (id, _) = setup.new_album("Bibliothek").await;
    mock.page(&[newest(setup, &id)], "c-1", false, false);
    session.sync().await.unwrap();
    let ben = other_identity().0;
    let current = Arc::new(Mutex::new(other_identity().1));
    mock.rule({
        let (ben, current) = (ben.clone(), Arc::clone(&current));
        move |request| {
            let identity = current.lock().unwrap().clone();
            (request.line == "POST /v1/people/lookup")
                .then(|| (200, json!({"account_id": ben, "public_identity": identity})))
        }
    });
    session.find_contact("ben@example.org").await.unwrap();
    *current.lock().unwrap() = other_identity().1;
    let contact = session.find_contact("ben@example.org").await.unwrap();
    let once = std::sync::atomic::AtomicBool::new(false);
    let album = newest(setup, &id);
    mock.rule(move |request| {
        if request.line != "GET /v1/changes" {
            return None;
        }
        if !once.swap(true, std::sync::atomic::Ordering::Relaxed) {
            let session = &setup.session;
            session.accept_contact(&ben, &contact.safety_code).unwrap();
        }
        // Only who starts without a position gets everything.
        let changes = if request.query.contains("after=") {
            json!([])
        } else {
            json!([album])
        };
        Some((
            200,
            json!({"changes": changes, "cursor": "c-9", "more": false}),
        ))
    });
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.missing_files, summary.missing_albums), (0, 0));
    assert_eq!(session.albums().unwrap().len(), 1);
}

#[tokio::test]
async fn a_library_does_not_vanish_without_deletions() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    session.sync().await.unwrap();
    let mut files = Vec::new();
    for name in ["1", "2", "3", "4", "5", "6"] {
        files.push(queue(&setup, name).await);
    }
    session.run_uploads(None).await.unwrap();
    let count = || session.timeline(&TimelineScope::Library).unwrap().count();
    assert_eq!(count(), 6);
    assert_eq!(session.safe_to_remove_local_ids().unwrap().len(), 6);
    let served = |id: &String| {
        let body = mock.body(&format!("PUT /v1/files/{id}"));
        json!({
            "type": "file", "id": id, "owner_id": session.account_id(), "revision": 1,
            "created_at": 1, "content_id": body["content_id"], "sealed_key": body["sealed_key"],
            "sealed_metadata": body["sealed_metadata"],
            "blobs": [{"kind": "original", "size": 100}, {"kind": "thumbnail", "size": 100}],
        })
    };
    // Photos that were deleted leave as usual, the others stay.
    let gone = json!({"type": "file", "id": files[0], "deleted": true});
    mock.page(&[served(&files[1]), gone], "b-1", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.missing_files, summary.missing_albums), (4, 0));
    assert_eq!(count(), 5);
    assert_eq!(session.safe_to_remove_local_ids().unwrap(), ["2"]);
    mock.page(&[served(&files[2])], "b-2", false, false);
    assert_eq!(session.sync().await.unwrap().missing_files, 3);
    assert_eq!(count(), 5);

    session.forget_missing().await.unwrap();
    assert_eq!(count(), 2);
    assert_eq!(session.sync().await.unwrap().missing_files, 0);
    // A single one does not have to be asked about, but it is reported once.
    files.extend([queue(&setup, "7").await, queue(&setup, "8").await]);
    files.extend([queue(&setup, "9").await]);
    session.run_uploads(None).await.unwrap();
    let changes: Vec<Value> = [1, 6, 7, 8].map(|n| served(&files[n])).to_vec();
    mock.page(&changes, "b-3", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.missing_files, summary.lost_files), (0, 1));
    assert_eq!(session.sync().await.unwrap().lost_files, 0);
    assert_eq!(count(), 4);
}

#[tokio::test]
async fn signing_in_again_keeps_the_memory_of_the_device() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    let owner = person();
    let id = "ab".repeat(16);
    mock.page(&[foreign(&setup, &owner, &id, 1, 1)], "x-1", false, false);
    session.sync().await.unwrap();
    mock.page(&[foreign(&setup, &owner, &id, 2, 2)], "x-2", false, false);
    session.sync().await.unwrap();
    let contact = session.contact(&id_of(&owner)).unwrap();
    session
        .verify_contact(&id_of(&owner), &contact.safety_code)
        .unwrap();
    session.set_setting("theme", "1").unwrap();
    queue(&setup, "waiting").await;

    accept_login(mock, mock.body("POST /v1/accounts"));
    let again = login(&setup.config, "a long password").await.unwrap();
    // The server pretends that nothing has ever happened.
    mock.page(&[], "y-0", false, false);
    mock.page(&[foreign(&setup, &owner, &id, 9, 1)], "y-1", false, false);
    let summary = again.sync().await.unwrap();
    assert_eq!(summary.rejected, 1);
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    let trust = again.contact(&id_of(&owner)).unwrap().trust;
    assert_eq!(trust, Trust::Verified);
    assert_eq!(again.settings().unwrap().len(), 1);
    assert_eq!(again.uploads().unwrap().len(), 1);
}

#[tokio::test]
async fn a_link_counts_until_the_album_has_a_new_key() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_albums(&setup, Vec::new());
    accept_uploads(&setup, |_| None);
    let (id, _) = setup.new_album("Sommer").await;
    let short = NewLink {
        expires_at: Some(now() + 1500),
        ..link("a")
    };
    session.create_link(&id, short, false).await.unwrap();
    session.sync().await.unwrap();
    // The server loses the album for a moment.
    let gone = json!({"type": "album", "id": id, "deleted": true});
    mock.page(&[gone, newest(&setup, &id)], "x-1", false, false);
    session.sync().await.unwrap();
    assert!(upload_to(&setup, session, "with.bmp", &id).await.1);

    tokio::time::sleep(std::time::Duration::from_millis(1600)).await;
    assert_eq!(
        session.album(&id).unwrap().hold,
        Some(AlbumHold::RenewingKey)
    );
    session.sync().await.unwrap();
    assert_eq!(mock.count(&rekey(&id)), 2, "visitors know the key before");
    assert_eq!(session.album(&id).unwrap().hold, None);
    assert!(!upload_to(&setup, session, "after.bmp", &id).await.1);
}

#[tokio::test]
async fn an_older_private_record_changes_nothing() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    session.set_setting("theme", "1").unwrap();
    session.sync().await.unwrap();
    let old = saved_records(mock);
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    session.set_setting("theme", "2").unwrap();
    session.set_setting("other", "3").unwrap();
    session.sync().await.unwrap();
    let before = mock.count("POST /v1/records");
    let old: Vec<Value> = old
        .iter()
        .map(|record| with(record, json!({"revision": 9})))
        .collect();
    mock.page(&old, "x-1", false, false);
    session.sync().await.unwrap();
    let values: Vec<String> = session
        .settings()
        .unwrap()
        .into_iter()
        .map(|setting| setting.value_json)
        .collect();
    assert_eq!(values, ["3", "2"]);
    assert_eq!(mock.count("POST /v1/records"), before + 1, "written back");
    // Something unreadable takes nothing away either.
    let broken = with(&old[0], json!({"revision": 10, "sealed": "AAAA"}));
    mock.page(&[broken], "x-2", false, false);
    assert_eq!(session.sync().await.unwrap().rejected, 1);
    assert_eq!(session.settings().unwrap().len(), 2);
}

#[tokio::test]
async fn nothing_gets_into_an_album_whose_owner_has_moved() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let eve = other_identity();
    let people = vec![("ben@example.org", eve.0.clone(), eve.1.clone())];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    let owner = person();
    let id = "ab".repeat(16);
    mock.page(&[foreign(&setup, &owner, &id, 1, 1)], "x-1", false, false);
    session.sync().await.unwrap();
    assert!(!session.album(&id).unwrap().owner_changed);
    // The server says that the address belongs to Eve.
    session.find_contact("ben@example.org").await.unwrap();
    assert!(session.album(&id).unwrap().owner_changed);
    let (file, _) = upload_to(&setup, session, "a.jpg", &id).await;
    let run = session.run_uploads(None).await.unwrap();
    assert_eq!((run.failed, run.waiting), (0, 1));
    let sent = mock.body(&format!("PUT /v1/files/{file}"));
    assert_eq!(sent["album_entries"], json!([]));

    let contact = session.contact(&id_of(&owner)).unwrap();
    session
        .accept_contact(&contact.account_id, &contact.safety_code)
        .unwrap();
    mock.page(&[], "x-2", false, false);
    mock.page(&[foreign(&setup, &owner, &id, 1, 1)], "x-3", false, false);
    session.sync().await.unwrap();
    assert!(!session.album(&id).unwrap().owner_changed);
    assert_eq!(mock.count(&format!("POST /v1/albums/{id}/entries")), 1);
}

#[tokio::test]
async fn unreadable_guest_photos_are_shown_and_can_be_rejected() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let item = |id: String| {
        json!({
            "id": id, "link_id": "ab".repeat(16), "album_id": "cd".repeat(16),
            "guest_key": "AAAA", "sealed_metadata": "AAAA", "created_at": 5,
            "blobs": [{"kind": "original", "size": 7}],
        })
    };
    mock.rule(move |request| match request.line.as_str() {
        "GET /v1/inbox" => {
            let is_second = request.query.contains("after=p2");
            let page = if is_second {
                json!({"items": [item("22".repeat(16))]})
            } else {
                json!({"items": [item("11".repeat(16))], "next": "p2"})
            };
            Some((200, page))
        }
        line if line.starts_with("DELETE /v1/inbox/") => Some((204, Value::Null)),
        _ => None,
    });
    let inbox = session.inbox().await.unwrap();
    assert_eq!(inbox.len(), 2);
    assert!(inbox.iter().all(|file| file.is_unreadable));
    assert_eq!((inbox[1].original_bytes, inbox[1].received_at), (7, 5));
    let opened = session
        .open_inbox_media(&inbox[1].id, MediaKind::Original)
        .await;
    assert!(opened.is_err());
    session.reject_inbox_file(&inbox[1].id).await.unwrap();
}

#[tokio::test]
async fn small_wishes_of_the_app() {
    let setup = setup().await;
    let session = &setup.session;
    accept_uploads(&setup, |_| None);
    let photo = setup.directory.path().join("a");
    std::fs::write(&photo, b"\xFF\xD8\xFF\xDA\0\x02a\xFF\xD9").unwrap();
    let mut request = upload(&photo);
    request.caption = Some("Am See".to_owned());
    let mut too_long = request.clone();
    too_long.caption = Some("x".repeat(4001));
    assert!(session.queue_upload(too_long).await.is_err());
    let Queued::Upload { file_id, .. } = session.queue_upload(request).await.unwrap() else {
        panic!()
    };
    session.run_uploads(None).await.unwrap();
    let caption = session.file(&file_id).unwrap().caption;
    assert_eq!(caption.as_deref(), Some("Am See"));

    let nobody = "0".repeat(32);
    assert!(matches!(
        session.album(&nobody),
        Err(ClientError::InvalidInput { .. })
    ));
}

/// An own file as an older version has left it, and its blob.
fn stored_as_unsafe(setup: &Setup, id: &str, original: &[u8]) -> (Value, Vec<u8>) {
    let sizes = json!({"original": original.len()});
    stored_with(setup, id, original, &sizes)
}

fn stored_with(setup: &Setup, id: &str, original: &[u8], sizes: &Value) -> (Value, Vec<u8>) {
    let secret = setup.session.keychain_secret().unwrap().to_vec();
    let secret: Value = serde_json::from_slice(&secret).unwrap();
    let text = |value: &Value| B64.decode(value.as_str().unwrap()).unwrap();
    let record = &secret["storage_record"];
    let account = hex::decode(setup.session.account_id()).unwrap();
    let storage = photo_core::StorageRecord {
        account_id: photo_core::AccountId(account.clone().try_into().unwrap()),
        master_key_by_recovery: text(&record["master_key_by_recovery"]),
        recovery_key_by_master: text(&record["recovery_key_by_master"]),
        identity_by_master: text(&record["identity_by_master"]),
        public_identity: identity_of_session(&setup.mock),
    };
    let master = photo_core::Key::from_slice(&text(&secret["master_key"])).unwrap();
    let unlocked = photo_core::Unlocked::with_master_key(&storage, master).unwrap();
    let id_bytes = hex::decode(id).unwrap();
    let key = photo_core::Key::generate().unwrap();
    let context = photo_core::Context::new([account.as_slice(), &id_bytes]);
    let purpose = photo_core::Purpose::FileKeyInStorage;
    let storage_key = unlocked.storage_key().unwrap();
    let sealed_key = photo_core::seal_key(&storage_key, purpose, &context, &key).unwrap();
    let metadata = json!({
        "v": 1, "name": "a.jpg", "mime": "image/jpeg", "media": "photo", "taken_at": 5,
        "width": 1, "height": 1, "blobs": sizes,
    });
    let context = photo_core::Context::new([b"file", id_bytes.as_slice()]);
    let purpose = photo_core::Purpose::Metadata;
    let metadata = metadata.to_string();
    let metadata = photo_core::seal(&key, purpose, &context, metadata.as_bytes()).unwrap();
    let kind = photo_core::Kind::Original;
    let chunk = photo_core::ChunkSize::LARGE;
    let app = photo_core::App::Photos;
    let blob = photo_core::encrypt(&key, app, kind, chunk, original).unwrap();
    let file = json!({
        "type": "file", "id": id, "owner_id": setup.session.account_id(), "revision": 1,
        "created_at": 1, "content_id": B64.encode([1; 32]), "sealed_key": B64.encode(sealed_key),
        "sealed_metadata": B64.encode(metadata),
        "blobs": [{"kind": "original", "size": blob.len()}],
    });
    (file, blob)
}

#[tokio::test]
async fn photos_an_older_version_did_not_understand_are_checked_again() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    mock.rule(|request| {
        (request.line.starts_with("PATCH /v1/files/")).then(|| (200, json!({"revision": 2})))
    });
    let clean = include_bytes!("../../core/tests/progressive/320.jpg");
    let comment = b"\xFF\xFE\0\x0ABerlin 7";
    let with_text = [&clean[..2], comment, &clean[2..]].concat();
    for (n, original, is_clean) in [("a1", with_text.as_slice(), false), ("a2", clean, true)] {
        let id = n.repeat(16);
        let (file, blob) = stored_as_unsafe(&setup, &id, original);
        mock.0.lock().unwrap().blob = blob;
        mock.page(&[file], n, false, false);
        session.sync().await.unwrap();
        assert!(!session.file(&id).unwrap().is_location_removed);
        session.run_uploads(None).await.unwrap();
        assert_eq!(session.file(&id).unwrap().is_location_removed, is_clean);
        assert_eq!(
            mock.count(&format!("PATCH /v1/files/{id}")),
            usize::from(is_clean)
        );
        let reads = mock.count(&format!("GET /v1/files/{id}"));
        assert!(reads > 0);
        session.run_uploads(None).await.unwrap();
        assert_eq!(
            mock.count(&format!("GET /v1/files/{id}")),
            reads,
            "only once"
        );
    }
}

#[tokio::test]
async fn downloads_wait_for_their_turn() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let id = "a1".repeat(16);
    let photo = include_bytes!("../../core/tests/progressive/48.jpg");
    let (file, blob) = stored_as_unsafe(&setup, &id, photo);
    mock.0.lock().unwrap().blob = blob;
    mock.page(&[file], "x-1", false, false);
    session.sync().await.unwrap();
    let left = Arc::new(Mutex::new(2));
    mock.rule({
        let left = Arc::clone(&left);
        move |request| {
            let mut left = left.lock().unwrap();
            if !request.line.contains("/blobs/") || *left == 0 {
                return None;
            }
            *left -= 1;
            Some((429, json!([1, {"code": "rate_limited", "scope": "item"}])))
        }
    });
    let media = session.open_media(&id, MediaKind::Original).await.unwrap();
    assert_eq!(media.read(0, 2).await.unwrap(), [0xFF, 0xD8]);
    assert_eq!(*left.lock().unwrap(), 0);

    // Not forever, and then it is clear that only this one has to wait.
    *left.lock().unwrap() = 100;
    let refused = session.open_media(&id, MediaKind::Original).await;
    assert!(matches!(
        refused.err(),
        Some(ClientError::RateLimited {
            is_only_this: true,
            ..
        })
    ));
    assert_eq!(*left.lock().unwrap(), 96);
}

#[tokio::test]
async fn single_sign_on_can_be_switched_off() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let record = mock.body("POST /v1/accounts")["storage_record"].clone();
    let id = session.account_id();
    mock.rule(move |request| match request.line.as_str() {
        "GET /v1/account" => Some((
            200,
            json!({
                "account_id": id, "email": "anna@example.org", "used_bytes": 0,
                "quota_bytes": null, "passkeys": [], "trusted_contact": null,
                "storage_record": record, "sso": {"linked": true, "allowed": true},
            }),
        )),
        "PUT /v1/account/sso" if request.body["allowed"] == true => Some((
            403,
            json!({"error": {"code": "recent_login_required", "message": ""}}),
        )),
        "PUT /v1/account/sso" => Some((204, Value::Null)),
        _ => None,
    });
    let expected = SsoStatus {
        is_linked: true,
        is_allowed: true,
    };
    assert_eq!(session.account().await.unwrap().sso, Some(expected));
    session.set_sso_allowed(false).await.unwrap();
    assert_eq!(mock.body("PUT /v1/account/sso"), json!({"allowed": false}));
    let refused = session.set_sso_allowed(true).await;
    assert_eq!(refused, Err(ClientError::RecentLoginRequired));
}

#[tokio::test]
async fn an_interrupted_removal_still_deletes_the_comments() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    // Asked first.
    let is_down = Arc::new(Mutex::new(false));
    mock.rule({
        let is_down = Arc::clone(&is_down);
        move |request| {
            let is_removal = request.line.starts_with("DELETE /v1/albums/");
            (is_removal && *is_down.lock().unwrap()).then(|| (503, json!({})))
        }
    });
    accept_albums(
        &setup,
        vec![("ben@example.org", ben.0.clone(), ben.1.clone())],
    );
    let (id, _) = setup.new_album("Sommer").await;
    session.find_contact("ben@example.org").await.unwrap();
    session
        .invite(&id, &ben.0, AlbumRole::Viewer, false)
        .await
        .unwrap();
    *is_down.lock().unwrap() = true;
    session.remove_member(&id, &ben.0, true).await.unwrap_err();
    *is_down.lock().unwrap() = false;
    session.sync().await.unwrap();
    let removal = format!("DELETE /v1/albums/{id}/members/{}", ben.0);
    let with_comments = || {
        let world = mock.0.lock().unwrap();
        let requests = world.requests.iter();
        requests
            .filter(|request| request.line == removal && request.query == "records=true")
            .count()
    };
    assert_eq!(with_comments(), 1);
    assert_eq!(session.album(&id).unwrap().hold, None);
    session.sync().await.unwrap();
    assert_eq!(with_comments(), 1);
}

#[tokio::test]
async fn the_server_cannot_hide_a_picture_from_the_check() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let id = "a3".repeat(16);
    let clean = include_bytes!("../../core/tests/progressive/320.jpg");
    let sizes = json!({"original": clean.len(), "preview": 9});
    let (file, blob) = stored_with(&setup, &id, clean, &sizes);
    mock.0.lock().unwrap().blob = blob;
    mock.page(&[file], "x-1", false, false);
    session.sync().await.unwrap();
    session.run_uploads(None).await.unwrap();
    assert!(!session.file(&id).unwrap().is_location_removed);
    assert_eq!(mock.count("PATCH /v1/files/"), 0);
}

/// An uploaded file as the server reports it.
fn served(setup: &Setup, id: &str, fields: Value) -> Value {
    let body = setup.mock.body(&format!("PUT /v1/files/{id}"));
    let file = json!({
        "type": "file", "id": id, "owner_id": setup.session.account_id(), "revision": 1,
        "created_at": 1, "content_id": body["content_id"], "sealed_key": body["sealed_key"],
        "sealed_metadata": body["sealed_metadata"],
        "blobs": [{"kind": "original", "size": 100}, {"kind": "thumbnail", "size": 100}],
    });
    with(&file, fields)
}

#[tokio::test]
async fn deleted_photos_only_come_back_to_their_owner() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    let deleted_album = Arc::new(Mutex::new((String::new(), 0)));
    mock.rule({
        // The deleted album, after Ben was removed from it.
        let deleted_album = Arc::clone(&deleted_album);
        let account = session.account_id();
        let state = Mutex::new((0, 0, Value::Null, false));
        move |request| {
            let (id, key_revision) = deleted_album.lock().unwrap().clone();
            let mut state = state.lock().unwrap();
            let line = request.line.as_str();
            if id.is_empty() {
                return None;
            }
            let is_rekey = line == rekey(&id);
            if line == format!("PUT /v1/albums/{id}") || is_rekey {
                state.0 = request.body["revision"].as_i64().unwrap() + 1;
                state.1 = if is_rekey { state.0 } else { state.1 };
                state.2 = request.body.clone();
            }
            if line.starts_with(&format!("DELETE /v1/albums/{id}/members/")) {
                state.3 = true;
            }
            if line == "GET /v1/changes" && std::mem::take(&mut state.3) {
                let album = json!({
                    "type": "album", "id": id, "owner_id": account, "role": "owner",
                    "revision": state.0, "key_revision": state.1.max(key_revision), "members": [],
                    "sealed_key": state.2["sealed_key"],
                    "sealed_metadata": state.2["sealed_metadata"],
                });
                let page = json!({"changes": [album], "cursor": "z", "more": false});
                return Some((200, page));
            }
            let is_done =
                line == "POST /v1/files/delete" || line == format!("DELETE /v1/albums/{id}");
            is_done.then_some((204, Value::Null))
        }
    });
    let people = vec![("ben@example.org", ben.0.clone(), ben.1.clone())];
    accept_albums(&setup, people);
    accept_uploads(&setup, |_| None);
    let (summer, summer_state) = shared_album(&setup, &ben).await;
    let (old, old_state) = shared_album(&setup, &ben).await;
    let (private, private_state) = setup.new_album("privat").await;
    let private_state = setup.album(&private, 1, 1, &private_state);
    mock.page(&[summer_state, old_state], "x-1", false, false);
    session.sync().await.unwrap();
    session.create_link(&old, link("alt"), false).await.unwrap();
    let mut files = Vec::new();
    for name in ["gone", "stays"] {
        files.push(upload_to(&setup, session, name, &summer).await.0);
        session.run_uploads(None).await.unwrap();
        let ids = std::slice::from_ref(&files[files.len() - 1]);
        session.add_to_album(&old, ids, false).await.unwrap();
        session.add_to_album(&private, ids, false).await.unwrap();
    }
    let members = json!([member(&ben.0, &ben.1, "viewer")]);
    let summer_state = with(&newest(&setup, &summer), json!({"members": members}));
    let old_state = with(&newest(&setup, &old), json!({"members": members}));
    let mut changes = saved_records(mock);
    let key_revision = old_state["key_revision"].as_i64().unwrap();
    changes.extend([summer_state, old_state, private_state]);
    changes.extend(files.iter().map(|id| served(&setup, id, json!({}))));
    for request in &mock.0.lock().unwrap().requests {
        let line = request.line.split('/').collect::<Vec<_>>();
        let (album, list) = match line.as_slice() {
            ["POST ", "v1", "albums", album, "entries"] => (json!(album), "entries"),
            ["PUT ", "v1", "files", _] => (json!(summer), "album_entries"),
            _ => continue,
        };
        for entry in request.body[list].as_array().unwrap() {
            let file = match &entry["file_id"] {
                Value::Null => json!(line[3]),
                file => file.clone(),
            };
            changes.push(json!({
                "type": "entry", "album_id": album, "file_id": file, "added_at": 1,
                "sealed_file_key": entry["sealed_file_key"],
            }));
        }
    }
    *deleted_album.lock().unwrap() = (old.clone(), key_revision);
    let gone = std::slice::from_ref(&files[0]);
    session.delete_forever(gone).await.unwrap();
    session.delete_album(&old).await.unwrap();
    let members_of_old = format!("DELETE /v1/albums/{old}/members/{}", ben.0);
    assert_eq!(mock.count(&members_of_old), 0);

    mock.page(&changes, "y-1", false, true);
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.returned_files, summary.returned_albums), (1, 1));
    assert_eq!((summary.rejected, summary.lost_files), (0, 0));
    assert!(summary.left_out_file_ids.is_empty());
    // Back in the library and in what only the owner sees.
    let albums = |id: &String| {
        let mut albums = session.file(id).unwrap().album_ids;
        albums.sort();
        albums
    };
    let sorted = |mut ids: Vec<String>| {
        ids.sort();
        ids
    };
    assert_eq!(
        albums(&files[0]),
        sorted(vec![old.clone(), private.clone()])
    );
    assert_eq!(
        albums(&files[1]),
        sorted(vec![old.clone(), private.clone(), summer.clone()])
    );
    let removed = mock.body(&format!("POST /v1/albums/{summer}/entries/remove"));
    assert_eq!(removed["file_ids"], json!(gone));
    let renewed = mock.body(&rekey(&summer));
    assert_eq!(renewed["entries"].as_array().unwrap().len(), 1);
    assert_eq!(renewed["entries"][0]["file_id"], json!(files[1]));
    assert_eq!(renewed["members"].as_array().unwrap().len(), 1);
    assert_eq!(mock.count(&members_of_old), 1);
    assert_eq!(mock.count("DELETE /v1/links/"), 1);
    let renewed = mock.body(&rekey(&old));
    assert_eq!(renewed["members"], json!([]));
    assert_eq!(renewed["entries"].as_array().unwrap().len(), 2);
    assert!(session.album(&old).unwrap().members.is_empty());

    // The same photo is known again, and only its owner puts it into the album.
    let summary = session.sync().await.unwrap();
    assert_eq!((summary.returned_files, summary.returned_albums), (0, 0));
    session.add_to_album(&summer, gone, false).await.unwrap();
    session.sync().await.unwrap();
    assert!(albums(&files[0]).contains(&summer));
    assert_eq!(mock.count(&rekey(&summer)), 2);
}

#[tokio::test]
async fn a_photo_without_its_original_is_saved_again() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    let first = queue(&setup, "a").await;
    session.run_uploads(None).await.unwrap();
    let blobs = json!([{"kind": "thumbnail", "size": 100}]);
    let lost = served(&setup, &first, json!({"content_id": null, "blobs": blobs}));
    mock.page(&[lost], "x-1", false, false);
    session.sync().await.unwrap();
    assert!(session.safe_to_remove_local_ids().unwrap().is_empty());
    assert!(session.local_files().unwrap().is_empty());
    // Panics if the photo counts as saved.
    let second = queue(&setup, "a").await;
    assert_ne!(first, second);
    let run = session.run_uploads(None).await.unwrap();
    assert_eq!((run.finished, run.blocked), (1, 0));
    assert_eq!(session.safe_to_remove_local_ids().unwrap(), ["a"]);
}

#[tokio::test]
async fn a_heart_given_while_its_removal_is_sent_is_kept() {
    let setup: &'static Setup = Box::leak(Box::new(setup().await));
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(setup, |_| None);
    let (id, _) = setup.new_album("Sommer").await;
    let file = queue(setup, "a").await;
    session.run_uploads(None).await.unwrap();
    let line = format!("POST /v1/albums/{id}/records");
    let revision = Mutex::new(0);
    mock.rule({
        let (line, id, file) = (line.clone(), id.clone(), file.clone());
        move |request| {
            if request.line != line {
                return None;
            }
            let mut revision = revision.lock().unwrap();
            *revision += 1;
            if *revision == 2 {
                setup.session.set_like(&id, &file, true).unwrap();
            }
            let results = json!([{"id": request.body["records"][0]["id"], "revision": *revision}]);
            Some((200, json!({"results": results})))
        }
    });
    session.set_like(&id, &file, true).unwrap();
    session.sync().await.unwrap();
    session.set_like(&id, &file, false).unwrap();
    session.sync().await.unwrap();
    assert_eq!(session.likes(&id, &file).unwrap().len(), 1);
    assert_eq!(mock.count(&line), 3);
    let last = mock.body(&line)["records"][0].clone();
    assert_eq!(last["revision"], 2);
    assert!(last["sealed"].is_string());
}

#[tokio::test]
async fn a_photo_can_only_leave_the_device_with_all_its_parts() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    let (still, moving) = (session.new_id().unwrap(), session.new_id().unwrap());
    let mut files = Vec::new();
    for (name, partner) in [
        ("live", Some((&still, &moving))),
        ("moving", Some((&moving, &still))),
        ("edited", None),
        ("edited#original", None),
        ("burst 1", None),
        ("burst 2", None),
        ("single", None),
    ] {
        let photo = setup.directory.path().join(name);
        let content = [b"\xFF\xD8\xFF\xDA\0\x02", name.as_bytes(), b"\xFF\xD9"].concat();
        std::fs::write(&photo, content).unwrap();
        let mut request = upload(&photo);
        request.local_id = Some(name.to_owned());
        if let Some((id, partner)) = partner {
            request.file_id = Some(id.clone());
            request.live_partner_id = Some(partner.clone());
        }
        if name == "moving" {
            request.kind = FileKind::Video;
        }
        match session.queue_upload(request).await.unwrap() {
            Queued::Upload { file_id, .. } => files.push(file_id),
            Queued::AlreadyThere { .. } => panic!(),
        }
    }
    let safe = || {
        let mut names = session.safe_to_remove_local_ids().unwrap();
        names.sort();
        names.join(", ")
    };
    assert_eq!(safe(), "");
    session.run_uploads(None).await.unwrap();
    session
        .create_stack(&files[4..6], &files[4], StackSource::Burst)
        .unwrap();
    let all = "burst 1, burst 2, edited, edited#original, live, moving, single";
    assert_eq!(safe(), all);

    let no_original = json!({"blobs": [{"kind": "thumbnail", "size": 100}]});
    let short = json!({"blobs": [{"kind": "original", "size": 5}]});
    let (live, edited) = ("live, moving, ", "edited, edited#original, ");
    for (n, (file, problem, blocked)) in [
        (1, &no_original, live),
        (0, &no_original, live),
        (1, &json!({"trashed_at": 5}), live),
        (3, &no_original, edited),
        (2, &short, edited),
        (5, &json!({"trashed_at": 5}), "burst 1, burst 2, "),
        (4, &no_original, "burst 1, burst 2, "),
    ]
    .into_iter()
    .enumerate()
    {
        let broken = served(&setup, &files[file], problem.clone());
        mock.page(&[broken], &format!("x-{n}"), false, false);
        session.sync().await.unwrap();
        assert_eq!(safe(), all.replace(blocked, ""), "{n}");
        let whole = served(&setup, &files[file], json!({}));
        mock.page(&[whole], &format!("y-{n}"), false, false);
        session.sync().await.unwrap();
        assert_eq!(safe(), all, "{n}");
    }
    // The video is gone for good, and the still picture alone is not the whole photo.
    let gone = json!({"type": "file", "id": files[1], "deleted": true});
    mock.page(&[gone], "z-1", false, false);
    session.sync().await.unwrap();
    assert_eq!(safe(), "burst 1, burst 2, edited, edited#original, single");
    // A new version of the edited photo still has to be sent.
    let photo = setup.directory.path().join("again");
    std::fs::write(&photo, b"\xFF\xD8\xFF\xDA\0\x02again\xFF\xD9").unwrap();
    let mut request = upload(&photo);
    request.local_id = Some("edited".to_owned());
    session.queue_upload(request).await.unwrap();
    assert_eq!(safe(), "burst 1, burst 2, single");
}

/// The server knows this account, as it was registered.
fn accept_login(mock: &Mock, account: Value) {
    mock.rule(move |request| match request.line.as_str() {
        "POST /v1/login/start" => {
            let slot = &account["password_slot"];
            let params = json!({
                "salt": slot["salt"], "memory_kib": slot["memory_kib"],
                "iterations": slot["iterations"],
            });
            Some((200, params))
        }
        "POST /v1/login" if request.body["login_key"] != account["login_key"] => Some((
            401,
            json!({"error": {"code": "unauthorized", "message": ""}}),
        )),
        "POST /v1/login" => Some((
            200,
            json!({
                "token": "another-token-another-token", "account_id": account["account_id"],
                "password_slot": account["password_slot"],
                "storage_record": account["storage_record"],
            }),
        )),
        _ => None,
    });
}

async fn login(config: &ClientConfig, password: &str) -> Result<Session> {
    let connection = Connection::new(config)?;
    match connection
        .login("anna@example.org", password.to_owned())
        .await?
    {
        LoginOutcome::SignedIn(session) => Ok(*session),
        LoginOutcome::PasskeyNeeded(_) => panic!(),
    }
}

fn secret(session: &Session) -> Vec<u8> {
    session.keychain_secret().unwrap().to_vec()
}

fn account_dir(config: &ClientConfig, account: &str) -> std::path::PathBuf {
    std::path::Path::new(&config.data_dir).join(account)
}

#[tokio::test]
async fn after_the_server_has_ended_a_session_everything_goes_on() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    assert!(!session.kept_local_data());
    accept_albums(&setup, Vec::new());
    let is_ended = Arc::new(Mutex::new(false));
    accept_uploads(&setup, {
        let is_ended = Arc::clone(&is_ended);
        move |_| is_ended.lock().unwrap().then(|| (401, Value::Null))
    });
    let owner = person();
    let id = "ab".repeat(16);
    for epoch in [1_u8, 2] {
        let album = foreign(&setup, &owner, &id, epoch.into(), epoch);
        mock.page(&[album], &format!("x-{epoch}"), false, false);
        session.sync().await.unwrap();
    }
    let contact = session.contact(&id_of(&owner)).unwrap();
    session
        .verify_contact(&id_of(&owner), &contact.safety_code)
        .unwrap();
    let waiting = queue(&setup, "waiting").await;
    // One part is with the operating system, which only has the old token.
    let parts = session.take_background_parts(1).await.unwrap();
    assert_eq!(parts.len(), 1);
    accept_login(mock, mock.body("POST /v1/accounts"));
    *is_ended.lock().unwrap() = true;
    session.retry_uploads().unwrap();
    assert_eq!(
        session.run_uploads(None).await,
        Err(ClientError::Unauthorized)
    );
    let old_secret = secret(session);
    session.close().await.unwrap();
    *is_ended.lock().unwrap() = false;

    // Neither a wrong password nor a server that is away changes anything.
    let refused = login(&setup.config, "a wrong password").await;
    assert_eq!(refused.err(), Some(ClientError::WrongPassword));
    mock.0.lock().unwrap().lost = vec!["POST /v1/login".to_owned()];
    let refused = login(&setup.config, "a long password").await;
    assert!(matches!(refused.err(), Some(ClientError::Network { .. })));
    let resumed = Session::resume(&setup.config, old_secret).unwrap();
    assert!(resumed.kept_local_data());
    assert_eq!(resumed.uploads().unwrap()[0].file_id, waiting);
    resumed.close().await.unwrap();

    let again = login(&setup.config, "a long password").await.unwrap();
    assert!(again.kept_local_data());
    assert!(!std::path::Path::new(&parts[0].path).exists());
    // The server pretends that nothing has ever happened.
    mock.page(&[], "y-0", false, false);
    mock.page(&[foreign(&setup, &owner, &id, 9, 1)], "y-1", false, false);
    let summary = again.sync().await.unwrap();
    assert_eq!((summary.rejected, summary.is_history_missing), (1, false));
    assert_eq!(summary.tampered_album_ids, std::slice::from_ref(&id));
    assert_eq!(
        again.contact(&id_of(&owner)).unwrap().trust,
        Trust::Verified
    );
    let summary = again.run_uploads(None).await.unwrap();
    assert_eq!((summary.finished, summary.waiting), (1, 0));
    assert_eq!(mock.count(&format!("PUT /v1/files/{waiting}")), 1);
}

#[tokio::test]
async fn only_the_same_account_on_the_same_server_goes_on() {
    let setup = setup().await;
    let account = setup.mock.body("POST /v1/accounts");
    let id = setup.session.account_id();
    accept_login(&setup.mock, account.clone());
    let elsewhere = self::setup().await;
    let moved = ClientConfig {
        server_url: elsewhere.config.server_url.clone(),
        ..setup.config.clone()
    };
    setup.session.set_setting("theme", "1").unwrap();
    queue(&setup, "waiting").await;
    setup.session.close().await.unwrap();

    // The other server does not know the password yet, and says so.
    accept_login(&elsewhere.mock, elsewhere.mock.body("POST /v1/accounts"));
    let refused = login(&moved, "a wrong password").await;
    assert_eq!(refused.err(), Some(ClientError::WrongPassword));
    let own = login(&setup.config, "a long password").await.unwrap();
    assert!(own.kept_local_data());
    assert_eq!(own.uploads().unwrap().len(), 1);
    own.close().await.unwrap();

    // The same account there.
    elsewhere.mock.0.lock().unwrap().rules.clear();
    accept_login(&elsewhere.mock, account);
    let other = login(&moved, "a long password").await.unwrap();
    assert_eq!(other.account_id(), id);
    assert!(!other.kept_local_data());
    assert!(other.uploads().unwrap().is_empty() && other.settings().unwrap().is_empty());
    let staged = std::fs::read_dir(account_dir(&moved, &id).join("staging"));
    assert_eq!(staged.unwrap().count(), 0);
    other.close().await.unwrap();

    // Another account. What it replaces goes only now.
    elsewhere.mock.0.lock().unwrap().rules.clear();
    accept_login(&elsewhere.mock, elsewhere.mock.body("POST /v1/accounts"));
    assert!(login(&moved, "a wrong password").await.is_err());
    assert!(account_dir(&moved, &id).exists());
    let exports = std::path::Path::new(&moved.data_dir).join("exports");
    std::fs::create_dir(&exports).unwrap();
    let other = login(&moved, "a long password").await.unwrap();
    assert_eq!(other.account_id(), elsewhere.session.account_id());
    assert!(!other.kept_local_data());
    assert!(!account_dir(&moved, &id).exists() && exports.exists());
}

#[tokio::test]
async fn a_closed_session_ends_its_work_and_says_so() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let held = [
        "GET /v1/changes",
        "GET /v1/changes/wait",
        "POST /v1/uploads",
    ];
    mock.0.lock().unwrap().held = held.map(str::to_owned).to_vec();
    queue(&setup, "a").await;
    let close = async {
        while held.iter().any(|line| mock.count(line) == 0) {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        session.close().await.unwrap();
    };
    let ended = tokio::time::timeout(std::time::Duration::from_secs(20), async {
        tokio::join!(
            session.sync(),
            session.wait_for_changes(),
            session.run_uploads(None),
            session.run_uploads(None),
            close
        )
    });
    let (sync, wait, uploads, next, ()) = ended.await.unwrap();
    assert!(matches!(sync, Err(ClientError::Network { .. })));
    assert!(matches!(wait, Err(ClientError::Network { .. })));
    assert_eq!(uploads.unwrap().waiting, 1);
    assert_eq!(next, Err(ClientError::Closed));

    let closed = ClientError::Closed;
    session.close().await.unwrap();
    assert_eq!(session.sync().await, Err(closed.clone()));
    assert_eq!(session.uploads(), Err(closed.clone()));
    assert_eq!(session.devices().await, Err(closed.clone()));
    assert_eq!(
        session.is_picture_cached(&"ab".repeat(16), MediaKind::Thumbnail),
        Err(closed.clone())
    );
    assert_eq!(session.set_setting("a", "1"), Err(closed.clone()));
    assert_eq!(session.sign_out().await, Err(closed.clone()));

    mock.0.lock().unwrap().held.clear();
    let resumed = Session::resume(&setup.config, secret(session)).unwrap();
    assert_eq!(resumed.uploads().unwrap()[0].state, UploadState::Waiting);
    resumed.sync().await.unwrap();
    // Leaving on purpose still deletes everything.
    resumed.sign_out().await.unwrap();
    assert!(!account_dir(&setup.config, &resumed.account_id()).exists());
    assert_eq!(resumed.uploads(), Err(closed));
}

#[tokio::test]
async fn opening_tells_what_is_wrong_and_deletes_nothing() {
    let setup = setup().await;
    let session = &setup.session;
    session.set_setting("theme", "1").unwrap();
    let secret = secret(session);
    session.close().await.unwrap();
    let open = |secret: &[u8]| Session::resume(&setup.config, secret.to_vec());
    let failed = |secret: &[u8]| open(secret).err();

    let with = |field: &str, value: Value| {
        let mut saved: Value = serde_json::from_slice(&secret).unwrap();
        saved[field] = value;
        serde_json::to_vec(&saved).unwrap()
    };
    let damaged = Some(ClientError::InvalidInput {
        field: "session".to_owned(),
    });
    assert_eq!(failed(b"x"), damaged);
    assert_eq!(failed(&with("token", json!("x"))), damaged);
    assert_eq!(failed(&with("master_key", json!("AAAA"))), damaged);
    let other_key = B64.encode([7; 32]);
    assert_eq!(failed(&with("master_key", json!(other_key))), damaged);
    assert_eq!(failed(br#"{"v": 2}"#), Some(ClientError::NewerVersion));

    let database = account_dir(&setup.config, &session.account_id()).join("library.db");
    let whole = std::fs::read(&database).unwrap();
    // At the start, and in a part that is not read when it is opened.
    for at in [0, whole.len() - 4000] {
        let mut broken = whole.clone();
        broken[at..at + 64].fill(1);
        std::fs::write(&database, &broken).unwrap();
        let opened = open(&secret);
        if at == 0 {
            assert_eq!(opened.err(), Some(ClientError::DatabaseDamaged));
            assert_eq!(std::fs::read(&database).unwrap(), broken);
        } else {
            opened.unwrap().close().await.unwrap();
        }
    }

    // A new sign-in replaces it, wherever the damage is.
    accept_login(&setup.mock, setup.mock.body("POST /v1/accounts"));
    let again = login(&setup.config, "a long password").await.unwrap();
    assert!(!again.kept_local_data() && again.settings().unwrap().is_empty());
    again.close().await.unwrap();

    std::fs::remove_file(&database).unwrap();
    std::fs::create_dir(&database).unwrap();
    assert!(matches!(
        failed(&secret),
        Some(ClientError::Database { .. })
    ));
    std::fs::remove_dir(&database).unwrap();
    // Without the file there is nothing to go on with, and the app hears about it.
    assert!(!open(&secret).unwrap().kept_local_data());
}

#[tokio::test]
async fn taking_over_an_account_on_a_rebuilt_server_finds_what_is_missing() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    let mut files = Vec::new();
    for name in ["a", "b", "c", "d"] {
        files.push(queue(&setup, name).await);
    }
    session.run_uploads(None).await.unwrap();
    let all: Vec<Value> = files
        .iter()
        .map(|id| served(&setup, id, json!({})))
        .collect();
    mock.page(&all, "x-1", false, false);
    session.sync().await.unwrap();
    let words = session.recovery_words().await.unwrap().to_string();
    queue(&setup, "waiting").await;
    session.close().await.unwrap();

    let account = mock.body("POST /v1/accounts");
    let id = session.account_id();
    mock.rule(move |request| match request.line.as_str() {
        "POST /v1/recovery/claim/start" => Some((
            200,
            json!({
                "challenge": B64.encode([1; 32]), "storage_record": account["storage_record"],
            }),
        )),
        "POST /v1/recovery/claim/finish" => Some((
            200,
            json!({"token": "another-token-another-token", "account_id": account["account_id"]}),
        )),
        _ => None,
    });
    let taken = Connection::new(&setup.config)
        .unwrap()
        .recover_from_storage(
            &id,
            "anna@example.org",
            "123456",
            words,
            "a new password".to_owned(),
        )
        .await
        .unwrap();
    assert!(taken.kept_local_data());
    mock.page(&all[..1], "z-1", false, true);
    let summary = taken.sync().await.unwrap();
    assert_eq!(
        (summary.missing_files, summary.is_history_missing),
        (3, false)
    );
    // The position from before told the server that it does not know this device's state.
    let first = {
        let world = mock.0.lock().unwrap();
        let asked = world
            .requests
            .iter()
            .filter(|r| r.line == "GET /v1/changes");
        asked.map(|r| r.query.clone()).collect::<Vec<_>>()
    };
    assert!(
        first
            .iter()
            .rev()
            .take(2)
            .any(|query| query.contains("after=x-1")),
        "{first:?}"
    );
    assert_eq!(taken.uploads().unwrap().len(), 1);
    assert_eq!(taken.run_uploads(None).await.unwrap().finished, 1);
}

#[tokio::test]
async fn an_open_change_of_the_recovery_key_survives_a_new_sign_in() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let other_device = new_device(&setup);
    let change = async |session: &Session| {
        let words = session.prepare_new_recovery_key().unwrap().to_string();
        session
            .confirm_new_recovery_key(words, TrustedContactChange::Remove)
            .await
    };
    mock.0.lock().unwrap().lost = vec!["PUT /v1/account/recovery".to_owned()];
    assert!(change(session).await.unwrap_err().is_temporary());
    session.close().await.unwrap();
    change(&other_device).await.unwrap();

    let mut account = mock.body("POST /v1/accounts");
    account["storage_record"] = mock.0.lock().unwrap().storage_record.clone();
    accept_login(mock, account);
    let again = login(&setup.config, "a long password").await.unwrap();
    assert_eq!(
        again.recovery_key_state().await.unwrap(),
        RecoveryKeyState::ReplacedElsewhere
    );
}
