use std::time::Duration;

use axum::{Json as Reply, extract::State};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    auth::Session,
    error::Result,
    state::App,
    sync,
    types::{MAX_LIST, Query},
};

const LONGEST_WAIT: Duration = Duration::from_secs(30);

#[derive(Deserialize)]
pub struct After {
    after: Option<String>,
    limit: Option<i64>,
}

impl After {
    fn limit(&self) -> i64 {
        let max = i64::try_from(MAX_LIST).unwrap_or(i64::MAX);
        self.limit.unwrap_or(max).clamp(1, max)
    }
}

fn reply(page: sync::Page) -> Reply<Value> {
    Reply(json!({
        "changes": page.changes,
        "cursor": page.cursor,
        "more": page.more,
        "reset": page.reset,
    }))
}

pub async fn list(
    State(app): State<App>,
    session: Session,
    Query(query): Query<After>,
) -> Result<Reply<Value>> {
    let page = sync::page(
        &app,
        session.account_id,
        query.after.as_deref(),
        query.limit(),
    )
    .await?;
    Ok(reply(page))
}

/// Same answer as `list`, but waits up to 30 seconds if there is nothing yet.
pub async fn wait(
    State(app): State<App>,
    session: Session,
    Query(query): Query<After>,
) -> Result<Reply<Value>> {
    let _slot = app.wait_slots.take(session.account_id)?;
    let end = tokio::time::Instant::now() + LONGEST_WAIT;
    loop {
        let page = sync::page(
            &app,
            session.account_id,
            query.after.as_deref(),
            query.limit(),
        )
        .await?;
        if !page.changes.is_empty() || page.reset || tokio::time::Instant::now() >= end {
            return Ok(reply(page));
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}
