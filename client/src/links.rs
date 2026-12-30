use photo_core::{Context, KdfParams, Key, Length, LinkKeys, LinkSecret, Purpose};
use reqwest::Method;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Map, Value};
use zeroize::Zeroizing;

use crate::{
    ClientError, Result, Session,
    albums::{AlbumState, Joining, MAX_ROUNDS},
    db,
    encoding::{Bytes, Id, SealedKey, from_base64, now_ms, to_base64},
    http::MAX_CHANGES,
    media::{MediaReader, Source},
    model::{self, Document, FileMeta},
    session::seal_entry,
    sync::PRIVATE,
    types::{AlbumRole, FileKind, InboxFile, MediaKind, NewLink, SharedLink},
    wire::{self, Kind},
};

struct OpenedLink {
    label: String,
    secret: LinkSecret,
    password: Option<Zeroizing<String>>,
    album: Id,
    settings: LinkSettings,
}

/// What the server only stores. The sealed copy counts.
#[derive(Clone, Copy, PartialEq, Eq)]
struct LinkSettings {
    expires_at: Option<i64>,
    allow_upload: bool,
    upload_limit: Option<u32>,
}

impl OpenedLink {
    fn matches(&self, info: &wire::LinkInfo) -> bool {
        self.album == info.album_id
            && self.settings.expires_at == info.expires_at
            && self.settings.allow_upload == info.allow_upload
            && self.settings.upload_limit == info.upload_limit
    }
}

const MAX_INBOX_PAGES: u32 = 1000;
/// A withdrawal by another device is taken over after this time if it was not finished.
const TAKE_OVER_MS: i64 = 10 * 60 * 1000;

/// Notes albums with links, and a withdrawn link for good, whatever happens to the record
/// later.
pub(crate) fn adopt(t: &Connection, record: &Value) -> Result<()> {
    let id = |field: &str| record.get(field)?.as_str()?.parse::<Id>().ok();
    let flag = |field: &str| record.get(field).and_then(Value::as_bool) == Some(true);
    let (Some(link), Some(album)) = (id("link_id"), id("album_id")) else {
        return Ok(());
    };
    if !flag("revoked") {
        // Whether the link has the current key only the device knows that made it.
        t.prepare_cached("INSERT OR IGNORE INTO album_links (album_id, stale) VALUES (?, 1)")?
            .execute([album])?;
    } else {
        let at = record
            .get("revoked_at")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        t.prepare_cached(
            "INSERT INTO revoked_links (link_id, album_id, at, is_mine, is_done)
             VALUES (?1, ?2, ?3, 0, ?4)
             ON CONFLICT (link_id) DO UPDATE SET is_done = is_done OR ?4",
        )?
        .execute(params![link, album, at, flag("done")])?;
    }
    Ok(())
}

fn is_revoked(c: &Connection, link: Id) -> Result<bool> {
    Ok(
        c.prepare_cached("SELECT 1 FROM revoked_links WHERE link_id = ?")?
            .exists([link])?,
    )
}

impl Session {
    /// Creates a link for an own album. Everything a visitor needs is in its address and,
    /// if set, in the password. For `leave_out_unsafe` see `invite`.
    pub async fn create_link(
        &self,
        album_id: &str,
        link: NewLink,
        leave_out_unsafe: bool,
    ) -> Result<SharedLink> {
        let album = Id::parse(album_id)?;
        let label = model::check_text("label", &link.label, 200)?;
        let password = link.password.filter(|password| !password.is_empty());
        if password
            .as_ref()
            .is_some_and(|password| password.len() > 500)
        {
            return Err(ClientError::input("password"));
        }
        if link.expires_at.is_some_and(|at| at <= now_ms()) {
            return Err(ClientError::input("expires_at"));
        }
        if self.album_state(album)?.role != AlbumRole::Owner {
            return Err(ClientError::Forbidden);
        }
        let _guard = self.sync_lock.lock().await;
        self.album_state(album)?.check_members(None)?;
        if !leave_out_unsafe {
            self.check_locations(album)?;
        }
        let opened = OpenedLink {
            label,
            secret: LinkSecret::generate()?,
            password: password.map(Zeroizing::new),
            album,
            settings: LinkSettings {
                expires_at: link.expires_at,
                allow_upload: link.allow_upload,
                upload_limit: link.upload_limit,
            },
        };
        let id = Id::random()?;
        // Noted first, so that the link is renewed together with the album key in any case.
        self.db.write(|t| self.note_link(t, id, album, |_| {}))?;
        if let Err(error) = self.publish_link(id, &opened, leave_out_unsafe).await {
            // It may have arrived all the same. The next sync cleans up.
            self.db.write(|t| self.note_revoked(t, id, album))?;
            return Err(error);
        }
        Ok(self.shared_link(
            &wire::LinkInfo {
                id,
                album_id: album,
                sealed_label: SealedKey::default(),
                sealed_secret: SealedKey::default(),
                expires_at: link.expires_at,
                allow_upload: link.allow_upload,
                upload_limit: link.upload_limit,
                views: 0,
                created_at: now_ms(),
            },
            &opened,
        ))
    }

    async fn publish_link(&self, id: Id, link: &OpenedLink, leave_out: bool) -> Result<()> {
        let joining = Joining::Link(id, link.settings.expires_at);
        self.renew_for(link.album, &joining, leave_out).await?;
        for _ in 0..MAX_ROUNDS {
            let state = self.ready_album(link.album)?;
            let is_noted = |roster: &crate::roster::Roster| roster.links.contains_key(&id);
            if !state.roster.as_ref().is_some_and(is_noted) {
                break;
            }
            match self.write_link(id, &state, link).await {
                Err(ClientError::Conflict) => self.refresh().await?,
                other => return other,
            }
        }
        Err(ClientError::Conflict)
    }

    async fn write_link(&self, id: Id, album: &AlbumState, link: &OpenedLink) -> Result<()> {
        let settings = &link.settings;
        let mut secret = Document::new();
        secret.set("secret", to_base64(link.secret.expose()));
        secret.set_or_remove("password", link.password.as_ref().map(|p| p.to_string()));
        secret.set("album_id", link.album.to_string());
        secret.set_or_remove("expires_at", settings.expires_at);
        secret.set("allow_upload", settings.allow_upload);
        secret.set_or_remove("upload_limit", settings.upload_limit);
        let mut label = Document::new();
        label.set("label", link.label.clone());
        let (keys, password) = link_keys(link).await?;
        let body = wire::LinkWrite {
            album_id: album.id,
            key_revision: album.key_revision,
            sealed_label: self.seal_for_link(id, Purpose::LinkLabel, &label)?,
            sealed_secret: self.seal_for_link(id, Purpose::LinkSecret, &secret)?,
            sealed_album_key: Bytes(keys.seal_album_key(id.bytes(), &album.key)?),
            password,
            access_key: Bytes(keys.access.expose().to_vec()),
            expires_at: settings.expires_at,
            allow_upload: settings.allow_upload,
            upload_limit: settings.upload_limit,
        };
        self.http
            .send_only(Method::PUT, &format!("/v1/links/{id}"), &body)
            .await
    }

    fn seal_for_link(&self, id: Id, purpose: Purpose, document: &Document) -> Result<SealedKey> {
        let context = Context::new([self.account.bytes(), id.bytes()]);
        let text = Zeroizing::new(document.text());
        let sealed = photo_core::seal(&self.keys.links, purpose, &context, text.as_bytes())?;
        Bytes::checked(sealed)
    }

    fn open_link(&self, info: &wire::LinkInfo) -> Result<OpenedLink> {
        let context = Context::new([self.account.bytes(), info.id.bytes()]);
        let open = |purpose, sealed: &SealedKey| {
            let plain = photo_core::open(&self.keys.links, purpose, &context, &sealed.0)?;
            Document::parse(&plain)
        };
        let secret = open(Purpose::LinkSecret, &info.sealed_secret)?;
        let label = open(Purpose::LinkLabel, &info.sealed_label)?;
        let bytes = secret
            .str("secret")
            .and_then(from_base64)
            .ok_or_else(|| ClientError::invalid("sealed_secret"))?;
        let field = |name: &str| ClientError::invalid(format!("sealed_secret {name}"));
        Ok(OpenedLink {
            album: secret
                .str("album_id")
                .and_then(|id| id.parse().ok())
                .ok_or_else(|| field("album_id"))?,
            settings: LinkSettings {
                expires_at: secret.int("expires_at"),
                allow_upload: secret
                    .get("allow_upload")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| field("allow_upload"))?,
                upload_limit: secret
                    .int("upload_limit")
                    .map(u32::try_from)
                    .transpose()
                    .map_err(|_| field("upload_limit"))?,
            },
            label: model::clean(label.str("label").unwrap_or_default(), 200),
            secret: LinkSecret::from_slice(&bytes)?,
            password: secret
                .str("password")
                .map(|password| Zeroizing::new(password.to_owned())),
        })
    }

    fn shared_link(&self, info: &wire::LinkInfo, opened: &OpenedLink) -> SharedLink {
        SharedLink {
            id: info.id.to_string(),
            album_id: opened.album.to_string(),
            label: opened.label.clone(),
            url: format!(
                "{}#{}",
                self.http.server().join(&format!("/s/{}", info.id)),
                to_base64(opened.secret.expose())
            ),
            password: opened.password.as_ref().map(|p| p.to_string()),
            expires_at: opened.settings.expires_at,
            allow_upload: opened.settings.allow_upload,
            upload_limit: opened.settings.upload_limit,
            views: info.views,
            created_at: info.created_at,
            is_revoked: false,
            is_tampered: !opened.matches(info),
        }
    }

    /// All links of this account, newest first.
    pub async fn links(&self) -> Result<Vec<SharedLink>> {
        let infos = self.fetch_links().await?;
        let mut links = Vec::with_capacity(infos.len());
        for info in &infos {
            if let Ok(opened) = self.open_link(info) {
                let mut link = self.shared_link(info, &opened);
                link.is_revoked = self.db.read(|c| is_revoked(c, info.id))?;
                links.push(link);
            }
        }
        links.sort_by_key(|link| std::cmp::Reverse(link.created_at));
        Ok(links)
    }

    async fn fetch_links(&self) -> Result<Vec<wire::LinkInfo>> {
        let answer: wire::Links = self.http.get("/v1/links").await?;
        Ok(answer.links)
    }

    /// Withdraws the link and renews the album key, because everyone who had the link knows
    /// it. If the connection breaks the call fails, the next sync carries on and until then
    /// `links` shows the link as revoked.
    pub async fn delete_link(&self, id: &str) -> Result<()> {
        let id = Id::parse(id)?;
        let album = match self.noted_album(id)? {
            Some(album) => album,
            None => {
                let links = self.fetch_links().await?;
                let info = links.iter().find(|info| info.id == id);
                let info = info.ok_or(ClientError::NotFound)?;
                self.open_link(info)
                    .map_or(info.album_id, |opened| opened.album)
            }
        };
        self.db.write(|t| self.note_revoked(t, id, album))?;
        let _guard = self.sync_lock.lock().await;
        self.finish_revocations().await?;
        match self.album_state(album) {
            Ok(_) => self.renew_key_if_needed(album).await,
            // Deleted in the meantime, or never readable here.
            Err(ClientError::NotFound | ClientError::Decrypt) => Ok(()),
            Err(error) => Err(error),
        }
    }

    pub(crate) fn note_revoked(&self, t: &Transaction<'_>, id: Id, album: Id) -> Result<()> {
        self.note_link(t, id, album, |record| {
            record.insert("revoked".to_owned(), true.into());
            record.insert("revoked_at".to_owned(), now_ms().into());
        })?;
        t.execute(
            "UPDATE revoked_links SET is_mine = 1 WHERE link_id = ?",
            [id],
        )?;
        Ok(())
    }

    /// The album this account has made the link for.
    fn noted_album(&self, link: Id) -> Result<Option<Id>> {
        let record = self.derived_id("link", &[link.bytes()])?;
        self.db.read(|c| {
            let json: Option<Option<String>> = c
                .prepare_cached("SELECT json FROM records WHERE album_id = ? AND id = ?")?
                .query_row([PRIVATE, record], |row| row.get(0))
                .optional()?;
            Ok(json.flatten().and_then(|json| {
                let value: Value = serde_json::from_str(&json).ok()?;
                value.get("album_id")?.as_str()?.parse().ok()
            }))
        })
    }

    fn note_link(
        &self,
        t: &Transaction<'_>,
        link: Id,
        album: Id,
        edit: impl FnOnce(&mut Map<String, Value>),
    ) -> Result<()> {
        let id = self.derived_id("link", &[link.bytes()])?;
        self.edit_record(t, PRIVATE, id, "link", |record| {
            record.insert("link_id".to_owned(), link.to_string().into());
            record.insert("album_id".to_owned(), album.to_string().into());
            edit(record);
            Ok(())
        })
    }

    /// The caller holds `sync_lock`.
    pub(crate) async fn finish_revocations(&self) -> Result<()> {
        let open: Vec<(Id, Id)> = self.db.read(|c| {
            let mut statement = c.prepare_cached(
                "SELECT link_id, album_id FROM revoked_links
                 WHERE NOT is_done AND (is_mine OR at < ?)",
            )?;
            let rows = statement.query_map([now_ms() - TAKE_OVER_MS], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        for (link, album) in open {
            let path = format!("/v1/links/{link}");
            match self.http.call(Method::DELETE, &path).await {
                Err(ClientError::NotFound) => {}
                other => other?,
            }
            let flagged = self
                .change_album(album, |_, roster| {
                    roster.links.remove(&link);
                    roster.renew = true;
                    Ok(())
                })
                .await;
            match flagged {
                Err(ClientError::NotFound | ClientError::Decrypt | ClientError::Forbidden) => {}
                // About this album only. It stays open and the next sync tries again.
                Err(
                    ClientError::Conflict
                    | ClientError::NewerVersion
                    | ClientError::AlbumOnHold { .. },
                ) => continue,
                other => other?,
            }
            self.db.write(|t| {
                self.note_link(t, link, album, |record| {
                    record.insert("revoked".to_owned(), true.into());
                    record.insert("done".to_owned(), true.into());
                })
            })?;
        }
        Ok(())
    }

    /// Gives existing links the current album key. Address and password stay the same. Only
    /// for links this account has noted itself, with the album and the rights it has sealed.
    pub(crate) async fn renew_links(&self) -> Result<()> {
        let stale = self
            .db
            .read(|c| db::ids(c, "SELECT album_id FROM album_links WHERE stale", []))?;
        if stale.is_empty() {
            return Ok(());
        }
        let links = self.fetch_links().await?;
        'albums: for album in stale {
            let state = match self.ready_album(album) {
                Err(ClientError::AlbumOnHold { .. }) => continue,
                Err(error @ (ClientError::Database { .. } | ClientError::DatabaseDamaged)) => {
                    return Err(error);
                }
                state => state.ok(),
            };
            let mut has_links = state.is_none();
            if let Some(state) = state {
                has_links = state.roster.as_ref().is_some_and(|r| !r.links.is_empty());
                for info in links.iter().filter(|info| info.album_id == album) {
                    let Ok(opened) = self.open_link(info) else {
                        continue;
                    };
                    let has_expired = opened.settings.expires_at.is_some_and(|at| at <= now_ms());
                    if has_expired || !opened.matches(info) || !self.is_active_link(info.id)? {
                        continue;
                    }
                    has_links = true;
                    match self.write_link(info.id, &state, &opened).await {
                        // One broken link must not hold up everything else.
                        Err(
                            ClientError::NotFound
                            | ClientError::InvalidInput { .. }
                            | ClientError::Decrypt,
                        ) => {}
                        // Another device has just renewed the key.
                        Err(ClientError::Conflict) => continue 'albums,
                        other => other?,
                    }
                }
            }
            self.db.write(|t| {
                let sql = if has_links {
                    "UPDATE album_links SET stale = 0 WHERE album_id = ?"
                } else {
                    "DELETE FROM album_links WHERE album_id = ?"
                };
                t.execute(sql, [album])?;
                Ok(())
            })?;
        }
        Ok(())
    }

    fn is_active_link(&self, link: Id) -> Result<bool> {
        let record = self.derived_id("link", &[link.bytes()])?;
        self.db.read(|c| {
            let is_noted = c
                .prepare_cached(
                    "SELECT 1 FROM records WHERE album_id = ? AND id = ? AND kind = 'link'
                         AND deleted = 0",
                )?
                .exists([PRIVATE, record])?;
            Ok(is_noted && !is_revoked(c, link)?)
        })
    }

    /// Photos from guests that wait for a decision, oldest first.
    pub async fn inbox(&self) -> Result<Vec<InboxFile>> {
        let mut files = Vec::new();
        self.each_inbox_item(|item| {
            files.push(self.inbox_file(&item));
            true
        })
        .await?;
        Ok(files)
    }

    fn inbox_file(&self, item: &wire::InboxItem) -> InboxFile {
        let read = || {
            let (_, document) = self.open_inbox_item(item).ok()?;
            let size = FileMeta::plaintext_len(&document, Kind::Original)?;
            Some((FileMeta::read(&document).ok()?, size))
        };
        let mut file = InboxFile {
            id: item.id.to_string(),
            album_id: item.album_id.to_string(),
            link_id: item.link_id.to_string(),
            name: String::new(),
            kind: FileKind::Photo,
            taken_at: item.created_at,
            width: 0,
            height: 0,
            original_bytes: item.blobs.iter().map(|blob| blob.size).sum(),
            received_at: item.created_at,
            is_unreadable: true,
        };
        if let Some((meta, size)) = read() {
            file = InboxFile {
                name: meta.name,
                kind: meta.kind,
                taken_at: meta.taken_at,
                width: meta.width,
                height: meta.height,
                original_bytes: size,
                is_unreadable: false,
                ..file
            };
        }
        file
    }

    /// Page by page until `next` returns `false`.
    async fn each_inbox_item(
        &self,
        mut next: impl FnMut(wire::InboxItem) -> bool + Send,
    ) -> Result<()> {
        let mut after: Option<String> = None;
        for _ in 0..MAX_INBOX_PAGES {
            let mut request = self.http.request(Method::GET, "/v1/inbox");
            if let Some(after) = &after {
                request = request.query(&[("after", after)]);
            }
            let page: wire::Inbox = self.http.json(request, MAX_CHANGES).await?;
            for item in page.items {
                if !next(item) {
                    return Ok(());
                }
            }
            if page.next.is_none() {
                return Ok(());
            }
            if page.next == after {
                break;
            }
            after = page.next;
        }
        Err(ClientError::invalid("too many pages"))
    }

    async fn inbox_item(&self, id: Id) -> Result<wire::InboxItem> {
        let mut found = None;
        self.each_inbox_item(|item| {
            if item.id == id {
                found = Some(item);
            }
            found.is_none()
        })
        .await?;
        found.ok_or(ClientError::NotFound)
    }

    fn open_inbox_item(&self, item: &wire::InboxItem) -> Result<(Key, Document)> {
        let identity = self.unlocked.identity();
        let key = identity.open_guest_key(item.link_id.bytes(), &item.guest_key.0)?;
        let context = Context::new([b"guest-file", item.link_id.bytes(), item.id.bytes()]);
        let sealed = &item.sealed_metadata.0;
        let plain = photo_core::open(&key, Purpose::Metadata, &context, sealed)?;
        Ok((key, Document::parse(&plain)?))
    }

    pub async fn open_inbox_media(&self, id: &str, kind: MediaKind) -> Result<MediaReader> {
        let item = self.inbox_item(Id::parse(id)?).await?;
        self.inbox_reader(&item, kind.into()).await
    }

    async fn inbox_reader(&self, item: &wire::InboxItem, kind: Kind) -> Result<MediaReader> {
        let (key, document) = self.open_inbox_item(item)?;
        let blob = item
            .blobs
            .iter()
            .find(|blob| blob.kind == kind)
            .ok_or(ClientError::NotFound)?;
        let length = FileMeta::plaintext_len(&document, kind)
            .ok_or_else(|| ClientError::invalid("metadata blobs"))?;
        MediaReader::open(
            &self.http,
            Source {
                path: format!("/v1/inbox/{}/blobs/{}", item.id, kind.name()),
                key: &key,
                kind,
                stored_len: blob.size,
                length: Length::Trusted(length),
                mime: FileMeta::read(&document)?.mime,
            },
        )
        .await
    }

    /// Puts a guest's photo into the library and the album of the link. Reads the whole
    /// original once, to check it and to recognise duplicates. If it could still contain a
    /// location, it only gets into the library. Returns the file's id, which
    /// is that of the existing copy if there is one.
    pub async fn accept_inbox_file(&self, id: &str) -> Result<String> {
        let id = Id::parse(id)?;
        let item = self.inbox_item(id).await?;
        let (key, guest_document) = self.open_inbox_item(&item)?;
        let meta = FileMeta::read(&guest_document)?;
        let reader = self.inbox_reader(&item, Kind::Original).await?;
        let copy = self.partial()?;
        crate::media::write_all(&reader, &copy.0, None).await?;
        let content_key = self.keys.content.clone();
        let (content_id, is_plain) = tokio::task::spawn_blocking(move || {
            crate::upload::check_received(&copy.0, &content_key)
        })
        .await??;
        // A guest's browser has already taken the location out. Whoever changed that page
        // must not get one into an album through it.
        let mut is_location_removed = is_plain;
        for kind in [Kind::Thumbnail, Kind::Preview] {
            if item.blobs.iter().any(|blob| blob.kind == kind) {
                let reader = self.inbox_reader(&item, kind).await?;
                let picture = reader.read(0, reader.size()).await?;
                is_location_removed &= crate::upload::without_location(picture.clone())
                    .is_ok_and(|cleaned| cleaned == picture);
            }
        }
        if item.blobs.iter().any(|blob| blob.kind == Kind::VideoSmall) {
            is_location_removed = false;
        }
        // The server names the album too, but only the own note says where the link leads.
        let target = self
            .noted_album(item.link_id)?
            .filter(|album| *album == item.album_id);
        if let Some(existing) = self.file_with_content(&content_id)? {
            if let Some(album) = target {
                let ids = [existing.to_string()];
                match self.add_to_album(&album.to_string(), &ids, true).await {
                    // The photo is there all the same.
                    Err(ClientError::AlbumFull { .. }) => {}
                    other => other.map(|_| ())?,
                }
            }
            self.reject_inbox_file(&id.to_string()).await?;
            return Ok(existing.to_string());
        }

        // Written anew from checked values, so that nothing else of the guest's data stays.
        let mut document = Document::new();
        document.set("name", meta.name);
        document.set("mime", meta.mime);
        document.set("media", crate::files::media_name(meta.kind));
        document.set("taken_at", meta.taken_at);
        document.set_or_remove("tz_offset_min", meta.tz_offset_min);
        document.set("width", meta.width);
        document.set("height", meta.height);
        document.set_or_remove("duration_ms", meta.duration_ms);
        document.set_or_remove("tiny", meta.tiny.map(|tiny| to_base64(&tiny)));
        if is_location_removed {
            document.set("location_removed", true);
        }
        let sizes: serde_json::Map<String, serde_json::Value> = item
            .blobs
            .iter()
            .filter_map(|blob| {
                let size = FileMeta::plaintext_len(&guest_document, blob.kind)?;
                Some((blob.kind.name().to_owned(), size.into()))
            })
            .collect();
        document.set("blobs", sizes);
        let mut private = Document::new();
        private.set("content_id", to_base64(&content_id));
        document.set("private", self.seal_private(id, &private)?);
        for _ in 0..MAX_ROUNDS {
            let album = match target.filter(|_| is_location_removed) {
                Some(album) => match self.ready_album(album) {
                    Err(ClientError::NotFound | ClientError::AlbumOnHold { .. }) => None,
                    album => Some(album?),
                },
                None => None,
            };
            let entry = album
                .map(|album| {
                    Ok::<_, ClientError>(wire::Entry {
                        album_id: album.id,
                        key_revision: album.key_revision,
                        sealed_file_key: seal_entry(album.id, &album.key, id, &key)?,
                    })
                })
                .transpose()?;
            let is_added = entry.is_some();
            let body = wire::NewFile {
                content_id: Bytes(content_id.to_vec()),
                sealed_key: self.seal_file_key(id, &key)?,
                sealed_metadata: crate::files::seal_file_meta(id, &key, &document)?,
                blobs: Vec::new(),
                album_entries: entry.into_iter().collect(),
            };
            let path = format!("/v1/inbox/{id}/accept");
            match self
                .http
                .send::<wire::SavedFile>(Method::POST, &path, &body)
                .await
            {
                // Either the album has a new key or another device was faster.
                Err(ClientError::Conflict) => {
                    let _guard = self.sync_lock.lock().await;
                    self.refresh().await?;
                    if let Some(existing) = self.file_with_content(&content_id)? {
                        return Ok(existing.to_string());
                    }
                }
                Err(error) => return Err(error),
                Ok(saved) => {
                    self.db.write(|t| {
                        for album in saved.full_albums.iter().filter(|id| target == Some(**id)) {
                            crate::albums::note_full(t, *album)?;
                        }
                        Ok(())
                    })?;
                    if let Some(album) = target.filter(|_| is_location_removed && !is_added) {
                        self.add_later(album, &[id])?;
                    }
                    self.sync().await?;
                    return Ok(id.to_string());
                }
            }
        }
        Err(ClientError::Conflict)
    }

    pub async fn reject_inbox_file(&self, id: &str) -> Result<()> {
        let id = Id::parse(id)?;
        self.http
            .call(Method::DELETE, &format!("/v1/inbox/{id}"))
            .await
    }

    /// Without its original a file does not count, so that it can be saved once more.
    pub(crate) fn file_with_content(&self, content_id: &[u8]) -> Result<Option<Id>> {
        self.db.read(|c| {
            Ok(db::ids(
                c,
                "SELECT id FROM file_data JOIN files USING (id)
                 WHERE content_id = ? AND own AND trashed_at IS NULL
                     AND EXISTS (SELECT 1 FROM blobs WHERE file_id = id AND kind = 'original')",
                params![content_id],
            )?
            .into_iter()
            .next())
        })
    }
}

async fn link_keys(link: &OpenedLink) -> Result<(LinkKeys, Option<wire::PasswordParams>)> {
    let Some(password) = link.password.clone() else {
        return Ok((link.secret.unlock()?, None));
    };
    let salt = LinkSecret::new_password_salt()?;
    let params = KdfParams::LINK;
    let secret = link.secret.clone();
    let keys =
        tokio::task::spawn_blocking(move || secret.unlock_with_password(&password, &salt, params))
            .await??;
    let password = wire::PasswordParams {
        salt: Bytes(salt.to_vec()),
        memory_kib: params.memory_kib(),
        iterations: params.iterations(),
    };
    Ok((keys, Some(password)))
}
