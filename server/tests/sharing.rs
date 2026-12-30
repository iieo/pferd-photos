#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use common::*;
use photo_server::{
    jobs,
    types::{DAY, now},
};
use serde_json::{Value, json};

#[tokio::test]
async fn links_open_change_and_end() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("beach").await;
    let hidden = anna.file("hidden").await;
    anna.add(&album, &photo).await;
    anna.add(&album, &hidden).await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [hidden]}))
        .await;
    let link_id = id();
    let path = format!("/v1/links/{link_id}");
    let mut body = link(&album, 1, false);
    body["password"] = json!({"salt": b64([5; 16]), "memory_kib": 65536, "iterations": 3});
    anna.ok("PUT", &path, body).await;

    let info = format!("/v1/public/links/{link_id}");
    let (_, reply) = server.call("GET", &info, None, Value::Null).await;
    assert_eq!(reply["requires_access"], true);
    assert_eq!(reply["password"]["salt"], b64([5; 16]));
    assert_eq!(open(&server, &link_id, 9).await.0, 403);
    assert_eq!(open(&server, &id(), 1).await.0, 404);
    let (_, reply) = open(&server, &link_id, 1).await;
    assert_eq!(reply["album_id"], album);
    assert_eq!(reply["allow_upload"], false);
    assert_eq!(reply["upload"], Value::Null);
    assert_eq!(
        reply["owner_public_identity"],
        storage_record(&anna.material.record.storage)["public_identity"]
    );
    let token = reply["token"].as_str().unwrap().to_owned();
    let see = async |token: &str| {
        server
            .call("GET", "/v1/public/album", Some(token), Value::Null)
            .await
    };
    let (_, seen) = see(&token).await;
    assert_eq!(seen["entries"].as_array().unwrap().len(), 1);
    assert_eq!(seen["entries"][0]["file_id"], photo);
    let text = seen.to_string();
    for private in [
        &anna.id,
        &hidden,
        "anna@example.org",
        "content_id",
        "sealed_key",
    ] {
        assert!(!text.contains(private), "{private}");
    }
    let guest = server
        .call(
            "POST",
            "/v1/public/uploads",
            Some(&token),
            json!({"size": 5}),
        )
        .await;
    assert_eq!(guest.0, 403);

    anna.ok("PUT", &path, link(&album, 2, true)).await;
    assert_eq!(
        see(&token).await.0,
        401,
        "a changed link has to be opened again"
    );
    assert_eq!(open(&server, &link_id, 1).await.0, 403);
    let token = open(&server, &link_id, 2).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let list = anna.ok("GET", "/v1/links", Value::Null).await;
    assert_eq!(list["links"][0]["views"], 2);
    assert_eq!(list["links"][0]["has_password"], false);

    let mut expired = link(&album, 2, true);
    expired["expires_at"] = json!(now() - 1);
    anna.ok("PUT", &path, expired).await;
    assert_eq!(open(&server, &link_id, 2).await.0, 404);
    assert_eq!(server.call("GET", &info, None, Value::Null).await.0, 404);
    anna.ok("PUT", &path, link(&album, 2, true)).await;
    let again = open(&server, &link_id, 2).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(see(&token).await.0, 401);
    anna.ok("DELETE", &path, Value::Null).await;
    assert_eq!(see(&again).await.0, 401);
    assert_eq!(open(&server, &link_id, 2).await.0, 404);
    server.stop().await;
}

#[tokio::test]
async fn guests_send_photos_that_the_owner_accepts() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let foreign = ben.file("dog").await;
    let album = anna.album().await;
    let link_id = id();
    let mut body = link(&album, 1, true);
    body["upload_limit"] = json!(3);
    anna.ok("PUT", &format!("/v1/links/{link_id}"), body).await;
    let token = open(&server, &link_id, 1).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let send = async |item: &str, bytes: &[u8]| {
        let upload = upload(&server, "/v1/public/uploads", &token, bytes).await;
        let body = json!({
            "id": item, "guest_key": sealed("guest key"), "sealed_metadata": sealed("guest"),
            "blobs": [{"kind": "original", "upload_id": upload}],
        });
        let first = server
            .call("POST", "/v1/public/inbox", Some(&token), body.clone())
            .await
            .0;
        let again = server
            .call("POST", "/v1/public/inbox", Some(&token), body)
            .await
            .0;
        assert_eq!(first, again, "repeating changes nothing");
        first
    };
    let (kept, refused) = (id(), id());
    assert_eq!(send(&kept, b"one").await, 204);
    assert_eq!(send(&refused, b"two").await, 204);
    assert_eq!(send(&kept, b"another").await, 409);
    // The guest cannot find out that this file exists.
    assert_eq!(send(&foreign, b"three").await, 204);
    assert_eq!(send(&id(), b"four").await, 413);

    // Three in the inbox, and one that was uploaded and turned away twice.
    let used = async || {
        let sums = "SELECT (SELECT used_bytes FROM accounts WHERE email = 'anna@example.org')
            - (SELECT COALESCE(sum(b.size), 0) FROM blobs b JOIN files f ON f.id = b.file_id
               JOIN accounts a ON a.id = f.owner_id WHERE a.email = 'anna@example.org')::bigint
            - (SELECT COALESCE(sum(octet_length(sealed_metadata)), 0) FROM files f
               JOIN accounts a ON a.id = f.owner_id WHERE a.email = 'anna@example.org')::bigint";
        server.count(sums).await
    };
    let empty = "SELECT octet_length(sealed_metadata)::bigint FROM albums";
    let base = used().await - 3 - 3 - 5;
    assert!(base == 0 || base == server.count(empty).await, "{base}");
    let items = anna.ok("GET", "/v1/inbox", Value::Null).await;
    assert_eq!(items["items"].as_array().unwrap().len(), 3);
    let first = &items["items"][0];
    assert_eq!(
        (&first["id"], &first["link_id"], &first["album_id"]),
        (&json!(kept), &json!(link_id), &json!(album))
    );
    assert_eq!(first["blobs"], json!([{"kind": "original", "size": 3}]));
    let blob = format!("/v1/inbox/{kept}/blobs/original");
    assert_eq!(get(&server, &blob, &anna.token, None).await.2, b"one");

    let thumbnail = anna.upload(b"small").await;
    let accept = |entries: Value, blobs: Value| {
        json!({
            "content_id": content("one"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
            "album_entries": entries, "blobs": blobs,
        })
    };
    let entry = json!([{"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}]);
    let extra = json!([{"kind": "thumbnail", "upload_id": thumbnail}]);
    let path = format!("/v1/inbox/{kept}/accept");
    let file = anna.ok("POST", &path, accept(entry, extra)).await;
    assert_eq!(file["id"], kept);
    assert_eq!(file["blobs"].as_array().unwrap().len(), 2);
    assert!(anna.entry(&album, &kept).await["sealed_file_key"].is_string());
    let blob = format!("/v1/files/{kept}/blobs/original");
    assert_eq!(get(&server, &blob, &anna.token, None).await.2, b"one");
    let clash = json!({
        "content_id": content("three"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
    });
    let status = anna
        .call("POST", &format!("/v1/inbox/{foreign}/accept"), clash)
        .await
        .0;
    assert!(matches!(status, 404 | 409), "{status}");
    assert_eq!(
        ben.find("file", &foreign).await["sealed_metadata"],
        sealed("metadata of dog")
    );

    // What was sent stays when the link is gone.
    anna.ok("DELETE", &format!("/v1/links/{link_id}"), Value::Null)
        .await;
    anna.ok("DELETE", &format!("/v1/inbox/{refused}"), Value::Null)
        .await;
    anna.ok("DELETE", &format!("/v1/inbox/{foreign}"), Value::Null)
        .await;
    assert_eq!(
        anna.ok("GET", "/v1/inbox", Value::Null).await["items"],
        json!([])
    );
    assert_eq!(used().await, base, "the inbox takes up nothing any more");
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    // The two that were turned away went with the link.
    assert_eq!(server.count("SELECT count(*) FROM uploads").await, 0);
    let left = walk(server.storage.path());
    assert!(
        left.iter().all(|(path, _)| !path.contains("/uploads/")),
        "{left:?}"
    );
    server.stop().await;
}

#[tokio::test]
async fn trusted_contact_waits() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let body = |days| trusted_contact(&anna.material, &ben.id, days, "recovery");
    anna.fail("PUT", "/v1/trusted-contact", body(6), 400).await;
    anna.ok("PUT", "/v1/trusted-contact", body(9)).await;
    let carol = server.register("carol@example.org").await;
    let other = trusted_contact(&anna.material, &carol.id, 7, "recovery");
    let error = anna.fail("PUT", "/v1/trusted-contact", other, 409).await;
    assert_eq!(error["code"], "conflict");
    let mut missing = body(7);
    missing
        .as_object_mut()
        .unwrap()
        .remove("master_key_by_recovery");
    anna.fail("PUT", "/v1/trusted-contact", missing, 400).await;
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(account["trusted_contact"]["wait_days"], 9);
    // The same person with another waiting period.
    anna.ok("PUT", "/v1/trusted-contact", body(7)).await;
    let list = ben.ok("GET", "/v1/trusted-for", Value::Null).await;
    assert_eq!(list["accounts"][0]["email"], "anna@example.org");
    let request = format!("/v1/trusted-for/{}/request", anna.id);
    let claim = format!("/v1/trusted-for/{}/claim", anna.id);
    ben.fail("POST", &claim, Value::Null, 403).await;
    let asked = ben.ok("POST", &request, Value::Null).await;
    assert_eq!(
        ben.ok("POST", &request, Value::Null).await,
        asked,
        "asking again changes nothing"
    );
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(
        account["trusted_contact"]["available_at"],
        asked["available_at"]
    );
    ben.fail("POST", &claim, Value::Null, 403).await;
    anna.ok("POST", "/v1/trusted-contact/reject", Value::Null)
        .await;
    ben.fail("POST", &request, Value::Null, 409).await;
    let later = async |sql: &'static str| {
        sqlx::query(sql)
            .bind(8 * DAY)
            .execute(&server.app.db)
            .await
            .unwrap();
    };
    later("UPDATE trusted_contacts SET rejected_at = rejected_at - $1").await;
    ben.ok("POST", &request, Value::Null).await;
    jobs::clean_up(&server.app, now()).await.unwrap();
    let reminded = "SELECT count(*) FROM trusted_contacts WHERE reminded_at IS NOT NULL";
    assert_eq!(server.count(reminded).await, 0);
    jobs::clean_up(&server.app, now() + 5 * DAY + 1000)
        .await
        .unwrap();
    assert_eq!(server.count(reminded).await, 1);
    later("UPDATE trusted_contacts SET requested_at = requested_at - $1").await;
    let reply = ben.ok("POST", &claim, Value::Null).await;
    assert_eq!(reply["shared_recovery_key"], sealed("recovery"));
    assert_eq!(
        reply["storage_record"],
        storage_record(&anna.material.record.storage)
    );
    // Too late to refuse, and the app has to say so.
    let error = anna
        .fail("POST", "/v1/trusted-contact/reject", Value::Null, 409)
        .await;
    assert_eq!(error["reason"], "already_claimed");
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert!(account["trusted_contact"]["claimed_at"].is_i64());
    ben.ok("POST", &claim, Value::Null).await;
    ben.ok(
        "DELETE",
        &format!("/v1/trusted-for/{}", anna.id),
        Value::Null,
    )
    .await;
    ben.fail("POST", &claim, Value::Null, 404).await;
    server.stop().await;
}

#[tokio::test]
async fn television_shows_one_album() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("beach").await;
    let private = anna.file("private").await;
    anna.add(&album, &photo).await;
    anna.share(&album, &ben, "viewer").await;
    let public_key = b64(anna.material.record.storage.public_identity.to_bytes());
    let mut tvs = Vec::new();
    for account in [&anna, &ben] {
        let tv = server
            .post("/v1/tv", json!({"public_key": public_key}))
            .await
            .1;
        let code = tv["code"].as_str().unwrap().to_owned();
        let token = tv["tv_token"].as_str().unwrap().to_owned();
        let status = server
            .call("GET", "/v1/tv/session", Some(&token), Value::Null)
            .await;
        assert_eq!(status, (200, json!({})));
        assert_eq!(
            server
                .call("GET", "/v1/public/album", Some(&token), Value::Null)
                .await
                .0,
            401
        );
        // Typed by hand with a space and in lower case.
        let typed = format!("{}-{}", &code[..4], &code[4..]).to_lowercase();
        let shown = account
            .ok("GET", &format!("/v1/tv/{typed}"), Value::Null)
            .await;
        assert_eq!(shown["public_key"], public_key);
        let body = json!({"album_id": album, "sealed_album_key": sealed("for tv")});
        account.ok("PUT", &format!("/v1/tv/{code}"), body).await;
        tvs.push((code, token));
    }
    let see = async |token: &str| {
        server
            .call("GET", "/v1/public/album", Some(token), Value::Null)
            .await
    };
    for (_, token) in &tvs {
        let (_, status) = server
            .call("GET", "/v1/tv/session", Some(token), Value::Null)
            .await;
        assert_eq!(
            status,
            json!({"album_id": album, "sealed_album_key": sealed("for tv")})
        );
        assert_eq!(see(token).await.1["entries"][0]["file_id"], photo);
        let blob = |file: &str| format!("/v1/public/files/{file}/blobs/original");
        assert_eq!(get(&server, &blob(&photo), token, None).await.2, b"beach");
        assert_eq!(get(&server, &blob(&private), token, None).await.0, 404);
        let upload = server
            .call(
                "POST",
                "/v1/public/uploads",
                Some(token),
                json!({"size": 1}),
            )
            .await;
        assert_eq!(upload.0, 403);
    }
    // Ben loses the album, and with it his television.
    anna.ok(
        "DELETE",
        &format!("/v1/albums/{album}/members/{}", ben.id),
        Value::Null,
    )
    .await;
    assert_eq!(see(&tvs[1].1).await.0, 401);
    assert_eq!(see(&tvs[0].1).await.0, 200);
    let end = format!("/v1/tv/{}", tvs[0].0);
    assert_eq!(
        server
            .call("DELETE", &end, Some(&tvs[0].1), Value::Null)
            .await
            .0,
        204
    );
    assert_eq!(see(&tvs[0].1).await.0, 401);
    server.stop().await;
}

#[tokio::test]
async fn accepting_twice() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    let (link_id, item) = (id(), id());
    anna.ok(
        "PUT",
        &format!("/v1/links/{link_id}"),
        link(&album, 1, true),
    )
    .await;
    send_to_inbox(&server, &link_id, &item, b"one").await;
    let thumbnail = anna.upload(b"small").await;
    let path = format!("/v1/inbox/{item}/accept");
    let body = accepting(
        &album,
        json!([{"kind": "thumbnail", "upload_id": thumbnail}]),
    );
    let tries = (0..5).map(|_| anna.call("POST", &path, body.clone()));
    let mut answers = futures_util::future::join_all(tries).await;
    answers.push(anna.call("POST", &path, body.clone()).await);
    for (status, answer) in answers {
        assert_eq!(status, 200, "{answer}");
        assert_eq!(answer["id"], item);
        assert_eq!(answer["blobs"].as_array().unwrap().len(), 2);
    }
    ben.fail("POST", &path, body, 404).await;
    let other = accepting(&album, json!([{"kind": "preview", "upload_id": id()}]));
    anna.fail("POST", &path, other, 409).await;
    server.stop().await;
}

/// A visitor who never finishes their requests only stands in their own way.
#[tokio::test]
async fn one_visitor_does_not_block_the_others() {
    use tokio::io::AsyncWriteExt;
    let server = Server::start(&[("TRUSTED_PROXIES", "127.0.0.0/8")]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let link_id = id();
    anna.ok(
        "PUT",
        &format!("/v1/links/{link_id}"),
        link(&album, 1, true),
    )
    .await;
    let token = open(&server, &link_id, 1).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let address = server.base.trim_start_matches("http://").to_owned();
    let mut dead = Vec::new();
    for _ in 0..6 {
        let mut stream = tokio::net::TcpStream::connect(&address).await.unwrap();
        let request = format!(
            "POST /v1/public/uploads HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 1.1.1.1\r\n\
             Authorization: Bearer {token}\r\nContent-Type: application/json\r\n\
             Content-Length: 1000\r\n\r\n{{"
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        dead.push(stream);
    }
    let ask = async |from: &str| {
        let request = server
            .http
            .post(format!("{}/v1/public/uploads", server.base))
            .bearer_auth(&token)
            .header("X-Forwarded-For", from)
            .json(&json!({"size": 5}))
            .send();
        tokio::time::timeout(std::time::Duration::from_secs(5), request)
            .await
            .ok()
            .map(|answer| answer.unwrap().status().as_u16())
    };
    while server
        .app
        .write_slots
        .take(format!("{link_id} 1.1.1.1"))
        .is_ok()
    {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert_eq!(ask("2.2.2.2").await, Some(200));
    assert_eq!(ask("1.1.1.1").await, None, "this visitor has to wait");
    drop(dead);
    server.stop().await;
}

#[tokio::test]
async fn a_429_says_what_has_to_wait() {
    let server = Server::start(&[
        ("TRUSTED_PROXIES", "127.0.0.0/8"),
        ("DEV_RATE_LIMIT_FACTOR", "1"),
    ])
    .await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let link_id = id();
    anna.ok(
        "PUT",
        &format!("/v1/links/{link_id}"),
        link(&album, 1, true),
    )
    .await;
    let token = open(&server, &link_id, 1).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let scope = |answer: (u16, Value)| {
        assert_eq!(answer.0, 429, "{}", answer.1);
        answer.1["error"]["scope"].as_str().unwrap().to_owned()
    };

    let part = async |base: &str, token: &str, upload: &str| {
        let request = server
            .http
            .put(format!("{}{base}/{upload}/parts/0", server.base))
            .bearer_auth(token)
            .header(
                "X-Content-SHA256",
                hex::encode(photo_server::types::sha256("12345")),
            )
            .body("12345");
        let answer = request.send().await.unwrap();
        assert!(answer.headers().contains_key("retry-after"));
        (
            answer.status().as_u16(),
            answer.json::<Value>().await.unwrap(),
        )
    };
    let begun = anna.ok("POST", "/v1/uploads", json!({"size": 5})).await;
    let upload = begun["upload_id"].as_str().unwrap();
    let all: Vec<_> = (0..8)
        .map(|_| server.app.upload_slots.take(&anna.id).unwrap())
        .collect();
    assert_eq!(
        scope(part("/v1/uploads", &anna.token, upload).await),
        "account"
    );
    drop(all);
    let one = server.app.join_slots.take(upload).unwrap();
    let complete = format!("/v1/uploads/{upload}/complete");
    assert_eq!(
        scope(anna.call("POST", &complete, Value::Null).await),
        "item"
    );
    drop(one);
    let lookup = json!({"email": "nobody@example.org"});
    loop {
        let answer = anna.call("POST", "/v1/people/lookup", lookup.clone()).await;
        if answer.0 == 429 {
            assert_eq!(scope(answer), "item");
            break;
        }
    }
    let all: Vec<_> = (0..32)
        .map(|_| server.app.guest_slots.take(&link_id).unwrap())
        .collect();
    assert_eq!(
        scope(part("/v1/public/uploads", &token, &id()).await),
        "address"
    );
    drop(all);

    // Existing or not, the answers are the same.
    let refused = async |path: &str, body: Value, from: &str| {
        for _ in 0..200 {
            let request = server
                .http
                .post(format!("{}{path}", server.base))
                .header("X-Forwarded-For", from)
                .json(&body);
            let answer = request.send().await.unwrap();
            if answer.status().as_u16() == 429 {
                return (429, answer.json::<Value>().await.unwrap());
            }
        }
        panic!("{path} has no limit");
    };
    let login =
        |email: &str| json!({"email": email, "login_key": b64([1; 32]), "device_name": "x"});
    let known = refused("/v1/login", login("anna@example.org"), "1.1.1.1").await;
    let unknown = refused("/v1/login", login("nobody@example.org"), "1.1.1.2").await;
    assert_eq!(known, unknown);
    assert_eq!(scope(known), "address");
    let access = json!({"access_key": b64([9; 32])});
    let path = |id: &str| format!("/v1/public/links/{id}/open");
    let known = refused(&path(&link_id), access.clone(), "1.1.1.3").await;
    let unknown = refused(&path(&id()), access, "1.1.1.4").await;
    assert_eq!(known, unknown);
    assert_eq!(scope(known), "address");
    server.stop().await;
}

#[tokio::test]
async fn guests_take_back_unfinished_uploads() {
    let server = Server::start(&[("MAX_GUEST_BYTES", "100")]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let (first, second) = (id(), id());
    for (link_id, key) in [(&first, 1), (&second, 2)] {
        let mut body = link(&album, key, true);
        body["upload_limit"] = json!(3);
        anna.ok("PUT", &format!("/v1/links/{link_id}"), body).await;
    }
    let max = server.app.config.max_file_bytes;
    let reply = open(&server, &first, 1).await.1;
    assert_eq!(
        reply["upload"],
        json!({"items_left": 3, "bytes_left": 100, "max_file_bytes": max})
    );
    let token = reply["token"].as_str().unwrap().to_owned();
    let other = open(&server, &second, 2).await.1["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let base = "/v1/public/uploads";
    let remove = async |token: &str, upload: &str| {
        let path = format!("{base}/{upload}");
        server
            .call("DELETE", &path, Some(token), Value::Null)
            .await
            .0
    };

    let sent = upload(&server, base, &token, b"sent").await;
    let body = json!({
        "id": id(), "guest_key": sealed("g"), "sealed_metadata": sealed("m"),
        "blobs": [{"kind": "original", "upload_id": sent}],
    });
    assert_eq!(
        server
            .call("POST", "/v1/public/inbox", Some(&token), body)
            .await
            .0,
        204
    );
    let begun = server
        .call("POST", base, Some(&token), json!({"size": 90}))
        .await
        .1;
    let begun = begun["upload_id"].as_str().unwrap();
    let ready = upload(&server, base, &token, b"ready").await;
    let owned = anna.upload(b"by the owner").await;
    let full = json!({"size": 10});
    assert_eq!(
        server
            .call("POST", base, Some(&token), full.clone())
            .await
            .0,
        413
    );
    let left = open(&server, &first, 1).await.1["upload"].clone();
    assert_eq!(
        (&left["items_left"], &left["bytes_left"]),
        (&json!(2), &json!(1))
    );

    // Neither what was sent, nor uploads of another link or of the owner, nor a random ID.
    for (token, upload) in [
        (&token, sent.as_str()),
        (&token, &owned),
        (&token, &id()),
        (&other, begun),
        (&other, &ready),
    ] {
        assert_eq!(remove(token, upload).await, 404);
    }
    assert_eq!(remove(&token, begun).await, 204);
    assert_eq!(remove(&token, begun).await, 404);
    assert_eq!(remove(&token, &ready).await, 204);
    assert_eq!(server.call("POST", base, Some(&token), full).await.0, 200);
    let inbox = anna.ok("GET", "/v1/inbox", Value::Null).await;
    assert_eq!(inbox["items"].as_array().unwrap().len(), 1);
    for _ in 0..50 {
        if !walk(server.storage.path())
            .iter()
            .any(|(path, _)| path.contains(&ready))
        {
            server.stop().await;
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    panic!("the upload is still in the storage");
}

#[tokio::test]
async fn a_viewer_cannot_use_up_the_space_of_the_owner() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "viewer").await;
    let path = format!("/v1/albums/{album}/records");
    let comment = || json!({"records": [{"id": id(), "revision": 0, "sealed": sealed(&"x".repeat(190_000))}]});
    let used = async || {
        anna.ok("GET", "/v1/account", Value::Null).await["used_bytes"]
            .as_i64()
            .unwrap()
    };
    let mut answers = Vec::new();
    for _ in 0..30 {
        answers.push(ben.call("POST", &path, comment()).await);
    }
    let accepted = answers.iter().filter(|(status, _)| *status == 200).count();
    assert_eq!(accepted, 22, "4 MiB");
    assert_eq!(answers[29].0, 413);
    assert_eq!(answers[29].1["error"]["code"], "quota_exceeded");
    assert!(used().await <= 4 << 20);
    anna.ok("POST", &path, comment()).await;
    let own = used().await - 22 * 190_000;

    // Without asking for it the comments stay, as before.
    let member = format!("/v1/albums/{album}/members/{}", ben.id);
    anna.ok("DELETE", &member, Value::Null).await;
    assert!(used().await > 22 * 190_000);
    // It also works once the person is gone.
    let everything = format!("{member}?records=true");
    ben.fail("DELETE", &everything, Value::Null, 404).await;
    anna.ok("DELETE", &everything, Value::Null).await;
    assert_eq!(used().await, own);
    let left = walk(server.storage.path())
        .into_iter()
        .filter(|(path, _)| path.contains("/records/"));
    assert_eq!(left.count(), 1);
    let gone = anna.changes("").await.0;
    let gone = gone
        .iter()
        .filter(|change| change["type"] == "record" && change["deleted"] == true);
    assert_eq!(gone.count(), 22);
    server.stop().await;
}

#[tokio::test]
async fn the_inbox_comes_in_pages() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let eve = server.register("eve@example.org").await;
    let album = anna.album().await;
    // Two in the same millisecond at the border, and none of them has any content.
    sqlx::query(
        "INSERT INTO inbox (owner_id, id, link_id, album_id, guest_key, sealed_metadata, created_at)
         SELECT $1, decode(lpad(to_hex(n), 32, '0'), 'hex'), $2, $2, 'k', 'm', n / 2
         FROM generate_series(1, 1201) AS n",
    )
    .bind(anna.id.parse::<photo_server::types::Id>().unwrap())
    .bind(album.parse::<photo_server::types::Id>().unwrap())
    .execute(&server.app.db)
    .await
    .unwrap();
    let mut seen = std::collections::BTreeSet::new();
    let (mut path, mut pages) = ("/v1/inbox".to_owned(), 0);
    loop {
        let page = anna.ok("GET", &path, Value::Null).await;
        pages += 1;
        for item in page["items"].as_array().unwrap() {
            assert!(seen.insert(item["id"].as_str().unwrap().to_owned()));
        }
        let Some(next) = page["next"].as_str() else {
            break;
        };
        path = format!("/v1/inbox?after={next}");
    }
    assert_eq!((pages, seen.len()), (3, 1201));
    anna.fail("GET", "/v1/inbox?after=x", Value::Null, 400)
        .await;
    let path = format!("/v1/inbox/{}", seen.first().unwrap());
    eve.fail("DELETE", &path, Value::Null, 404).await;
    anna.ok("DELETE", &path, Value::Null).await;
    anna.fail("DELETE", &path, Value::Null, 404).await;
    server.stop().await;
}

/// Knowing the ID of a link is not enough to keep others out of it.
#[tokio::test]
async fn wrong_keys_do_not_close_a_link() {
    let server = Server::start(&[
        ("DEV_RATE_LIMIT_FACTOR", "1"),
        ("TRUSTED_PROXIES", "127.0.0.0/8"),
    ])
    .await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let link_id = id();
    let path = format!("/v1/links/{link_id}");
    anna.ok("PUT", &path, link(&album, 1, false)).await;
    let open = async |from: String, key: u8| {
        let url = format!("{}/v1/public/links/{link_id}/open", server.base);
        let request = server.http.post(url).header("X-Forwarded-For", from);
        let request = request.json(&json!({"access_key": b64([key; 32])}));
        request.send().await.unwrap().status().as_u16()
    };
    for n in 0..700 {
        open(format!("7.7.{}.{}", n / 200, n % 200), 2).await;
    }
    assert_eq!(open("9.9.9.9".into(), 1).await, 200);
    for _ in 0..40 {
        assert_eq!(
            open("9.9.9.9".into(), 1).await,
            200,
            "only wrong keys count"
        );
    }
    for _ in 0..30 {
        assert_eq!(open("6.6.6.6".into(), 2).await, 403);
    }
    assert_eq!(open("6.6.6.6".into(), 1).await, 429);
    server.stop().await;
}

/// Whoever takes many downloads and never reads them only stands in their own way.
#[tokio::test]
async fn downloads_are_limited_by_link_and_address() {
    let server = Server::start(&[("TRUSTED_PROXIES", "127.0.0.0/8")]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("photo").await;
    anna.add(&album, &photo).await;
    let link_id = id();
    let path = format!("/v1/links/{link_id}");
    anna.ok("PUT", &path, link(&album, 1, false)).await;
    let token = open(&server, &link_id, 1).await.1["token"].clone();
    let url = format!("{}/v1/public/files/{photo}/blobs/original", server.base);
    let ask = async |from: &str| {
        let request = server.http.get(&url).bearer_auth(token.as_str().unwrap());
        let request = request.header("X-Forwarded-For", from).send();
        let waited = tokio::time::timeout(std::time::Duration::from_secs(2), request).await;
        waited.ok().map(|answer| answer.unwrap().status().as_u16())
    };
    let slots = &server.app.guest_download_slots;
    let held: Vec<_> = (0..32)
        .map(|_| slots.take(format!("{link_id} 1.1.1.1")).unwrap())
        .collect();
    assert_eq!(ask("1.1.1.1").await, None);
    assert_eq!(ask("2.2.2.2").await, Some(200));
    drop(held);
    for _ in 0..40 {
        assert_eq!(ask("1.1.1.1").await, Some(200), "places come back");
    }
    server.stop().await;
}

#[tokio::test]
async fn a_page_of_an_album_ends_before_it_gets_too_large() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let link_id = id();
    let path = format!("/v1/links/{link_id}");
    anna.ok("PUT", &path, link(&album, 1, false)).await;
    let mut photos = std::collections::BTreeSet::new();
    for n in 0..150 {
        let photo = anna.file(&format!("photo {n}")).await;
        anna.add(&album, &photo).await;
        photos.insert(photo);
    }
    sqlx::query("UPDATE files SET sealed_metadata = decode(repeat('ab', 65536), 'hex')")
        .execute(&server.app.db)
        .await
        .unwrap();
    let token = open(&server, &link_id, 1).await.1["token"].clone();
    let (mut path, mut sizes) = ("/v1/public/album".to_owned(), Vec::new());
    loop {
        let (_, page) = server.call("GET", &path, token.as_str(), Value::Null).await;
        let entries = page["entries"].as_array().unwrap();
        sizes.push(entries.len());
        for entry in entries {
            assert!(photos.remove(entry["file_id"].as_str().unwrap()));
        }
        let Some(next) = page["next"].as_str() else {
            break;
        };
        path = format!("/v1/public/album?after={next}");
    }
    assert!(photos.is_empty());
    assert_eq!(sizes, [64, 64, 22]);
    server.stop().await;
}

#[tokio::test]
async fn entries_of_an_album_stay_small() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("photo").await;
    let entry = json!({"file_id": photo, "sealed_file_key": sealed(&"k".repeat(600))});
    let body = json!({"key_revision": 1, "entries": [entry]});
    anna.fail("POST", &format!("/v1/albums/{album}/entries"), body, 400)
        .await;
    server.stop().await;
}

#[tokio::test]
async fn albums_together_have_a_limit() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let (first, second) = (anna.file("first").await, anna.file("second").await);
    for _ in 0..5 {
        anna.album().await;
    }
    // Without checking the references this takes seconds instead of minutes.
    let mut tx = server.app.db.begin().await.unwrap();
    sqlx::query("SELECT set_config('test.album', $1, true)")
        .bind(&album)
        .execute(&mut *tx)
        .await
        .unwrap();
    for query in [
        "SET LOCAL session_replication_role = replica",
        "INSERT INTO album_entries
         SELECT id, substring(sha256(int4send(n)) FOR 16), 'k', 1
         FROM albums, generate_series(1, 100000) n WHERE NOT id = decode(current_setting('test.album'), 'hex')
         LIMIT 499999",
    ] {
        sqlx::query(query).execute(&mut *tx).await.unwrap();
    }
    tx.commit().await.unwrap();
    anna.add(&album, &first).await;
    let entry = json!({"file_id": second, "sealed_file_key": sealed("k")});
    let body = json!({"key_revision": 1, "entries": [entry]});
    let path = format!("/v1/albums/{album}/entries");
    anna.fail("POST", &path, body.clone(), 409).await;
    // Removing one makes room at once.
    sqlx::query("DELETE FROM album_entries WHERE file_id = $1")
        .bind(first.parse::<photo_server::types::Id>().unwrap())
        .execute(&server.app.db)
        .await
        .unwrap();
    anna.ok("POST", &path, body).await;
    server.stop().await;
}

#[tokio::test]
async fn a_full_album_does_not_stop_a_photo_from_being_saved() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("before").await;
    let mut tx = server.app.db.begin().await.unwrap();
    for query in [
        "SET LOCAL session_replication_role = replica",
        "INSERT INTO album_entries
         SELECT id, substring(sha256(int4send(n)) FOR 16), 'k', 1
         FROM albums, generate_series(1, 99999) n",
    ] {
        sqlx::query(query).execute(&mut *tx).await.unwrap();
    }
    tx.commit().await.unwrap();
    let entries = json!([{"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}]);
    let (status, last) = anna.put_file(&id(), "last", entries.clone()).await;
    assert_eq!((status, last.get("full_albums")), (200, None));
    let cursor = anna.changes("").await.1;
    let one_too_many = id();
    let (status, reply) = anna.put_file(&one_too_many, "more", entries).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(reply["full_albums"], json!([album]));
    assert_eq!(reply["type"], "file");
    let changes = anna.changes(&cursor).await.0;
    let entry = changes.iter().find(|change| change["type"] == "entry");
    let entry = entry.unwrap();
    assert_eq!(
        (&entry["file_id"], &entry["deleted"]),
        (&json!(one_too_many), &json!(true))
    );
    // Adding it later says why it does not work. What is in there already can be sent again.
    let path = format!("/v1/albums/{album}/entries");
    let add = |file: &Value| json!({"key_revision": 1, "entries": [{"file_id": file, "sealed_file_key": sealed("k")}]});
    let error = anna.fail("POST", &path, add(&json!(photo)), 409).await;
    assert_eq!(error["reason"], "album_full");
    assert_eq!(error.get("current"), None);
    anna.ok("POST", &path, add(&last["id"])).await;
    let count = "SELECT count(*) FROM album_entries";
    assert_eq!(server.count(count).await, 100_000);
    server.stop().await;
}
