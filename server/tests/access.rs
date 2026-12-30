#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use common::*;
use serde_json::{Value, json};

/// The patterns of all routes between two functions of the router.
fn routes(from: &str, to: &str) -> Vec<String> {
    let source = include_str!("../src/routes/mod.rs");
    let part = &source[source.find(from).unwrap()..source.find(to).unwrap()];
    let mut found: Vec<String> = part
        .split('"')
        .filter(|text| text.starts_with("/v1/"))
        .map(str::to_owned)
        .collect();
    found.sort();
    found
}

/// `/v1/files/<32 hex>/blobs/original` belongs to `/v1/files/{id}/blobs/{kind}`.
fn matches(pattern: &str, path: &str) -> bool {
    let path = path.split('?').next().unwrap();
    pattern.split('/').count() == path.split('/').count()
        && pattern
            .split('/')
            .zip(path.split('/'))
            .all(|(pattern, part)| pattern.starts_with('{') || pattern == part)
}

#[tokio::test]
async fn every_protected_route_needs_a_token() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let account = routes("fn account_routes", "async fn limit_address");
    let guest = routes("fn guest_routes", "fn account_routes");
    assert!(account.len() > 35 && guest.len() > 5);
    let fill = |pattern: &str| {
        pattern
            .replace("{kind}", "original")
            .replace("{n}", "0")
            .replace("{code}", "ABCDEFGH")
            .replace("{account_id}", &id())
            .replace("{id}", &id())
    };
    let unknown = b64([7; 32]);
    for pattern in account.iter().chain(&guest) {
        for method in ["GET", "POST", "PUT", "PATCH", "DELETE"] {
            for token in [None, Some(unknown.as_str()), Some("short")] {
                let (status, _) = server
                    .call(method, &fill(pattern), token, Value::Null)
                    .await;
                // 404 is the answer to a method that does not exist.
                assert!(matches!(status, 401 | 404), "{method} {pattern}: {status}");
            }
        }
    }
    // Tokens of accounts are not good for guest routes.
    for pattern in &guest {
        for method in ["GET", "POST", "PUT"] {
            let (status, _) = anna.call(method, &fill(pattern), Value::Null).await;
            assert!(matches!(status, 401 | 404), "{method} {pattern}: {status}");
        }
    }
    server.stop().await;
}

#[tokio::test]
async fn foreign_objects_do_not_exist() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let eve = server.register("eve@example.org").await;
    let photo = anna.file("beach").await;
    let trashed = anna.file("old").await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [trashed]}))
        .await;
    let album = anna.album().await;
    anna.add(&album, &photo).await;
    let own_album = eve.album().await;
    let own_photo = eve.file("dog").await;
    let upload = anna.upload(b"waiting").await;
    let session = anna.ok("GET", "/v1/sessions", Value::Null).await["sessions"][0]["id"].clone();
    let session = session.as_str().unwrap();
    let link = id();
    let put_link = |album: &str| {
        json!({
            "album_id": album, "sealed_label": sealed("l"), "sealed_secret": sealed("s"),
            "sealed_album_key": sealed("k"), "access_key": b64([1; 32]), "allow_upload": true,
        })
    };
    anna.ok("PUT", &format!("/v1/links/{link}"), put_link(&album))
        .await;
    let open = json!({"access_key": b64([1; 32])});
    let guest = server
        .post(&format!("/v1/public/links/{link}/open"), open)
        .await
        .1;
    let guest = guest["token"].as_str().unwrap();
    let sent = upload_as(&server, guest).await;
    let item = id();
    let body = json!({
        "id": item, "guest_key": sealed("g"), "sealed_metadata": sealed("m"),
        "blobs": [{"kind": "original", "upload_id": sent}],
    });
    assert_eq!(
        server
            .call("POST", "/v1/public/inbox", Some(guest), body)
            .await
            .0,
        204
    );
    let public_key = b64(anna.material.record.storage.public_identity.to_bytes());
    let tv = server
        .post("/v1/tv", json!({"public_key": public_key}))
        .await
        .1;
    let code = tv["code"].as_str().unwrap();
    let connect = |album: &str| json!({"album_id": album, "sealed_album_key": sealed("k")});
    anna.ok("PUT", &format!("/v1/tv/{code}"), connect(&album))
        .await;
    let passkey = id();
    sqlx::query(
        "INSERT INTO passkeys (id, account_id, name, credential, created_at)
         VALUES ($1, $2, 'x', '{}', 0)",
    )
    .bind(passkey.parse::<photo_server::types::Id>().unwrap())
    .bind(anna.id.parse::<photo_server::types::Id>().unwrap())
    .execute(&server.app.db)
    .await
    .unwrap();

    let blobs = json!([{"kind": "original", "upload_id": eve.upload(b"x").await}]);
    let file = |blobs: &Value, entries: Value| {
        json!({
            "content_id": content("new"), "sealed_key": sealed("k"),
            "sealed_metadata": sealed("m"), "blobs": blobs, "album_entries": entries,
        })
    };
    let entry = |file: &str| json!({"key_revision": 1, "entries": [{"file_id": file, "sealed_file_key": sealed("k")}]});
    let member = json!({"role": "contributor", "shared_key": sealed("k"), "key_revision": 1});
    let foreign_entry =
        json!([{"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}]);
    let put_album = |revision: Value| json!({"revision": revision, "sealed_key": sealed("k"), "sealed_metadata": sealed("m")});
    let rekey = json!({
        "revision": 1, "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
        "members": [], "entries": [],
    });
    let accept = json!({
        "content_id": content("guest"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
    });
    let foreign_upload = json!([{"kind": "original", "upload_id": upload}]);
    let none = Value::Null;
    let cases: Vec<(&str, String, Value)> = vec![
        (
            "DELETE",
            format!("/v1/trusted-for/{}", anna.id),
            none.clone(),
        ),
        ("DELETE", format!("/v1/sessions/{session}"), none.clone()),
        (
            "DELETE",
            format!("/v1/account/passkeys/{passkey}"),
            none.clone(),
        ),
        ("GET", format!("/v1/uploads/{upload}"), none.clone()),
        ("PUT", format!("/v1/uploads/{upload}/parts/0"), none.clone()),
        (
            "POST",
            format!("/v1/uploads/{upload}/complete"),
            none.clone(),
        ),
        ("PUT", format!("/v1/files/{photo}"), file(&blobs, json!([]))),
        (
            "PUT",
            format!("/v1/files/{}", id()),
            file(&foreign_upload, json!([])),
        ),
        (
            "PUT",
            format!("/v1/files/{}", id()),
            file(&blobs, foreign_entry.clone()),
        ),
        (
            "PATCH",
            format!("/v1/files/{photo}"),
            json!({"revision": 1, "sealed_metadata": sealed("m")}),
        ),
        (
            "GET",
            format!("/v1/files/{photo}/blobs/original"),
            none.clone(),
        ),
        (
            "PUT",
            format!("/v1/files/{photo}/blobs/preview"),
            json!({"upload_id": blobs[0]["upload_id"]}),
        ),
        (
            "PUT",
            format!("/v1/files/{own_photo}/blobs/preview"),
            json!({"upload_id": upload}),
        ),
        ("POST", "/v1/files/trash".into(), json!({"ids": [photo]})),
        (
            "POST",
            "/v1/files/restore".into(),
            json!({"ids": [trashed]}),
        ),
        (
            "PUT",
            format!("/v1/albums/{album}"),
            put_album(none.clone()),
        ),
        ("PUT", format!("/v1/albums/{album}"), put_album(json!(1))),
        ("DELETE", format!("/v1/albums/{album}"), none.clone()),
        (
            "POST",
            format!("/v1/albums/{album}/entries"),
            entry(&own_photo),
        ),
        (
            "POST",
            format!("/v1/albums/{own_album}/entries"),
            entry(&photo),
        ),
        (
            "POST",
            format!("/v1/albums/{album}/entries/remove"),
            json!({"file_ids": [photo]}),
        ),
        (
            "PUT",
            format!("/v1/albums/{album}/members/{}", eve.id),
            member.clone(),
        ),
        (
            "PUT",
            format!("/v1/albums/{own_album}/members/{}", id()),
            member,
        ),
        (
            "DELETE",
            format!("/v1/albums/{album}/members/{}", eve.id),
            none.clone(),
        ),
        ("POST", format!("/v1/albums/{album}/rekey"), rekey),
        (
            "POST",
            format!("/v1/albums/{album}/records"),
            json!({"records": [{"id": id(), "revision": 0, "sealed": sealed("x")}]}),
        ),
        ("PUT", format!("/v1/links/{link}"), put_link(&own_album)),
        ("PUT", format!("/v1/links/{}", id()), put_link(&album)),
        ("DELETE", format!("/v1/links/{link}"), none.clone()),
        (
            "GET",
            format!("/v1/inbox/{item}/blobs/original"),
            none.clone(),
        ),
        ("POST", format!("/v1/inbox/{item}/accept"), accept),
        ("DELETE", format!("/v1/inbox/{item}"), none.clone()),
        (
            "PUT",
            "/v1/trusted-contact".into(),
            trusted_contact(&eve.material, &id(), 7, "k"),
        ),
        (
            "POST",
            format!("/v1/trusted-for/{}/request", anna.id),
            none.clone(),
        ),
        (
            "POST",
            format!("/v1/trusted-for/{}/claim", anna.id),
            none.clone(),
        ),
        ("GET", format!("/v1/tv/{code}"), none.clone()),
        ("PUT", format!("/v1/tv/{code}"), connect(&own_album)),
        ("DELETE", format!("/v1/tv/{code}"), none.clone()),
    ];
    let before = anna.changes("").await.0;
    for (method, path, body) in &cases {
        let status = if path.contains("/parts/") {
            put_part(&server, "/v1/uploads", &eve.token, &upload, 0, b"waiting").await
        } else {
            eve.call(method, path, body.clone()).await.0
        };
        assert_eq!(status, 404, "{method} {path} {body}");
    }
    for pattern in routes("fn account_routes", "async fn limit_address") {
        let tested = cases.iter().any(|(_, path, _)| matches(&pattern, path));
        assert!(tested || !pattern.contains('{'), "{pattern} has no test");
    }
    // An unknown ID and a foreign one get the same answer.
    let foreign = eve
        .fail("POST", "/v1/files/trash", json!({"ids": [photo]}), 404)
        .await;
    let unknown = eve
        .fail("POST", "/v1/files/trash", json!({"ids": [id()]}), 404)
        .await;
    assert_eq!(foreign, unknown);
    // Deleting is idempotent, so foreign files count as already gone.
    eve.call("POST", "/v1/files/delete", json!({"ids": [trashed]}))
        .await;
    assert_eq!(
        anna.changes("").await.0,
        before,
        "nothing changed for the owner"
    );
    let eves: Vec<Value> = eve.changes("").await.0;
    assert_eq!(eves.len(), 2, "{eves:?}");
    server.stop().await;
}

async fn upload_as(server: &Server, token: &str) -> String {
    upload(server, "/v1/public/uploads", token, b"from a guest").await
}

#[tokio::test]
async fn guests_stay_inside_their_album() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let shared = anna.file("shared").await;
    let private = anna.file("private").await;
    let mut tokens = Vec::new();
    for photo in [&shared, &private] {
        let album = anna.album().await;
        anna.add(&album, photo).await;
        let link = id();
        let body = json!({
            "album_id": album, "sealed_label": sealed("l"), "sealed_secret": sealed("s"),
            "sealed_album_key": sealed("k"), "access_key": b64([1; 32]), "allow_upload": true,
        });
        anna.ok("PUT", &format!("/v1/links/{link}"), body).await;
        let open = json!({"access_key": b64([1; 32])});
        let reply = server
            .post(&format!("/v1/public/links/{link}/open"), open)
            .await
            .1;
        tokens.push(reply["token"].as_str().unwrap().to_owned());
    }
    let blob = |file: &str| format!("/v1/public/files/{file}/blobs/original");
    assert_eq!(
        get(&server, &blob(&shared), &tokens[0], None).await.2,
        b"shared"
    );
    assert_eq!(get(&server, &blob(&private), &tokens[0], None).await.0, 404);
    let sent = upload_as(&server, &tokens[0]).await;
    let owned = anna.upload(b"by the owner").await;
    for (token, upload) in [(&tokens[1], &sent), (&tokens[0], &owned)] {
        let path = format!("/v1/public/uploads/{upload}");
        assert_eq!(
            server.call("GET", &path, Some(token), Value::Null).await.0,
            404
        );
        let complete = format!("{path}/complete");
        assert_eq!(
            server
                .call("POST", &complete, Some(token), Value::Null)
                .await
                .0,
            404
        );
        let base = "/v1/public/uploads";
        assert_eq!(
            put_part(&server, base, token, upload, 0, b"from a guest").await,
            404
        );
        let body = json!({
            "id": id(), "guest_key": sealed("g"), "sealed_metadata": sealed("m"),
            "blobs": [{"kind": "original", "upload_id": upload}],
        });
        assert_eq!(
            server
                .call("POST", "/v1/public/inbox", Some(token), body)
                .await
                .0,
            404
        );
    }
    // The owner cannot use an upload by a guest as their own either.
    anna.fail("GET", &format!("/v1/uploads/{sent}"), Value::Null, 404)
        .await;
    server.stop().await;
}
