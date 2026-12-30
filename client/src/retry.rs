//! When a request of an upload is sent again, and for how long uploads pause.

use std::time::Duration;

use rusqlite::params;
use tokio::sync::watch;

use crate::{
    ClientError, Result, Session, db,
    encoding::{Id, now_ms},
};

const MAX_ATTEMPTS: u32 = 4;
/// Nothing else happens while one request waits, so only short times are waited for in place.
const LONGEST_WAIT_SECS: u64 = 30;
/// The server never asks for more. Also protects against a clock that was set back.
const LONGEST_PAUSE_MS: i64 = 60 * 60 * 1000;
const PAUSED_UNTIL: &str = "uploads_paused_until";

/// What may happen if a request arrives twice.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Repeat {
    /// Nothing: the server recognises it.
    Safe,
    /// It would count twice, so only when the server has certainly not carried it out.
    OnlyIfRefused,
}

/// Stops an upload run between two parts and while it waits.
#[derive(Default)]
pub(crate) struct Stop(watch::Sender<bool>);

impl Stop {
    pub fn set(&self, stopped: bool) {
        self.0.send_replace(stopped);
    }

    pub fn is_set(&self) -> bool {
        *self.0.borrow()
    }

    pub async fn stopped(&self) {
        // Fails only without a sender, and that is in here.
        let _ = self.0.subscribe().wait_for(|stopped| *stopped).await;
    }

    /// Returns `false` if it was stopped in the meantime.
    pub async fn wait(&self, time: Duration) -> bool {
        let mut stopped = self.0.subscribe();
        tokio::time::timeout(time, stopped.wait_for(|stopped| *stopped))
            .await
            .is_err()
    }
}

impl ClientError {
    /// Not a problem of one file: the account or the address has to wait.
    pub(crate) const fn is_for_everything(&self) -> bool {
        matches!(self, Self::RateLimited { retry_after_secs, is_only_this: false } if *retry_after_secs > LONGEST_WAIT_SECS)
    }
}

/// Between 0 and `below`.
fn random(below: u64) -> u64 {
    let mut bytes = [0; 4];
    // Without randomness the time is only less spread out.
    let _ = getrandom::fill(&mut bytes);
    u64::from(u32::from_le_bytes(bytes)) % below.max(1)
}

/// `None` if another attempt makes no sense or may do harm.
fn wait_before_next(error: &ClientError, attempt: u32, repeat: Repeat) -> Option<Duration> {
    if attempt + 1 >= MAX_ATTEMPTS || error.is_for_everything() {
        return None;
    }
    let millis = match error {
        ClientError::RateLimited {
            retry_after_secs, ..
        } if *retry_after_secs > LONGEST_WAIT_SECS => return None,
        ClientError::RateLimited {
            retry_after_secs, ..
        } => retry_after_secs * 1000 + random(1000),
        _ if error.is_temporary() && (repeat == Repeat::Safe || error.is_offline()) => {
            let step = 1000_u64 << attempt;
            step / 2 + random(step)
        }
        _ => return None,
    };
    Some(Duration::from_millis(millis))
}

impl Session {
    /// All requests of an upload go through here.
    pub(crate) async fn repeat<T, F>(
        &self,
        repeat: Repeat,
        request: impl Fn() -> F + Send + Sync,
    ) -> Result<T>
    where
        F: Future<Output = Result<T>> + Send,
    {
        let mut attempt = 0;
        loop {
            let error = match request().await {
                Ok(answer) => return Ok(answer),
                Err(error) => error,
            };
            match wait_before_next(&error, attempt, repeat) {
                Some(time) if self.stop.wait(time).await => attempt += 1,
                _ => return Err(error),
            }
        }
    }

    /// Lets this file wait, longer with every time.
    pub(crate) fn defer_upload(&self, id: Id, error: &ClientError, name: &str) -> Result<()> {
        let at_least = match error {
            ClientError::RateLimited {
                retry_after_secs, ..
            } => i64::try_from(retry_after_secs.saturating_mul(1000)).unwrap_or(LONGEST_PAUSE_MS),
            _ => 0,
        };
        self.db.write(|t| {
            let attempts: u32 = t.query_row(
                "SELECT coalesce(max(attempts), 0) FROM uploads WHERE file_id = ?",
                [id],
                |row| row.get(0),
            )?;
            let step = 24_000_u64 << attempts.min(7);
            let delay = i64::try_from(step + random(step / 2)).unwrap_or(LONGEST_PAUSE_MS);
            t.execute(
                "UPDATE uploads SET state = 'waiting', error = ?2, attempts = attempts + 1,
                     next_at = ?3 WHERE file_id = ?1",
                params![
                    id,
                    name,
                    now_ms() + delay.max(at_least).min(LONGEST_PAUSE_MS)
                ],
            )?;
            Ok(())
        })
    }

    pub(crate) fn pause_uploads(&self, retry_after_secs: u64) -> Result<()> {
        let millis = i64::try_from(retry_after_secs.saturating_mul(1000))
            .unwrap_or(LONGEST_PAUSE_MS)
            .min(LONGEST_PAUSE_MS);
        let until = (now_ms() + millis).to_string();
        self.db.write(|t| db::set_meta(t, PAUSED_UNTIL, &until))
    }

    fn paused_until(&self) -> Result<Option<i64>> {
        let until = self.db.read(|c| db::meta(c, PAUSED_UNTIL))?;
        Ok(until.and_then(|until| until.parse().ok()).filter(is_ahead))
    }

    /// Fails with the remaining time while the server wants no uploads from this account.
    pub(crate) fn check_pause(&self) -> Result<()> {
        match self.paused_until()? {
            Some(until) => Err(ClientError::RateLimited {
                retry_after_secs: u64::try_from((until - now_ms() + 999) / 1000).unwrap_or(1),
                is_only_this: false,
            }),
            None => Ok(()),
        }
    }

    /// Files whose turn it is, oldest first.
    pub(crate) fn due_uploads(&self) -> Result<Vec<Id>> {
        self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT file_id, next_at FROM uploads
                 WHERE state NOT IN ('blocked', 'missing', 'held')
                 ORDER BY created_at, rowid",
            )?;
            let rows = statement
                .query_map([], |row| Ok((row.get(0)?, row.get::<_, Option<i64>>(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            Ok(rows
                .into_iter()
                .filter(|(_, next)| !next.as_ref().is_some_and(is_ahead))
                .map(|(id, _)| id)
                .collect())
        })
    }

    /// When the next call of `run_uploads` makes sense, in milliseconds since 1970: after a
    /// pause the server asked for, or when the first waiting file is due again. `None` means
    /// that there is nothing to wait for.
    pub fn uploads_resume_at(&self) -> Result<Option<i64>> {
        if let Some(until) = self.paused_until()? {
            return Ok(Some(until));
        }
        if !self.due_uploads()?.is_empty() {
            return Ok(None);
        }
        self.db.read(|c| {
            Ok(c.query_row(
                "SELECT min(next_at) FROM uploads
                 WHERE state NOT IN ('blocked', 'missing', 'held')",
                [],
                |row| row.get(0),
            )?)
        })
    }
}

fn is_ahead(time: &i64) -> bool {
    let now = now_ms();
    *time > now && *time <= now + LONGEST_PAUSE_MS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeats_only_what_is_harmless_and_not_forever() {
        let limited_by = |retry_after_secs, is_only_this| ClientError::RateLimited {
            retry_after_secs,
            is_only_this,
        };
        let limited = |retry_after_secs| limited_by(retry_after_secs, false);
        assert!(limited(31).is_for_everything() && !limited(5).is_for_everything());
        assert!(!limited_by(300, true).is_for_everything());
        assert_eq!(
            wait_before_next(&limited_by(300, true), 0, Repeat::Safe),
            None
        );
        let network = |detail: &str| ClientError::Network {
            detail: detail.to_owned(),
        };
        let server = |code: &str| ClientError::Server {
            code: code.to_owned(),
        };
        let wait = |error: &ClientError, attempt, repeat| {
            wait_before_next(error, attempt, repeat).map(|time| time.as_millis())
        };
        use Repeat::{OnlyIfRefused, Safe};
        for repeat in [Safe, OnlyIfRefused] {
            assert!((5000..6000).contains(&wait(&limited(5), 0, repeat).unwrap()));
            assert_eq!(wait(&limited(31), 0, repeat), None);
            assert_eq!(wait(&limited(5), 3, repeat), None);
            assert!(wait(&network("connection failed"), 0, repeat).is_some());
            assert_eq!(wait(&ClientError::Conflict, 0, repeat), None);
            assert_eq!(wait(&ClientError::Unauthorized, 0, repeat), None);
        }
        for error in [network("connection interrupted"), server("unavailable")] {
            assert_eq!(wait(&error, 0, OnlyIfRefused), None);
            assert!((500..1500).contains(&wait(&error, 0, Safe).unwrap()));
            assert!((2000..6000).contains(&wait(&error, 2, Safe).unwrap()));
        }
        assert_eq!(wait(&server("quota"), 0, Safe), None);
    }

    #[tokio::test]
    async fn stopping_ends_a_wait() {
        let stop = Stop::default();
        assert!(stop.wait(Duration::from_millis(5)).await);
        let start = std::time::Instant::now();
        let (went_on, ()) = tokio::join!(stop.wait(Duration::from_secs(60)), async {
            tokio::time::sleep(Duration::from_millis(20)).await;
            stop.set(true);
        });
        assert!(!went_on && start.elapsed() < Duration::from_secs(10));
        assert!(!stop.wait(Duration::from_secs(60)).await);
    }
}
