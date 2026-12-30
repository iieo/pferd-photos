#![allow(dead_code)]

use std::{collections::HashMap, net::SocketAddr, sync::OnceLock};

use photo_core::{
    Identity, KdfParams, Key, NewAccount, PasswordKeys, RecoveryKey, StorageRecord, Unlocked,
};
use photo_server::{
    config::Config,
    routes,
    state::App,
    types::{encode, random, sha256},
};
use reqwest::Method;
use serde_json::{Value, json};
use sqlx::{AssertSqlSafe, Connection, Executor, PgConnection};

/// Host and login of the test database, see README.md.
const POSTGRES: &str = match option_env!("PHOTOS_TEST_POSTGRES") {
    Some(address) => address,
    None => "postgres://photos:photos@127.0.0.1:55432",
};

pub fn id() -> String {
    hex::encode(random::<16>().unwrap())
}

pub fn b64(bytes: impl AsRef<[u8]>) -> String {
    encode(bytes)
}

/// Stands in for something encrypted. The server must treat it as opaque.
pub fn sealed(text: &str) -> String {
    encode(text)
}

pub fn content(text: &str) -> String {
    encode(sha256(text))
}

pub struct Server {
    pub app: App,
    pub base: String,
    pub http: reqwest::Client,
    pub storage: tempfile::TempDir,
    vars: HashMap<String, String>,
    database: String,
    task: tokio::task::JoinHandle<()>,
}

pub type Reply = (u16, Value);

impl Server {
    pub async fn start(extra: &[(&str, &str)]) -> Self {
        logs();
        let database = format!("test_{}", id());
        let mut admin = PgConnection::connect(&format!("{POSTGRES}/photos"))
            .await
            .unwrap();
        admin
            .execute(AssertSqlSafe(format!("CREATE DATABASE {database}")))
            .await
            .unwrap();
        let storage = tempfile::tempdir().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut vars: HashMap<String, String> = [
            ("DATABASE_URL", format!("{POSTGRES}/{database}")),
            ("PUBLIC_URL", format!("http://localhost:{port}")),
            ("STORAGE", storage.path().display().to_string()),
            ("STORAGE_FSYNC", "false".into()),
            ("REGISTRATION", "open".into()),
            ("DEV_LOG_CODES", "true".into()),
            ("DEV_RATE_LIMIT_FACTOR", "1000".into()),
        ]
        .into_iter()
        .map(|(key, value)| (format!("PHOTOS_{key}"), value))
        .collect();
        for (key, value) in extra {
            vars.insert(format!("PHOTOS_{key}"), (*value).to_owned());
        }
        let app = App::new(Config::from_vars(vars.clone()).unwrap())
            .await
            .unwrap();
        let service =
            routes::router(app.clone()).into_make_service_with_connect_info::<SocketAddr>();
        let task = tokio::spawn(async move { axum::serve(listener, service).await.unwrap() });
        Self {
            app,
            base: format!("http://127.0.0.1:{port}"),
            http: reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .no_proxy()
                .build()
                .unwrap(),
            storage,
            vars,
            database,
            task,
        }
    }

    /// An app with other settings on the same database and storage.
    pub async fn with(&self, extra: &[(&str, &str)]) -> App {
        let mut vars = self.vars.clone();
        for (key, value) in extra {
            vars.insert(format!("PHOTOS_{key}"), (*value).to_owned());
        }
        App::new(Config::from_vars(vars).unwrap()).await.unwrap()
    }

    pub async fn stop(self) {
        self.task.abort();
        self.app.db.close().await;
        let mut admin = PgConnection::connect(&format!("{POSTGRES}/photos"))
            .await
            .unwrap();
        admin
            .execute(AssertSqlSafe(format!(
                "DROP DATABASE {} WITH (FORCE)",
                self.database
            )))
            .await
            .unwrap();
    }

    pub async fn call(&self, method: &str, path: &str, token: Option<&str>, body: Value) -> Reply {
        let mut request = self.http.request(
            Method::from_bytes(method.as_bytes()).unwrap(),
            format!("{}{path}", self.base),
        );
        if let Some(token) = token {
            request = request.bearer_auth(token);
        }
        if !body.is_null() {
            request = request.json(&body);
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        let text = response.text().await.unwrap();
        explain(status, method, path);
        (status, serde_json::from_str(&text).unwrap_or(Value::Null))
    }

    pub async fn post(&self, path: &str, body: Value) -> Reply {
        self.call("POST", path, None, body).await
    }

    pub async fn code(
        &self,
        email: &str,
        purpose: photo_server::routes::accounts::Purpose,
    ) -> String {
        photo_server::routes::accounts::new_code(
            &self.app,
            &email.trim().to_lowercase(),
            purpose,
            None,
        )
        .await
        .unwrap()
    }

    pub async fn register(&self, email: &str) -> Account<'_> {
        let material = material();
        let code = self
            .code(email, photo_server::routes::accounts::Purpose::Register)
            .await;
        let (status, reply) = self
            .post("/v1/accounts", registration(&material, email, &code))
            .await;
        assert_eq!(status, 200, "{reply}");
        Account {
            server: self,
            id: hex::encode(material.unlocked.account_id().0),
            email: email.to_owned(),
            token: reply["token"].as_str().unwrap().to_owned(),
            material,
        }
    }

    pub async fn count(&self, query: &'static str) -> i64 {
        sqlx::query_scalar(query)
            .fetch_one(&self.app.db)
            .await
            .unwrap()
    }
}

/// Real keys, as the apps make them.
pub fn material() -> NewAccount {
    NewAccount::create(PASSWORD, KdfParams::ACCOUNT).unwrap()
}

pub const PASSWORD: &str = "correct horse battery";

pub fn slot(slot: &photo_core::PasswordSlot) -> Value {
    json!({
        "salt": b64(slot.salt),
        "memory_kib": slot.params.memory_kib(),
        "iterations": slot.params.iterations(),
        "master_key": b64(&slot.master_key),
    })
}

pub fn storage_record(record: &photo_core::StorageRecord) -> Value {
    json!({
        "account_id": hex::encode(record.account_id.0),
        "master_key_by_recovery": b64(&record.master_key_by_recovery),
        "recovery_key_by_master": b64(&record.recovery_key_by_master),
        "identity_by_master": b64(&record.identity_by_master),
        "public_identity": b64(record.public_identity.to_bytes()),
    })
}

pub fn registration(material: &NewAccount, email: &str, code: &str) -> Value {
    json!({
        "email": email,
        "code": code,
        "account_id": hex::encode(material.unlocked.account_id().0),
        "password_slot": slot(&material.record.password),
        "storage_record": storage_record(&material.record.storage),
        "login_key": b64(material.login_key.expose()),
        "device_name": "Test",
    })
}

pub struct Account<'a> {
    pub server: &'a Server,
    pub id: String,
    pub email: String,
    pub token: String,
    pub material: NewAccount,
}

impl Account<'_> {
    pub async fn call(&self, method: &str, path: &str, body: Value) -> Reply {
        self.server
            .call(method, path, Some(&self.token), body)
            .await
    }

    pub async fn ok(&self, method: &str, path: &str, body: Value) -> Value {
        let (status, reply) = self.call(method, path, body).await;
        assert!(status < 300, "{method} {path}: {status} {reply}");
        reply
    }

    pub async fn fail(&self, method: &str, path: &str, body: Value, expected: u16) -> Value {
        let (status, reply) = self.call(method, path, body).await;
        assert_eq!(status, expected, "{method} {path}: {reply}");
        reply["error"].clone()
    }

    pub async fn upload(&self, bytes: &[u8]) -> String {
        upload(self.server, "/v1/uploads", &self.token, bytes).await
    }

    pub async fn put_file(&self, id: &str, text: &str, album_entries: Value) -> Reply {
        let original = self.upload(text.as_bytes()).await;
        let thumbnail = self.upload(format!("thumbnail of {text}").as_bytes()).await;
        self.call(
            "PUT",
            &format!("/v1/files/{id}"),
            json!({
                "content_id": content(text),
                "sealed_key": sealed(&format!("key of {text}")),
                "sealed_metadata": sealed(&format!("metadata of {text}")),
                "blobs": [
                    {"kind": "original", "upload_id": original},
                    {"kind": "thumbnail", "upload_id": thumbnail},
                ],
                "album_entries": album_entries,
            }),
        )
        .await
    }

    pub async fn file(&self, text: &str) -> String {
        let id = id();
        let (status, reply) = self.put_file(&id, text, json!([])).await;
        assert_eq!(status, 200, "{reply}");
        id
    }

    pub async fn album(&self) -> String {
        let id = id();
        self.ok(
            "PUT",
            &format!("/v1/albums/{id}"),
            json!({"sealed_key": sealed("album key"), "sealed_metadata": sealed("album name")}),
        )
        .await;
        id
    }

    pub async fn share(&self, album: &str, with: &Account<'_>, role: &str) {
        let key_revision = self.find("album", album).await["key_revision"].clone();
        self.ok(
            "PUT",
            &format!("/v1/albums/{album}/members/{}", with.id),
            json!({"role": role, "shared_key": sealed("shared"), "key_revision": key_revision}),
        )
        .await;
    }

    pub async fn add(&self, album: &str, file: &str) {
        self.ok(
            "POST",
            &format!("/v1/albums/{album}/entries"),
            json!({"key_revision": 1, "entries": [
                {"file_id": file, "sealed_file_key": sealed(&format!("{file} in album"))}
            ]}),
        )
        .await;
    }

    pub async fn changes(&self, after: &str) -> (Vec<Value>, String) {
        let mut all = Vec::new();
        let mut cursor = after.to_owned();
        loop {
            let page = self
                .ok("GET", &format!("/v1/changes?after={cursor}"), Value::Null)
                .await;
            all.extend(page["changes"].as_array().unwrap().iter().cloned());
            cursor = page["cursor"].as_str().unwrap().to_owned();
            if page["more"] == false {
                return (all, cursor);
            }
        }
    }

    /// The current state of one object as this account sees it.
    pub async fn find(&self, kind: &str, id: &str) -> Value {
        self.changes("")
            .await
            .0
            .into_iter()
            .find(|change| change["type"] == kind && change["id"] == id)
            .unwrap_or(Value::Null)
    }

    pub async fn entry(&self, album: &str, file: &str) -> Value {
        self.changes("")
            .await
            .0
            .into_iter()
            .find(|change| {
                change["type"] == "entry"
                    && change["album_id"] == album
                    && change["file_id"] == file
            })
            .unwrap_or(Value::Null)
    }

    pub async fn sign_in(&mut self) {
        let body = json!({
            "email": self.email, "login_key": b64(self.material.login_key.expose()),
            "device_name": "again",
        });
        let (status, reply) = self.server.post("/v1/login", body).await;
        assert_eq!(status, 200, "{reply}");
        self.token = reply["token"].as_str().unwrap().to_owned();
    }

    pub async fn stale(&self) {
        sqlx::query("UPDATE sessions SET fresh_until = 0")
            .execute(&self.server.app.db)
            .await
            .unwrap();
    }

    pub fn identity(&self) -> &Identity {
        self.material.unlocked.identity()
    }
}

pub async fn upload(server: &Server, base: &str, token: &str, bytes: &[u8]) -> String {
    let (status, reply) = server
        .call("POST", base, Some(token), json!({"size": bytes.len()}))
        .await;
    assert_eq!(status, 200, "{reply}");
    let id = reply["upload_id"].as_str().unwrap().to_owned();
    let part_size = usize::try_from(reply["part_size"].as_u64().unwrap()).unwrap();
    for (n, part) in bytes.chunks(part_size).enumerate() {
        assert_eq!(put_part(server, base, token, &id, n, part).await, 204);
    }
    let (status, reply) = server
        .call(
            "POST",
            &format!("{base}/{id}/complete"),
            Some(token),
            Value::Null,
        )
        .await;
    assert_eq!(status, 204, "{reply}");
    id
}

pub async fn put_part(
    server: &Server,
    base: &str,
    token: &str,
    id: &str,
    n: usize,
    part: &[u8],
) -> u16 {
    let status = server
        .http
        .put(format!("{}{base}/{id}/parts/{n}", server.base))
        .bearer_auth(token)
        .header("X-Content-SHA256", hex::encode(sha256(part)))
        .body(part.to_vec())
        .send()
        .await
        .unwrap()
        .status()
        .as_u16();
    explain(status, "PUT", &format!("{base}/{id}/parts/{n}"));
    status
}

pub async fn get(
    server: &Server,
    path: &str,
    token: &str,
    range: Option<&str>,
) -> (u16, reqwest::header::HeaderMap, Vec<u8>) {
    let mut request = server
        .http
        .get(format!("{}{path}", server.base))
        .bearer_auth(token);
    if let Some(range) = range {
        request = request.header("Range", range);
    }
    let response = request.send().await.unwrap();
    let (status, headers) = (response.status().as_u16(), response.headers().clone());
    explain(status, "GET", path);
    (status, headers, response.bytes().await.unwrap().to_vec())
}

/// Resets the password with the recovery key, signing for `server_name`.
pub fn recovery_proof(
    material: &NewAccount,
    server_name: &str,
    challenge: &Value,
) -> (String, Value, String) {
    use base64::{Engine, prelude::BASE64_URL_SAFE_NO_PAD};
    let words = material.recovery_key.to_words().unwrap();
    let recovery = RecoveryKey::from_words(&words).unwrap();
    let unlocked = Unlocked::with_recovery_key(&material.record.storage, &recovery).unwrap();
    let challenge: [u8; 32] = BASE64_URL_SAFE_NO_PAD
        .decode(challenge.as_str().unwrap())
        .unwrap()
        .try_into()
        .unwrap();
    let signature = unlocked.identity().prove_recovery(server_name, &challenge);
    let (new_slot, login) = unlocked
        .set_password("a new password", KdfParams::ACCOUNT)
        .unwrap();
    (b64(signature), slot(&new_slot), b64(login.expose()))
}

pub fn login_key(password: &str, params: &Value) -> Key {
    use base64::{Engine, prelude::BASE64_URL_SAFE_NO_PAD};
    let salt: [u8; 16] = BASE64_URL_SAFE_NO_PAD
        .decode(params["salt"].as_str().unwrap())
        .unwrap()
        .try_into()
        .unwrap();
    let number = |name: &str| u32::try_from(params[name].as_u64().unwrap()).unwrap();
    let params = KdfParams::new(number("memory_kib"), number("iterations")).unwrap();
    PasswordKeys::derive(password, &salt, params).unwrap().login
}

/// Everything the process logs, at the level a server runs with.
pub fn logs() -> &'static std::sync::Mutex<Vec<u8>> {
    static LOGS: OnceLock<&'static std::sync::Mutex<Vec<u8>>> = OnceLock::new();
    struct Sink(&'static std::sync::Mutex<Vec<u8>>);
    impl std::io::Write for Sink {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    LOGS.get_or_init(|| {
        let buffer: &'static std::sync::Mutex<Vec<u8>> = Box::leak(Box::default());
        tracing_subscriber::fmt()
            .with_env_filter(
                "info,photo_server=trace,sqlx=debug,tower_http=trace,object_store=debug",
            )
            .with_writer(move || Sink(buffer))
            .init();
        buffer
    })
}

/// Prints what the server logged about its failures, because the answer does not say it.
/// Other tests of the same file run at the same time, so some lines may be theirs.
fn explain(status: u16, method: &str, path: &str) {
    if status >= 500 {
        let logged = String::from_utf8_lossy(&logs().lock().unwrap()).into_owned();
        let failures: Vec<&str> = logged
            .lines()
            .filter(|line| line.contains("ERROR") || line.contains("WARN"))
            .collect();
        let last = failures.len().saturating_sub(5);
        eprintln!("{method} {path}: {status}\n{}", failures[last..].join("\n"));
    }
}

/// Every stored file with its path.
pub fn walk(dir: &std::path::Path) -> Vec<(String, Vec<u8>)> {
    let mut found = Vec::new();
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return found,
        Err(error) => panic!("{}: {error}", dir.display()),
    };
    for entry in entries {
        let path = entry.unwrap().path();
        if path.is_dir() {
            found.extend(walk(&path));
        } else {
            match std::fs::read(&path) {
                Ok(bytes) => found.push((path.display().to_string(), bytes)),
                // The server writes under another name first and may be at it right now.
                Err(error) => assert_eq!(error.kind(), std::io::ErrorKind::NotFound),
            }
        }
    }
    found
}

pub async fn empty_database(server: &Server) {
    sqlx::query(
        "TRUNCATE accounts, invites, email_codes, sessions, passkeys, challenges, changes, files,
             blobs, albums, album_members, album_entries, records, links, link_sessions, inbox,
             uploads, upload_parts, trusted_contacts, tv_sessions, settings, deleted_files,
             repairs CASCADE",
    )
    .execute(&server.app.db)
    .await
    .unwrap();
}

/// Sends the body only after `meanwhile`, when the server has long let the request in.
pub async fn late_body(
    account: &Account<'_>,
    method: &str,
    path: &str,
    body: &str,
    meanwhile: impl Future<Output = ()>,
) -> u16 {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let address = account.server.base.trim_start_matches("http://");
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {}\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n ",
        account.token,
        body.len() + 1
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    meanwhile.await;
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).await.unwrap();
    answer.split(' ').nth(1).unwrap().parse().unwrap()
}

pub fn link(album: &str, access: u8, allow_upload: bool) -> Value {
    json!({
        "album_id": album,
        "sealed_label": sealed("label"),
        "sealed_secret": sealed("secret"),
        "sealed_album_key": sealed("album key for the link"),
        "access_key": b64([access; 32]),
        "allow_upload": allow_upload,
    })
}

pub async fn open(server: &Server, id: &str, access: u8) -> (u16, Value) {
    let body = json!({"access_key": b64([access; 32])});
    server
        .post(&format!("/v1/public/links/{id}/open"), body)
        .await
}

/// A guest opens the link and sends one photo.
pub async fn send_to_inbox(server: &Server, link: &str, item: &str, bytes: &[u8]) {
    let (_, reply) = open(server, link, 1).await;
    let token = reply["token"].as_str().unwrap();
    let upload = upload(server, "/v1/public/uploads", token, bytes).await;
    let body = json!({
        "id": item, "guest_key": sealed("guest key"), "sealed_metadata": sealed("guest"),
        "blobs": [{"kind": "original", "upload_id": upload}],
    });
    let sent = server
        .call("POST", "/v1/public/inbox", Some(token), body)
        .await;
    assert_eq!(sent.0, 204, "{}", sent.1);
}

pub fn accepting(album: &str, blobs: Value) -> Value {
    json!({
        "content_id": content("from a guest"), "sealed_key": sealed("k"),
        "sealed_metadata": sealed("m"), "blobs": blobs,
        "album_entries": [
            {"album_id": album, "key_revision": 1, "sealed_file_key": sealed("k")}
        ],
    })
}

/// The request for a new recovery key, and the account material as it is afterwards.
pub fn new_recovery(material: &NewAccount, contact: Value) -> (Value, RecoveryKey, StorageRecord) {
    let old = &material.record.storage;
    let (key, new) = material.unlocked.new_recovery_key(old).unwrap();
    let body = json!({
        "master_key_by_recovery": b64(&new.master_key_by_recovery),
        "recovery_key_by_master": b64(&new.recovery_key_by_master),
        "previous_master_key_by_recovery": b64(&old.master_key_by_recovery),
        "trusted_contact": contact,
    });
    (body, key, new)
}

/// The body of `PUT /v1/trusted-contact`.
pub fn trusted_contact(material: &NewAccount, contact: &str, wait_days: i64, key: &str) -> Value {
    json!({
        "account_id": contact, "wait_days": wait_days, "shared_recovery_key": sealed(key),
        "master_key_by_recovery": b64(&material.record.storage.master_key_by_recovery),
    })
}
