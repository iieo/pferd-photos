use axum::{Json as Reply, extract::State};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    auth::Session,
    error::{Error, Result},
    mirror,
    repair::Target,
    state::App,
    store::{self, RecordFile},
    sync::{Object, Role, Write, album_accounts, view},
    types::{Id, Json, Path, SealedRecord, check_list, check_unique},
};

#[derive(Deserialize)]
pub struct NewRecord {
    id: Id,
    /// The revision this change is based on, 0 for a new record.
    revision: i64,
    sealed: Option<SealedRecord>,
    #[serde(default)]
    deleted: bool,
}

#[derive(Deserialize)]
pub struct Records {
    records: Vec<NewRecord>,
}

pub async fn private(
    State(app): State<App>,
    session: Session,
    Json(body): Json<Records>,
) -> Result<Reply<Value>> {
    write_records(&app, session.account_id, None, body.records).await
}

pub async fn in_album(
    State(app): State<App>,
    session: Session,
    Path(album): Path<Id>,
    Json(body): Json<Records>,
) -> Result<Reply<Value>> {
    write_records(&app, session.account_id, Some(album), body.records).await
}

/// What one person may write into the album of someone else, whose quota it uses up. Deleted
/// records keep a row and count towards the number.
const MAX_FOREIGN_BYTES: i64 = 4 << 20;
const MAX_FOREIGN_RECORDS: i64 = 20_000;

async fn check_share(write: &mut Write, album: Id, author: Id) -> Result<()> {
    let (records, bytes): (i64, i64) = sqlx::query_as(
        "SELECT count(*), COALESCE(sum(octet_length(sealed)), 0)::bigint FROM records
         WHERE album_id = $1 AND author_id = $2",
    )
    .bind(album)
    .bind(author)
    .fetch_one(&mut *write.tx)
    .await?;
    if records > MAX_FOREIGN_RECORDS || bytes > MAX_FOREIGN_BYTES {
        return Err(Error::Quota);
    }
    Ok(())
}

async fn write_records(
    app: &App,
    account: Id,
    album: Option<Id>,
    mut records: Vec<NewRecord>,
) -> Result<Reply<Value>> {
    check_list(records.len())?;
    check_unique(records.iter().map(|record| record.id))?;
    if records
        .iter()
        .any(|record| record.deleted == record.sealed.is_some() || record.revision < 0)
    {
        return Err(Error::invalid("a record needs either sealed or deleted"));
    }
    let order: Vec<Id> = records.iter().map(|record| record.id).collect();
    records.sort_unstable_by_key(|record| record.id);

    let mut write = Write::begin(&app.db).await?;
    let (container, payer, role, viewers) = match album {
        None => (account, account, Role::Owner, vec![account]),
        Some(album) => {
            let (row, role) = write.lock_album(album, account).await?;
            let viewers = album_accounts(&mut write.tx, album).await?;
            (album, row.owner_id, role, viewers)
        }
    };
    let object = |record| {
        album.map_or(Object::Record(record), |album| Object::AlbumRecord {
            album,
            record,
        })
    };
    let mut results: Vec<(Id, Value)> = Vec::with_capacity(records.len());
    let mut files = Vec::new();
    let mut gone = Vec::new();
    let mut gone_ids = Vec::new();
    for record in records {
        // Makes sure there is a row to lock, also for two devices creating the same record.
        sqlx::query(
            "INSERT INTO records (container_id, id, account_id, album_id, author_id, revision)
             VALUES ($1, $2, $3, $4, $5, 0) ON CONFLICT DO NOTHING",
        )
        .bind(container)
        .bind(record.id)
        .bind(album.is_none().then_some(account))
        .bind(album)
        .bind(account)
        .execute(&mut *write.tx)
        .await?;
        let (author, revision, sealed): (Id, i64, Option<SealedRecord>) = sqlx::query_as(
            "SELECT author_id, revision, sealed FROM records
             WHERE container_id = $1 AND id = $2 FOR UPDATE",
        )
        .bind(container)
        .bind(record.id)
        .fetch_one(&mut *write.tx)
        .await?;
        if author != account && !(record.deleted && role == Role::Owner) {
            return Err(Error::Forbidden);
        }
        let exists = sealed.is_some();
        if (sealed == record.sealed && revision == record.revision + 1)
            || (record.deleted && !exists)
        {
            results.push((record.id, json!({"id": record.id, "revision": revision})));
            continue;
        }
        if revision != record.revision {
            let current = view(&mut write.tx, account, &[object(record.id)])
                .await?
                .pop();
            results.push((
                record.id,
                json!({"id": record.id, "conflict": true, "current": current}),
            ));
            continue;
        }
        let revision = revision + 1;
        sqlx::query(
            "UPDATE records SET revision = $3, sealed = $4 WHERE container_id = $1 AND id = $2",
        )
        .bind(container)
        .bind(record.id)
        .bind(revision)
        .bind(&record.sealed)
        .execute(&mut *write.tx)
        .await?;
        let path = album.map_or_else(
            || store::record_path(account, record.id),
            |album| store::album_record_path(payer, album, record.id),
        );
        let size = |sealed: &Option<SealedRecord>| {
            sealed
                .as_ref()
                .and_then(|sealed| i64::try_from(sealed.0.len()).ok())
                .unwrap_or_default()
        };
        write.charge(payer, size(&record.sealed) - size(&sealed));
        match record.sealed {
            Some(sealed) => files.push((
                path,
                RecordFile {
                    v: 1,
                    id: record.id,
                    author_id: author,
                    revision,
                    sealed,
                },
            )),
            None => {
                gone.push(path);
                gone_ids.push(record.id);
            }
        }
        for viewer in &viewers {
            write.touch(*viewer, object(record.id));
        }
        results.push((record.id, json!({"id": record.id, "revision": revision})));
    }
    // Placeholders of records that were not created after all.
    sqlx::query("DELETE FROM records WHERE container_id = $1 AND id = ANY($2) AND revision = 0")
        .bind(container)
        .bind(&order)
        .execute(&mut *write.tx)
        .await?;
    if let Some(album) = album
        && payer != account
        && !files.is_empty()
    {
        check_share(&mut write, album, account).await?;
    }
    let targets: Vec<Target> = match album {
        Some(album) => vec![Target::Album {
            owner: payer,
            album,
        }],
        None => files
            .iter()
            .map(|(_, file)| file.id)
            .chain(gone_ids)
            .map(|record| Target::Record {
                owner: account,
                record,
            })
            .collect(),
    };
    if !files.is_empty() || !gone.is_empty() {
        write.prepare(app, targets).await?;
    }
    app.store.put_all(&files).await?;
    mirror::delete(app, &gone).await?;
    write.commit().await?;
    results.sort_unstable_by_key(|(id, _)| order.iter().position(|other| other == id));
    let results: Vec<Value> = results.into_iter().map(|(_, result)| result).collect();
    Ok(Reply(json!({"results": results})))
}
