#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::collections::HashSet;

use common::*;
use serde_json::{Value, json};

#[tokio::test]
async fn uploads_in_parts() {
    let server = Server::start(&[("MAX_FILE_BYTES", "30000000")]).await;
    let anna = server.register("anna@example.org").await;
    let part = 8 << 20;
    let bytes: Vec<u8> = (0..part * 2 + 1000)
        .map(|n: usize| (n % 251) as u8)
        .collect();
    let start = anna
        .ok("POST", "/v1/uploads", json!({"size": bytes.len()}))
        .await;
    let id = start["upload_id"].as_str().unwrap().to_owned();
    let send = async |n: usize, bytes: &[u8]| {
        put_part(&server, "/v1/uploads", &anna.token, &id, n, bytes).await
    };
    assert_eq!(send(2, &bytes[part * 2..]).await, 204);
    assert_eq!(send(0, &bytes[..part]).await, 204);
    assert_eq!(send(0, &bytes[..part]).await, 204, "repeating is fine");
    assert_eq!(send(1, &bytes[..10]).await, 400, "too short");
    assert_eq!(send(3, &bytes[..10]).await, 400, "no such part");
    let path = format!("/v1/uploads/{id}");
    assert_eq!(
        anna.ok("GET", &path, Value::Null).await["parts"],
        json!([0, 2])
    );
    anna.fail("POST", &format!("{path}/complete"), Value::Null, 409)
        .await;
    let wrong_hash = server
        .http
        .put(format!("{}{path}/parts/1", server.base))
        .bearer_auth(&anna.token)
        .header("X-Content-SHA256", "00".repeat(32))
        .body(bytes[part..part * 2].to_vec())
        .send()
        .await
        .unwrap();
    assert_eq!(wrong_hash.status(), 400);
    assert_eq!(send(1, &bytes[part..part * 2]).await, 204);
    anna.ok("POST", &format!("{path}/complete"), Value::Null)
        .await;
    anna.ok("POST", &format!("{path}/complete"), Value::Null)
        .await;

    let file = common::id();
    let body = json!({
        "content_id": content("video"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
        "blobs": [{"kind": "original", "upload_id": id}],
    });
    anna.ok("PUT", &format!("/v1/files/{file}"), body.clone())
        .await;
    anna.ok("PUT", &format!("/v1/files/{file}"), body).await;
    let blob = format!("/v1/files/{file}/blobs/original");
    let (status, headers, whole) = get(&server, &blob, &anna.token, None).await;
    assert_eq!((status, whole == bytes), (200, true));
    assert_eq!(headers["accept-ranges"], "bytes");
    let (status, headers, middle) =
        get(&server, &blob, &anna.token, Some("bytes=8388600-8388619")).await;
    assert_eq!(status, 206);
    assert_eq!(
        headers["content-range"],
        format!("bytes 8388600-8388619/{}", bytes.len())
    );
    assert_eq!(middle, bytes[8_388_600..8_388_620]);
    let (status, _, tail) = get(&server, &blob, &anna.token, Some("bytes=-7")).await;
    assert_eq!((status, tail.as_slice()), (206, &bytes[bytes.len() - 7..]));
    let (status, headers, _) = get(&server, &blob, &anna.token, Some("bytes=99999999-")).await;
    assert_eq!(status, 416);
    assert_eq!(headers["content-range"], format!("bytes */{}", bytes.len()));

    for size in [
        json!(0),
        json!(-1),
        json!(30_000_001),
        json!(1e30),
        json!("5"),
    ] {
        anna.fail("POST", "/v1/uploads", json!({"size": size}), 400)
            .await;
    }
    server.stop().await;
}

#[tokio::test]
async fn quota_covers_running_uploads() {
    let server = Server::start(&[("DEFAULT_QUOTA_BYTES", "1000")]).await;
    let anna = server.register("anna@example.org").await;
    anna.ok("POST", "/v1/uploads", json!({"size": 600})).await;
    let error = anna
        .fail("POST", "/v1/uploads", json!({"size": 600}), 413)
        .await;
    assert_eq!(error["code"], "quota_exceeded");
    let (a, b) = tokio::join!(
        anna.call("POST", "/v1/uploads", json!({"size": 300})),
        anna.call("POST", "/v1/uploads", json!({"size": 300})),
    );
    assert_eq!(HashSet::from([a.0, b.0]), HashSet::from([200, 413]));
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(
        (&account["used_bytes"], &account["quota_bytes"]),
        (&json!(900), &json!(1000))
    );
    let record = |size: usize| json!({"records": [{"id": id(), "revision": 0, "sealed": b64(vec![1; size])}]});
    anna.fail("POST", "/v1/records", record(101), 413).await;
    anna.ok("POST", "/v1/records", record(100)).await;
    anna.fail("POST", "/v1/records", record(1), 413).await;
    server.stop().await;
}

#[tokio::test]
async fn files_live_and_die() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let file = anna.file("beach").await;
    let (status, reply) = anna.put_file(&id(), "beach", json!([])).await;
    assert_eq!(status, 409);
    assert_eq!(reply["error"]["existing_file_id"], file);
    let path = format!("/v1/files/{file}");

    let edit =
        |revision: i64, text: &str| json!({"revision": revision, "sealed_metadata": sealed(text)});
    assert_eq!(anna.ok("PATCH", &path, edit(1, "new")).await["revision"], 2);
    assert_eq!(
        anna.ok("PATCH", &path, edit(1, "new")).await["revision"],
        2,
        "repeated"
    );
    let error = anna.fail("PATCH", &path, edit(1, "other"), 409).await;
    assert_eq!(error["current"], anna.find("file", &file).await);

    let small = anna.upload(b"small video").await;
    let body = json!({"upload_id": small});
    anna.ok("PUT", &format!("{path}/blobs/video_small"), body.clone())
        .await;
    let reply = anna
        .ok("PUT", &format!("{path}/blobs/video_small"), body.clone())
        .await;
    assert_eq!(reply["blobs"].as_array().unwrap().len(), 3);
    let again = json!({"upload_id": anna.upload(b"x").await});
    anna.fail("PUT", &format!("{path}/blobs/original"), again, 409)
        .await;

    let ids = json!({"ids": [file]});
    anna.fail("POST", "/v1/files/delete", ids.clone(), 409)
        .await;
    anna.ok("POST", "/v1/files/trash", ids.clone()).await;
    anna.ok("POST", "/v1/files/trash", ids.clone()).await;
    assert!(anna.find("file", &file).await["trashed_at"].is_i64());
    // The same photo again, so the old one cannot come back next to it.
    let second = anna.file("beach").await;
    let reply = anna.ok("POST", "/v1/files/restore", ids.clone()).await;
    assert_eq!(reply["ids"], json!([]));
    assert_eq!(
        reply["conflicts"],
        json!([{"id": file, "existing_file_id": second}])
    );
    anna.ok("POST", "/v1/files/trash", json!({"ids": [second]}))
        .await;
    let reply = anna.ok("POST", "/v1/files/restore", ids.clone()).await;
    assert_eq!(reply["ids"], json!([file]));
    anna.ok("POST", "/v1/files/trash", ids.clone()).await;
    anna.stale().await;
    anna.fail("POST", "/v1/files/delete", ids.clone(), 403)
        .await;
    let confirm = json!({"login_key": b64(anna.material.login_key.expose())});
    anna.ok("POST", "/v1/session/confirm", confirm).await;
    anna.ok("POST", "/v1/files/delete", ids.clone()).await;
    anna.ok("POST", "/v1/files/delete", ids.clone()).await;
    assert_eq!(
        anna.find("file", &file).await,
        json!({"type": "file", "id": file, "deleted": true})
    );
    let many: Vec<String> = (0..501).map(|_| id()).collect();
    anna.fail("POST", "/v1/files/trash", json!({"ids": many}), 400)
        .await;
    server.stop().await;
}

#[tokio::test]
async fn albums_show_each_person_the_right_things() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("beach").await;
    anna.add(&album, &photo).await;
    ben.ok(
        "POST",
        "/v1/people/lookup",
        json!({"email": "anna@example.org"}),
    )
    .await;
    ben.fail(
        "POST",
        "/v1/people/lookup",
        json!({"email": "eve@example.org"}),
        404,
    )
    .await;
    anna.share(&album, &ben, "viewer").await;

    let seen = ben.find("album", &album).await;
    assert_eq!(seen["role"], "viewer");
    assert_eq!(seen["owner_email"], "anna@example.org");
    assert_eq!(seen["shared_key"], sealed("shared"));
    assert_eq!(seen.get("sealed_key"), None);
    let seen = ben.find("file", &photo).await;
    assert_eq!(seen["sealed_metadata"], sealed("metadata of beach"));
    for private in ["sealed_key", "content_id", "trashed_at"] {
        assert_eq!(seen.get(private), None, "{private}");
    }
    assert!(ben.entry(&album, &photo).await["sealed_file_key"].is_string());
    let blob = format!("/v1/files/{photo}/blobs/original");
    assert_eq!(get(&server, &blob, &ben.token, None).await.2, b"beach");

    // A viewer may look and comment, nothing else.
    let own = ben.file("dog").await;
    let entry =
        json!({"key_revision": 1, "entries": [{"file_id": own, "sealed_file_key": sealed("k")}]});
    let entries = format!("/v1/albums/{album}/entries");
    ben.fail("POST", &entries, entry.clone(), 403).await;
    let body = json!({"revision": 1, "sealed_key": sealed("k"), "sealed_metadata": sealed("m")});
    ben.fail("PUT", &format!("/v1/albums/{album}"), body, 403)
        .await;
    ben.fail("DELETE", &format!("/v1/albums/{album}"), Value::Null, 403)
        .await;
    anna.share(&album, &ben, "contributor").await;
    ben.ok("POST", &entries, entry).await;
    let others =
        json!({"key_revision": 1, "entries": [{"file_id": photo, "sealed_file_key": sealed("k")}]});
    ben.fail("POST", &entries, others, 404).await;
    let remove = format!("/v1/albums/{album}/entries/remove");
    ben.fail("POST", &remove, json!({"file_ids": [photo]}), 403)
        .await;

    // The trash hides a photo from others at once.
    anna.ok("POST", "/v1/files/trash", json!({"ids": [photo]}))
        .await;
    assert_eq!(ben.find("file", &photo).await["deleted"], true);
    assert_eq!(ben.entry(&album, &photo).await["deleted"], true);
    assert_eq!(get(&server, &blob, &ben.token, None).await.0, 404);
    anna.ok("POST", "/v1/files/restore", json!({"ids": [photo]}))
        .await;
    assert_eq!(get(&server, &blob, &ben.token, None).await.0, 200);

    // Leaving takes the own photos along and ends access.
    ben.ok(
        "DELETE",
        &format!("/v1/albums/{album}/members/{}", ben.id),
        Value::Null,
    )
    .await;
    ben.fail(
        "DELETE",
        &format!("/v1/albums/{album}/members/{}", ben.id),
        Value::Null,
        404,
    )
    .await;
    assert_eq!(ben.find("album", &album).await["deleted"], true);
    assert_eq!(ben.find("file", &photo).await["deleted"], true);
    assert_eq!(get(&server, &blob, &ben.token, None).await.0, 404);
    assert_eq!(anna.entry(&album, &own).await["deleted"], true);
    assert_eq!(anna.find("file", &own).await["deleted"], true);
    anna.ok("DELETE", &format!("/v1/albums/{album}"), Value::Null)
        .await;
    assert_eq!(
        anna.find("file", &photo).await["deleted"],
        Value::Null,
        "photos stay"
    );
    server.stop().await;
}

fn rekey(revision: i64, members: &[&str], entries: &[&str]) -> Value {
    json!({
        "revision": revision,
        "sealed_key": sealed("new album key"),
        "sealed_metadata": sealed("name and old_keys"),
        "members": members.iter()
            .map(|id| json!({"account_id": id, "shared_key": sealed("new shared")}))
            .collect::<Vec<_>>(),
        "entries": entries.iter()
            .map(|id| json!({"file_id": id, "sealed_file_key": sealed(&format!("{id} rekeyed"))}))
            .collect::<Vec<_>>(),
    })
}

#[tokio::test]
async fn new_album_key_after_someone_leaves() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let eve = server.register("eve@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "contributor").await;
    anna.share(&album, &eve, "contributor").await;
    let photo = anna.file("beach").await;
    let hidden = ben.file("dog").await;
    anna.add(&album, &photo).await;
    ben.add(&album, &hidden).await;
    ben.ok("POST", "/v1/files/trash", json!({"ids": [hidden]}))
        .await;
    assert_eq!(anna.entry(&album, &hidden).await["deleted"], true);
    anna.ok(
        "DELETE",
        &format!("/v1/albums/{album}/members/{}", eve.id),
        Value::Null,
    )
    .await;

    let path = format!("/v1/albums/{album}/rekey");
    anna.fail("POST", &path, rekey(1, &[], &[&photo]), 409)
        .await;
    anna.fail("POST", &path, rekey(1, &[&ben.id], &[]), 409)
        .await;
    anna.fail("POST", &path, rekey(1, &[&ben.id, &eve.id], &[&photo]), 409)
        .await;
    let hidden_too = anna
        .fail("POST", &path, rekey(1, &[&ben.id], &[&photo, &hidden]), 409)
        .await;
    let unknown = anna
        .fail("POST", &path, rekey(1, &[&ben.id], &[&photo, &id()]), 409)
        .await;
    assert_eq!(hidden_too, unknown, "must not tell that the entry exists");
    assert_eq!(unknown["current"], anna.find("album", &album).await);
    ben.fail("POST", &path, rekey(1, &[&ben.id], &[&photo]), 403)
        .await;

    let reply = anna
        .ok("POST", &path, rekey(1, &[&ben.id], &[&photo]))
        .await;
    assert_eq!(reply, json!({"revision": 2, "key_revision": 2}));
    anna.ok("POST", &path, rekey(1, &[&ben.id], &[&photo]))
        .await;
    assert_eq!(
        ben.find("album", &album).await["shared_key"],
        sealed("new shared")
    );
    let entry = ben.entry(&album, &photo).await;
    assert_eq!(
        entry["sealed_file_key"],
        sealed(&format!("{photo} rekeyed"))
    );

    // A phone that has not heard of the new key yet.
    let late = ben.file("cat").await;
    let entries = |key_revision: i64| json!({"key_revision": key_revision, "entries": [{"file_id": late, "sealed_file_key": sealed("k")}]});
    let add = format!("/v1/albums/{album}/entries");
    let error = ben.fail("POST", &add, entries(1), 409).await;
    assert_eq!(error["current"], ben.find("album", &album).await);
    ben.fail("POST", &add, json!({"entries": []}), 400).await;
    let old = json!([{"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}]);
    assert_eq!(ben.put_file(&id(), "horse", old).await.0, 409);
    let body = json!({"key_revision": 1, "role": "viewer", "shared_key": sealed("old")});
    anna.fail(
        "PUT",
        &format!("/v1/albums/{album}/members/{}", ben.id),
        body,
        409,
    )
    .await;
    // Renaming does not change the key.
    let rename = json!({"revision": 2, "sealed_key": sealed("new album key"), "sealed_metadata": sealed("n")});
    let reply = anna.ok("PUT", &format!("/v1/albums/{album}"), rename).await;
    assert_eq!(reply, json!({"revision": 3, "key_revision": 2}));
    ben.ok("POST", &add, entries(2)).await;

    ben.ok("POST", "/v1/files/restore", json!({"ids": [hidden]}))
        .await;
    let entry = anna.entry(&album, &hidden).await;
    assert_eq!(
        entry["sealed_file_key"],
        sealed(&format!("{hidden} in album")),
        "old key"
    );

    for file in [&photo, &hidden, &late] {
        let blob = format!("/v1/files/{file}/blobs/original");
        assert_eq!(get(&server, &blob, &eve.token, None).await.0, 404);
        assert_eq!(eve.entry(&album, file).await.get("sealed_file_key"), None);
        assert_eq!(eve.find("file", file).await.get("sealed_metadata"), None);
    }
    assert_eq!(
        eve.find("album", &album).await,
        json!({"type": "album", "id": album, "deleted": true})
    );
    eve.fail("POST", &add, entries(2), 404).await;
    eve.fail("POST", &path, rekey(3, &[], &[]), 404).await;
    eve.fail(
        "POST",
        &format!("/v1/albums/{album}/records"),
        json!({"records": []}),
        404,
    )
    .await;
    server.stop().await;
}

/// Whatever comes first, no visible entry may end up with the old key unnoticed.
#[tokio::test]
async fn rekey_and_trash_at_the_same_time() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let mut outcomes = HashSet::new();
    for round in 0..25 {
        let album = anna.album().await;
        anna.share(&album, &ben, "contributor").await;
        let photo = anna.file(&format!("beach {round}")).await;
        let other = ben.file(&format!("dog {round}")).await;
        anna.add(&album, &photo).await;
        ben.add(&album, &other).await;
        let path = format!("/v1/albums/{album}/rekey");
        let trash = json!({"ids": [other]});
        let (rekeyed, trashed) = tokio::join!(
            anna.call("POST", &path, rekey(1, &[&ben.id], &[&photo, &other])),
            async {
                tokio::time::sleep(std::time::Duration::from_micros(round * 150)).await;
                ben.call("POST", "/v1/files/trash", trash.clone()).await
            },
        );
        assert_eq!(trashed.0, 200);
        outcomes.insert(rekeyed.0);
        let expected = match rekeyed.0 {
            200 => sealed(&format!("{other} rekeyed")),
            // The trash was first. The app starts again with what it sees now.
            409 => {
                anna.ok("POST", &path, rekey(1, &[&ben.id], &[&photo]))
                    .await;
                sealed(&format!("{other} in album"))
            }
            status => panic!("{status} {}", rekeyed.1),
        };
        ben.ok("POST", "/v1/files/restore", trash).await;
        assert_eq!(
            anna.entry(&album, &other).await["sealed_file_key"],
            expected
        );
        assert_eq!(ben.entry(&album, &other).await["sealed_file_key"], expected);
        assert_eq!(anna.find("album", &album).await["key_revision"], 2);
    }
    println!("{outcomes:?}");
    server.stop().await;
}

#[tokio::test]
async fn records_merge_and_belong_to_their_author() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let record = id();
    let write = |revision: i64, text: &str| json!({"records": [{"id": record, "revision": revision, "sealed": sealed(text)}]});
    let remove =
        |revision: i64| json!({"records": [{"id": record, "revision": revision, "deleted": true}]});
    let result = |reply: Value| reply["results"][0].clone();
    assert_eq!(
        result(anna.ok("POST", "/v1/records", write(0, "a")).await)["revision"],
        1
    );
    assert_eq!(
        result(anna.ok("POST", "/v1/records", write(0, "a")).await)["revision"],
        1
    );
    let conflict = result(anna.ok("POST", "/v1/records", write(0, "b")).await);
    assert_eq!(conflict["conflict"], true);
    assert_eq!(conflict["current"], anna.find("record", &record).await);
    assert_eq!(
        result(anna.ok("POST", "/v1/records", write(1, "b")).await)["revision"],
        2
    );
    // The same ID in another account is another record.
    assert_eq!(
        result(ben.ok("POST", "/v1/records", write(0, "c")).await)["revision"],
        1
    );
    assert_eq!(
        result(anna.ok("POST", "/v1/records", remove(2)).await)["revision"],
        3
    );
    let conflict = result(anna.ok("POST", "/v1/records", write(2, "d")).await);
    assert_eq!(conflict["current"]["revision"], 3);
    assert_eq!(conflict["current"]["deleted"], true);
    assert_eq!(conflict["current"], anna.find("record", &record).await);
    assert_eq!(
        result(anna.ok("POST", "/v1/records", write(3, "d")).await)["revision"],
        4
    );
    let missing = json!({"records": [{"id": id(), "revision": 7, "sealed": sealed("x")}]});
    assert_eq!(
        result(anna.ok("POST", "/v1/records", missing).await)["conflict"],
        true
    );
    let both =
        json!({"records": [{"id": id(), "revision": 0, "sealed": sealed("x"), "deleted": true}]});
    anna.fail("POST", "/v1/records", both, 400).await;

    let album = anna.album().await;
    anna.share(&album, &ben, "viewer").await;
    let path = format!("/v1/albums/{album}/records");
    ben.ok("POST", &path, write(0, "comment")).await;
    let seen = anna
        .changes("")
        .await
        .0
        .into_iter()
        .find(|change| change["album_id"] == album && change["type"] == "record")
        .unwrap();
    assert_eq!(
        (&seen["author_id"], &seen["sealed"]),
        (&json!(ben.id), &json!(sealed("comment")))
    );
    anna.fail("POST", &path, write(1, "forged"), 403).await;
    anna.ok("POST", &path, remove(1)).await;
    server.stop().await;
}

#[tokio::test]
async fn cursor_starts_over_only_when_needed() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let read = async |anna: &Account<'_>, after: &str| {
        anna.ok(
            "GET",
            &format!("/v1/changes?after={after}&limit=2"),
            Value::Null,
        )
        .await
    };
    let first = read(&anna, "").await;
    assert_eq!(
        (&first["reset"], &first["more"]),
        (&json!(true), &json!(false))
    );
    let empty = first["cursor"].as_str().unwrap().to_owned();
    assert_eq!(
        read(&anna, &empty).await["reset"],
        false,
        "never twice for a fresh cursor"
    );
    for text in ["a", "b", "c"] {
        anna.file(text).await;
    }
    let page = read(&anna, &empty).await;
    assert_eq!(
        (&page["reset"], &page["more"]),
        (&json!(false), &json!(true))
    );
    assert_eq!(page["changes"].as_array().unwrap().len(), 2);
    let last = read(&anna, page["cursor"].as_str().unwrap()).await;
    assert_eq!(last["changes"].as_array().unwrap().len(), 1);
    for bad in ["x", "00000000000000000000000000000001-1", "-5"] {
        assert_eq!(read(&anna, bad).await["reset"], true, "{bad}");
    }
    let end = last["cursor"].as_str().unwrap().to_owned();
    photo_server::recover::resync(&server.app).await.unwrap();
    anna.sign_in().await;
    let page = read(&anna, &end).await;
    assert_eq!(page["reset"], true);
    assert_eq!(page["changes"].as_array().unwrap().len(), 2);
    assert_eq!(
        read(&anna, page["cursor"].as_str().unwrap()).await["reset"],
        false
    );
    server.stop().await;
}

#[tokio::test]
async fn waiting_ends_with_the_next_change() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let (_, cursor) = anna.changes("").await;
    let path = format!("/v1/changes/wait?after={cursor}");
    let start = std::time::Instant::now();
    let (reply, album) = tokio::join!(anna.ok("GET", &path, Value::Null), async {
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        anna.album().await
    });
    assert_eq!(reply["changes"][0]["id"], album);
    assert!(start.elapsed().as_secs() < 5);
    server.stop().await;
}

/// One device keeps reading while many others write to the same account and shared album.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cursor_loses_nothing_with_parallel_writers() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "contributor").await;
    let done = std::sync::atomic::AtomicBool::new(false);
    let write = async |account: &Account<'_>, writer: usize| {
        let mut ids = Vec::new();
        for n in 0..12 {
            let record = id();
            let records =
                json!({"records": [{"id": record, "revision": 0, "sealed": sealed("x")}]});
            let path = if n % 2 == 0 {
                "/v1/records".to_owned()
            } else {
                format!("/v1/albums/{album}/records")
            };
            account.ok("POST", &path, records).await;
            if n % 2 == 1 || account.id == anna.id {
                ids.push(record);
            }
            if n % 4 == 0 {
                let file = id();
                let entries = json!([
                    {"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}
                ]);
                let text = format!("{} {writer} {n}", account.id);
                assert_eq!(account.put_file(&file, &text, entries).await.0, 200);
                ids.push(file);
            }
        }
        ids
    };
    let writers = async {
        let mut all = Vec::new();
        let anna_writes = futures_util::future::join_all((0..6).map(|n| write(&anna, n)));
        let ben_writes = futures_util::future::join_all((0..6).map(|n| write(&ben, n)));
        let (a, b) = tokio::join!(anna_writes, ben_writes);
        all.extend(a.into_iter().flatten());
        all.extend(b.into_iter().flatten());
        done.store(true, std::sync::atomic::Ordering::SeqCst);
        all
    };
    let reader = async {
        let mut seen = HashSet::new();
        let mut cursor = String::new();
        loop {
            let finished = done.load(std::sync::atomic::Ordering::SeqCst);
            let (changes, next) = anna.changes(&cursor).await;
            cursor = next;
            for change in &changes {
                assert_eq!(change.get("deleted"), None);
                if let Some(id) = change["id"].as_str() {
                    seen.insert(id.to_owned());
                }
            }
            if finished {
                return seen;
            }
        }
    };
    let (written, seen) = tokio::join!(writers, reader);
    assert_eq!(written.len(), 6 * 12 + 6 * 6 + 12 * 3);
    let missing: Vec<&String> = written.iter().filter(|id| !seen.contains(*id)).collect();
    assert!(missing.is_empty(), "{} missing", missing.len());
    server.stop().await;
}

#[tokio::test]
async fn completing_twice_at_once() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let bytes = vec![7_u8; (8 << 20) + 5];
    let begun = anna
        .ok("POST", "/v1/uploads", json!({"size": bytes.len()}))
        .await;
    let upload = begun["upload_id"].as_str().unwrap().to_owned();
    for (n, part) in bytes.chunks(8 << 20).enumerate() {
        put_part(&server, "/v1/uploads", &anna.token, &upload, n, part).await;
    }
    let path = format!("/v1/uploads/{upload}/complete");
    let tries =
        futures_util::future::join_all((0..6).map(|_| anna.call("POST", &path, Value::Null)));
    let statuses: Vec<u16> = tries.await.into_iter().map(|(status, _)| status).collect();
    assert!(statuses.contains(&204), "{statuses:?}");
    assert!(
        statuses.iter().all(|status| matches!(status, 204 | 429)),
        "{statuses:?}"
    );
    anna.ok("POST", &path, Value::Null).await;
    server.stop().await;
}

#[tokio::test]
async fn the_same_file_at_once() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let upload = anna.upload(b"beach").await;
    let path = format!("/v1/files/{}", id());
    let body = json!({
        "content_id": content("beach"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
        "blobs": [{"kind": "original", "upload_id": upload}],
    });
    let tries = (0..5).map(|_| anna.call("PUT", &path, body.clone()));
    for (status, answer) in futures_util::future::join_all(tries).await {
        assert_eq!(status, 200, "{answer}");
    }
    server.stop().await;
}

/// Deletions that share albums must neither block each other nor themselves.
#[tokio::test]
async fn deleting_from_shared_albums_at_once() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let albums = [anna.album().await, anna.album().await, anna.album().await];
    let mut files = Vec::new();
    for n in 0..12 {
        let file = anna.file(&format!("photo {n}")).await;
        for (index, album) in albums.iter().enumerate() {
            if (n + index) % 3 != 0 {
                anna.add(album, &file).await;
            }
        }
        files.push(file);
    }
    anna.ok("POST", "/v1/files/trash", json!({"ids": files}))
        .await;
    let start = std::time::Instant::now();
    let tries = files
        .iter()
        .map(|file| anna.call("POST", "/v1/files/delete", json!({"ids": [file]})));
    for (status, answer) in futures_util::future::join_all(tries).await {
        assert_eq!(status, 200, "{answer}");
    }
    assert!(start.elapsed().as_secs() < 12, "{:?}", start.elapsed());
    assert_eq!(server.count("SELECT count(*) FROM files").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn dead_connections_do_not_lock_the_account() {
    use tokio::io::AsyncWriteExt;
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let address = server.base.trim_start_matches("http://").to_owned();
    let mut dead = Vec::new();
    for _ in 0..6 {
        let mut stream = tokio::net::TcpStream::connect(&address).await.unwrap();
        let request = format!(
            "POST /v1/records HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {}\r\n\
             Content-Type: application/json\r\nContent-Length: 1000\r\n\r\n{{",
            anna.token
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        dead.push(stream);
    }
    while server.app.write_slots.take(&anna.id).is_ok() {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    anna.album().await;
    drop(dead);
    server.stop().await;
}

/// Sends a request in pieces and returns the status, with the time it took.
async fn send_slowly(
    server: &Server,
    head: &str,
    pieces: impl IntoIterator<Item = Vec<u8>>,
    pause: std::time::Duration,
) -> (u16, std::time::Duration) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let start = std::time::Instant::now();
    let address = server.base.trim_start_matches("http://");
    let (mut answers, mut stream) = tokio::net::TcpStream::connect(address)
        .await
        .unwrap()
        .into_split();
    let head = head.to_owned();
    let pieces: Vec<Vec<u8>> = pieces.into_iter().collect();
    let sender = tokio::spawn(async move {
        stream.write_all(head.as_bytes()).await.unwrap();
        for piece in pieces {
            // The server may have given up already.
            if stream.write_all(&piece).await.is_err() {
                break;
            }
            tokio::time::sleep(pause).await;
        }
        std::future::pending::<()>().await;
        drop(stream);
    });
    let mut answer = [0_u8; 12];
    answers.read_exact(&mut answer).await.unwrap();
    let took = start.elapsed();
    sender.abort();
    let status = std::str::from_utf8(&answer[9..]).unwrap().parse().unwrap();
    (status, took)
}

/// All limits are a thirtieth of the real ones: 2 seconds without a byte end a part.
#[tokio::test]
async fn slow_connections_get_their_time() {
    use std::time::Duration;
    let server = Server::start(&[("DEV_BODY_IDLE_MS", "2000")]).await;
    let anna = server.register("anna@example.org").await;
    let part: Vec<u8> = (0..80_000_u32).map(|n| (n % 251) as u8).collect();
    let begun = anna
        .ok("POST", "/v1/uploads", json!({"size": part.len()}))
        .await;
    let upload = begun["upload_id"].as_str().unwrap();
    let head = format!(
        "PUT /v1/uploads/{upload}/parts/0 HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {}\r\n\
         X-Content-SHA256: {}\r\nContent-Length: {}\r\n\r\n",
        anna.token,
        hex::encode(photo_server::types::sha256(&part)),
        part.len()
    );
    let pieces = || part.chunks(2000).map(<[u8]>::to_vec);
    let pause = Duration::from_millis(200);

    let (stopped, took) = send_slowly(&server, &head, pieces().take(3), pause).await;
    assert_eq!(stopped, 408);
    assert!(took >= Duration::from_secs(2), "{took:?}");

    // Never still for long, but it would take hours.
    let drops = (0..200).map(|_| vec![0]);
    assert_eq!(send_slowly(&server, &head, drops, pause).await.0, 408);

    let slow = send_slowly(&server, &head, pieces(), pause);
    let watch = async {
        for _ in 0..5 {
            tokio::time::sleep(Duration::from_secs(1)).await;
            let db = &server.app.db;
            assert_eq!(
                db.num_idle(),
                db.size() as usize,
                "nothing may hold a connection"
            );
        }
    };
    let ((status, took), ()) = tokio::join!(slow, watch);
    assert_eq!(status, 204);
    assert!(
        took > Duration::from_secs(6),
        "three times the limit: {took:?}"
    );
    anna.ok(
        "POST",
        &format!("/v1/uploads/{upload}/complete"),
        Value::Null,
    )
    .await;

    let head = format!(
        "POST /v1/records HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {}\r\n\
         Content-Type: application/json\r\nContent-Length: 1000\r\n\r\n",
        anna.token
    );
    assert_eq!(
        send_slowly(&server, &head, [b"{".to_vec()], pause).await.0,
        408
    );
    let head = "POST /v1/login HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\
                Content-Length: 1000\r\n\r\n";
    let drops = (0..200).map(|_| b" ".to_vec());
    assert_eq!(send_slowly(&server, head, drops, pause).await.0, 408);
    server.stop().await;
}

/// Takes minutes, see the README.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "measures"]
async fn a_large_library_is_as_fast_as_a_small_one() {
    const LARGE: i32 = 50_000;
    const ROUND: usize = 200;
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let measure = async |name: &str| {
        let start = std::time::Instant::now();
        for n in 0..ROUND {
            let entries = json!([{
                "album_id": album, "key_revision": 1, "sealed_file_key": sealed("k"),
            }]);
            let (status, reply) = anna.put_file(&id(), &format!("{name} {n}"), entries).await;
            assert_eq!(status, 200, "{reply}");
        }
        let time = start.elapsed().as_secs_f64() * 1000.0 / ROUND as f64;
        println!("{name}: {time:.1} ms per photo");
        time
    };
    measure("warm-up").await;
    let small = measure("small library").await;

    let owner: photo_server::types::Id = anna.id.parse().unwrap();
    let files = server
        .storage
        .path()
        .join(format!("accounts/{owner}/files"));
    for query in [
        "INSERT INTO files (id, owner_id, revision, content_id, sealed_key, sealed_metadata,
                            created_at)
         SELECT substring(sha256(int4send(n)) FOR 16), $1, 1, sha256(int4send(n)), '\\x00',
                decode(repeat('00', 300), 'hex'), n FROM generate_series(1, $2) n",
        "INSERT INTO blobs SELECT f.id, k, substring(sha256(f.id || k::bytea) FOR 16), 1000
         FROM files f, unnest(ARRAY['original', 'thumbnail', 'preview']) k
         WHERE f.owner_id = $1 AND f.created_at <= $2",
        "INSERT INTO album_entries SELECT a.id, f.id, '\\x00', f.created_at FROM files f, albums a
         WHERE f.owner_id = $1 AND f.created_at <= $2",
        "INSERT INTO changes SELECT $1, k, CASE k WHEN 2 THEN f.id ELSE a.id END,
             CASE k WHEN 2 THEN decode(repeat('00', 16), 'hex') ELSE f.id END,
             1000000 + f.created_at * 2 + k FROM files f, albums a, unnest(ARRAY[2, 3]::smallint[]) k
         WHERE f.owner_id = $1 AND f.created_at <= $2",
        "INSERT INTO inbox SELECT owner_id, id, id, id, '', '', 0 FROM files
         WHERE owner_id = $1 AND created_at <= $2",
        "INSERT INTO uploads SELECT substring(sha256(i.id || k::bytea) FOR 16), $1, i.id, 1, true,
                i.id, k, 0, 0
         FROM inbox i, unnest(ARRAY['original', 'thumbnail']) k WHERE $2 > 0",
        "UPDATE accounts SET change_seq = 2000000 WHERE id = $1 AND $2 > 0",
    ] {
        sqlx::query(query)
            .bind(owner)
            .bind(LARGE)
            .execute(&server.app.db)
            .await
            .unwrap();
        // Usually done in the background. Without it the next step takes minutes.
        sqlx::query("ANALYZE").execute(&server.app.db).await.unwrap();
    }
    for n in 1..=LARGE {
        let hash = photo_server::types::sha256(n.to_be_bytes());
        let dir = files.join(hex::encode(&hash[..16]));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("file.json"), "{}").unwrap();
    }
    let read = "SELECT COALESCE(sum(seq_tup_read), 0)::bigint FROM pg_stat_user_tables";
    let pause = std::time::Duration::from_secs(2);
    tokio::time::sleep(pause).await;
    let before = server.count(read).await;
    let large = measure("50,000 photos").await;
    let again = measure("50,000 photos, again").await;
    tokio::time::sleep(pause).await;
    let scanned = (server.count(read).await - before) / (2 * i64::try_from(ROUND).unwrap());
    println!("{scanned} rows per photo read without an index");
    server.stop().await;
    assert!(scanned < 1000, "{scanned}");
    assert!(large.min(again) < small * 1.5, "{small} {large} {again}");
}
