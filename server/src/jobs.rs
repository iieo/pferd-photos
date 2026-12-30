use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

use crate::{
    auth::SESSION_IDLE,
    error::{Error, Result},
    mirror, orphans, recover, repair,
    routes::{files::delete_files, trusted},
    state::App,
    store,
    types::{DAY, HOUR, Id, MINUTE, now},
};

const TRASH: i64 = 30 * DAY;
const UPLOADS: i64 = 7 * DAY;
/// Guests use the space of someone else, so they lose it sooner.
const GUEST_UPLOADS: i64 = 2 * HOUR;
/// Expired links stay visible for a while, so their owner can extend them.
const EXPIRED_LINKS: i64 = 30 * DAY;

pub async fn run(app: App) {
    // Before the other jobs, which compare storage and database. Requests do not have to wait:
    // a repair takes the same locks as they do.
    report("repair", repair::run_pending(&app, 0).await);
    report("repair", repair::remove_replaced(&app).await);
    let repairs = app.clone();
    tokio::spawn(async move {
        let mut minutes = tokio::time::interval(Duration::from_secs(60));
        loop {
            minutes.tick().await;
            report("repair", repair::run_pending(&repairs, MINUTE).await);
            report("repair", repair::remove_replaced(&repairs).await);
        }
    });
    let mut hours = tokio::time::interval(Duration::from_secs(3600));
    let mut hour = 0_u64;
    loop {
        hours.tick().await;
        report("clean-up", clean_up(&app, now()).await);
        if hour % 24 == 1 {
            report("storage clean-up", sweep(&app, now()).await);
        }
        report(
            "delayed deletions",
            mirror::expire(&app, app.config.mirror_delete_after).await,
        );
        if let Some(mirror) = &app.mirror {
            match mirror::run(&app, mirror, app.config.mirror_delete_after).await {
                Ok(done) if done.failed + done.lost > 0 => {
                    tracing::error!(?done, "the second copy is not complete");
                }
                Ok(done) if done.unclear > 0 => {
                    tracing::error!(
                        ?done,
                        "the second copy has files that are missing here although nobody deleted \
                         them, or it belongs to another database. Nothing there is deleted until \
                         you decide. `server orphans` lists them"
                    );
                }
                Ok(done) => tracing::info!(?done, "second copy updated"),
                Err(Error::Conflict(reason, _)) => tracing::info!(reason, "second copy skipped"),
                Err(error) => tracing::error!(%error, "the second copy is not up to date"),
            }
        }
        hour += 1;
    }
}

fn report(job: &str, result: Result<()>) {
    if let Err(error) = result {
        tracing::error!(job, %error, "a background job failed, it runs again later");
    }
}

pub async fn clean_up(app: &App, now: i64) -> Result<()> {
    app.limits.clean_up();
    empty_trash(app, now).await?;

    let uploads: Vec<(Id, Id)> = sqlx::query_as(
        "DELETE FROM uploads WHERE inbox_id IS NULL
             AND active_at < CASE WHEN link_id IS NULL THEN $1 ELSE $2 END
         RETURNING account_id, id",
    )
    .bind(now - UPLOADS)
    .bind(now - GUEST_UPLOADS)
    .fetch_all(&app.db)
    .await?;
    for (account, upload) in uploads {
        app.store
            .delete_dir(&store::upload_dir(account, upload))
            .await?;
    }
    for (query, before) in [
        (
            "DELETE FROM sessions WHERE last_used_at < $1",
            now - SESSION_IDLE,
        ),
        (
            "DELETE FROM known_networks WHERE last_used_at < $1",
            now - SESSION_IDLE,
        ),
        ("DELETE FROM challenges WHERE expires_at < $1", now),
        ("DELETE FROM email_codes WHERE expires_at < $1", now),
        ("DELETE FROM invites WHERE expires_at < $1", now),
        ("DELETE FROM link_sessions WHERE expires_at < $1", now),
        ("DELETE FROM tv_sessions WHERE expires_at < $1", now),
        (
            "DELETE FROM links WHERE expires_at < $1",
            now - EXPIRED_LINKS,
        ),
    ] {
        sqlx::query(query).bind(before).execute(&app.db).await?;
    }
    remind_owners(app, now).await
}

async fn empty_trash(app: &App, now: i64) -> Result<()> {
    let old: Vec<(Id, Id)> =
        sqlx::query_as("SELECT owner_id, id FROM files WHERE trashed_at < $1 ORDER BY owner_id")
            .bind(now - TRASH)
            .fetch_all(&app.db)
            .await?;
    let mut by_owner: BTreeMap<Id, Vec<Id>> = BTreeMap::new();
    for (owner, file) in old {
        by_owner.entry(owner).or_default().push(file);
    }
    for (owner, files) in by_owner {
        for files in files.chunks(200) {
            if let Err(error) = delete_files(app, owner, files, Some(now - TRASH)).await {
                tracing::warn!(%error, "part of a trash was not emptied");
            }
        }
    }
    Ok(())
}

/// The owner hears about a request once more before the waiting period ends.
async fn remind_owners(app: &App, now: i64) -> Result<()> {
    let owners: Vec<Option<String>> = sqlx::query_scalar(
        "UPDATE trusted_contacts t SET reminded_at = $1 FROM accounts a
         WHERE a.id = t.owner_id AND t.reminded_at IS NULL
           AND t.requested_at + (t.wait_days - 2) * $2 < $1
         RETURNING a.email",
    )
    .bind(now)
    .bind(DAY)
    .fetch_all(&app.db)
    .await?;
    for email in owners.into_iter().flatten() {
        app.mailer
            .send(&email, app.config.name.clone(), trusted::warning(2));
    }
    Ok(())
}

/// Compares storage with the database, writes missing descriptions again and names what is
/// left over or lost. Deletes only uploads that were never finished: the database itself may
/// be what is incomplete.
pub async fn sweep(app: &App, now: i64) -> Result<()> {
    if recover::storage_is_missing(app).await? {
        return Err(Error::internal("the storage is empty, nothing is checked"));
    }
    let (unfinished, finished) = orphans::old_uploads(app, now).await?;
    if !unfinished.is_empty() {
        tracing::info!(count = unfinished.len(), "removing unfinished uploads");
        app.store.delete_all(&unfinished).await?;
    }
    let waiting = mirror::deleted_here(app).await?;
    let mut accounts: BTreeSet<String> = sqlx::query_scalar::<_, Id>("SELECT id FROM accounts")
        .fetch_all(&app.db)
        .await?
        .into_iter()
        .map(|id| id.to_string())
        .collect();
    accounts.extend(app.store.list_dirs("accounts").await?);
    let mut unknown = finished;
    for account in accounts {
        let found = orphans::compare(app, &account, now).await?;
        unknown.extend(found.unknown);
        let mut incomplete = BTreeSet::new();
        for path in found.missing {
            if ["/account.json", "/file.json", "/album.json"]
                .iter()
                .any(|name| path.ends_with(name))
            {
                incomplete.extend(repair::target_of(&path));
            } else if repair::is_known(app, &path).await? {
                tracing::error!(path, "missing in the storage, restore it from a copy");
            }
        }
        for target in incomplete {
            if let Err(error) = repair::check_carefully(app, target).await {
                tracing::warn!(%error, "left as it is because it cannot be checked");
            }
        }
    }
    unknown.retain(|(path, _)| !waiting.contains(path));
    if !unknown.is_empty() {
        tracing::error!(
            files = unknown.len(),
            bytes = unknown.iter().map(|(_, size)| size).sum::<u64>(),
            "the storage has files that the database does not know. They stay. If the database \
             was lost, they may be photos of someone. `server orphans` lists them"
        );
    }
    app.store.prune("uploads").await?;
    app.store.prune("accounts").await
}
