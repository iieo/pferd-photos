//! What happens when the database or the storage is incomplete. Nothing may be deleted then
//! that nobody deleted.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use common::*;
use photo_server::{
    jobs, mirror, orphans, recover,
    repair::{self, Target, leave},
    types::{DAY, now},
};
use serde_json::{Value, json};

async fn delete_for_good(account: &Account<'_>, photo: &str) {
    for path in ["/v1/files/trash", "/v1/files/delete"] {
        account.ok("POST", path, json!({"ids": [photo]})).await;
    }
    // Its files go right after the answer.
    for _ in 0..100 {
        if account
            .server
            .count("SELECT count(*) FROM repairs WHERE removed")
            .await
            == 0
        {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    panic!("the files of a deleted photo stay");
}

#[tokio::test]
async fn an_account_without_its_description_keeps_its_photos() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    anna.file("a").await;
    ben.album().await;
    let photo = ben.file("b").await;
    let dir = server.storage.path().join("accounts").join(&ben.id);
    std::fs::remove_file(dir.join("account.json")).unwrap();
    let before = walk(&dir);
    empty_database(&server).await;
    let report = recover::recover(&server.app, false).await.unwrap();
    assert_eq!((report.accounts, report.skipped), (1, 1));
    for days in [0, 3, 100] {
        jobs::sweep(&server.app, now() + days * DAY).await.unwrap();
        assert_eq!(walk(&dir), before);
    }
    // Neither does a write that fails now.
    let owner = ben.id.parse().unwrap();
    let file = photo.parse().unwrap();
    sqlx::query("DELETE FROM settings WHERE name = 'restored'")
        .execute(&server.app.db)
        .await
        .unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(2100)).await;
    leave(
        &server.app,
        &[Target::Account(owner), Target::File { owner, file }],
        false,
    )
    .await
    .unwrap();
    repair::run_pending(&server.app, 0).await.unwrap();
    assert_eq!(server.count("SELECT count(*) FROM repairs").await, 0);
    assert_eq!(walk(&dir), before);

    // Only the operator can remove them, and only what the list has shown.
    let list = orphans::in_storage(&server.app, now() + 3 * DAY)
        .await
        .unwrap();
    assert_eq!(list.len(), before.len());
    let mut shorter = list.clone();
    shorter.pop();
    assert_ne!(
        orphans::code("storage", &list),
        orphans::code("storage", &shorter)
    );
    assert_ne!(
        orphans::code("storage", &list),
        orphans::code("second copy", &list)
    );
    assert!(
        orphans::in_storage(&server.app, now())
            .await
            .unwrap()
            .is_empty(),
        "too young to tell"
    );
    let removed = orphans::remove(&server.app, &list).await.unwrap();
    assert_eq!(removed, before.len());
    assert!(!dir.exists());
    server.stop().await;
}

#[tokio::test]
async fn a_photo_without_its_description_stays() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let photo = anna.file("a").await;
    let dir = server
        .storage
        .path()
        .join(format!("accounts/{}/files/{photo}", anna.id));
    std::fs::remove_file(dir.join("file.json")).unwrap();
    let before = walk(&dir);
    empty_database(&server).await;
    recover::recover(&server.app, false).await.unwrap();
    jobs::sweep(&server.app, now() + 10 * DAY).await.unwrap();
    assert_eq!(walk(&dir), before);
    server.stop().await;
}

#[tokio::test]
async fn a_photo_only_the_storage_took_out_of_the_trash_stays() {
    let server = Server::start(&[]).await;
    let anna = server.register("anna@example.org").await;
    let (kept, old) = (anna.file("kept").await, anna.file("old").await);
    anna.ok("POST", "/v1/files/trash", json!({"ids": [old]}))
        .await;
    // As in a backup from before the photo was restored, without `resync`.
    sqlx::query("UPDATE files SET trashed_at = $1")
        .bind(now() - 40 * DAY)
        .execute(&server.app.db)
        .await
        .unwrap();
    jobs::clean_up(&server.app, now()).await.unwrap();
    assert_ne!(anna.find("file", &kept).await["deleted"], true);
    assert_eq!(anna.find("file", &old).await["deleted"], true);
    server.stop().await;
}

/// Database and part of the storage are lost together. The copy has the last version.
#[tokio::test]
async fn the_second_copy_outlives_a_partial_loss() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let anna = server.register("anna@example.org").await;
    let (lost, half) = (anna.file("lost").await, anna.file("half").await);
    let deleted = anna.file("deleted").await;
    anna.file("whole").await;
    mirror::run(&server.app, copy, 30 * DAY).await.unwrap();
    delete_for_good(&anna, &deleted).await;
    let report = mirror::run(&server.app, copy, 30 * DAY).await.unwrap();
    assert_eq!((report.waiting, report.unclear), (3, 0));
    let before = walk(&target.path().join("accounts"));

    let files = server
        .storage
        .path()
        .join(format!("accounts/{}/files", anna.id));
    std::fs::remove_dir_all(files.join(&lost)).unwrap();
    for (path, _) in walk(&files.join(&half)) {
        if path.contains("original-") {
            std::fs::remove_file(path).unwrap();
        }
    }
    empty_database(&server).await;
    recover::recover(&server.app, false).await.unwrap();
    for _ in 0..3 {
        let report = mirror::run(&server.app, copy, 0).await.unwrap();
        assert_eq!((report.deleted, report.waiting), (0, 0), "{report:?}");
        assert_eq!(report.unclear, 3 + 1 + 3);
    }
    assert_eq!(walk(&target.path().join("accounts")), before);

    // The operator decides. After that the usual time starts.
    let list = mirror::unclear(&server.app, copy).await.unwrap();
    assert_eq!(list.len(), 7);
    mirror::give_up(&server.app, copy, &list).await.unwrap();
    let report = mirror::run(&server.app, copy, DAY).await.unwrap();
    assert_eq!((report.waiting, report.unclear, report.deleted), (7, 0, 0));
    let report = mirror::run(&server.app, copy, 0).await.unwrap();
    assert_eq!((report.waiting, report.unclear, report.deleted), (0, 0, 7));
    server.stop().await;
}

#[tokio::test]
async fn a_new_server_does_not_empty_the_copy_of_the_old_one() {
    let target = tempfile::tempdir().unwrap();
    let vars = [("MIRROR", target.path().to_str().unwrap())];
    let old = Server::start(&vars).await;
    let anna = old.register("anna@example.org").await;
    anna.file("photo").await;
    mirror::run(&old.app, old.app.mirror.as_ref().unwrap(), 30 * DAY)
        .await
        .unwrap();
    let dir = target.path().join("accounts").join(&anna.id);
    let before = walk(&dir);
    assert_eq!(before.len(), 4);
    old.stop().await;

    let new = Server::start(&vars).await;
    let ben = new.register("ben@example.org").await;
    let photo = ben.file("mine").await;
    let copy = new.app.mirror.as_ref().unwrap();
    let report = mirror::run(&new.app, copy, 0).await.unwrap();
    assert_eq!((report.copied, report.unclear, report.deleted), (4, 4, 0));
    // Its own deletions are carried out all the same.
    delete_for_good(&ben, &photo).await;
    let report = mirror::run(&new.app, copy, DAY).await.unwrap();
    assert_eq!((report.waiting, report.unclear, report.deleted), (3, 4, 0));
    let report = mirror::run(&new.app, copy, 0).await.unwrap();
    assert_eq!((report.waiting, report.unclear, report.deleted), (0, 4, 3));
    assert_eq!(walk(&dir), before);
    new.stop().await;
}

/// Whatever disappears without a deletion stays in the copy, however much it is.
#[tokio::test]
async fn files_that_vanish_are_not_deletions() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let anna = server.register("anna@example.org").await;
    let mut photos = Vec::new();
    for n in 0..5 {
        photos.push(anna.file(&format!("photo {n}")).await);
    }
    let deleted = photos.pop().unwrap();
    mirror::run(&server.app, copy, 0).await.unwrap();
    delete_for_good(&anna, &deleted).await;
    // Neither storage nor the database knows them any more, and nobody deleted them.
    for photo in &photos {
        let dir = format!("accounts/{}/files/{photo}", anna.id);
        std::fs::remove_dir_all(server.storage.path().join(dir)).unwrap();
    }
    sqlx::query("DELETE FROM files")
        .execute(&server.app.db)
        .await
        .unwrap();
    for deleted in [3, 0] {
        let report = mirror::run(&server.app, copy, 0).await.unwrap();
        assert_eq!((report.deleted, report.unclear), (deleted, 12));
    }
    assert_eq!(
        server.count("SELECT count(*) FROM deleted_files").await,
        0,
        "only until the copy has followed"
    );
    server.stop().await;
}

#[tokio::test]
async fn a_photo_without_its_original_can_be_saved_again() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let (gone, broken) = (anna.file("gone").await, anna.file("broken").await);
    let files = server
        .storage
        .path()
        .join(format!("accounts/{}/files", anna.id));
    for (path, _) in walk(&files) {
        if path.contains("original-") && path.contains(&gone) {
            std::fs::remove_file(path).unwrap();
        } else if path.contains("original-") {
            // What a power failure leaves.
            std::fs::write(path, "").unwrap();
        }
    }
    empty_database(&server).await;
    let report = recover::recover(&server.app, false).await.unwrap();
    assert_eq!((report.files, report.skipped), (2, 2));
    anna.token = "A".repeat(43);
    sqlx::query(
        "INSERT INTO sessions (id, account_id, token_hash, device_name, created_at, last_used_at,
                               fresh_until)
         SELECT id, id, $1, 'x', $2, $2, $2 FROM accounts",
    )
    .bind(photo_server::types::sha256(&anna.token))
    .bind(now())
    .execute(&server.app.db)
    .await
    .unwrap();
    for (text, old) in [("gone", &gone), ("broken", &broken)] {
        let (status, reply) = anna.put_file(&id(), text, json!([])).await;
        assert_eq!(status, 200, "{reply}");
        let file = anna.find("file", old).await;
        assert_eq!(file["content_id"], Value::Null);
        assert_eq!(file["blobs"].as_array().unwrap().len(), 1, "the thumbnail");
    }
    server.stop().await;
}

/// The backup knows what was ended since then.
#[tokio::test]
async fn resync_brings_no_session_back() {
    let server = Server::start(&[]).await;
    let mut anna = server.register("anna@example.org").await;
    let ben = server.register("ben@example.org").await;
    let contact = trusted_contact(&anna.material, &ben.id, 7, "k");
    anna.ok("PUT", "/v1/trusted-contact", contact).await;
    let request = format!("/v1/trusted-for/{}/request", anna.id);
    ben.ok("POST", &request, Value::Null).await;
    for query in [
        "CREATE TABLE old_sessions AS SELECT * FROM sessions",
        "CREATE TABLE old_contacts AS SELECT * FROM trusted_contacts",
    ] {
        sqlx::query(query).execute(&server.app.db).await.unwrap();
    }
    anna.ok("POST", "/v1/trusted-contact/reject", Value::Null)
        .await;
    anna.ok("POST", "/v1/logout", Value::Null).await;
    anna.fail("GET", "/v1/account", Value::Null, 401).await;

    for query in [
        "DELETE FROM sessions",
        "INSERT INTO sessions SELECT * FROM old_sessions",
        "DELETE FROM trusted_contacts",
        "INSERT INTO trusted_contacts SELECT * FROM old_contacts",
    ] {
        sqlx::query(query).execute(&server.app.db).await.unwrap();
    }
    recover::resync(&server.app).await.unwrap();
    anna.fail("GET", "/v1/account", Value::Null, 401).await;
    ben.fail("GET", "/v1/account", Value::Null, 401).await;
    anna.sign_in().await;
    let account = anna.ok("GET", "/v1/account", Value::Null).await;
    assert_eq!(account["trusted_contact"]["account_id"], ben.id);
    assert_eq!(account["trusted_contact"].get("requested_at"), None);
    server.stop().await;
}

/// After a recovery the copy still belongs to the lost database. What people delete from then
/// on goes as usual, and only that.
#[tokio::test]
async fn deletions_after_a_recovery_reach_the_copy() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let mut anna = server.register("anna@example.org").await;
    let (lost, gone) = (anna.file("lost").await, anna.file("gone").await);
    let before = anna.file("deleted before").await;
    mirror::run(&server.app, copy, 30 * DAY).await.unwrap();
    delete_for_good(&anna, &before).await;
    mirror::run(&server.app, copy, 30 * DAY).await.unwrap();
    let dir = format!("accounts/{}/files", anna.id);
    std::fs::remove_dir_all(server.storage.path().join(&dir).join(&lost)).unwrap();
    // The old database deleted this one too, but long ago. The usual time starts anew.
    let state = target.path().join("mirror.json");
    let mut old: Value = serde_json::from_slice(&std::fs::read(&state).unwrap()).unwrap();
    for (path, _) in walk(&target.path().join(&dir).join(&gone)) {
        let path = &path[path.find("accounts/").unwrap()..];
        old["deleted"][path] = json!(1);
    }
    empty_database(&server).await;
    recover::recover(&server.app, false).await.unwrap();
    anna.token = "A".repeat(43);
    sqlx::query(
        "INSERT INTO sessions (id, account_id, token_hash, device_name, created_at, last_used_at,
                               fresh_until)
         SELECT id, id, $1, 'x', $2, $2, $2 + 600000 FROM accounts",
    )
    .bind(photo_server::types::sha256(&anna.token))
    .bind(now())
    .execute(&server.app.db)
    .await
    .unwrap();
    delete_for_good(&anna, &gone).await;
    std::fs::write(&state, old.to_string()).unwrap();
    let there = |photo: &str| target.path().join(&dir).join(photo).exists();
    let report = mirror::run(&server.app, copy, 30 * DAY).await.unwrap();
    assert_eq!((report.waiting, report.unclear, report.deleted), (3, 6, 0));
    assert!(there(&gone));
    for deleted in [3, 0] {
        let report = mirror::run(&server.app, copy, 0).await.unwrap();
        assert_eq!(
            (report.waiting, report.unclear, report.deleted),
            (0, 6, deleted)
        );
    }
    assert!(!there(&gone) && there(&lost) && there(&before));
    server.stop().await;
}

/// The server stops after a new preview is saved and before the old one is removed.
#[tokio::test]
async fn a_replaced_preview_does_not_stay_forever() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    let anna = server.register("anna@example.org").await;
    let photo = anna.file("photo").await;
    mirror::run(&server.app, copy, 0).await.unwrap();
    let dir = format!("accounts/{}/files/{photo}", anna.id);
    let old = walk(&server.storage.path().join(&dir))
        .into_iter()
        .map(|(path, _)| std::path::PathBuf::from(path))
        .find(|path| path.to_string_lossy().contains("thumbnail-"))
        .unwrap();
    // A directory cannot be removed like a file, so the removal does not happen.
    let kept = std::fs::read(&old).unwrap();
    std::fs::remove_file(&old).unwrap();
    std::fs::create_dir(&old).unwrap();
    let path = format!("/v1/files/{photo}/blobs/thumbnail");
    let upload = anna.upload(b"a better one").await;
    anna.ok("PUT", &path, json!({"upload_id": upload})).await;
    std::fs::remove_dir(&old).unwrap();
    std::fs::write(&old, kept).unwrap();

    repair::remove_replaced(&server.app).await.unwrap();
    assert!(!old.exists());
    assert_eq!(server.count("SELECT count(*) FROM replaced_files").await, 0);
    assert!(
        orphans::in_storage(&server.app, now() + 3 * DAY)
            .await
            .unwrap()
            .is_empty()
    );
    let report = mirror::run(&server.app, copy, 0).await.unwrap();
    assert_eq!((report.unclear, report.deleted), (0, 1));
    assert_eq!(walk(&server.storage.path().join(&dir)).len(), 3);
    // Something the database names stays, whatever the note says.
    let current = format!("{dir}/thumbnail-{upload}");
    sqlx::query("INSERT INTO replaced_files VALUES ($1)")
        .bind(&current)
        .execute(&server.app.db)
        .await
        .unwrap();
    repair::remove_replaced(&server.app).await.unwrap();
    assert!(server.storage.path().join(&current).exists());
    server.stop().await;
}

#[tokio::test]
async fn the_second_copy_has_one_run_at_a_time() {
    let target = tempfile::tempdir().unwrap();
    let server = Server::start(&[("MIRROR", target.path().to_str().unwrap())]).await;
    let copy = server.app.mirror.as_ref().unwrap();
    server.register("anna@example.org").await;
    // As another process would hold it.
    let mut other = server.app.db.begin().await.unwrap();
    sqlx::query("SELECT pg_advisory_xact_lock(7305114)")
        .execute(&mut *other)
        .await
        .unwrap();
    assert!(mirror::run(&server.app, copy, 0).await.is_err());
    assert!(mirror::give_up(&server.app, copy, &[]).await.is_err());
    assert!(!target.path().join("mirror.json").exists());
    other.rollback().await.unwrap();
    mirror::run(&server.app, copy, 0).await.unwrap();
    mirror::run(&server.app, copy, 0).await.unwrap();
    server.stop().await;
}
