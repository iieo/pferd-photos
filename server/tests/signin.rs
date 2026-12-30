#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::sync::{Arc, Mutex};

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair},
};
use axum::{
    Form, Json, Router,
    extract::State,
    routing::{get, post},
};
use common::*;
use photo_server::{invite, routes::accounts::Purpose, types::sha256};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// A software passkey: ES256, always with user verification.
struct Authenticator {
    key: EcdsaKeyPair,
    id: Vec<u8>,
    count: u32,
}

impl Authenticator {
    fn new() -> Self {
        Self {
            key: EcdsaKeyPair::generate(&ECDSA_P256_SHA256_ASN1_SIGNING).unwrap(),
            id: vec![42; 32],
            count: 0,
        }
    }

    fn client_data(kind: &str, origin: &str, options: &Value) -> Vec<u8> {
        json!({
            "type": kind,
            "challenge": options["publicKey"]["challenge"],
            "origin": origin,
            "crossOrigin": false,
        })
        .to_string()
        .into_bytes()
    }

    fn data(&mut self, flags: u8) -> Vec<u8> {
        self.count += 1;
        let mut data = sha256("localhost").to_vec();
        data.push(flags);
        data.extend(self.count.to_be_bytes());
        data
    }

    fn create(&mut self, origin: &str, options: &Value) -> Value {
        let mut data = self.data(0b0100_0101);
        data.extend([0; 16]);
        data.extend([0, 32]);
        data.extend(&self.id);
        let point = self.key.public_key().as_ref().to_vec();
        data.extend([0xa5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 32]);
        data.extend(&point[1..33]);
        data.extend([0x22, 0x58, 32]);
        data.extend(&point[33..]);
        let mut attestation = vec![0xa3, 0x63];
        attestation.extend(b"fmt\x64none\x67attStmt\xa0\x68authData\x58");
        attestation.push(u8::try_from(data.len()).unwrap());
        attestation.extend(&data);
        json!({
            "id": b64(&self.id), "rawId": b64(&self.id), "type": "public-key",
            "response": {
                "clientDataJSON": b64(Self::client_data("webauthn.create", origin, options)),
                "attestationObject": b64(attestation),
            },
            "extensions": {},
        })
    }

    fn sign(&mut self, origin: &str, options: &Value) -> Value {
        let client_data = Self::client_data("webauthn.get", origin, options);
        let data = self.data(0b0000_0101);
        let mut signed = data.clone();
        signed.extend(sha256(&client_data));
        let signature = self.key.sign(&SystemRandom::new(), &signed).unwrap();
        json!({
            "id": b64(&self.id), "rawId": b64(&self.id), "type": "public-key",
            "response": {
                "clientDataJSON": b64(client_data),
                "authenticatorData": b64(data),
                "signature": b64(signature.as_ref()),
                "userHandle": null,
            },
            "extensions": {},
        })
    }
}

#[tokio::test]
async fn passkey_as_second_factor() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let eve = server.register("eve@example.org").await;
    let origin = server.app.config.public_url.origin().ascii_serialization();
    let mut key = Authenticator::new();
    let begun = anna
        .ok("POST", "/v1/account/passkeys/start", Value::Null)
        .await;
    assert_eq!(begun["options"]["publicKey"]["rp"]["id"], "localhost");
    let finish = |begun: &Value, credential: Value| json!({"challenge_id": begun["challenge_id"], "name": "Key", "credential": credential});
    let body = finish(&begun, key.create(&origin, &begun["options"]));
    eve.fail("POST", "/v1/account/passkeys", body, 404).await;
    let begun = anna
        .ok("POST", "/v1/account/passkeys/start", Value::Null)
        .await;
    let body = finish(
        &begun,
        key.create("https://evil.example", &begun["options"]),
    );
    anna.fail("POST", "/v1/account/passkeys", body, 400).await;
    let begun = anna
        .ok("POST", "/v1/account/passkeys/start", Value::Null)
        .await;
    let body = finish(&begun, key.create(&origin, &begun["options"]));
    let added = anna.ok("POST", "/v1/account/passkeys", body).await;

    let login = json!({
        "email": anna.email, "login_key": b64(anna.material.login_key.expose()),
        "device_name": "Tablet",
    });
    let (status, reply) = server.post("/v1/login", login.clone()).await;
    assert_eq!(status, 200);
    assert_eq!(reply.get("token"), None);
    assert_eq!(reply.get("password_slot"), None);
    let answer = |asked: &Value, credential: Value| json!({"challenge_id": asked["challenge_id"], "credential": credential});
    let second = &reply["second_factor"];
    let mut other = Authenticator::new();
    let wrong = answer(second, other.sign(&origin, &second["options"]));
    assert_eq!(server.post("/v1/login/passkey", wrong).await.0, 401);
    let second = &server.post("/v1/login", login.clone()).await.1["second_factor"];
    let right = answer(second, key.sign(&origin, &second["options"]));
    let (status, reply) = server.post("/v1/login/passkey", right.clone()).await;
    assert_eq!((status, &reply["account_id"]), (200, &json!(anna.id)));
    assert_eq!(
        server.post("/v1/login/passkey", right).await.0,
        401,
        "used once"
    );

    anna.stale().await;
    let confirm = json!({"login_key": b64(anna.material.login_key.expose())});
    let (status, reply) = anna.call("POST", "/v1/session/confirm", confirm).await;
    assert_eq!(status, 200);
    anna.fail("DELETE", "/v1/account", Value::Null, 403).await;
    let second = &reply["second_factor"];
    let body = answer(second, key.sign(&origin, &second["options"]));
    // Neither for another account nor as a login.
    assert_eq!(
        eve.call("POST", "/v1/session/confirm", body.clone())
            .await
            .0
            / 100,
        4
    );
    let (_, reply) = anna
        .call(
            "POST",
            "/v1/session/confirm",
            json!({"login_key": b64(anna.material.login_key.expose())}),
        )
        .await;
    let second = &reply["second_factor"];
    let body = answer(second, key.sign(&origin, &second["options"]));
    assert_eq!(anna.call("POST", "/v1/session/confirm", body).await.0, 204);
    let path = format!("/v1/account/passkeys/{}", added["id"].as_str().unwrap());
    anna.ok("DELETE", &path, Value::Null).await;
    let token = server.post("/v1/login", login).await.1["token"].clone();

    // The session ends while the last step is still on its way.
    let begun = anna
        .ok("POST", "/v1/account/passkeys/start", Value::Null)
        .await;
    let body = finish(&begun, key.create(&origin, &begun["options"])).to_string();
    let path = "/v1/account/passkeys";
    let ended = async {
        sqlx::query("DELETE FROM sessions")
            .execute(&server.app.db)
            .await
            .unwrap();
    };
    assert!(token.is_string());
    assert_eq!(late_body(&anna, "POST", path, &body, ended).await, 401);
    assert_eq!(server.count("SELECT count(*) FROM passkeys").await, 0);
    server.stop().await;
}

struct Provider {
    issuer: String,
    key: EcdsaKeyPair,
    claims: Mutex<Value>,
    forms: Mutex<Vec<Value>>,
}

impl Provider {
    async fn start() -> Arc<Self> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let provider = Arc::new(Self {
            issuer: format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port()),
            key: EcdsaKeyPair::generate(&ECDSA_P256_SHA256_ASN1_SIGNING).unwrap(),
            claims: Mutex::default(),
            forms: Mutex::default(),
        });
        let router = Router::new()
            .route(
                "/.well-known/openid-configuration",
                get(|State(it): State<Arc<Self>>| async move {
                    Json(json!({
                        "issuer": it.issuer,
                        "authorization_endpoint": format!("{}/authorize", it.issuer),
                        "token_endpoint": format!("{}/token", it.issuer),
                        "jwks_uri": format!("{}/keys", it.issuer),
                    }))
                }),
            )
            .route(
                "/keys",
                get(|State(it): State<Arc<Self>>| async move {
                    let point = it.key.public_key().as_ref();
                    Json(json!({"keys": [{
                        "kty": "EC", "crv": "P-256", "alg": "ES256", "kid": "1", "use": "sig",
                        "x": b64(&point[1..33]), "y": b64(&point[33..]),
                    }]}))
                }),
            )
            .route(
                "/token",
                post(
                    |State(it): State<Arc<Self>>, Form(form): Form<Value>| async move {
                        it.forms.lock().unwrap().push(form);
                        let claims = it.claims.lock().unwrap().clone();
                        let alg = claims["alg"].as_str().unwrap_or("ES256");
                        let header = b64(json!({"alg": alg, "kid": "1"}).to_string());
                        let signed = format!("{header}.{}", b64(claims.to_string()));
                        let pkcs8 = it.key.to_pkcs8v1().unwrap();
                        let key = EcdsaKeyPair::from_pkcs8(
                            &aws_lc_rs::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
                            pkcs8.as_ref(),
                        )
                        .unwrap();
                        let signature = key.sign(&SystemRandom::new(), signed.as_bytes()).unwrap();
                        Json(json!({"id_token": format!("{signed}.{}", b64(signature.as_ref()))}))
                    },
                ),
            )
            .with_state(provider.clone());
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        provider
    }
}

async fn redirect(server: &Server, path: &str) -> url::Url {
    let response = server
        .http
        .get(format!("{}{path}", server.base))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 303);
    response.headers()["location"]
        .to_str()
        .unwrap()
        .parse()
        .unwrap()
}

fn param(url: &url::Url, name: &str) -> String {
    url.query_pairs()
        .find(|(key, _)| key == name)
        .unwrap()
        .1
        .into_owned()
}

#[tokio::test]
async fn sign_in_with_sso() {
    let provider = Provider::start().await;
    let server = Server::start(&[
        ("OIDC_ISSUER", &provider.issuer),
        ("OIDC_CLIENT_ID", "photos"),
        ("OIDC_CLIENT_SECRET", "s3cret"),
        ("OIDC_REGISTRATION", "true"),
        ("OIDC_APP_URL", "photos://sso"),
        ("REGISTRATION", "invite"),
    ])
    .await;
    let start = format!("/v1/sso/start?challenge={}", b64(sha256("verifier")));
    // Runs the browser part and returns where it ends in the app.
    let browser = async |change: &dyn Fn(&mut Value)| {
        let url = redirect(&server, &start).await;
        assert!(url.as_str().starts_with(&provider.issuer));
        assert_eq!(param(&url, "code_challenge_method"), "S256");
        let mut claims = json!({
            "iss": provider.issuer, "aud": "photos", "sub": "17", "nonce": param(&url, "nonce"),
            "exp": photo_server::types::now() / 1000 + 60,
            "email": "Anna@example.org", "email_verified": true,
        });
        change(&mut claims);
        *provider.claims.lock().unwrap() = claims;
        let state = param(&url, "state");
        let back = redirect(&server, &format!("/v1/sso/callback?code=abc&state={state}")).await;
        assert!(back.as_str().starts_with("photos://sso?"));
        let form = provider.forms.lock().unwrap().pop();
        if let Some(form) = form {
            let verifier = form["code_verifier"].as_str().unwrap();
            assert_eq!(b64(sha256(verifier)), param(&url, "code_challenge"));
        }
        let again = redirect(&server, &format!("/v1/sso/callback?code=abc&state={state}")).await;
        assert_eq!(param(&again, "error"), "sso_failed", "a state works once");
        back
    };
    let finish = async |code: &str, verifier: &str| {
        let body = json!({"code": code, "verifier": verifier, "device_name": "Phone"});
        server.post("/v1/sso/finish", body).await
    };
    let bad: [&dyn Fn(&mut Value); 7] = [
        &|claims| claims["nonce"] = json!("other"),
        &|claims| claims["aud"] = json!("other"),
        &|claims| claims["iss"] = json!("https://evil.example"),
        &|claims| claims["exp"] = json!(1000),
        &|claims| claims["email_verified"] = json!(false),
        &|claims| claims["alg"] = json!("HS256"),
        &|claims| claims["alg"] = json!("none"),
    ];
    for change in bad {
        assert_eq!(param(&browser(change).await, "error"), "sso_failed");
    }

    let code = param(&browser(&|_| {}).await, "code");
    assert_eq!(finish(&code, "stolen").await.0, 401);
    let code = param(&browser(&|_| {}).await, "code");
    let (_, reply) = finish(&code, "verifier").await;
    assert_eq!(reply["registration"]["email"], "anna@example.org");
    let material = material();
    let mut body = registration(&material, "anna@example.org", "");
    body.as_object_mut().unwrap().remove("code");
    body["sso_ticket"] = reply["registration"]["sso_ticket"].clone();
    let mut other = body.clone();
    other["email"] = json!("ben@example.org");
    assert_eq!(server.post("/v1/accounts", other).await.0 / 100, 4);
    let code = param(&browser(&|_| {}).await, "code");
    let ticket = finish(&code, "verifier").await.1["registration"]["sso_ticket"].clone();
    body["sso_ticket"] = ticket;
    let (status, reply) = server.post("/v1/accounts", body).await;
    assert_eq!(status, 200, "{reply}");

    let code = param(
        &browser(&|claims| claims["email"] = json!("new@example.org")).await,
        "code",
    );
    let (_, reply) = finish(&code, "verifier").await;
    assert_eq!(
        reply["account_id"],
        hex::encode(material.unlocked.account_id().0)
    );
    assert_eq!(finish(&code, "verifier").await.0, 401);
    let token = reply["token"].as_str().unwrap();
    let (_, error) = server
        .call("DELETE", "/v1/account", Some(token), Value::Null)
        .await;
    assert_eq!(error["error"]["code"], "recent_login_required");
    // Another person at the provider cannot take the address.
    let code = param(
        &browser(&|claims| claims["sub"] = json!("18")).await,
        "code",
    );
    assert_eq!(finish(&code, "verifier").await.0, 401);

    // An account that existed before gets connected, until its owner refuses.
    let ben = {
        let material = common::material();
        let code = server.code("ben@example.org", Purpose::Register).await;
        let mut body = registration(&material, "ben@example.org", &code);
        body["invite"] = json!(
            invite::invite(&server.app, "ben@example.org")
                .await
                .unwrap()
        );
        let (status, reply) = server.post("/v1/accounts", body).await;
        assert_eq!(status, 200, "{reply}");
        Account {
            server: &server,
            id: hex::encode(material.unlocked.account_id().0),
            email: "ben@example.org".into(),
            token: reply["token"].as_str().unwrap().to_owned(),
            material,
        }
    };
    let as_ben = |claims: &mut Value| {
        claims["sub"] = json!("19");
        claims["email"] = json!("ben@example.org");
    };
    let state = async || ben.ok("GET", "/v1/account", Value::Null).await["sso"].clone();
    assert_eq!(state().await, json!({"linked": false, "allowed": true}));
    let code = param(&browser(&as_ben).await, "code");
    assert_eq!(finish(&code, "verifier").await.1["account_id"], ben.id);
    assert_eq!(state().await, json!({"linked": true, "allowed": true}));
    let path = "/v1/account/sso";
    ben.ok("PUT", path, json!({"allowed": false})).await;
    assert_eq!(state().await, json!({"linked": false, "allowed": false}));
    let code = param(&browser(&as_ben).await, "code");
    assert_eq!(finish(&code, "verifier").await.0, 401);
    ben.ok("PUT", path, json!({"allowed": true})).await;
    let code = param(&browser(&as_ben).await, "code");
    assert_eq!(finish(&code, "verifier").await.0, 200);
    ben.stale().await;
    ben.fail("PUT", path, json!({"allowed": false}), 403).await;
    server.stop().await;
}

/// Accepts one mail after the other and keeps their text.
async fn mail_server() -> (u16, tokio::sync::mpsc::UnboundedReceiver<String>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (send, receive) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let send = send.clone();
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut lines = BufReader::new(read).lines();
                write.write_all(b"220 test\r\n").await.unwrap();
                while let Ok(Some(line)) = lines.next_line().await {
                    let reply = if line.starts_with("DATA") {
                        write.write_all(b"354 go\r\n").await.unwrap();
                        let mut text = String::new();
                        while let Ok(Some(line)) = lines.next_line().await {
                            if line == "." {
                                break;
                            }
                            text.push_str(&line);
                            text.push('\n');
                        }
                        send.send(text).unwrap();
                        "250 ok\r\n"
                    } else if line.starts_with("QUIT") {
                        "221 bye\r\n"
                    } else {
                        "250 ok\r\n"
                    };
                    if write.write_all(reply.as_bytes()).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    (port, receive)
}

#[tokio::test]
async fn codes_arrive_by_mail_and_not_in_the_log() {
    let logs = logs();
    let (port, mut mails) = mail_server().await;
    let server = Server::start(&[
        ("SMTP_URL", &format!("smtp://127.0.0.1:{port}")),
        ("SMTP_FROM", "Photos <photos@example.org>"),
        ("DEV_LOG_CODES", ""),
    ])
    .await;
    let ask = json!({"email": "anna@example.org", "purpose": "register"});
    assert_eq!(
        server
            .post("/v1/accounts/verify-email", ask.clone())
            .await
            .0,
        202
    );
    let mail = mails.recv().await.unwrap();
    assert!(mail.contains("To: anna@example.org"), "{mail}");
    let code = mail
        .split(|c: char| !c.is_ascii_digit())
        .find(|word| word.len() == 6)
        .unwrap()
        .to_owned();
    let material = material();
    let body = registration(&material, "anna@example.org", &code);
    let (status, account) = server.post("/v1/accounts", body).await;
    assert_eq!(status, 200);
    let (body, ..) = new_recovery(&material, Value::Null);
    let token = account["token"].as_str();
    let path = "/v1/account/recovery";
    assert_eq!(server.call("PUT", path, token, body).await.0, 204);
    let mail = mails.recv().await.unwrap();
    assert!(
        mail.contains("To: anna@example.org") && mail.contains("Recovery Key"),
        "{mail}"
    );
    // For a known address the mail says so, the answer stays the same.
    assert_eq!(server.post("/v1/accounts/verify-email", ask).await.0, 202);
    let mail = mails.recv().await.unwrap();
    assert!(
        mail.split(|c: char| !c.is_ascii_digit())
            .all(|word| word.len() != 6),
        "{mail}"
    );
    let logs = String::from_utf8_lossy(&logs.lock().unwrap()).into_owned();
    assert!(logs.contains("/v1/accounts/verify-email"));
    assert!(!logs.contains(&code) && !logs.contains("anna@example.org"));
    server.stop().await;
}

#[tokio::test]
async fn operator_codes_replace_missing_mail() {
    let server = Server::start(&[("DEV_LOG_CODES", "")]).await;
    let code = photo_server::invite::register_code(&server.app, "Anna@example.org")
        .await
        .unwrap();
    // Asking for a mail that never comes must not destroy the code.
    let ask = json!({"email": "anna@example.org", "purpose": "register"});
    assert_eq!(server.post("/v1/accounts/verify-email", ask).await.0, 202);
    let wrong = if code == "000000" { "000001" } else { "000000" };
    let material = material();
    for _ in 0..4 {
        let body = registration(&material, "anna@example.org", wrong);
        assert_eq!(server.post("/v1/accounts", body).await.0, 400);
    }
    let body = registration(&material, "anna@example.org", &code);
    assert_eq!(server.post("/v1/accounts", body).await.0, 200);
    let id = hex::encode(material.unlocked.account_id().0);
    let claim = photo_server::invite::claim_code(&server.app, &id, "x@example.org").await;
    assert!(claim.is_err(), "the account is in use");
    server.stop().await;
}
