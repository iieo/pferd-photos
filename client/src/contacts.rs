use photo_core::{PublicIdentity, Unlocked};
use reqwest::Method;
use rusqlite::OptionalExtension;
use serde_json::json;

use crate::{
    ClientError, Result, Session,
    albums::{Joining, MAX_ROUNDS, trust},
    db,
    encoding::{Bytes, Id, now_ms},
    model,
    pins::{self, CHANGED, pin},
    roster::Roster,
    sync::start_again,
    types::{ClaimedAccount, Contact, Television, Trust, TrustedAccount},
    wire,
};

/// The server ends a connection after 12 hours, some time is added for clocks that differ.
const TELEVISION_MS: i64 = 13 * 60 * 60 * 1000;

impl Session {
    /// Finds an account by its exact address. The server limits how often this works.
    pub async fn find_contact(&self, email: &str) -> Result<Contact> {
        let email = email.trim().to_lowercase();
        let person: wire::Person = self
            .http
            .send(Method::POST, "/v1/people/lookup", &json!({"email": email}))
            .await?;
        if person.account_id == self.account {
            return Err(ClientError::input("email"));
        }
        self.db.write(|t| {
            pin(
                t,
                person.account_id,
                Some(&email),
                &person.public_identity.0,
            )
        })?;
        self.contact_by_id(person.account_id)
    }

    /// Everyone this device has shared with or found. For comparing safety codes.
    pub fn contacts(&self) -> Result<Vec<Contact>> {
        self.db
            .read(|c| db::ids(c, "SELECT account_id FROM people ORDER BY email", []))?
            .into_iter()
            .map(|id| self.contact_by_id(id))
            .collect()
    }

    pub fn contact(&self, account_id: &str) -> Result<Contact> {
        self.contact_by_id(Id::parse(account_id)?)
    }

    fn contact_by_id(&self, id: Id) -> Result<Contact> {
        self.db.read(|c| self.contact_in(c, id))
    }

    /// If the identity has changed, the code belongs to the new one, so that both people
    /// can compare it before it is accepted.
    fn contact_in(&self, c: &rusqlite::Connection, id: Id) -> Result<Contact> {
        let row: Option<(String, Vec<u8>, bool, bool)> = c
            .prepare_cached(&format!(
                "SELECT coalesce(changed_email, email), coalesce(changed_to, identity), verified,
                        {CHANGED} FROM people p WHERE account_id = ?",
            ))?
            .query_row([id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .optional()?;
        let (email, identity, verified, changed) = row.ok_or(ClientError::NotFound)?;
        let identity = PublicIdentity::from_bytes(&identity)?;
        Ok(Contact {
            account_id: id.to_string(),
            email,
            safety_code: self.unlocked.identity().public().safety_code(&identity),
            trust: trust(verified, changed),
        })
    }

    /// Call it only after both people have compared the code. `safety_code` is the one that
    /// was on the screen: if the server has changed the identity since, this fails.
    pub fn verify_contact(&self, account_id: &str, safety_code: &str) -> Result<()> {
        self.accept(account_id, safety_code, true)
    }

    /// Accepts a changed identity without comparing, for example after the person has
    /// created a new account.
    pub fn accept_contact(&self, account_id: &str, safety_code: &str) -> Result<()> {
        self.accept(account_id, safety_code, false)
    }

    fn accept(&self, account_id: &str, safety_code: &str, verified: bool) -> Result<()> {
        let id = Id::parse(account_id)?;
        self.db.write(|t| {
            let contact = self.contact_in(t, id)?;
            if contact.safety_code != safety_code {
                return Err(ClientError::IdentityChanged {
                    account_id: id.to_string(),
                });
            }
            pins::accept(t, id, verified)?;
            self.save_contacts(t)?;
            if contact.trust == Trust::Changed {
                // Albums of this person were refused in the meantime and are needed again.
                start_again(t)?;
            }
            Ok(())
        })
    }

    /// Ends the request of the trusted contact. `AlreadyClaimed` if they have the recovery key
    /// already, then only a new one helps.
    pub async fn reject_trusted_contact(&self) -> Result<()> {
        self.http
            .call(Method::POST, "/v1/trusted-contact/reject")
            .await
    }

    /// Accounts that have named this one.
    pub async fn trusted_accounts(&self) -> Result<Vec<TrustedAccount>> {
        let answer: wire::TrustedFor = self.http.get("/v1/trusted-for").await?;
        self.db.write(|t| {
            for owner in &answer.accounts {
                pin(
                    t,
                    owner.account_id,
                    Some(&owner.email),
                    &owner.public_identity.0,
                )?;
            }
            Ok(())
        })?;
        Ok(answer
            .accounts
            .into_iter()
            .map(|owner| TrustedAccount {
                account_id: owner.account_id.to_string(),
                email: model::clean(&owner.email, 254),
                wait_days: owner.wait_days,
                requested_at: owner.requested_at,
                available_at: owner.available_at,
            })
            .collect())
    }

    pub async fn request_trusted_access(&self, account_id: &str) -> Result<()> {
        let id = Id::parse(account_id)?;
        self.http
            .call(Method::POST, &format!("/v1/trusted-for/{id}/request"))
            .await
    }

    /// This account no longer wants to be the trusted contact of someone.
    pub async fn resign_trusted_access(&self, account_id: &str) -> Result<()> {
        let id = Id::parse(account_id)?;
        self.http
            .call(Method::DELETE, &format!("/v1/trusted-for/{id}"))
            .await
    }

    /// After the waiting period. The words are passed on to the owner, or used with
    /// `Connection::recover` to set a new password.
    pub async fn claim_trusted_access(&self, account_id: &str) -> Result<ClaimedAccount> {
        let id = Id::parse(account_id)?;
        let claimed: wire::Claimed = self
            .http
            .request_json(Method::POST, &format!("/v1/trusted-for/{id}/claim"))
            .await?;
        let storage: photo_core::StorageRecord = claimed.storage_record.try_into()?;
        let (identity, changed) = self.db.read(|c| pins::pinned(c, id))?;
        if changed || storage.account_id.0 != id.0 || storage.public_identity != identity {
            return Err(ClientError::IdentityChanged {
                account_id: id.to_string(),
            });
        }
        let recovery = self.unlocked.identity().open_recovery_key(
            &identity,
            &storage.account_id,
            &claimed.shared_recovery_key.0,
        )?;
        Unlocked::with_recovery_key(&storage, &recovery)?;
        Ok(ClaimedAccount {
            account_id: id.to_string(),
            email: self.contact_by_id(id)?.email,
            recovery_words: recovery.to_words()?.to_string(),
        })
    }

    /// Reads the code from the television's screen or QR code (`https://…/tv#code.number`).
    /// With the QR code the number is compared here, otherwise the person has to do it.
    pub async fn find_television(&self, input: &str) -> Result<Television> {
        let text = input.trim();
        let (code, number) = match text.split_once("/tv#") {
            Some((server, rest)) => {
                if server != self.http.server().as_str() {
                    return Err(ClientError::input("code"));
                }
                rest.split_once('.')
                    .map(|(code, number)| (code, Some(number)))
                    .ok_or_else(|| ClientError::input("code"))?
            }
            None => (text, None),
        };
        let code: String = code
            .chars()
            .filter(|c| !matches!(c, ' ' | '-'))
            .collect::<String>()
            .to_uppercase();
        let identity = self.television_identity(&code).await?;
        let safety_code = identity.tv_code();
        if number.is_some_and(|number| number != safety_code.replace(' ', "")) {
            return Err(ClientError::TvCodeMismatch);
        }
        Ok(Television { code, safety_code })
    }

    async fn television_identity(&self, code: &str) -> Result<PublicIdentity> {
        if code.is_empty() || code.len() > 32 || !code.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Err(ClientError::input("code"));
        }
        let television: wire::Television = self.http.get(&format!("/v1/tv/{code}")).await?;
        PublicIdentity::from_bytes(&television.public_key.0)
            .map_err(|_| ClientError::invalid("public_key"))
    }

    /// Only own albums. The television can show this album for up to 12 hours. Each one gets a
    /// new album key, so another television with the same album has to be connected again.
    pub async fn show_on_television(&self, television: &Television, album_id: &str) -> Result<()> {
        let id = Id::parse(album_id)?;
        let identity = self.television_identity(&television.code).await?;
        if identity.tv_code() != television.safety_code {
            return Err(ClientError::TvCodeMismatch);
        }
        let _guard = self.sync_lock.lock().await;
        let television_id = self.derived_id("television", &[television.code.as_bytes()])?;
        let joining = Joining::Television(television_id, now_ms() + TELEVISION_MS);
        self.renew_for(id, &joining, false).await?;
        for _ in 0..MAX_ROUNDS {
            let state = self.ready_album(id)?;
            let is_noted = |roster: &Roster| roster.televisions.contains_key(&television_id);
            if !state.roster.as_ref().is_some_and(is_noted) {
                break;
            }
            let sealed = identity.seal_tv_key(id.bytes(), &state.key)?;
            let body = json!({
                "album_id": id,
                "key_revision": state.key_revision,
                "sealed_album_key": Bytes::<4096>(sealed),
            });
            let path = format!("/v1/tv/{}", television.code);
            match self.http.send_only(Method::PUT, &path, &body).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                other => return other,
            }
        }
        Err(ClientError::Conflict)
    }

    pub async fn stop_television(&self, television: &Television) -> Result<()> {
        let code = crate::account::segment(&television.code)?;
        let path = format!("/v1/tv/{code}");
        match self.http.call(Method::DELETE, &path).await {
            // It has ended by itself or in an earlier attempt.
            Err(ClientError::NotFound) => {}
            other => other?,
        }
        // Whoever still has the key must not see anything new.
        let id = self.derived_id("television", &[television.code.as_bytes()])?;
        let _guard = self.sync_lock.lock().await;
        for album in self.albums_on_television(id)? {
            self.change_album(album, |_, roster| {
                roster.televisions.remove(&id);
                roster.renew = true;
                Ok(())
            })
            .await?;
            self.renew_key_if_needed(album).await?;
        }
        Ok(())
    }

    fn albums_on_television(&self, television: Id) -> Result<Vec<Id>> {
        let rosters: Vec<(Id, String)> = self.db.read(|c| {
            let mut statement =
                c.prepare_cached("SELECT id, roster FROM albums WHERE roster IS NOT NULL")?;
            let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        let mut found = Vec::new();
        for (album, roster) in rosters {
            if Roster::parse(&roster)?
                .televisions
                .contains_key(&television)
            {
                found.push(album);
            }
        }
        Ok(found)
    }
}
