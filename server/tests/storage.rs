#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::collections::BTreeMap;

use common::*;
use photo_server::{
    invite, jobs, mirror, orphans, recover,
    routes::accounts::Purpose,
    types::{DAY, now},
};
use serde_json::{Value, json};

/// Mails would otherwise end up in the log, which `secrets_stay_secret` looks through.
const NO_MAIL: (&str, &str) = ("DEV_LOG_CODES", "");

/// Everything a person sees, without what a rebuilt server may number differently.
async fn picture(account: &Account<'_>) -> BTreeMap<String, Value> {
    account
        .changes("")
        .await
        .0
        .into_iter()
        .filter(|change| change["deleted"] != true)
        .map(|mut change| {
            // A recovery starts the 30 days in the trash again.
            if change["trashed_at"].is_i64() {
                change["trashed_at"] = json!("some time");
            }
            let key = ["type", "album_id", "file_id", "id"]
                .map(|name| change[name].as_str().unwrap_or("").to_owned())
                .join("/");
            (key, change)
        })
        .collect()
}

async fn claim(server: &Server, account: &mut Account<'_>, code: &str) -> (u16, Value) {
    let begun = server
        .post(
            "/v1/recovery/claim/start",
            json!({"account_id": account.id}),
        )
        .await
        .1;
    let name = server.app.config.server_name();
    let proof = recovery_proof(&account.material, &name, &begun["challenge"]);
    let body = json!({
        "challenge": begun["challenge"], "signature": proof.0, "email": account.email,
        "code": code, "password_slot": proof.1, "login_key": proof.2, "device_name": "Phone",
    });
    let reply = server.post("/v1/recovery/claim/finish", body).await;
    if let Some(token) = reply.1["token"].as_str() {
        account.token = token.to_owned();
    }
    reply
}

#[tokio::test]
async fn library_comes_back_from_storage() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let mut ben = server.register("ben@example.org").await;
    let eve = server.register("eve@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "contributor").await;
    anna.share(&album, &eve, "viewer").await;
    let beach = anna.file("beach").await;
    let dog = ben.file("dog").await;
    let hidden = ben.file("hidden").await;
    let trashed = anna.file("trashed").await;
    anna.add(&album, &beach).await;
    anna.add(&album, &trashed).await;
    ben.add(&album, &dog).await;
    ben.add(&album, &hidden).await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [trashed]}))
        .await;
    ben.ok("POST", "/v1/files/trash", json!({"ids": [hidden]}))
        .await;
    anna.ok(
        "PATCH",
        &format!("/v1/files/{beach}"),
        json!({"revision": 1, "sealed_metadata": sealed("edited")}),
    )
    .await;
    let records =
        |text: &str| json!({"records": [{"id": id(), "revision": 0, "sealed": sealed(text)}]});
    anna.ok("POST", "/v1/records", records("person")).await;
    ben.ok(
        "POST",
        &format!("/v1/albums/{album}/records"),
        records("comment"),
    )
    .await;
    anna.ok(
        "DELETE",
        &format!("/v1/albums/{album}/members/{}", eve.id),
        Value::Null,
    )
    .await;
    let rekeyed =
        |file: &str| json!({"file_id": file, "sealed_file_key": sealed(&format!("{file} new"))});
    anna.ok(
        "POST",
        &format!("/v1/albums/{album}/rekey"),
        json!({
            "revision": 1, "sealed_key": sealed("new"), "sealed_metadata": sealed("with old_keys"),
            "members": [{"account_id": ben.id, "shared_key": sealed("new shared")}],
            "entries": [rekeyed(&beach), rekeyed(&dog), rekeyed(&trashed)],
        }),
    )
    .await;
    let deleted = anna.file("deleted").await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [deleted]}))
        .await;
    anna.ok("POST", "/v1/files/delete", json!({"ids": [deleted]}))
        .await;
    let used = "SELECT sum(used_bytes)::bigint FROM accounts";
    let before = (
        picture(&anna).await,
        picture(&ben).await,
        server.count(used).await,
    );
    let old_cursor = anna.changes("").await.1;
    assert!(
        recover::recover(&server.app, false).await.is_err(),
        "only into an empty database"
    );

    empty_database(&server).await;
    assert!(recover::needs_recovery(&server.app).await.unwrap());
    let app = server.with(&[]).await;
    let report = recover::recover(&app, false).await.unwrap();
    assert_eq!(
        (
            report.accounts,
            report.files,
            report.albums,
            report.entries,
            report.records,
            report.skipped
        ),
        (3, 4, 1, 4, 2, 0)
    );
    assert!(!recover::needs_recovery(&server.app).await.unwrap());
    // Locked until someone proves the recovery key.
    let login = json!({"email": anna.email, "login_key": b64(anna.material.login_key.expose()), "device_name": "x"});
    assert_eq!(server.post("/v1/login", login).await.0, 401);
    anna.fail("GET", "/v1/account", Value::Null, 401).await;

    // The same process kept its old secret, so codes come from the restarted one.
    let code = photo_server::routes::accounts::new_code(
        &server.app,
        "anna@example.org",
        Purpose::Claim,
        None,
    )
    .await
    .unwrap();
    let wrong = if code == "000000" { "000001" } else { "000000" };
    let (status, reply) = claim(&server, &mut anna, wrong).await;
    assert_eq!(status, 400);
    assert_eq!(reply["error"]["reason"], "wrong_code");
    let (status, reply) = claim(&server, &mut anna, &code).await;
    assert_eq!(status, 200, "{reply}");
    // Without mail the operator makes the code, for exactly this account.
    let for_eve = invite::claim_code(&server.app, &eve.id, "ben@example.org")
        .await
        .unwrap();
    assert_eq!(claim(&server, &mut ben, &for_eve).await.0, 400);
    assert!(
        invite::claim_code(&server.app, &ben.id, "anna@example.org")
            .await
            .is_err()
    );
    assert!(
        invite::claim_code(&server.app, &anna.id, "new@example.org")
            .await
            .is_err()
    );
    // As the app shows it.
    let groups: Vec<&str> = (0..32).step_by(4).map(|at| &ben.id[at..at + 4]).collect();
    let number = format!(" {} ", groups.join(" ").to_uppercase());
    let for_ben = invite::claim_code(&server.app, &number, "ben@example.org")
        .await
        .unwrap();
    assert_eq!(claim(&server, &mut ben, &for_ben).await.0, 200);
    assert_eq!(claim(&server, &mut ben, &for_ben).await.0, 400, "used once");

    let after = (
        picture(&anna).await,
        picture(&ben).await,
        server.count(used).await,
    );
    assert_eq!(before, after);
    let page = anna
        .ok(
            "GET",
            &format!("/v1/changes?after={old_cursor}"),
            Value::Null,
        )
        .await;
    assert_eq!(page["reset"], true);
    let blob = format!("/v1/files/{beach}/blobs/original");
    assert_eq!(get(&server, &blob, &ben.token, None).await.2, b"beach");
    ben.ok("POST", "/v1/files/restore", json!({"ids": [hidden]}))
        .await;
    let entry = anna.entry(&album, &hidden).await;
    assert_eq!(
        entry["sealed_file_key"],
        sealed(&format!("{hidden} in album")),
        "with the old key"
    );
    anna.ok("POST", "/v1/files/restore", json!({"ids": [trashed]}))
        .await;
    anna.file("life goes on").await;
    app.db.close().await;
    server.stop().await;
}

#[tokio::test]
async fn recovery_leaves_out_damaged_items() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let good = anna.file("good").await;
    let bad = anna.file("bad").await;
    let partial = anna.file("partial").await;
    let dir = server
        .storage
        .path()
        .join(format!("accounts/{}/files", anna.id));
    std::fs::write(dir.join(&bad).join("file.json"), "{").unwrap();
    for entry in std::fs::read_dir(dir.join(&partial)).unwrap() {
        let path = entry.unwrap().path();
        if path.to_string_lossy().contains("thumbnail") {
            std::fs::remove_file(path).unwrap();
        }
    }
    empty_database(&server).await;
    let report = recover::recover(&server.app, false).await.unwrap();
    assert_eq!((report.files, report.skipped), (2, 2));
    assert_eq!(server.count("SELECT count(*) FROM blobs").await, 3);
    // What was left out must not be thrown away afterwards.
    jobs::sweep(&server.app, now() + 10 * DAY).await.unwrap();
    assert!(dir.join(&good).join("file.json").exists());
    assert!(dir.join(&bad).join("file.json").exists());
    assert_eq!(
        std::fs::read_dir(dir.join(&bad)).unwrap().count(),
        3,
        "content stays too"
    );
    server.stop().await;
}

#[tokio::test]
async fn secrets_stay_secret() {
    let logs = logs();
    let server = Server::start(&[("DEV_LOG_CODES", "")]).await;
    let anna = server.register("anna-secret@example.org").await;
    let ben = server.register("ben-secret@example.org").await;
    let login = json!({
        "email": anna.email, "login_key": b64(anna.material.login_key.expose()), "device_name": "x",
    });
    server.post("/v1/login", login).await;
    // Sealed the way an app does it, with names that must never appear anywhere.
    let key = photo_core::Key::generate().unwrap();
    let title = "Hochzeit von Klara am Bodensee";
    let context = photo_core::Context::new([b"album"]);
    let metadata = photo_core::seal(
        &key,
        photo_core::Purpose::Metadata,
        &context,
        title.as_bytes(),
    );
    let metadata = b64(metadata.unwrap());
    let album = id();
    anna.ok(
        "PUT",
        &format!("/v1/albums/{album}"),
        json!({"sealed_key": sealed("k"), "sealed_metadata": metadata}),
    )
    .await;
    anna.share(&album, &ben, "viewer").await;
    anna.file("photo").await;
    let access = b64([77; 32]);
    let link = id();
    anna.ok(
        "PUT",
        &format!("/v1/links/{link}"),
        json!({
            "album_id": album, "sealed_label": sealed("l"), "sealed_secret": sealed("s"),
            "sealed_album_key": sealed("k"), "access_key": access, "allow_upload": true,
        }),
    )
    .await;
    let guest = server
        .post(
            &format!("/v1/public/links/{link}/open"),
            json!({"access_key": access}),
        )
        .await
        .1;
    anna.call(
        "POST",
        "/v1/login",
        json!({"email": anna.email, "login_key": 5}),
    )
    .await;

    let tables: Vec<String> = sqlx::query_scalar(
        "SELECT quote_ident(table_name) FROM information_schema.tables
         WHERE table_schema = 'public'",
    )
    .fetch_all(&server.app.db)
    .await
    .unwrap();
    assert!(tables.len() > 20, "{tables:?}");
    let mut database = String::new();
    for table in tables {
        let query = format!("SELECT t::text FROM {table} t");
        let rows: Vec<String> = sqlx::query_scalar(sqlx::AssertSqlSafe(query))
            .fetch_all(&server.app.db)
            .await
            .unwrap();
        database.push_str(&rows.join("\n"));
    }
    let storage: String = walk(server.storage.path())
        .into_iter()
        .map(|(path, bytes)| format!("{path}\n{}\n", String::from_utf8_lossy(&bytes)))
        .collect();
    let logged = String::from_utf8_lossy(&logs.lock().unwrap()).into_owned();
    assert!(
        database.contains("anna-secret@example.org"),
        "these are the real tables"
    );
    assert!(storage.contains(&metadata) && logged.contains("/v1/albums/{id}"));

    let hex_of = |text: &str| {
        use base64::Engine;
        hex::encode(
            base64::prelude::BASE64_URL_SAFE_NO_PAD
                .decode(text)
                .unwrap(),
        )
    };
    let login_key = b64(anna.material.login_key.expose());
    let guest = guest["token"].as_str().unwrap();
    let words = anna.material.recovery_key.to_words().unwrap();
    for (name, secret) in [
        ("password", PASSWORD.to_owned()),
        ("title", title.to_owned()),
        ("recovery key", words.to_string()),
        ("login key", login_key.clone()),
        ("login key", hex_of(&login_key)),
        ("token", anna.token.clone()),
        ("token", hex_of(&anna.token)),
        ("guest token", guest.to_owned()),
        ("guest token", hex_of(guest)),
        ("access key", access.clone()),
        ("access key", hex_of(&access)),
    ] {
        assert!(!database.contains(&secret), "{name} in the database");
        assert!(!storage.contains(&secret), "{name} in storage");
        assert!(!logged.contains(&secret), "{name} in the log");
    }
    let slot = slot(&anna.material.record.password);
    for private in [
        "password_slot",
        "@example.org",
        "login",
        slot["master_key"].as_str().unwrap(),
    ] {
        assert!(!storage.contains(private), "{private} in storage");
    }
    // The names of columns are fine there, sqlx logs statements without their values.
    for private in ["@example.org", slot["master_key"].as_str().unwrap()] {
        assert!(!logged.contains(private), "{private} in the log");
    }
    for id in [&anna.id, &album, &link] {
        assert!(
            !logged.contains(id.as_str()),
            "IDs do not belong into the log"
        );
    }
    server.stop().await;
}

#[tokio::test]
async fn mirror_delays_deletions() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let run = async |delay: i64| mirror::run(&server.app, copy, delay).await;
    assert!(
        run(DAY).await.is_err(),
        "an empty main storage is suspicious"
    );
    let anna = server.register("anna@example.org").await;
    let photo = anna.file("beach").await;
    let report = run(DAY).await.unwrap();
    assert_eq!((report.copied, report.deleted), (4, 0));
    let count = |dir: &std::path::Path| walk(&dir.join("accounts")).len();
    assert_eq!(count(target.path()), count(server.storage.path()));
    anna.ok("POST", "/v1/files/trash", json!({"ids": [photo]}))
        .await;
    anna.ok("POST", "/v1/files/delete", json!({"ids": [photo]}))
        .await;
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    assert_eq!(count(server.storage.path()), 1);
    let report = run(DAY).await.unwrap();
    assert_eq!((report.waiting, report.deleted), (3, 0));
    assert_eq!(count(target.path()), 4);
    let report = run(0).await.unwrap();
    assert_eq!((report.waiting, report.deleted), (0, 3));
    assert_eq!(count(target.path()), 1);

    // The copy is a complete storage of its own.
    let photo = anna.file("mountain").await;
    run(DAY).await.unwrap();
    empty_database(&server).await;
    let app = server
        .with(&[("STORAGE", target.path().to_str().unwrap()), ("MIRROR", "")])
        .await;
    assert_eq!(recover::recover(&app, false).await.unwrap().files, 1);
    assert_eq!(server.count("SELECT count(*) FROM files").await, 1);
    assert!(
        walk(target.path())
            .iter()
            .any(|(path, _)| path.contains(&photo))
    );
    app.db.close().await;
    server.stop().await;
}

#[tokio::test]
async fn old_things_are_cleaned_up() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let old = anna.file("old").await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [old]}))
        .await;
    let kept = anna.file("kept").await;
    let unfinished = anna.upload(b"never used").await;
    invite::invite(&server.app, "ben@example.org")
        .await
        .unwrap();
    server.code("ben@example.org", Purpose::Register).await;
    server
        .post("/v1/recovery/start", json!({"email": "anna@example.org"}))
        .await;
    let link = id();
    anna.ok(
        "PUT",
        &format!("/v1/links/{link}"),
        json!({
            "album_id": album, "sealed_label": sealed("l"), "sealed_secret": sealed("s"),
            "sealed_album_key": sealed("k"), "access_key": b64([1; 32]), "allow_upload": true,
            "expires_at": now() + 1000,
        }),
    )
    .await;
    server
        .post(
            &format!("/v1/public/links/{link}/open"),
            json!({"access_key": b64([1; 32])}),
        )
        .await;
    let public_key = b64(anna.material.record.storage.public_identity.to_bytes());
    server
        .post("/v1/tv", json!({"public_key": public_key}))
        .await;

    jobs::clean_up(&server.app, now()).await.unwrap();
    jobs::sweep(&server.app, now()).await.unwrap();
    let left = "SELECT (SELECT count(*) FROM files) + (SELECT count(*) FROM uploads)
        + (SELECT count(*) FROM email_codes) + (SELECT count(*) FROM invites)
        + (SELECT count(*) FROM challenges) + (SELECT count(*) FROM links)
        + (SELECT count(*) FROM link_sessions) + (SELECT count(*) FROM tv_sessions)
        + (SELECT count(*) FROM sessions)";
    assert_eq!(server.count(left).await, 10, "nothing is old yet");
    jobs::clean_up(&server.app, now() + 29 * DAY).await.unwrap();
    assert_eq!(server.count("SELECT count(*) FROM files").await, 2);
    assert_eq!(server.count("SELECT count(*) FROM links").await, 1);
    jobs::clean_up(&server.app, now() + 31 * DAY).await.unwrap();
    assert_eq!(server.count(left).await, 2, "one file and the session");
    assert_eq!(anna.find("file", &old).await["deleted"], true);
    assert_eq!(anna.find("file", &kept).await.get("deleted"), None);
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    let paths = walk(server.storage.path());
    assert!(
        !paths
            .iter()
            .any(|(path, _)| path.contains(&old) || path.contains(&unfinished))
    );

    // Leftovers of a crash: content without a row, and an upload nobody knows.
    let account = server.storage.path().join("accounts").join(&anna.id);
    let orphan = account.join(format!("files/{kept}/original-{}", id()));
    std::fs::write(&orphan, "x").unwrap();
    let upload = server
        .storage
        .path()
        .join(format!("uploads/{}/{}", anna.id, id()));
    std::fs::create_dir_all(&upload).unwrap();
    std::fs::write(upload.join("0"), "x").unwrap();
    // Two joins, one of them interrupted long ago. The storage does not list such files.
    let joins = [upload.join("data#1"), upload.join("data#2")];
    for join in &joins {
        std::fs::write(join, "x").unwrap();
    }
    let long_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(3 * 24 * 3600);
    let join = std::fs::File::options()
        .write(true)
        .open(&joins[0])
        .unwrap();
    join.set_modified(long_ago).unwrap();
    jobs::sweep(&server.app, now() + DAY).await.unwrap();
    assert!(orphan.exists(), "could belong to a running request");
    jobs::sweep(&server.app, now() + 3 * DAY).await.unwrap();
    assert!(!upload.join("0").exists());
    // The database could be what is incomplete, so only the operator removes this one.
    assert!(orphan.exists());
    let found = orphans::in_storage(&server.app, now() + 3 * DAY)
        .await
        .unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(orphans::remove(&server.app, &found).await.unwrap(), 1);
    assert!(!orphan.exists());
    assert!(!joins[0].exists() && joins[1].exists());
    let blob = format!("/v1/files/{kept}/blobs/original");
    assert_eq!(get(&server, &blob, &anna.token, None).await.2, b"kept");
    jobs::clean_up(&server.app, now() + 181 * DAY)
        .await
        .unwrap();
    anna.fail("GET", "/v1/account", Value::Null, 401).await;
    server.stop().await;
}

#[tokio::test]
async fn pages_and_app_links() {
    let web = tempfile::tempdir().unwrap();
    std::fs::create_dir(web.path().join("assets")).unwrap();
    std::fs::write(web.path().join("index.html"), "<p>link").unwrap();
    std::fs::write(web.path().join("tv.html"), "<p>tv").unwrap();
    std::fs::write(web.path().join("assets/app-1.js"), "1").unwrap();
    let fingerprint = ["AB"; 32].join(":");
    std::fs::write(web.path().join("assets/app-1.js.br"), "br").unwrap();
    std::fs::write(web.path().join("assets/app-1.js.gz"), "gz").unwrap();
    let server = Server::start(&[
        ("WEB_DIR", web.path().to_str().unwrap()),
        ("APPLE_APP_IDS", "TEAM.org.example.photos"),
        ("ANDROID_APPS", &format!("org.example.photos={fingerprint}")),
    ])
    .await;
    let page = async |path: &str| {
        let response = server
            .http
            .get(format!("{}{path}", server.base))
            .send()
            .await
            .unwrap();
        let (status, headers) = (response.status().as_u16(), response.headers().clone());
        (status, headers, response.text().await.unwrap())
    };
    for (path, text) in [
        ("/s/0123abcd", "<p>link"),
        ("/s/", "<p>link"),
        ("/tv", "<p>tv"),
    ] {
        let (status, headers, body) = page(path).await;
        assert_eq!((status, body.as_str()), (200, text), "{path}");
        let policy = headers["content-security-policy"].to_str().unwrap();
        assert!(policy.contains("default-src 'none'") && !policy.contains("unsafe-inline"));
        assert_eq!(headers["referrer-policy"], "no-referrer");
        assert_eq!(headers["cache-control"], "no-cache");
    }
    let (_, headers, _) = page("/s/assets/app-1.js").await;
    assert!(
        headers["cache-control"]
            .to_str()
            .unwrap()
            .contains("immutable")
    );
    for (accept, encoding, text) in [
        ("br, gzip", Some("br"), "br"),
        ("gzip", Some("gzip"), "gz"),
        ("identity", None, "1"),
    ] {
        let request = server
            .http
            .get(format!("{}/s/assets/app-1.js", server.base))
            .header("Accept-Encoding", accept);
        let response = request.send().await.unwrap();
        let headers = response.headers().clone();
        let found = headers
            .get("content-encoding")
            .map(|value| value.to_str().unwrap());
        assert_eq!(found, encoding);
        assert_eq!(headers["vary"], "accept-encoding");
        assert_eq!(headers["content-type"], "text/javascript");
        assert_eq!(response.text().await.unwrap(), text);
    }
    let request = server
        .http
        .get(format!("{}/v1/server", server.base))
        .header("Accept-Encoding", "br, gzip");
    let response = request.send().await.unwrap();
    assert!(!response.headers().contains_key("content-encoding"));
    assert_eq!(
        page("/s/assets/missing.js").await.1["cache-control"],
        "no-cache"
    );
    for path in ["/s/..%2f..%2fetc/passwd", "/s/../../etc/passwd"] {
        assert!(!page(path).await.2.contains("root:"), "{path}");
    }
    let (_, headers, body) = page("/.well-known/apple-app-site-association").await;
    assert_eq!(headers["content-type"], "application/json");
    assert!(body.contains("TEAM.org.example.photos"));
    let (_, _, body) = page("/.well-known/assetlinks.json").await;
    assert!(body.contains(&fingerprint));
    server.stop().await;

    let server = Server::start(&[]).await;
    for path in [
        "/s/x",
        "/tv",
        "/.well-known/assetlinks.json",
        "/etc",
        "/v1/none",
    ] {
        assert_eq!(
            server.call("GET", path, None, Value::Null).await.0,
            404,
            "{path}"
        );
    }
    server.stop().await;
}

/// Needs an S3 server, see the README.
#[tokio::test]
#[ignore = "needs an S3 server on 127.0.0.1:55434"]
async fn storage_in_a_bucket() {
    let prefix = format!("s3://photos/{}", id());
    let mirror = format!("s3://photos/{}", id());
    let mut vars = vec![("STORAGE", prefix.as_str()), ("MIRROR", mirror.as_str())];
    for (name, value) in [
        ("S3_ENDPOINT", "http://127.0.0.1:55434"),
        ("S3_ACCESS_KEY", "photostest"),
        ("S3_SECRET_KEY", "photostest"),
    ] {
        for target in ["STORAGE", "MIRROR"] {
            vars.push((
                Box::leak(format!("{target}_{name}").into_boxed_str()),
                value,
            ));
        }
    }
    let server = Server::start(&vars).await;
    let anna = server.register("anna@example.org").await;
    let big: Vec<u8> = (0..20_000_000_u32).map(|n| (n % 251) as u8).collect();
    let upload = anna.upload(&big).await;
    let file = id();
    anna.ok(
        "PUT",
        &format!("/v1/files/{file}"),
        json!({
            "content_id": content("big"), "sealed_key": sealed("k"),
            "sealed_metadata": sealed("m"),
            "blobs": [{"kind": "original", "upload_id": upload}],
        }),
    )
    .await;
    let gone = anna.file("gone").await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [gone]}))
        .await;
    anna.ok("POST", "/v1/files/delete", json!({"ids": [gone]}))
        .await;
    let blob = format!("/v1/files/{file}/blobs/original");
    assert!(get(&server, &blob, &anna.token, None).await.2 == big);
    let part = get(&server, &blob, &anna.token, Some("bytes=16777210-16777230")).await;
    assert_eq!(
        (part.0, part.2.as_slice()),
        (206, &big[16_777_210..=16_777_230])
    );
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let report = mirror::run(&server.app, copy, DAY).await.unwrap();
    assert_eq!((report.copied, report.deleted), (3, 0));
    jobs::sweep(&server.app, now() + 3 * DAY).await.unwrap();
    assert!(get(&server, &blob, &anna.token, None).await.2 == big);
    empty_database(&server).await;
    let report = recover::recover(&server.app, false).await.unwrap();
    assert_eq!((report.accounts, report.files, report.skipped), (1, 1, 0));
    for store in [&server.app.store, copy] {
        store.delete_dir("").await.unwrap();
    }
    server.stop().await;
}

/// What storage says, without the choice of keys that only an unfinished key change needs.
fn contents(server: &Server) -> BTreeMap<String, Value> {
    walk(&server.storage.path().join("accounts"))
        .into_iter()
        .map(|(path, bytes)| {
            let mut value: Value = serde_json::from_slice(&bytes).unwrap_or(json!(bytes.len()));
            if let Some(key) = value["keys"][0]["sealed_file_key"]
                .as_str()
                .map(str::to_owned)
            {
                value["keys"] = json!(key);
            }
            if let Some(blobs) = value.get_mut("blobs").and_then(Value::as_array_mut) {
                blobs.sort_by_key(|blob| blob["kind"].to_string());
            }
            (path, value)
        })
        .collect()
}

async fn settled(server: &Server) {
    for _ in 0..50 {
        photo_server::repair::run_pending(&server.app, 0)
            .await
            .unwrap();
        if server.count("SELECT count(*) FROM repairs").await == 0 {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    panic!("some notes stay");
}

/// Every write fails at the very end, when storage has already changed.
#[tokio::test]
async fn failed_commits_do_not_leave_storage_behind() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "contributor").await;
    let photo = anna.file("beach").await;
    let trashed = anna.file("old").await;
    let dog = ben.file("dog").await;
    anna.add(&album, &photo).await;
    anna.add(&album, &trashed).await;
    ben.add(&album, &dog).await;
    let (record, comment) = (id(), id());
    let records = |id: &str, revision: i64, text: &str| json!({"records": [{"id": id, "revision": revision, "sealed": sealed(text)}]});
    let gone = |id: &str| json!({"records": [{"id": id, "revision": 1, "deleted": true}]});
    let comments = format!("/v1/albums/{album}/records");
    anna.ok("POST", "/v1/records", records(&record, 0, "a"))
        .await;
    ben.ok("POST", &comments, records(&comment, 0, "a")).await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [trashed]}))
        .await;
    let preview = anna.upload(b"preview").await;
    let original = anna.upload(b"new photo").await;
    let key = |file: &str| json!({"file_id": file, "sealed_file_key": sealed("rekeyed")});
    let own = anna.file("own").await;
    let (link_id, item) = (id(), id());
    anna.ok(
        "PUT",
        &format!("/v1/links/{link_id}"),
        link(&album, 1, true),
    )
    .await;
    send_to_inbox(&server, &link_id, &item, b"from a guest").await;

    let anna_does: Vec<(&str, String, Value)> = vec![
        (
            "PUT",
            format!("/v1/files/{}", id()),
            json!({
                "content_id": content("new"), "sealed_key": sealed("k"), "sealed_metadata": sealed("m"),
                "blobs": [{"kind": "original", "upload_id": original}],
                "album_entries": [{"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}],
            }),
        ),
        (
            "PATCH",
            format!("/v1/files/{photo}"),
            json!({"revision": 1, "sealed_metadata": sealed("x")}),
        ),
        (
            "PUT",
            format!("/v1/files/{photo}/blobs/thumbnail"),
            json!({"upload_id": preview}),
        ),
        (
            "PUT",
            format!("/v1/files/{trashed}/blobs/thumbnail"),
            json!({"upload_id": anna.upload(b"another preview").await}),
        ),
        (
            "POST",
            format!("/v1/inbox/{item}/accept"),
            accepting(
                &album,
                json!([{"kind": "thumbnail", "upload_id": anna.upload(b"small").await}]),
            ),
        ),
        ("POST", "/v1/files/trash".into(), json!({"ids": [photo]})),
        (
            "POST",
            "/v1/files/restore".into(),
            json!({"ids": [trashed]}),
        ),
        ("POST", "/v1/files/delete".into(), json!({"ids": [trashed]})),
        (
            "PUT",
            format!("/v1/albums/{}", id()),
            json!({"sealed_key": sealed("k"), "sealed_metadata": sealed("m")}),
        ),
        (
            "PUT",
            format!("/v1/albums/{album}"),
            json!({"revision": 1, "sealed_key": sealed("k"), "sealed_metadata": sealed("m")}),
        ),
        (
            "POST",
            format!("/v1/albums/{album}/entries"),
            json!({"key_revision": 1, "entries": [key(&own)]}),
        ),
        (
            "POST",
            format!("/v1/albums/{album}/entries/remove"),
            json!({"file_ids": [photo]}),
        ),
        (
            "PUT",
            format!("/v1/albums/{album}/members/{}", ben.id),
            json!({"key_revision": 1, "role": "viewer", "shared_key": sealed("k")}),
        ),
        (
            "DELETE",
            format!("/v1/albums/{album}/members/{}", ben.id),
            Value::Null,
        ),
        (
            "POST",
            format!("/v1/albums/{album}/rekey"),
            json!({
                "revision": 1, "sealed_key": sealed("n"), "sealed_metadata": sealed("n"),
                "members": [{"account_id": ben.id, "shared_key": sealed("n")}],
                "entries": [key(&photo), key(&trashed), key(&dog)],
            }),
        ),
        ("POST", "/v1/records".into(), records(&record, 1, "b")),
        ("POST", "/v1/records".into(), records(&id(), 0, "new")),
        ("POST", "/v1/records".into(), gone(&record)),
        ("POST", comments.clone(), gone(&comment)),
        ("DELETE", format!("/v1/albums/{album}"), Value::Null),
    ];
    let cara = server.register("cara@example.org").await;
    anna.share(&album, &cara, "contributor").await;
    cara.ok("POST", &comments, records(&id(), 0, "bye")).await;
    let leave = format!("/v1/albums/{album}/members/{}", cara.id);
    cara.ok("DELETE", &leave, Value::Null).await;
    // The uploads finished long before they are used.
    let long_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(3600);
    for (path, _) in walk(&server.storage.path().join("uploads")) {
        let file = std::fs::File::open(path).unwrap();
        file.set_modified(long_ago).unwrap();
    }
    let before = contents(&server);
    sqlx::raw_sql(
        "CREATE FUNCTION fail() RETURNS trigger LANGUAGE plpgsql AS
             $$ BEGIN RAISE EXCEPTION 'the disk is full'; END $$;
         CREATE CONSTRAINT TRIGGER fail AFTER INSERT OR UPDATE ON changes
             DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail();
         CREATE CONSTRAINT TRIGGER fail AFTER INSERT OR DELETE ON accounts
             DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail();",
    )
    .execute(&server.app.db)
    .await
    .unwrap();
    let check = async |what: &str, status: u16, tampered: bool| {
        assert_eq!(status, 500, "{what}");
        assert!(
            !tampered || contents(&server) != before,
            "{what} must reach storage first"
        );
        assert!(
            server.count("SELECT count(*) FROM repairs").await > 0,
            "{what}"
        );
        settled(&server).await;
        let after = contents(&server);
        let different: Vec<&String> = before
            .keys()
            .chain(after.keys())
            .filter(|path| before.get(*path) != after.get(*path))
            .collect();
        assert!(different.is_empty(), "{what}: {different:#?}");
    };
    for (method, path, body) in &anna_does {
        let status = anna.call(method, path, body.clone()).await.0;
        let what = format!("{method} {path} {body}");
        let removal =
            path.ends_with("/files/delete") || (*method == "DELETE" && !path.contains("members"));
        check(&what, status, !removal).await;
    }
    check(
        "leave",
        ben.call(
            "DELETE",
            &format!("/v1/albums/{album}/members/{}", ben.id),
            Value::Null,
        )
        .await
        .0,
        true,
    )
    .await;
    check(
        "delete account",
        ben.call("DELETE", "/v1/account", Value::Null).await.0,
        true,
    )
    .await;
    let status = cara.call("DELETE", "/v1/account", Value::Null).await.0;
    check("delete account after leaving", status, true).await;
    let material = material();
    let code = server.code("eve@example.org", Purpose::Register).await;
    let body = registration(&material, "eve@example.org", &code);
    check(
        "register",
        server.post("/v1/accounts", body.clone()).await.0,
        true,
    )
    .await;

    sqlx::raw_sql("DROP TRIGGER fail ON changes; DROP TRIGGER fail ON accounts")
        .execute(&server.app.db)
        .await
        .unwrap();
    assert_eq!(
        server.post("/v1/accounts", body).await.0,
        200,
        "the ID is free again"
    );
    let (_, path, body) = anna_does
        .iter()
        .find(|(_, path, _)| path.ends_with("/accept"))
        .unwrap();
    anna.ok("POST", path, body.clone()).await;
    let blob = format!("/v1/files/{item}/blobs/original");
    assert_eq!(
        get(&server, &blob, &anna.token, None).await.2,
        b"from a guest"
    );
    for (method, path, body) in &anna_does {
        // Some no longer apply after the others, but none may break.
        let status = anna.call(method, path, body.clone()).await.0;
        assert_ne!(status, 500, "{method} {path}");
    }
    settled(&server).await;
    let left = contents(&server);
    assert!(
        !left.keys().any(|path| path.contains(&album)),
        "the album is gone"
    );
    let seen = (picture(&anna).await, picture(&ben).await);
    let mut accounts = [anna, ben];
    empty_database(&server).await;
    recover::recover(&server.app, false).await.unwrap();
    let mut recovered = Vec::new();
    for account in &mut accounts {
        let code = invite::claim_code(&server.app, &account.id, &account.email)
            .await
            .unwrap();
        assert_eq!(claim(&server, account, &code).await.0, 200);
        recovered.push(picture(account).await);
    }
    assert_eq!((&recovered[0], &recovered[1]), (&seen.0, &seen.1));
    server.stop().await;
}

#[tokio::test]
async fn refused_writes_do_not_fill_the_disk() {
    let server = Server::start(&[("DEFAULT_QUOTA_BYTES", "1000")]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    anna.share(&album, &ben, "viewer").await;
    let before = contents(&server);
    let record = || json!({"records": [{"id": id(), "revision": 0, "sealed": b64([1; 1001])}]});
    for _ in 0..3 {
        anna.fail("POST", "/v1/records", record(), 413).await;
        ben.fail(
            "POST",
            &format!("/v1/albums/{album}/records"),
            record(),
            413,
        )
        .await;
    }
    assert_eq!(contents(&server), before);
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn a_lost_connection_does_not_stop_a_write() {
    use tokio::io::AsyncWriteExt;
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let address = server.base.trim_start_matches("http://").to_owned();
    for _ in 0..20 {
        let album = id();
        let body = json!({"sealed_key": sealed("k"), "sealed_metadata": sealed("m")}).to_string();
        let mut stream = tokio::net::TcpStream::connect(&address).await.unwrap();
        let request = format!(
            "PUT /v1/albums/{album} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {}\r\n\
             Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            anna.token,
            body.len()
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        stream.flush().await.unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(2)).await;
        drop(stream);
    }
    let stored = || {
        contents(&server)
            .keys()
            .filter(|path| path.ends_with("album.json"))
            .count()
    };
    // Nothing repairs here, so all writes have to come to their own end.
    for _ in 0..150 {
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        if stored() == 20 && server.count("SELECT count(*) FROM repairs").await == 0 {
            break;
        }
    }
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    assert_eq!(server.count("SELECT count(*) FROM albums").await, 20);
    assert_eq!(stored(), 20);
    server.stop().await;
}

#[tokio::test]
async fn second_copy_keeps_deleted_photos_apart() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let anna = server.register("anna@example.org").await;
    let gone = anna.file("gone").await;
    anna.file("kept").await;
    let copy = server.app.mirror.as_ref().unwrap();
    mirror::run(&server.app, copy, DAY).await.unwrap();
    anna.ok("POST", "/v1/files/trash", json!({"ids": [gone]}))
        .await;
    anna.ok("POST", "/v1/files/delete", json!({"ids": [gone]}))
        .await;
    settled(&server).await;
    mirror::run(&server.app, copy, DAY).await.unwrap();
    let app = server
        .with(&[("STORAGE", target.path().to_str().unwrap()), ("MIRROR", "")])
        .await;
    empty_database(&server).await;
    // The second copy was copied to its new place, which made every file look new.
    for (path, bytes) in walk(&target.path().join("accounts")) {
        std::fs::write(path, bytes).unwrap();
    }
    let report = recover::recover(&app, false).await.unwrap();
    assert_eq!((report.files, report.deleted), (1, 3));
    // Kept until the delay is over, then gone here as well.
    mirror::expire(&app, DAY).await.unwrap();
    assert!(
        walk(target.path())
            .iter()
            .any(|(path, _)| path.contains(&gone))
    );
    empty_database(&server).await;
    let report = recover::recover(&app, true).await.unwrap();
    assert_eq!((report.files, report.deleted), (2, 0));
    mirror::expire(&app, 0).await.unwrap();
    assert!(
        walk(target.path())
            .iter()
            .any(|(path, _)| path.contains(&gone))
    );
    app.db.close().await;
    server.stop().await;
}

#[tokio::test]
async fn delayed_deletions_spare_what_the_database_knows() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let photo = anna.file("beach").await;
    anna.add(&album, &photo).await;
    let sealed_text = json!({"records": [{"id": id(), "revision": 0, "sealed": sealed("x")}]});
    anna.ok("POST", "/v1/records", sealed_text.clone()).await;
    anna.ok("POST", &format!("/v1/albums/{album}/records"), sealed_text)
        .await;
    let root = server.storage.path().to_path_buf();
    let mut paths: Vec<String> = contents(&server)
        .into_keys()
        .map(|path| path[path.find("accounts/").unwrap()..].to_owned())
        .collect();
    assert!(paths.len() >= 8, "every kind of file: {paths:?}");
    let known = paths.clone();
    let owner = &anna.id;
    let unknown = [
        format!("accounts/{}/account.json", id()),
        format!("accounts/{owner}/files/{}/file.json", id()),
        format!("accounts/{owner}/files/{photo}/original-{}", id()),
        format!("accounts/{owner}/albums/{}/album.json", id()),
        format!("accounts/{owner}/albums/{album}/entries/{}.json", id()),
        format!("accounts/{owner}/albums/{album}/records/{}.json", id()),
        format!("accounts/{owner}/records/{}.json", id()),
    ];
    for path in &unknown {
        std::fs::create_dir_all(root.join(path).parent().unwrap()).unwrap();
        std::fs::write(root.join(path), "{}").unwrap();
    }
    paths.extend(unknown.iter().cloned());
    mirror::deleted_here(&server.app).await.unwrap();
    let database: Vec<u8> =
        sqlx::query_scalar("SELECT value FROM settings WHERE name = 'database'")
            .fetch_one(&server.app.db)
            .await
            .unwrap();
    let database = hex::encode(database);
    let missing: BTreeMap<String, i64> =
        paths.into_iter().map(|path| (path, now() + DAY)).collect();
    std::fs::write(
        root.join("mirror.json"),
        json!({"deleted": missing, "database": database}).to_string(),
    )
    .unwrap();
    mirror::expire(&server.app, -2 * DAY).await.unwrap();
    for path in known {
        assert!(root.join(&path).exists(), "{path}");
    }
    for path in unknown {
        assert!(!root.join(&path).exists(), "{path}");
    }
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn a_storage_that_is_not_mounted_stays_untouched() {
    let server = Server::start(&[]).await;
    assert!(!recover::storage_is_missing(&server.app).await.unwrap());
    let anna = server.register("anna@example.org").await;
    anna.file("beach").await;
    assert!(!recover::storage_is_missing(&server.app).await.unwrap());
    let accounts = server.storage.path().join("accounts");
    std::fs::rename(&accounts, server.storage.path().join("elsewhere")).unwrap();
    assert!(recover::storage_is_missing(&server.app).await.unwrap());
    assert!(jobs::sweep(&server.app, now()).await.is_err());
    assert!(!accounts.exists());
    server.stop().await;
}

/// The note of an earlier failure must survive a later success with the same object.
#[tokio::test]
async fn older_notes_are_still_worked_off() {
    use photo_server::repair::{Target, leave};
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let photo = anna.file("beach").await;
    let (owner, file) = (anna.id.parse().unwrap(), photo.parse().unwrap());
    leave(&server.app, &[Target::File { owner, file }], false)
        .await
        .unwrap();
    let stray = server
        .storage
        .path()
        .join(format!("accounts/{owner}/files/{file}/original-{}", id()));
    std::fs::write(&stray, "left by the failure").unwrap();
    let change = json!({"revision": 1, "sealed_metadata": sealed("new")});
    anna.ok("PATCH", &format!("/v1/files/{photo}"), change)
        .await;
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 1);
    settled(&server).await;
    assert!(!stray.exists());
    let originals = contents(&server)
        .into_keys()
        .filter(|path| path.contains("original-"));
    assert_eq!(originals.count(), 1);
    server.stop().await;
}

/// Ends every connection of the server, as a restart of Postgres does.
async fn cut_connections(server: &Server) {
    let other = sqlx::PgPool::connect(&server.app.config.database_url)
        .await
        .unwrap();
    sqlx::query(
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
         WHERE datname = current_database() AND pid <> pg_backend_pid()",
    )
    .execute(&other)
    .await
    .unwrap();
    other.close().await;
}

#[tokio::test]
async fn a_writer_without_its_connection_leaves_a_note() {
    use photo_server::{repair::Target, sync::Write};
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let owner = anna.id.parse().unwrap();
    let file = id();
    let mut write = Write::begin(&server.app.db).await.unwrap();
    let target = Target::File {
        owner,
        file: file.parse().unwrap(),
    };
    write.prepare(&server.app, [target]).await.unwrap();
    cut_connections(&server).await;
    // The lock is gone, so a repair uses up the note while the writer is still copying.
    settled(&server).await;
    let dir = server
        .storage
        .path()
        .join(format!("accounts/{owner}/files/{file}"));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(format!("original-{}", id())), "late").unwrap();
    assert!(write.commit().await.is_err());
    for _ in 0..100 {
        if server.count("SELECT count(*) FROM repairs").await > 0 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 1);
    settled(&server).await;
    assert!(!contents(&server).keys().any(|path| path.contains(&file)));
    server.stop().await;
}

/// Storage answers so late that the repair has lost its lock. By then the blob may belong to
/// a file that was saved in the meantime.
#[tokio::test]
async fn a_repair_without_its_connection_deletes_nothing() {
    use axum::{Router, http::Method, response::IntoResponse};
    use photo_server::repair::{Target, leave, run};
    use std::sync::{Arc, Mutex};
    use tokio::sync::Semaphore;
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let (owner, file) = (anna.id.parse().unwrap(), id());
    let blob = format!("accounts/{owner}/files/{file}/original-{}", id());
    let listing = format!(
        "<ListBucketResult><Name>photos</Name><IsTruncated>false</IsTruncated><Contents>\
         <Key>{blob}</Key><LastModified>2126-01-01T00:00:00.000Z</LastModified>\
         <ETag>\"1\"</ETag><Size>4</Size></Contents></ListBucketResult>"
    );
    let (asked, answer) = (Arc::new(Semaphore::new(0)), Arc::new(Semaphore::new(0)));
    let deleted = Arc::new(Mutex::new(Vec::new()));
    let bucket = {
        let (asked, answer, deleted) = (asked.clone(), answer.clone(), deleted.clone());
        Router::new().fallback(move |method: Method, uri: axum::http::Uri| async move {
            if method == Method::GET {
                asked.add_permits(1);
                answer.acquire().await.unwrap().forget();
                return ([("content-type", "application/xml")], listing).into_response();
            }
            deleted.lock().unwrap().push(format!("{method} {uri}"));
            "<DeleteResult><Deleted><Key>x</Key></Deleted></DeleteResult>".into_response()
        })
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let bucket = tokio::spawn(async move { axum::serve(listener, bucket).await.unwrap() });
    let app = server
        .with(&[
            ("STORAGE", "s3://photos"),
            ("STORAGE_S3_ENDPOINT", &endpoint),
            ("STORAGE_S3_ACCESS_KEY", "x"),
            ("STORAGE_S3_SECRET_KEY", "x"),
        ])
        .await;
    let target = Target::File {
        owner,
        file: file.parse().unwrap(),
    };
    leave(&app, &[target], false).await.unwrap();

    let repair = tokio::spawn({
        let app = app.clone();
        async move { run(&app, &[target]).await }
    });
    asked.acquire().await.unwrap().forget();
    cut_connections(&server).await;
    answer.add_permits(1);
    repair.await.unwrap();
    assert_eq!(*deleted.lock().unwrap(), Vec::<String>::new());
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 1);

    answer.add_permits(1);
    run(&app, &[target]).await;
    assert_eq!(deleted.lock().unwrap().len(), 1);
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    bucket.abort();
    app.db.close().await;
    app.notes_db.close().await;
    server.stop().await;
}

/// The database came back from a backup, so storage knows more than it does.
#[tokio::test]
async fn an_older_database_does_not_cost_photos() {
    use photo_server::repair::{Target, leave};
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let owner = anna.id.parse().unwrap();
    let album = anna.album().await;
    let trashed = anna.file("still in the trash").await;
    let restored = anna.file("taken out of the trash after the backup").await;
    let twice = anna.file("twice").await;
    anna.ok("POST", "/v1/files/trash", json!({"ids": [trashed]}))
        .await;
    sqlx::query("UPDATE files SET trashed_at = $1")
        .bind(now() - 33 * DAY)
        .execute(&server.app.db)
        .await
        .unwrap();
    let root = server.storage.path().join(format!("accounts/{owner}"));
    // The backup knows a second file with the same content that was deleted for good later on.
    let twin = anna.file("twice").await;
    std::fs::remove_dir_all(root.join(format!("files/{twin}"))).unwrap();
    let entries = root.join(format!("albums/{album}/entries"));
    let newer = entries.join(format!("{}.json", id()));
    let photo = id();
    let sidecar = root.join(format!("files/{photo}/file.json"));
    for path in [&newer, &sidecar] {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "{}").unwrap();
    }
    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    assert_eq!(recover::resync(&server.app).await.unwrap(), 1);
    anna.sign_in().await;
    tokio::time::sleep(std::time::Duration::from_millis(20)).await;

    jobs::clean_up(&server.app, now()).await.unwrap();
    assert_eq!(server.count("SELECT count(*) FROM files").await, 4);
    for photo in [&trashed, &twin] {
        assert!(anna.find("file", photo).await["trashed_at"].is_number());
    }
    for photo in [&restored, &twice] {
        let file = anna.find("file", photo).await;
        assert_eq!(file["trashed_at"], Value::Null, "{file}");
    }

    let stray = entries.join(format!("{}.json", id()));
    std::fs::write(&stray, "{}").unwrap();
    let target = Target::Album {
        owner,
        album: album.parse().unwrap(),
    };
    leave(&server.app, &[target], false).await.unwrap();
    settled(&server).await;
    assert!(newer.exists() && !stray.exists());

    let (status, answer) = anna.put_file(&photo, "a late repetition", json!([])).await;
    assert_eq!(status, 409, "{answer}");
    let target = Target::File {
        owner,
        file: photo.parse().unwrap(),
    };
    leave(&server.app, &[target], false).await.unwrap();
    settled(&server).await;
    assert!(sidecar.exists());

    // Whoever deletes the album means all of it.
    anna.ok("DELETE", &format!("/v1/albums/{album}"), Value::Null)
        .await;
    settled(&server).await;
    assert!(!newer.exists());
    server.stop().await;
}

#[tokio::test]
async fn a_retry_replaces_what_the_failure_left() {
    use photo_server::repair::{Target, leave};
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let photo = id();
    let sidecar = server
        .storage
        .path()
        .join(format!("accounts/{}/files/{photo}/file.json", anna.id));
    std::fs::create_dir_all(sidecar.parent().unwrap()).unwrap();
    std::fs::write(&sidecar, "{}").unwrap();
    let target = Target::File {
        owner: anna.id.parse().unwrap(),
        file: photo.parse().unwrap(),
    };
    leave(&server.app, &[target], false).await.unwrap();
    let (status, answer) = anna.put_file(&photo, "beach", json!([])).await;
    assert_eq!(status, 200, "{answer}");
    server.stop().await;
}

#[tokio::test]
async fn a_second_copy_needs_its_own_place() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    anna.file("beach").await;
    let before = contents(&server);
    let store = &server.app.store;
    assert!(mirror::is_same(store, store).await.unwrap());
    assert!(mirror::run(&server.app, store, DAY).await.is_err());
    assert_eq!(contents(&server), before);
    let other = tempfile::tempdir().unwrap();
    let app = server
        .with(&[("STORAGE", other.path().to_str().unwrap())])
        .await;
    assert!(!mirror::is_same(store, &app.store).await.unwrap());
    assert!(walk(other.path()).is_empty());
    app.db.close().await;
    server.stop().await;
}

/// Directories come and go all the time. No write may fail because of that.
#[tokio::test(flavor = "multi_thread")]
async fn writes_and_empty_directories() {
    let server = Server::start(&[]).await;
    let store = &server.app.store;
    let root = server.storage.path();
    let mut tasks = Vec::new();
    for worker in 0..8 {
        let store = store.clone();
        tasks.push(tokio::spawn(async move {
            for n in 0..300 {
                let dir = format!("uploads/shared/{worker}-{n}");
                let (from, to) = (format!("{dir}/a/0"), format!("{dir}/b/data"));
                store.put(&from, "part".into()).await.unwrap();
                store.copy(&from, &to, 4).await.unwrap();
                store.delete_dir(&dir).await.unwrap();
            }
        }));
    }
    while tasks.iter().any(|task| !task.is_finished()) {
        store.prune("uploads").await.unwrap();
        tokio::task::yield_now().await;
    }
    for task in tasks {
        task.await.unwrap();
    }
    store.prune("uploads").await.unwrap();
    assert!(!root.join("uploads").exists());
    server.stop().await;
}

#[tokio::test]
async fn one_album_in_two_places_does_not_stop_a_recovery() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let album = anna.album().await;
    let accounts = server.storage.path().join("accounts");
    let copy = accounts.join(format!("{}/albums/{album}", ben.id));
    std::fs::create_dir_all(&copy).unwrap();
    std::fs::copy(
        accounts.join(format!("{}/albums/{album}/album.json", anna.id)),
        copy.join("album.json"),
    )
    .unwrap();
    empty_database(&server).await;
    let report = recover::recover(&server.app, false).await.unwrap();
    assert_eq!((report.accounts, report.albums, report.skipped), (2, 1, 1));
    server.stop().await;
}

/// What the main storage lost is not what its owner deleted.
#[tokio::test]
async fn the_second_copy_keeps_what_the_main_storage_lost() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let anna = server.register("anna@example.org").await;
    let (lost, damaged) = (anna.file("lost").await, anna.file("damaged").await);
    let deleted = anna.file("deleted").await;
    let copy = server.app.mirror.as_ref().unwrap();
    mirror::run(&server.app, copy, DAY).await.unwrap();
    let before: Vec<_> = walk(&target.path().join("accounts"))
        .into_iter()
        .filter(|(path, _)| !path.contains(&deleted))
        .collect();

    anna.ok("POST", "/v1/files/trash", json!({"ids": [deleted]}))
        .await;
    anna.ok("POST", "/v1/files/delete", json!({"ids": [deleted]}))
        .await;
    settled(&server).await;
    let files = server
        .storage
        .path()
        .join(format!("accounts/{}/files", anna.id));
    std::fs::remove_dir_all(files.join(&lost)).unwrap();
    for entry in std::fs::read_dir(files.join(&damaged)).unwrap() {
        let path = entry.unwrap().path();
        if path.to_str().unwrap().contains("original-") {
            std::fs::write(path, "da").unwrap();
        }
    }
    let broken = anna.file("its description is broken").await;
    mirror::run(&server.app, copy, DAY).await.unwrap();
    let sidecar = files.join(&broken).join("file.json");
    let original = std::fs::read(&sidecar).unwrap();
    std::fs::write(&sidecar, &original[..20]).unwrap();
    for _ in 0..2 {
        let report = mirror::run(&server.app, copy, 0).await.unwrap();
        assert_eq!((report.lost, report.failed, report.waiting), (5, 0, 0));
    }
    let kept = target
        .path()
        .join(format!("accounts/{}/files/{broken}/file.json", anna.id));
    assert_eq!(std::fs::read(kept).unwrap(), original);
    let mut after = walk(&target.path().join("accounts"));
    after.retain(|(path, _)| !path.contains(&broken));
    let mut before = before;
    before.sort();
    after.sort();
    assert_eq!(before, after);
    server.stop().await;
}

/// A dying disk is when the second copy matters most.
#[cfg(unix)]
#[tokio::test]
async fn unreadable_files_do_not_stop_the_second_copy() {
    use std::os::unix::fs::PermissionsExt;
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let anna = server.register("anna@example.org").await;
    let mut photos = Vec::new();
    for n in 0..25 {
        photos.push(anna.file(&format!("photo {n}")).await);
    }
    photos.sort();
    let files = server
        .storage
        .path()
        .join(format!("accounts/{}/files", anna.id));
    let (bad, good) = photos.split_at(23);
    for photo in bad {
        for entry in std::fs::read_dir(files.join(photo)).unwrap() {
            let mode = std::fs::Permissions::from_mode(0o000);
            std::fs::set_permissions(entry.unwrap().path(), mode).unwrap();
        }
    }
    let copy = server.app.mirror.as_ref().unwrap();
    let report = mirror::run(&server.app, copy, DAY).await.unwrap();
    assert_eq!((report.copied, report.failed), (2 * 3 + 1, 23 * 3));
    let copied = walk(target.path());
    for photo in good {
        assert_eq!(
            copied
                .iter()
                .filter(|(path, _)| path.contains(photo))
                .count(),
            3
        );
    }
    server.stop().await;
}

#[tokio::test]
async fn a_new_recovery_key_is_the_only_one_everywhere() {
    use photo_server::repair::{Target, leave};
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap()), NO_MAIL]).await;
    let mut anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let contact = trusted_contact(&anna.material, &ben.id, 7, "k");
    anna.ok("PUT", "/v1/trusted-contact", contact).await;
    let copy = server.app.mirror.as_ref().unwrap();
    mirror::run(&server.app, copy, DAY).await.unwrap();
    sqlx::query("CREATE TABLE backup AS SELECT id, storage_record FROM accounts")
        .execute(&server.app.db)
        .await
        .unwrap();
    sqlx::query("CREATE TABLE contacts AS SELECT * FROM trusted_contacts")
        .execute(&server.app.db)
        .await
        .unwrap();

    let (body, key, record) = new_recovery(&anna.material, Value::Null);
    let old = body["previous_master_key_by_recovery"]
        .as_str()
        .unwrap()
        .to_owned();
    let path = "/v1/account/recovery";
    anna.ok("PUT", path, body).await;
    let holds_old = |dir: &std::path::Path| {
        walk(dir)
            .iter()
            .any(|(_, bytes)| String::from_utf8_lossy(bytes).contains(&old))
    };
    assert!(!holds_old(server.storage.path()));
    // The second copy does not wait for its next run.
    for _ in 0..50 {
        if !holds_old(target.path()) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(!holds_old(target.path()));

    // An older backup of the database knows the old key and the contact.
    for query in [
        "UPDATE accounts a SET storage_record = b.storage_record FROM backup b WHERE b.id = a.id",
        "INSERT INTO trusted_contacts SELECT * FROM contacts",
    ] {
        sqlx::query(query).execute(&server.app.db).await.unwrap();
    }
    // Not without the disk with the storage.
    let (root, away) = (server.storage.path(), target.path().join("away"));
    std::fs::rename(root.join("accounts"), &away).unwrap();
    assert!(recover::resync(&server.app).await.is_err());
    std::fs::rename(&away, root.join("accounts")).unwrap();
    recover::resync(&server.app).await.unwrap();
    anna.sign_in().await;
    leave(
        &server.app,
        &[Target::Account(anna.id.parse().unwrap())],
        false,
    )
    .await
    .unwrap();
    settled(&server).await;
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(account["storage_record"], storage_record(&record));
    assert_eq!(account["trusted_contact"], Value::Null);
    assert!(!holds_old(server.storage.path()));

    empty_database(&server).await;
    let app = server
        .with(&[("STORAGE", target.path().to_str().unwrap()), ("MIRROR", "")])
        .await;
    assert_eq!(recover::recover(&app, false).await.unwrap().accounts, 2);
    let code = server.code("anna@example.org", Purpose::Claim).await;
    anna.material.recovery_key = key;
    anna.material.record.storage = record;
    let (status, reply) = claim(&server, &mut anna, &code).await;
    assert_eq!(status, 200, "{reply}");
    app.db.close().await;
    server.stop().await;
}

#[tokio::test]
async fn a_failed_change_of_the_recovery_key_changes_nothing() {
    let server = Server::start(&[NO_MAIL]).await;
    let anna = server.register("anna@example.org").await;
    let before = contents(&server);
    for query in [
        "CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS
         $$ BEGIN RAISE EXCEPTION 'no'; END $$",
        "CREATE CONSTRAINT TRIGGER refuse AFTER UPDATE OF storage_record ON accounts
         DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION refuse()",
    ] {
        sqlx::query(query).execute(&server.app.db).await.unwrap();
    }
    let (body, ..) = new_recovery(&anna.material, Value::Null);
    let path = "/v1/account/recovery";
    assert_eq!(anna.call("PUT", path, body.clone()).await.0, 500);
    assert_ne!(contents(&server), before, "the storage is written first");
    // The note is left in the background.
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    settled(&server).await;
    assert_eq!(contents(&server), before);
    sqlx::query("DROP TRIGGER refuse ON accounts")
        .execute(&server.app.db)
        .await
        .unwrap();
    anna.ok("PUT", path, body).await;
    server.stop().await;
}

/// A run that has already read the older file must not write it after the newer one.
#[tokio::test]
async fn a_running_copy_does_not_bring_back_the_old_recovery_key() {
    use axum::{
        Router, body::Bytes, http::Method, http::StatusCode, http::Uri, response::IntoResponse,
    };
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    };
    use tokio::sync::Semaphore;
    let (asked, answer) = (Arc::new(Semaphore::new(0)), Arc::new(Semaphore::new(0)));
    let objects = Arc::new(Mutex::new(BTreeMap::<String, Bytes>::new()));
    let is_first = Arc::new(AtomicBool::new(true));
    let bucket = {
        let (asked, answer, objects) = (asked.clone(), answer.clone(), objects.clone());
        Router::new().fallback(move |method: Method, uri: Uri, body: Bytes| async move {
            let path = uri.path().to_owned();
            if method == Method::PUT {
                if path.ends_with("account.json") && is_first.swap(false, Ordering::SeqCst) {
                    asked.add_permits(1);
                    answer.acquire().await.unwrap().forget();
                }
                objects.lock().unwrap().insert(path, body);
                return ([("etag", "\"1\"")], "").into_response();
            }
            if uri.query().is_some_and(|query| query.contains("list-type")) {
                return "<ListBucketResult><Name>copy</Name><IsTruncated>false</IsTruncated>\
                        </ListBucketResult>"
                    .into_response();
            }
            StatusCode::NOT_FOUND.into_response()
        })
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let bucket = tokio::spawn(async move { axum::serve(listener, bucket).await.unwrap() });
    let server = Server::start(&[
        ("MIRROR", "s3://copy"),
        ("MIRROR_S3_ENDPOINT", &endpoint),
        ("MIRROR_S3_ACCESS_KEY", "x"),
        ("MIRROR_S3_SECRET_KEY", "x"),
        NO_MAIL,
    ])
    .await;
    let anna = server.register("anna@example.org").await;
    let run = tokio::spawn({
        let app = server.app.clone();
        async move { mirror::run(&app, app.mirror.as_ref().unwrap(), DAY).await }
    });
    asked.acquire().await.unwrap().forget();
    let (body, _, record) = new_recovery(&anna.material, Value::Null);
    anna.ok("PUT", "/v1/account/recovery", body).await;
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    answer.add_permits(1);
    run.await.unwrap().unwrap();
    let new = b64(&record.master_key_by_recovery);
    let is_new = || {
        let objects = objects.lock().unwrap();
        let (_, file) = objects
            .iter()
            .find(|(path, _)| path.ends_with("account.json"))
            .unwrap();
        String::from_utf8_lossy(file).contains(&new)
    };
    for _ in 0..50 {
        if is_new() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(is_new());
    bucket.abort();
    server.stop().await;
}
