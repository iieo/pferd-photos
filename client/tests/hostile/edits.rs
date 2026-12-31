//! How a photo was edited: stays with the photo, and nobody else learns about it.

use super::*;

const SECRET: &str = "{\"cover\":[0.25,0.5]}";

fn edit(data: &str, original: Option<&str>) -> SavedEdit {
    SavedEdit {
        data: data.to_owned(),
        original_file_id: original.map(str::to_owned),
    }
}

fn accept_changes(setup: &Setup) {
    let revision = Mutex::new(100);
    setup.mock.rule(move |request| {
        request.line.starts_with("PATCH /v1/files/").then(|| {
            let mut revision = revision.lock().unwrap();
            *revision += 1;
            (200, json!({"revision": *revision}))
        })
    });
    setup
        .mock
        .rule(|request| (request.line == "POST /v1/files/delete").then_some((204, Value::Null)));
}

async fn queue_with(setup: &Setup, name: &str, saved: Option<SavedEdit>) -> Result<String> {
    let photo = setup.directory.path().join(name);
    let content = [b"\xFF\xD8\xFF\xDA\0\x02", name.as_bytes(), b"\xFF\xD9"].concat();
    std::fs::write(&photo, content).unwrap();
    let mut request = upload(&photo);
    request.local_id = Some(name.to_owned());
    request.saved_edit = saved;
    match setup.session.queue_upload(request).await? {
        Queued::Upload { file_id, .. } | Queued::AlreadyThere { file_id, .. } => Ok(file_id),
    }
}

/// Opens metadata with the key of the file, as everyone in an album can.
fn open_metadata(session: &photo_core::Unlocked, account: &str, id: &str, body: &Value) -> Opened {
    let bytes = |value: &Value| B64.decode(value.as_str().unwrap()).unwrap();
    let (account, file) = (hex::decode(account).unwrap(), hex::decode(id).unwrap());
    let own = photo_core::Context::new([account.as_slice(), &file]);
    let storage = session.storage_key().unwrap();
    let purpose = photo_core::Purpose::FileKeyInStorage;
    let sealed = bytes(&body["sealed_key"]);
    let key = photo_core::open_key(&storage, purpose, &own, &sealed).unwrap();
    let context = photo_core::Context::new([b"file", file.as_slice()]);
    let purpose = photo_core::Purpose::Metadata;
    let sealed = bytes(&body["sealed_metadata"]);
    let shared = photo_core::open(&key, purpose, &context, &sealed).unwrap();
    let shared: Value = serde_json::from_slice(&shared).unwrap();
    let purpose = photo_core::Purpose::FilePrivate;
    let sealed = bytes(&shared["private"]);
    assert!(photo_core::open(&key, purpose, &own, &sealed).is_err());
    let private = photo_core::open(&storage, purpose, &own, &sealed).unwrap();
    Opened {
        shared,
        private_len: private.len(),
        private: serde_json::from_slice(&private).unwrap(),
        key,
    }
}

struct Opened {
    shared: Value,
    private: Value,
    private_len: usize,
    key: photo_core::Key,
}

fn unlocked(setup: &Setup) -> photo_core::Unlocked {
    let secret = setup.session.keychain_secret().unwrap().to_vec();
    let secret: Value = serde_json::from_slice(&secret).unwrap();
    let text = |value: &Value| B64.decode(value.as_str().unwrap()).unwrap();
    let record = &secret["storage_record"];
    let account = hex::decode(setup.session.account_id()).unwrap();
    let storage = photo_core::StorageRecord {
        account_id: photo_core::AccountId(account.try_into().unwrap()),
        master_key_by_recovery: text(&record["master_key_by_recovery"]),
        recovery_key_by_master: text(&record["recovery_key_by_master"]),
        identity_by_master: text(&record["identity_by_master"]),
        public_identity: identity_of_session(&setup.mock),
    };
    let master = photo_core::Key::from_slice(&text(&secret["master_key"])).unwrap();
    photo_core::Unlocked::with_master_key(&storage, master).unwrap()
}

/// The newest metadata of an uploaded file.
fn newest_metadata(setup: &Setup, id: &str) -> Value {
    let mut body = setup.mock.body(&format!("PUT /v1/files/{id}"));
    if setup.mock.count(&format!("PATCH /v1/files/{id}")) > 0 {
        let change = setup.mock.body(&format!("PATCH /v1/files/{id}"));
        body["sealed_metadata"] = change["sealed_metadata"].clone();
    }
    body
}

fn opened(setup: &Setup, id: &str) -> Opened {
    let account = setup.session.account_id();
    open_metadata(&unlocked(setup), &account, id, &newest_metadata(setup, id))
}

#[tokio::test]
async fn an_edit_stays_with_its_photo_and_only_its_owner_reads_it() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let ben = other_identity();
    accept_albums(
        &setup,
        vec![("ben@example.org", ben.0.clone(), ben.1.clone())],
    );
    accept_uploads(&setup, |_| None);
    accept_changes(&setup);
    let original = queue_with(&setup, "original", None).await.unwrap();
    let id = queue_with(&setup, "edited", Some(edit(SECRET, Some(&original))))
        .await
        .unwrap();
    session.run_uploads(None).await.unwrap();
    let wanted = Some(edit(SECRET, Some(&original)));
    assert_eq!(session.file(&id).unwrap().saved_edit, wanted);
    assert_eq!(session.file(&original).unwrap().saved_edit, None);

    let found = opened(&setup, &id);
    assert_eq!(
        found.private["edit"],
        json!({"data": SECRET, "original": original})
    );
    assert_eq!(
        found.private_len % 1024,
        0,
        "the length tells nothing exact"
    );
    let shared = found.shared.to_string();
    assert!(!shared.contains("cover") && !shared.contains(&original));
    let plain = opened(&setup, &original);
    assert_eq!(
        plain.private_len, 1024,
        "a photo without an edit is not told apart"
    );
    let plain = plain.shared;
    let fields =
        |value: &Value| -> Vec<String> { value.as_object().unwrap().keys().cloned().collect() };
    assert_eq!(fields(&found.shared), fields(&plain));

    // Whoever is in an album gets the key of the file and this very metadata, nothing more.
    let (album, state) = shared_album(&setup, &ben).await;
    mock.page(&[state], "x-1", false, false);
    session.sync().await.unwrap();
    let before = mock.0.lock().unwrap().requests.len();
    session
        .add_to_album(&album, std::slice::from_ref(&id), false)
        .await
        .unwrap();
    session.create_link(&album, link("l"), false).await.unwrap();
    session.sync().await.unwrap();
    let world = mock.0.lock().unwrap();
    let file_key = B64.encode(found.key.expose());
    for request in &world.requests[before..] {
        let body = request.body.to_string();
        for text in ["edit", "cover", original.as_str(), file_key.as_str()] {
            assert!(!body.contains(text), "{} tells {text}", request.line);
        }
        if request.line.ends_with("/entries") {
            let mut fields = fields(&request.body["entries"][0]);
            fields.sort();
            assert_eq!(fields, ["file_id", "sealed_file_key"]);
        }
    }
}

#[tokio::test]
async fn a_change_by_an_older_version_keeps_what_it_does_not_know() {
    let setup = setup().await;
    let session = &setup.session;
    accept_uploads(&setup, |_| None);
    accept_changes(&setup);
    let id = queue_with(&setup, "a", None).await.unwrap();
    session.run_uploads(None).await.unwrap();

    // Written by a version that knows more than this one.
    let account = session.account_id();
    let body = setup.mock.body(&format!("PUT /v1/files/{id}"));
    let keys = unlocked(&setup);
    let mut found = open_metadata(&keys, &account, &id, &body);
    let edit_value = json!({"data": SECRET, "original": null, "later": [1]});
    found.private["edit"] = edit_value.clone();
    found.private["future"] = json!({"x": 1});
    let (account, file) = (hex::decode(&account).unwrap(), hex::decode(&id).unwrap());
    let own = photo_core::Context::new([account.as_slice(), &file]);
    let private = found.private.to_string();
    let purpose = photo_core::Purpose::FilePrivate;
    let storage = keys.storage_key().unwrap();
    let private = photo_core::seal(&storage, purpose, &own, private.as_bytes()).unwrap();
    found.shared["private"] = B64.encode(private).into();
    let context = photo_core::Context::new([b"file", file.as_slice()]);
    let purpose = photo_core::Purpose::Metadata;
    let text = found.shared.to_string();
    let sealed = photo_core::seal(&found.key, purpose, &context, text.as_bytes()).unwrap();
    let fields = json!({"revision": 2, "sealed_metadata": B64.encode(sealed)});
    let file = served(&setup, &id, fields);
    setup.mock.page(&[file], "x-1", false, false);
    session.sync().await.unwrap();
    assert_eq!(
        session.file(&id).unwrap().saved_edit,
        Some(edit(SECRET, None))
    );

    let place = Location {
        lat: 48.0,
        lon: 11.0,
        alt: None,
        place: Some("München".to_owned()),
    };
    for location in [LocationEdit::Set { location: place }, LocationEdit::Remove] {
        let change = FileEdit {
            location: Some(location),
            caption: Some("neu".to_owned()),
            ..FileEdit::default()
        };
        let ids = std::slice::from_ref(&id);
        session.edit_files(ids, change).await.unwrap();
        let now = opened(&setup, &id).private;
        assert_eq!(now["future"], json!({"x": 1}));
        assert_eq!(now["edit"], edit_value);
    }
    session
        .set_saved_edit(&id, Some(&edit("new", None)))
        .await
        .unwrap();
    let now = opened(&setup, &id).private;
    assert_eq!(now["edit"], json!({"data": "new", "later": [1]}));
    session.set_saved_edit(&id, None).await.unwrap();
    let now = opened(&setup, &id).private;
    assert!(now.get("edit").is_none() && now.get("future").is_some());
}

#[tokio::test]
async fn too_large_is_an_error_and_a_full_edit_leaves_room() {
    let setup = setup().await;
    let session = &setup.session;
    accept_uploads(&setup, |_| None);
    accept_changes(&setup);
    let refused = |field: &str| {
        Err(ClientError::InvalidInput {
            field: field.to_owned(),
        })
    };
    let max = session.max_saved_edit_bytes() as usize;
    let large = edit(&"x".repeat(max + 1), None);
    let result = queue_with(&setup, "a", Some(large.clone())).await;
    assert_eq!(result.map(|_| ()), refused("saved_edit"));
    assert!(session.uploads().unwrap().is_empty());

    // As much as JSON in a text can grow.
    let full = edit(&"\"".repeat(max), None);
    let id = queue_with(&setup, "a", Some(full.clone())).await.unwrap();
    let queued = session.set_saved_edit(&id, Some(&large)).await;
    assert_eq!(queued, refused("saved_edit"));
    session.run_uploads(None).await.unwrap();
    let file = session.file(&id).unwrap();
    assert_eq!(file.saved_edit.as_ref(), Some(&full));
    assert!(file.is_location_removed, "an edit does not keep it private");
    let change = FileEdit {
        name: Some("\u{1F40E}".repeat(255)),
        caption: Some("\u{1F40E}".repeat(4000)),
        taken_at: None,
        location: Some(LocationEdit::Set {
            location: Location {
                lat: -12.345_678_901_234,
                lon: -123.456_789_012_345,
                alt: Some(-1_234.567_890_123),
                place: Some("\u{1F40E}".repeat(200)),
            },
        }),
    };
    session
        .edit_files(std::slice::from_ref(&id), change)
        .await
        .unwrap();
    let file = session.file(&id).unwrap();
    assert_eq!(file.caption.unwrap().chars().count(), 4000);
    assert_eq!(file.saved_edit, Some(full));
    assert_eq!(
        session.set_saved_edit(&id, Some(&large)).await,
        refused("saved_edit")
    );

    // Neither the photo itself nor one that nobody knows.
    let unknown = session.new_id().unwrap();
    for original in [&id, &unknown] {
        let wrong = edit("x", Some(original));
        let result = session.set_saved_edit(&id, Some(&wrong)).await;
        assert_eq!(result, refused("original_file_id"));
    }
}

#[tokio::test]
async fn an_edit_can_be_set_while_its_photo_waits_or_is_on_its_way() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    accept_changes(&setup);
    let id = queue_with(&setup, "edited", None).await.unwrap();
    let original = queue_with(&setup, "original", None).await.unwrap();
    let wanted = edit(SECRET, Some(&original));
    // Works without a connection, and is still there after a restart.
    session.set_saved_edit(&id, Some(&wanted)).await.unwrap();
    assert_eq!(mock.count("PATCH"), 0);
    session.close().await.unwrap();
    let secret = setup.session.keychain_secret().unwrap().to_vec();
    let session = Session::resume(&setup.config, secret).unwrap();

    // Changed again while the request with the first one is on its way.
    let late = edit("late", Some(&original));
    let put = format!("PUT /v1/files/{id}");
    mock.0.lock().unwrap().lost.push(put.clone());
    let (summary, ()) = tokio::join!(session.run_uploads(None), async {
        while mock.count(&put) == 0 {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
        session.set_saved_edit(&id, Some(&late)).await.unwrap();
    });
    assert_eq!(summary.unwrap().finished, 2);
    assert_eq!(session.file(&id).unwrap().saved_edit, Some(late));
}

#[tokio::test]
async fn deleting_the_original_empties_the_reference() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    accept_uploads(&setup, |_| None);
    accept_changes(&setup);
    let original = queue_with(&setup, "original", None).await.unwrap();
    let id = queue_with(&setup, "edited", Some(edit(SECRET, Some(&original))))
        .await
        .unwrap();
    session.run_uploads(None).await.unwrap();

    // Another device hears about the edited photo first and must not lose the way back.
    let tablet = new_device(&setup);
    let (edited, first) = (
        served(&setup, &id, json!({})),
        served(&setup, &original, json!({})),
    );
    mock.page(&[edited], "t-1", false, false);
    tablet.sync().await.unwrap();
    assert_eq!(
        tablet.file(&id).unwrap().saved_edit,
        Some(edit(SECRET, None))
    );
    tablet.run_uploads(None).await.unwrap();
    assert_eq!(mock.count(&format!("PATCH /v1/files/{id}")), 0);
    mock.page(&[first], "t-2", false, false);
    tablet.sync().await.unwrap();
    let whole = Some(edit(SECRET, Some(&original)));
    assert_eq!(tablet.file(&id).unwrap().saved_edit, whole);

    session
        .delete_forever(std::slice::from_ref(&original))
        .await
        .unwrap();
    let left = Some(edit(SECRET, None));
    assert_eq!(session.file(&id).unwrap().saved_edit, left);
    let now = opened(&setup, &id).private;
    assert_eq!(now["edit"], json!({"data": SECRET}));
    let changes = mock.count(&format!("PATCH /v1/files/{id}"));
    session.run_uploads(None).await.unwrap();
    assert_eq!(mock.count(&format!("PATCH /v1/files/{id}")), changes);

    // Deleted elsewhere, or by the server after 30 days in the trash.
    let gone = json!({"type": "file", "id": original, "deleted": true, "revision": 50});
    mock.page(&[gone], "t-3", false, false);
    tablet.sync().await.unwrap();
    assert_eq!(tablet.file(&id).unwrap().saved_edit, left);
    tablet.run_uploads(None).await.unwrap();
    assert_eq!(mock.count(&format!("PATCH /v1/files/{id}")), changes + 1);
}
