//! Files that the database does not know and that nobody deleted. After a loss they may be the
//! only thing left of someone's photos, so only the operator can remove them.
use std::collections::{BTreeMap, HashSet};

use futures_util::TryStreamExt;

use crate::{
    error::{Error, Result},
    mirror, repair,
    state::App,
    store,
    types::{DAY, Id, sha256},
};

/// Younger files may belong to a request that is still running.
pub const LEFTOVERS: i64 = 2 * DAY;

/// Path and size.
pub type Files = Vec<(String, u64)>;

pub struct Comparison {
    /// What the database names and storage does not have.
    pub missing: HashSet<String>,
    pub unknown: Files,
}

/// Everything of one account in storage next to what the database knows about it.
pub async fn compare(app: &App, owner: &str, now: i64) -> Result<Comparison> {
    // Asked before listing, so everything here must already have its files.
    let known: Vec<String> = match owner.parse::<Id>() {
        Ok(id) => {
            sqlx::query_scalar(
                "SELECT 'accounts/' || encode($1, 'hex') || '/' || rest FROM (
                     SELECT 'account.json' AS rest FROM accounts WHERE id = $1
                     UNION ALL
                     SELECT 'files/' || encode(id, 'hex') || '/file.json'
                     FROM files WHERE owner_id = $1
                     UNION ALL
                     SELECT 'files/' || encode(f.id, 'hex') || '/' || b.kind || '-'
                            || encode(b.blob_id, 'hex')
                     FROM blobs b JOIN files f ON f.id = b.file_id WHERE f.owner_id = $1
                     UNION ALL
                     SELECT 'albums/' || encode(id, 'hex') || '/album.json'
                     FROM albums WHERE owner_id = $1
                     UNION ALL
                     SELECT 'albums/' || encode(a.id, 'hex') || '/entries/'
                            || encode(e.file_id, 'hex') || '.json'
                     FROM album_entries e JOIN albums a ON a.id = e.album_id
                     WHERE a.owner_id = $1
                     UNION ALL
                     SELECT 'albums/' || encode(a.id, 'hex') || '/records/'
                            || encode(r.id, 'hex') || '.json'
                     FROM records r JOIN albums a ON a.id = r.album_id
                     WHERE a.owner_id = $1 AND r.sealed IS NOT NULL
                     UNION ALL
                     SELECT 'records/' || encode(id, 'hex') || '.json'
                     FROM records WHERE account_id = $1 AND sealed IS NOT NULL
                 ) AS t",
            )
            .bind(id)
            .fetch_all(&app.db)
            .await?
        }
        Err(_) => Vec::new(),
    };
    let mut missing: HashSet<String> = known.into_iter().collect();
    let mut unknown = Vec::new();
    let mut objects = app.store.list(&format!("accounts/{owner}"));
    while let Some(object) = objects.try_next().await? {
        let path = object.location.to_string();
        if !missing.remove(&path) && object.last_modified.timestamp_millis() < now - LEFTOVERS {
            unknown.push((path, object.size));
        }
    }
    Ok(Comparison { missing, unknown })
}

/// Uploads that no longer have a row, apart those that were never finished.
pub async fn old_uploads(app: &App, now: i64) -> Result<(Vec<String>, Files)> {
    let uploads: Vec<(Id, Id)> = sqlx::query_as("SELECT account_id, id FROM uploads")
        .fetch_all(&app.db)
        .await?;
    let uploads: HashSet<String> = uploads
        .into_iter()
        .map(|(account, upload)| store::upload_dir(account, upload))
        .collect();
    let (mut unfinished, mut finished) = (Vec::new(), Vec::new());
    let mut objects = app.store.list("uploads");
    while let Some(object) = objects.try_next().await? {
        let path = object.location.to_string();
        let known = path
            .rsplit_once('/')
            .is_some_and(|(dir, _)| uploads.contains(dir));
        if known || object.last_modified.timestamp_millis() >= now - LEFTOVERS {
            continue;
        }
        if path.ends_with("/data") {
            finished.push((path, object.size));
        } else {
            unfinished.push(path);
        }
    }
    Ok((unfinished, finished))
}

/// What only the storage still has.
pub async fn in_storage(app: &App, now: i64) -> Result<Files> {
    let (_, mut found) = old_uploads(app, now).await?;
    let waiting = mirror::deleted_here(app).await?;
    for owner in app.store.list_dirs("accounts").await? {
        found.extend(compare(app, &owner, now).await?.unknown);
    }
    found.retain(|(path, _)| !waiting.contains(path));
    found.sort_unstable();
    Ok(found)
}

/// Stands for exactly this list. Removing asks for it, so nothing goes that was not shown.
pub fn code(place: &str, files: &Files) -> String {
    let mut text = place.to_owned();
    for (path, size) in files {
        text.push_str(&format!("\n{path} {size}"));
    }
    let mut code = hex::encode(sha256(text));
    code.truncate(10);
    code
}

/// Number of files and bytes by photo, album or upload.
pub fn grouped(files: &Files) -> BTreeMap<String, (usize, u64)> {
    let mut groups: BTreeMap<String, (usize, u64)> = BTreeMap::new();
    for (path, size) in files {
        let name: Vec<&str> = path.split('/').take(4).collect();
        let group = groups.entry(name.join("/")).or_default();
        group.0 += 1;
        group.1 += size;
    }
    groups
}

/// Returns how many files are gone. The others are in use by now.
pub async fn remove(app: &App, files: &Files) -> Result<usize> {
    let mut removed = 0;
    for (path, _) in files {
        let gone = match path.strip_prefix("uploads/") {
            Some(rest) => {
                let upload = rest
                    .split('/')
                    .nth(1)
                    .and_then(|upload| upload.parse::<Id>().ok());
                let known: bool =
                    sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM uploads WHERE id = $1)")
                        .bind(upload)
                        .fetch_one(&app.db)
                        .await?;
                if !known {
                    app.store.delete(path).await?;
                }
                !known
            }
            None if path.starts_with("accounts/") => {
                repair::delete_if_unknown(app, path, true).await?
            }
            None => return Err(Error::internal(format!("{path} is not mine"))),
        };
        removed += usize::from(gone);
    }
    app.store.prune("uploads").await?;
    app.store.prune("accounts").await?;
    Ok(removed)
}
