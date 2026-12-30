#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use common::*;
use photo_core::Unlocked;
use photo_server::{
    invite,
    routes::accounts::Purpose,
    types::{DAY, Id},
};
use serde_json::{Value, json};

#[tokio::test]
async fn registers_signs_in_and_signs_out() {
    let server = Server::start(&[]).await;
    let anna = server.register("Anna@Example.org ").await;
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(account["email"], "anna@example.org");
    assert_eq!(account["account_id"], anna.id);
    assert_eq!(account["quota_bytes"], Value::Null);
    assert_eq!(
        account["storage_record"],
        storage_record(&anna.material.record.storage)
    );

    let (_, params) = server
        .post("/v1/login/start", json!({"email": "ANNA@example.org"}))
        .await;
    let login = |password: &str| {
        json!({
            "email": "anna@example.org",
            "login_key": b64(login_key(password, &params).expose()),
            "device_name": "Tablet",
        })
    };
    let (status, reply) = server.post("/v1/login", login(PASSWORD)).await;
    assert_eq!(status, 200);
    assert_eq!(reply["account_id"], anna.id);
    assert_eq!(reply["password_slot"], slot(&anna.material.record.password));
    let tablet = reply["token"].as_str().unwrap();
    assert_eq!(server.post("/v1/login", login("wrong")).await.0, 401);

    let list = anna.ok("GET", "/v1/sessions", Value::Null).await;
    let other = list["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|session| session["current"] == false)
        .unwrap();
    assert_eq!(other["device_name"], "Tablet");
    let path = format!("/v1/sessions/{}", other["id"].as_str().unwrap());
    anna.ok("DELETE", &path, Value::Null).await;
    anna.fail("DELETE", &path, Value::Null, 404).await;
    assert_eq!(
        server
            .call("GET", "/v1/account", Some(tablet), Value::Null)
            .await
            .0,
        401
    );
    anna.ok("POST", "/v1/logout", Value::Null).await;
    anna.fail("GET", "/v1/account", Value::Null, 401).await;
    server.stop().await;
}

#[tokio::test]
async fn unknown_addresses_look_like_known_ones() {
    let server = Server::start(&[]).await;
    server.register("anna@example.org").await;
    let shape = |value: &Value| {
        fn walk(value: &Value, out: &mut Vec<String>) {
            match value {
                Value::Object(map) => {
                    for (key, value) in map {
                        out.push(key.clone());
                        walk(value, out);
                    }
                }
                Value::String(text) => out.push(text.len().to_string()),
                other => out.push(other.to_string()),
            }
        }
        let mut out = Vec::new();
        walk(value, &mut out);
        out
    };
    for path in ["/v1/login/start", "/v1/recovery/start"] {
        let known = server
            .post(path, json!({"email": "anna@example.org"}))
            .await;
        let unknown = server.post(path, json!({"email": "eve@example.org"})).await;
        assert_eq!(known.0, unknown.0);
        assert_eq!(shape(&known.1), shape(&unknown.1), "{path}");
        let mut again = server
            .post(path, json!({"email": "eve@example.org"}))
            .await
            .1;
        let mut unknown = unknown.1;
        for value in [&mut again, &mut unknown] {
            value.as_object_mut().unwrap().remove("challenge");
        }
        assert_eq!(again, unknown, "{path} must be stable");
    }
    let key = b64([1; 32]);
    let login = |email: &str| json!({"email": email, "login_key": key, "device_name": "x"});
    let known = server.post("/v1/login", login("anna@example.org")).await;
    let unknown = server.post("/v1/login", login("eve@example.org")).await;
    assert_eq!(known, unknown);
    for email in ["anna@example.org", "eve@example.org"] {
        let body = json!({"email": email, "purpose": "register"});
        assert_eq!(
            server.post("/v1/accounts/verify-email", body).await,
            (202, Value::Null)
        );
    }
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    // Only the unknown address got a code.
    assert_eq!(server.count("SELECT count(*) FROM email_codes").await, 1);
    server.stop().await;
}

#[tokio::test]
async fn login_takes_as_long_for_unknown_addresses() {
    let server = Server::start(&[]).await;
    server.register("anna@example.org").await;
    let mut medians = Vec::new();
    for email in ["anna@example.org", "eve@example.org"] {
        let mut times = Vec::new();
        for _ in 0..15 {
            let body = json!({"email": email, "login_key": b64([1; 32]), "device_name": "x"});
            let start = std::time::Instant::now();
            server.post("/v1/login", body).await;
            times.push(start.elapsed().as_secs_f64());
        }
        times.sort_by(f64::total_cmp);
        medians.push(times[7]);
    }
    let ratio = medians[0] / medians[1];
    assert!((0.5..2.0).contains(&ratio), "{medians:?}");
    server.stop().await;
}

#[tokio::test]
async fn codes_expire_after_five_attempts() {
    let server = Server::start(&[]).await;
    let material = material();
    let code = server.code("anna@example.org", Purpose::Register).await;
    let wrong = if code == "000000" { "000001" } else { "000000" };
    for _ in 0..5 {
        let body = registration(&material, "anna@example.org", wrong);
        assert_eq!(server.post("/v1/accounts", body).await.0, 400);
    }
    let body = registration(&material, "anna@example.org", &code);
    assert_eq!(server.post("/v1/accounts", body.clone()).await.0, 400);

    let code = server.code("anna@example.org", Purpose::Register).await;
    let elsewhere = registration(&material, "eve@example.org", &code);
    assert_eq!(server.post("/v1/accounts", elsewhere).await.0, 400);
    sqlx::query("UPDATE email_codes SET expires_at = 0")
        .execute(&server.app.db)
        .await
        .unwrap();
    let late = registration(&material, "anna@example.org", &code);
    assert_eq!(server.post("/v1/accounts", late).await.0, 400);

    // The reason names the field, and says nothing about whether there is an account.
    server.register("ben@example.org").await;
    let mut answers = Vec::new();
    for address in ["ben@example.org", "nobody@example.org"] {
        let body = registration(&material, address, wrong);
        answers.push(server.post("/v1/accounts", body).await);
    }
    assert_eq!(answers[0], answers[1]);
    let error = &answers[0].1["error"];
    assert_eq!(
        (&error["code"], &error["reason"]),
        (&json!("invalid_request"), &json!("wrong_code"))
    );
    server.stop().await;
}

#[tokio::test]
async fn registration_needs_an_invitation_by_default() {
    let server = Server::start(&[("REGISTRATION", "")]).await;
    let (_, info) = server.call("GET", "/v1/server", None, Value::Null).await;
    assert_eq!(info["registration"], "invite");
    let material = material();
    let ask = json!({"email": "anna@example.org", "purpose": "register"});
    server.post("/v1/accounts/verify-email", ask.clone()).await;
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    assert_eq!(server.count("SELECT count(*) FROM email_codes").await, 0);

    let invitation = invite::invite(&server.app, "anna@example.org")
        .await
        .unwrap();
    server.post("/v1/accounts/verify-email", ask).await;
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    assert_eq!(server.count("SELECT count(*) FROM email_codes").await, 1);
    let code = server.code("anna@example.org", Purpose::Register).await;
    let mut body = registration(&material, "anna@example.org", &code);
    let (status, reply) = server.post("/v1/accounts", body.clone()).await;
    assert_eq!(status, 400);
    assert_eq!(reply["error"]["code"], "invalid_request");
    assert_eq!(reply["error"]["reason"], "wrong_invite");
    // The code survives a wrong invitation, and typing it in lower case is fine.
    body["invite"] = json!(invitation.to_lowercase().replace('-', " "));
    assert_eq!(server.post("/v1/accounts", body).await.0, 200);
    assert_eq!(server.count("SELECT count(*) FROM invites").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn closed_registration() {
    let server = Server::start(&[("REGISTRATION", "closed")]).await;
    let code = server.code("anna@example.org", Purpose::Register).await;
    let body = registration(&material(), "anna@example.org", &code);
    assert_eq!(server.post("/v1/accounts", body).await.0, 403);
    server.stop().await;
}

#[tokio::test]
async fn rejects_broken_account_material() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let material = material();
    let code = server.code("ben@example.org", Purpose::Register).await;
    let good = registration(&material, "ben@example.org", &code);
    let broken = |change: &dyn Fn(&mut Value)| {
        let mut body = good.clone();
        change(&mut body);
        body
    };
    let cases = [
        broken(&|body| body["password_slot"]["memory_kib"] = json!(65536)),
        broken(&|body| body["password_slot"]["master_key"] = json!(b64([1; 80]))),
        broken(&|body| body["storage_record"]["public_identity"] = json!(b64([0; 1248]))),
        broken(&|body| body["storage_record"]["account_id"] = json!(id())),
        broken(&|body| body["account_id"] = json!("../../etc/passwd")),
        broken(&|body| body["login_key"] = json!(b64([1; 31]))),
        broken(&|body| body["device_name"] = json!("a\u{0}b")),
        broken(&|body| body["email"] = json!("ben@example.org\r\nBcc: x@example.org")),
    ];
    for body in cases {
        assert_eq!(
            server.post("/v1/accounts", body.clone()).await.0,
            400,
            "{body}"
        );
    }
    // Someone else's account ID must not overwrite their record in storage.
    let path = server
        .storage
        .path()
        .join(format!("accounts/{}/account.json", anna.id));
    let before = std::fs::read(&path).unwrap();
    let stolen = broken(&|body| {
        body["account_id"] = json!(anna.id);
        body["storage_record"]["account_id"] = json!(anna.id);
    });
    assert_eq!(server.post("/v1/accounts", stolen).await.0, 409);
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert_eq!(server.post("/v1/accounts", good).await.0, 200);
    server.stop().await;
}

#[tokio::test]
async fn sensitive_changes_need_a_recent_login() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    anna.stale().await;
    let error = anna.fail("DELETE", "/v1/account", Value::Null, 403).await;
    assert_eq!(error["code"], "recent_login_required");
    let wrong = json!({"login_key": b64([1; 32])});
    let error = anna.fail("POST", "/v1/session/confirm", wrong, 403).await;
    assert_eq!(error["code"], "forbidden");
    let right = json!({"login_key": b64(anna.material.login_key.expose())});
    let (status, _) = anna.call("POST", "/v1/session/confirm", right).await;
    assert_eq!(status, 204);

    let tablet =
        photo_server::auth::new_session(&server.app.db, anna.id.parse().unwrap(), "Tablet", true)
            .await
            .unwrap();
    let (new_slot, login) = anna
        .material
        .unlocked
        .set_password("something else", photo_core::KdfParams::ACCOUNT)
        .unwrap();
    let body = json!({"password_slot": slot(&new_slot), "login_key": b64(login.expose())});
    anna.ok("PUT", "/v1/account/password", body).await;
    anna.ok("GET", "/v1/account", Value::Null).await;
    let (status, _) = server
        .call("GET", "/v1/account", Some(&tablet), Value::Null)
        .await;
    assert_eq!(status, 401, "other devices are signed out");
    let login = |key: &photo_core::Key| json!({"email": anna.email, "login_key": b64(key.expose()), "device_name": "x"});
    assert_eq!(
        server
            .post("/v1/login", login(&anna.material.login_key))
            .await
            .0,
        401
    );
    server.stop().await;
}

#[tokio::test]
async fn recovery_key_resets_the_password() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let name = server.app.config.server_name();
    let start = async |email: &str| {
        server
            .post("/v1/recovery/start", json!({"email": email}))
            .await
            .1
    };
    let finish = |challenge: &Value, proof: (String, Value, String)| {
        json!({
            "challenge": challenge, "signature": proof.0, "password_slot": proof.1,
            "login_key": proof.2, "device_name": "New phone",
        })
    };
    // Signed for another server, by another person, for an unknown address.
    let begun = start("anna@example.org").await;
    let proof = recovery_proof(&anna.material, "evil.example", &begun["challenge"]);
    let body = finish(&begun["challenge"], proof);
    assert_eq!(server.post("/v1/recovery/finish", body).await.0, 401);
    let begun = start("anna@example.org").await;
    let proof = recovery_proof(&material(), &name, &begun["challenge"]);
    let body = finish(&begun["challenge"], proof);
    assert_eq!(server.post("/v1/recovery/finish", body).await.0, 401);
    let begun = start("eve@example.org").await;
    let proof = recovery_proof(&anna.material, &name, &begun["challenge"]);
    let body = finish(&begun["challenge"], proof);
    assert_eq!(server.post("/v1/recovery/finish", body).await.0, 401);

    let begun = start("anna@example.org").await;
    assert_eq!(begun["account_id"], anna.id);
    let proof = recovery_proof(&anna.material, &name, &begun["challenge"]);
    let body = finish(&begun["challenge"], proof.clone());
    let (status, reply) = server.post("/v1/recovery/finish", body.clone()).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(reply["account_id"], anna.id);
    assert_eq!(
        server.post("/v1/recovery/finish", body).await.0,
        401,
        "used once"
    );
    anna.fail("GET", "/v1/account", Value::Null, 401).await;
    let login = json!({"email": anna.email, "login_key": proof.2, "device_name": "x"});
    assert_eq!(server.post("/v1/login", login).await.0, 200);
    server.stop().await;
}

#[tokio::test]
async fn deleting_an_account_removes_everything() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let shared = ben.album().await;
    ben.share(&shared, &anna, "contributor").await;
    let photo = anna.file("beach").await;
    anna.add(&shared, &photo).await;
    let comment = id();
    let record = json!({"records": [{"id": comment, "revision": 0, "sealed": sealed("nice")}]});
    anna.ok("POST", &format!("/v1/albums/{shared}/records"), record)
        .await;
    let own = anna.album().await;
    anna.share(&own, &ben, "viewer").await;
    let (_, cursor) = ben.changes("").await;

    anna.ok("DELETE", "/v1/account", Value::Null).await;
    anna.fail("GET", "/v1/account", Value::Null, 401).await;
    let (changes, _) = ben.changes(&cursor).await;
    let gone = |kind: &str, key: &str, value: &str| {
        changes.iter().any(|change| {
            change["type"] == kind && change[key] == value && change["deleted"] == true
        })
    };
    assert!(gone("album", "id", &own));
    assert!(gone("file", "id", &photo));
    assert!(gone("entry", "file_id", &photo));
    assert!(gone("record", "id", &comment));
    assert_eq!(ben.find("album", &shared).await["members"], json!([]));

    let dir = server.storage.path().join("accounts").join(&anna.id);
    for _ in 0..50 {
        if !dir.exists() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(!dir.exists());
    let left = walk(server.storage.path())
        .into_iter()
        .filter(|(path, bytes)| {
            path.contains(&anna.id)
                || path.contains(&photo)
                || String::from_utf8_lossy(bytes).contains(&anna.id)
        })
        .count();
    assert_eq!(left, 0);
    assert_eq!(server.count("SELECT used_bytes FROM accounts").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn limits_count_the_real_address() {
    let server = Server::start(&[
        ("DEV_RATE_LIMIT_FACTOR", "1"),
        ("TRUSTED_PROXIES", "127.0.0.0/8"),
    ])
    .await;
    let login = async |from: &str, email: &str| {
        let response = server
            .http
            .post(format!("{}/v1/login", server.base))
            .header("X-Forwarded-For", format!("9.9.9.9, {from}"))
            .json(&json!({"email": email, "login_key": b64([1; 32]), "device_name": "x"}))
            .send()
            .await
            .unwrap();
        let retry = response.headers().contains_key("retry-after");
        (response.status().as_u16(), retry)
    };
    for _ in 0..10 {
        assert_eq!(login("1.1.1.1", "anna@example.org").await, (401, false));
    }
    assert_eq!(login("1.1.1.1", "anna@example.org").await, (429, true));
    assert_eq!(login("2.2.2.2", "anna@example.org").await, (401, false));
    assert_eq!(login("1.1.1.1", "ben@example.org").await, (401, false));
    server.stop().await;
}

#[tokio::test]
async fn a_sign_in_with_the_old_password_does_not_outlive_it() {
    use photo_server::{
        routes::{accounts::sign_in, passkeys::LoginState},
        types::{Bin, sha256},
    };
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let state = async || {
        let hash: Vec<u8> = sqlx::query_scalar("SELECT login_hash FROM accounts")
            .fetch_one(&server.app.db)
            .await
            .unwrap();
        LoginState {
            device_name: "x".into(),
            password: Some(Bin(sha256(hash).to_vec())),
        }
    };
    let checked = state().await;
    let id = anna.id.parse().unwrap();
    assert!(sign_in(&server.app, id, &checked).await.is_ok());
    let (new_slot, login) = anna
        .material
        .unlocked
        .set_password("something else", photo_core::KdfParams::ACCOUNT)
        .unwrap();
    let body = json!({"password_slot": slot(&new_slot), "login_key": b64(login.expose())});
    anna.ok("PUT", "/v1/account/password", body).await;
    assert!(sign_in(&server.app, id, &checked).await.is_err());
    assert!(sign_in(&server.app, id, &state().await).await.is_ok());
    assert_eq!(server.count("SELECT count(*) FROM sessions").await, 2);
    server.stop().await;
}

#[tokio::test]
async fn a_new_recovery_key_ends_what_the_old_one_could_do() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let carol = server.register("carol@example.org").await;
    let contact = |id: &str, key: &str| json!({"account_id": id, "wait_days": 7, "shared_recovery_key": sealed(key)});
    let path = "/v1/account/recovery";
    let claim = format!("/v1/trusted-for/{}/claim", anna.id);
    let approve = async |who: &Account<'_>| {
        let request = format!("/v1/trusted-for/{}/request", anna.id);
        who.ok("POST", &request, Value::Null).await;
        sqlx::query("UPDATE trusted_contacts SET requested_at = requested_at - $1")
            .bind(8 * DAY)
            .execute(&server.app.db)
            .await
            .unwrap();
    };
    let first = trusted_contact(&anna.material, &ben.id, 7, "old");
    anna.ok("PUT", "/v1/trusted-contact", first).await;
    approve(&ben).await;
    ben.ok("POST", &claim, Value::Null).await;

    // The owner cannot just remove someone who holds the key.
    let error = anna
        .fail("DELETE", "/v1/trusted-contact", Value::Null, 409)
        .await;
    assert_eq!(error["code"], "conflict");
    let start = async || {
        let body = json!({"email": "anna@example.org"});
        server.post("/v1/recovery/start", body).await.1
    };
    let finish = async |challenge: &Value, material: &photo_core::NewAccount| {
        let name = server.app.config.server_name();
        let proof = recovery_proof(material, &name, challenge);
        let body = json!({
            "challenge": challenge, "signature": proof.0, "password_slot": proof.1,
            "login_key": proof.2, "device_name": "New phone",
        });
        server.post("/v1/recovery/finish", body).await.0
    };
    let (begun, late) = (
        start().await["challenge"].clone(),
        start().await["challenge"].clone(),
    );

    let (body, key, record) = new_recovery(&anna.material, contact(&carol.id, "new"));
    let old = storage_record(&anna.material.record.storage);
    for (field, value, status) in [
        (
            "previous_master_key_by_recovery",
            body["master_key_by_recovery"].clone(),
            400,
        ),
        ("previous_master_key_by_recovery", b64([1; 113]).into(), 409),
        ("master_key_by_recovery", b64([2; 113]).into(), 400),
        ("recovery_key_by_master", b64([1; 50]).into(), 400),
        ("trusted_contact", contact(&anna.id, "new"), 400),
        ("trusted_contact", contact(&id(), "new"), 404),
    ] {
        let mut wrong = body.clone();
        wrong[field] = value;
        anna.fail("PUT", path, wrong, status).await;
    }
    let mut missing = body.clone();
    missing.as_object_mut().unwrap().remove("trusted_contact");
    anna.fail("PUT", path, missing, 400).await;
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(account["storage_record"], old);
    assert_eq!(account["trusted_contact"]["account_id"], ben.id);

    // As if an attempt had read the old package before and was only stored afterwards.
    let hash = |challenge: &Value| photo_server::types::sha256(challenge.as_str().unwrap());
    sqlx::query("UPDATE challenges SET account_id = NULL WHERE id_hash = $1")
        .bind(hash(&late))
        .execute(&server.app.db)
        .await
        .unwrap();
    // The answer to the first one got lost.
    for _ in 0..2 {
        anna.ok("PUT", path, body.clone()).await;
    }
    sqlx::query("UPDATE challenges SET account_id = $2 WHERE id_hash = $1")
        .bind(hash(&late))
        .bind(anna.id.parse::<Id>().unwrap())
        .execute(&server.app.db)
        .await
        .unwrap();
    assert_eq!(finish(&begun, &anna.material).await, 401);
    assert_eq!(finish(&late, &anna.material).await, 401);

    ben.fail("POST", &claim, Value::Null, 404).await;
    let list = ben.ok("GET", "/v1/trusted-for", Value::Null).await;
    assert_eq!(list["accounts"], json!([]));
    carol.fail("POST", &claim, Value::Null, 403).await;
    approve(&carol).await;
    let claimed = carol.ok("POST", &claim, Value::Null).await;
    assert_eq!(claimed["shared_recovery_key"], sealed("new"));
    assert_eq!(claimed["storage_record"], storage_record(&record));

    // A device that still knows the old key.
    let stale = trusted_contact(&anna.material, &carol.id, 7, "old");
    anna.fail("PUT", "/v1/trusted-contact", stale, 409).await;
    let old_key = std::mem::replace(&mut anna.material.recovery_key, key);
    anna.material.record.storage = record;
    let storage = &anna.material.record.storage;
    assert!(Unlocked::with_recovery_key(storage, &old_key).is_err());

    // Without a contact, although one has access right now. Repeated as well.
    let (body, key, record) = new_recovery(&anna.material, Value::Null);
    anna.stale().await;
    let error = anna.fail("PUT", path, body.clone(), 403).await;
    assert_eq!(error["code"], "recent_login_required");
    let login = json!({"login_key": b64(anna.material.login_key.expose())});
    anna.ok("POST", "/v1/session/confirm", login).await;
    for _ in 0..2 {
        anna.ok("PUT", path, body.clone()).await;
    }
    carol.fail("POST", &claim, Value::Null, 404).await;
    anna.ok("DELETE", "/v1/trusted-contact", Value::Null).await;
    anna.material.recovery_key = key;
    anna.material.record.storage = record;

    // The contact may leave.
    let again = trusted_contact(&anna.material, &ben.id, 7, "x");
    anna.ok("PUT", "/v1/trusted-contact", again).await;
    anna.fail("PUT", path, body, 409).await;
    let resign = format!("/v1/trusted-for/{}", anna.id);
    carol.fail("DELETE", &resign, Value::Null, 404).await;
    ben.ok("DELETE", &resign, Value::Null).await;
    assert_eq!(
        server.count("SELECT count(*) FROM trusted_contacts").await,
        0
    );

    let begun = start().await;
    assert_eq!(
        begun["storage_record"],
        storage_record(&anna.material.record.storage)
    );
    assert_eq!(finish(&begun["challenge"], &anna.material).await, 200);
    server.stop().await;
}

#[tokio::test]
async fn two_devices_replace_the_recovery_key() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let contact = json!({"account_id": ben.id, "wait_days": 7, "shared_recovery_key": sealed("k")});
    let path = "/v1/account/recovery";
    let stored = server
        .storage
        .path()
        .join(format!("accounts/{}/account.json", anna.id));
    let mut material = photo_core::NewAccount {
        record: anna.material.record.clone(),
        login_key: photo_core::Key::generate().unwrap(),
        recovery_key: photo_core::RecoveryKey::generate().unwrap(),
        unlocked: Unlocked::with_recovery_key(
            &anna.material.record.storage,
            &anna.material.recovery_key,
        )
        .unwrap(),
    };
    for _ in 0..10 {
        let (phone, _, on_phone) = new_recovery(&material, contact.clone());
        let (tablet, _, on_tablet) = new_recovery(&material, Value::Null);
        let (first, second) = tokio::join!(
            anna.call("PUT", path, phone.clone()),
            anna.call("PUT", path, tablet.clone())
        );
        let (won, lost, record, has_contact) = match (first.0, second.0) {
            (204, 409) => (phone, tablet, on_phone, true),
            (409, 204) => (tablet, phone, on_tablet, false),
            other => panic!("{other:?}"),
        };
        anna.ok("PUT", path, won).await;
        anna.fail("PUT", path, lost, 409).await;
        let account = anna.ok("GET", "/v1/account", Value::Null).await;
        assert_eq!(account["storage_record"], storage_record(&record));
        assert_eq!(account["trusted_contact"].is_object(), has_contact);
        let file: Value = serde_json::from_slice(&std::fs::read(&stored).unwrap()).unwrap();
        assert_eq!(file["storage_record"], account["storage_record"]);
        material.record.storage = record;
    }
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    server.stop().await;
}

#[tokio::test]
async fn an_ended_session_does_not_replace_the_recovery_key() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let (body, ..) = new_recovery(&anna.material, Value::Null);
    let before = anna.ok("GET", "/v1/account", Value::Null).await;
    let mut tx = server.app.db.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM accounts FOR UPDATE")
        .execute(&mut *tx)
        .await
        .unwrap();
    let release = async {
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        sqlx::query("DELETE FROM sessions")
            .execute(&mut *tx)
            .await
            .unwrap();
        tx.commit().await.unwrap();
    };
    let (reply, ()) = tokio::join!(anna.call("PUT", "/v1/account/recovery", body), release);
    assert_eq!(reply.0, 401, "{}", reply.1);
    let record: Value = sqlx::query_scalar("SELECT storage_record FROM accounts")
        .fetch_one(&server.app.db)
        .await
        .unwrap();
    assert_eq!(record, before["storage_record"]);
    server.stop().await;
}

/// The request came in while the session was valid. Its body arrives when it no longer is.
#[tokio::test]
async fn an_ended_session_changes_nothing_about_the_sign_in() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let end = async || {
        sqlx::query("DELETE FROM sessions")
            .execute(&server.app.db)
            .await
            .unwrap();
    };
    let (new_slot, login) = anna
        .material
        .unlocked
        .set_password("of a thief", photo_core::KdfParams::ACCOUNT)
        .unwrap();
    let body = json!({"password_slot": slot(&new_slot), "login_key": b64(login.expose())});
    let path = "/v1/account/password";
    let status = late_body(&anna, "PUT", path, &body.to_string(), end()).await;
    assert_eq!(status, 401);
    anna.sign_in().await;

    // Deleting has no body to wait for, so it waits for the account.
    let mut tx = server.app.db.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM accounts FOR UPDATE")
        .execute(&mut *tx)
        .await
        .unwrap();
    let release = async {
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        end().await;
        tx.commit().await.unwrap();
    };
    let (reply, ()) = tokio::join!(anna.call("DELETE", "/v1/account", Value::Null), release);
    assert_eq!(reply.0, 401, "{}", reply.1);
    assert_eq!(server.count("SELECT count(*) FROM accounts").await, 1);
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    anna.sign_in().await;
    server.stop().await;
}

#[tokio::test]
async fn strangers_do_not_lock_anyone_out() {
    let server = Server::start(&[
        ("DEV_RATE_LIMIT_FACTOR", "1"),
        ("TRUSTED_PROXIES", "127.0.0.0/8"),
    ])
    .await;
    let anna = server.register("anna@example.org").await;
    let right = b64(anna.material.login_key.expose());
    let wrong = b64([1; 32]);
    let login = async |from: String, key: &str| {
        let body = json!({"email": "anna@example.org", "login_key": key, "device_name": "x"});
        let request = server.http.post(format!("{}/v1/login", server.base));
        let request = request.header("X-Forwarded-For", from).json(&body);
        request.send().await.unwrap().status().as_u16()
    };
    // The right password can be used as often as someone likes.
    for _ in 0..15 {
        assert_eq!(login("9.9.9.9".into(), &right).await, 200);
    }
    // One customer with many addresses does not use up what counts for everyone.
    for net in 0..10 {
        for _ in 0..10 {
            login(format!("2001:db8:0:{net}::1"), &wrong).await;
        }
    }
    assert_eq!(login("2001:db8:0:99::1".into(), &wrong).await, 429);
    assert_eq!(login("8.8.8.8".into(), &right).await, 200);
    // Many customers together do. Those at home do not notice.
    for net in 0..10 {
        for _ in 0..9 {
            login(format!("7.7.7.{net}"), &wrong).await;
        }
    }
    assert_eq!(login("5.5.5.5".into(), &right).await, 429);
    assert_eq!(login("9.9.9.9".into(), &right).await, 200);
    assert_eq!(login("8.8.8.8".into(), &right).await, 200);
    // There, too, guessing ends.
    for _ in 0..10 {
        assert_eq!(login("9.9.9.9".into(), &wrong).await, 401);
    }
    assert_eq!(login("9.9.9.9".into(), &wrong).await, 429);
    server.stop().await;
}

#[tokio::test]
async fn asking_again_keeps_the_code() {
    let server = Server::start(&[]).await;
    let code = async || server.code("anna@example.org", Purpose::Register).await;
    let first = code().await;
    assert_eq!(code().await, first);
    assert_eq!(first.len(), 6);
    let body = |code: &str| registration(&material(), "anna@example.org", code);
    let wrong = if first == "000000" {
        "000001"
    } else {
        "000000"
    };
    for _ in 0..4 {
        assert_eq!(server.post("/v1/accounts", body(wrong)).await.0, 400);
    }
    // Asking again does not give new attempts either.
    assert_eq!(code().await, first);
    assert_eq!(server.post("/v1/accounts", body(wrong)).await.0, 400);
    assert_eq!(server.post("/v1/accounts", body(&first)).await.0, 400);
    let mut second = code().await;
    if second == first {
        // One in a million.
        second = first;
    }
    assert_eq!(server.post("/v1/accounts", body(&second)).await.0, 200);
    server.stop().await;
}

#[tokio::test]
async fn a_new_password_ends_televisions() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let album = anna.album().await;
    let public_key = b64(anna.material.record.storage.public_identity.to_bytes());
    let tv = server
        .post("/v1/tv", json!({"public_key": public_key}))
        .await
        .1;
    let path = format!("/v1/tv/{}", tv["code"].as_str().unwrap());
    let body = json!({"album_id": album, "sealed_album_key": sealed("k")});
    anna.ok("PUT", &path, body).await;
    let token = tv["tv_token"].as_str();
    let show = async || {
        server
            .call("GET", "/v1/public/album", token, Value::Null)
            .await
            .0
    };
    assert_eq!(show().await, 200);
    let (new_slot, login) = anna
        .material
        .unlocked
        .set_password("something else", photo_core::KdfParams::ACCOUNT)
        .unwrap();
    let body = json!({"password_slot": slot(&new_slot), "login_key": b64(login.expose())});
    anna.ok("PUT", "/v1/account/password", body).await;
    assert_eq!(show().await, 401);
    server.stop().await;
}

#[tokio::test]
async fn an_id_is_never_empty() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let none = "0".repeat(32);
    let album = json!({"sealed_key": sealed("k"), "sealed_metadata": sealed("m")});
    anna.fail("PUT", &format!("/v1/albums/{none}"), album, 400)
        .await;
    assert_eq!(anna.put_file(&none, "a", json!([])).await.0, 400);
    let record = json!({"records": [{"id": none, "revision": 0, "sealed": sealed("a")}]});
    anna.fail("POST", "/v1/records", record, 400).await;
    server.stop().await;
}
