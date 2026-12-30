//! Write transactions and the change feed.
//!
//! `changes` holds one pointer per account and object: "look at this again". Its number comes
//! from a counter in the account row. Updating that row locks it until the transaction ends,
//! so numbers of one account become visible in order and a cursor cannot skip any.
//!
//! Locks are always taken in this order, each group sorted by ID, so writers cannot deadlock:
//! albums, files, records, account rows (only in `commit`).
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use serde::Serialize;
use sqlx::{FromRow, PgConnection, PgPool, Postgres, Transaction};

use crate::{
    error::{Error, Result},
    repair::{self, Target},
    state::App,
    store::{AlbumFile, FileFile, StoredBlob, StoredMember},
    types::{BlobKind, Bytes32, Id, IdentityBytes, SealedKey, SealedMetadata, SealedRecord, now},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Object {
    Album(Id),
    File(Id),
    Entry { album: Id, file: Id },
    Record(Id),
    AlbumRecord { album: Id, record: Id },
}

impl Object {
    const fn columns(self) -> (i16, Id, Id) {
        match self {
            Self::Album(id) => (1, id, Id::NONE),
            Self::File(id) => (2, id, Id::NONE),
            Self::Entry { album, file } => (3, album, file),
            Self::Record(id) => (4, id, Id::NONE),
            Self::AlbumRecord { album, record } => (5, album, record),
        }
    }

    const fn from_columns(kind: i16, a: Id, b: Id) -> Option<Self> {
        match kind {
            1 => Some(Self::Album(a)),
            2 => Some(Self::File(a)),
            3 => Some(Self::Entry { album: a, file: b }),
            4 => Some(Self::Record(a)),
            5 => Some(Self::AlbumRecord {
                album: a,
                record: b,
            }),
            _ => None,
        }
    }
}

pub struct Write {
    pub tx: Transaction<'static, Postgres>,
    touched: BTreeMap<Id, Vec<Object>>,
    usage: BTreeMap<Id, i64>,
    notes: Notes,
}

/// Notes a transaction holds, and whether they outlive it.
///
/// If the transaction fails they are left again. Its lock may have ended with a lost
/// connection, so a repair may have used them up while files were still being written.
#[derive(Default)]
struct Notes {
    held: BTreeMap<Target, bool>,
    since: i64,
    app: Option<App>,
}

impl Drop for Notes {
    fn drop(&mut self) {
        if let Some(app) = self.app.take()
            && let Ok(runtime) = tokio::runtime::Handle::try_current()
        {
            let held = std::mem::take(&mut self.held);
            let since = self.since;
            runtime.spawn(async move {
                for removed in [false, true] {
                    let targets: Vec<Target> = held
                        .iter()
                        .filter(|(_, keep)| **keep == removed)
                        .map(|(target, _)| *target)
                        .collect();
                    if let Err(error) = repair::leave_since(&app, &targets, removed, since).await {
                        tracing::error!(%error, "cannot note that storage has to be checked");
                    }
                }
            });
        }
    }
}

#[derive(Clone, Debug, FromRow)]
pub struct AlbumRow {
    pub id: Id,
    pub owner_id: Id,
    pub revision: i64,
    pub key_id: Id,
    pub key_revision: i64,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub created_at: i64,
}

#[derive(Clone, Debug, FromRow)]
pub struct FileRow {
    pub id: Id,
    pub owner_id: Id,
    pub revision: i64,
    pub content_id: Option<Bytes32>,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub created_at: i64,
    pub trashed_at: Option<i64>,
}

impl Write {
    pub async fn begin(db: &PgPool) -> Result<Self> {
        Ok(Self {
            tx: db.begin().await?,
            touched: BTreeMap::new(),
            usage: BTreeMap::new(),
            notes: Notes::default(),
        })
    }

    /// Has to run before the first write to storage: refuses what does not fit the quota and
    /// makes sure that storage is repaired if this transaction does not commit. Needs the
    /// objects to be locked.
    pub async fn prepare(
        &mut self,
        app: &App,
        targets: impl IntoIterator<Item = Target>,
    ) -> Result<()> {
        self.announce(app, targets, false).await
    }

    /// The same for objects that go away. Their files are removed by `repair::run` after the
    /// commit, or later if the server stops before.
    pub async fn prepare_removal(
        &mut self,
        app: &App,
        targets: impl IntoIterator<Item = Target>,
    ) -> Result<()> {
        self.announce(app, targets, true).await
    }

    async fn announce(
        &mut self,
        app: &App,
        targets: impl IntoIterator<Item = Target>,
        keep: bool,
    ) -> Result<()> {
        for (account, bytes) in self.usage.iter().filter(|(_, bytes)| **bytes > 0) {
            let quota: Option<(i64, Option<i64>)> =
                sqlx::query_as("SELECT used_bytes, quota_bytes FROM accounts WHERE id = $1")
                    .bind(account)
                    .fetch_optional(&mut *self.tx)
                    .await?;
            if let Some((used, Some(quota))) = quota
                && used + bytes + reserved(&mut self.tx, *account).await? > quota
            {
                return Err(Error::Quota);
            }
        }
        let new: BTreeSet<Target> = targets
            .into_iter()
            .filter(|target| !self.notes.held.contains_key(target))
            .collect();
        if !new.is_empty() {
            if self.notes.app.is_none() {
                self.notes.since = now();
            }
            repair::announce(app, &mut self.tx, &new, keep).await?;
            self.notes.app = Some(app.clone());
            self.notes
                .held
                .extend(new.into_iter().map(|target| (target, keep)));
        }
        Ok(())
    }

    pub fn touch(&mut self, account: Id, object: Object) {
        self.touched.entry(account).or_default().push(object);
    }

    pub fn charge(&mut self, account: Id, bytes: i64) {
        *self.usage.entry(account).or_default() += bytes;
        self.touched.entry(account).or_default();
    }

    pub async fn commit(mut self) -> Result<()> {
        for (account, objects) in std::mem::take(&mut self.touched) {
            let mut seen = HashSet::new();
            let (mut kinds, mut a, mut b) = (Vec::new(), Vec::new(), Vec::new());
            for object in objects {
                if seen.insert(object) {
                    let columns = object.columns();
                    kinds.push(columns.0);
                    a.push(columns.1);
                    b.push(columns.2);
                }
            }
            let bytes = self.usage.get(&account).copied().unwrap_or_default();
            let count = i64::try_from(kinds.len()).map_err(Error::internal)?;
            let row: Option<(i64, i64, Option<i64>)> = sqlx::query_as(
                "UPDATE accounts SET change_seq = change_seq + $2, used_bytes = used_bytes + $3
                 WHERE id = $1 RETURNING change_seq - $2, used_bytes, quota_bytes",
            )
            .bind(account)
            .bind(count)
            .bind(bytes)
            .fetch_optional(&mut *self.tx)
            .await?;
            // The account was deleted in this very transaction.
            let Some((base, used, quota)) = row else {
                continue;
            };
            // Again, now that the row is locked.
            if bytes > 0
                && let Some(quota) = quota
                && used + reserved(&mut self.tx, account).await? > quota
            {
                return Err(Error::Quota);
            }
            sqlx::query(
                "INSERT INTO changes (account_id, kind, a, b, seq)
                 SELECT $1, t.kind, t.a, t.b, $2 + t.n
                 FROM UNNEST($3::smallint[], $4::bytea[], $5::bytea[])
                      WITH ORDINALITY AS t (kind, a, b, n)
                 ON CONFLICT (account_id, kind, a, b) DO UPDATE SET seq = excluded.seq",
            )
            .bind(account)
            .bind(base)
            .bind(kinds)
            .bind(a)
            .bind(b)
            .execute(&mut *self.tx)
            .await?;
        }
        let done: Vec<Target> = self
            .notes
            .held
            .iter()
            .filter(|(_, keep)| !**keep)
            .map(|(target, _)| *target)
            .collect();
        if !done.is_empty() {
            let (owners, kinds, ids) = repair::columns(&done);
            sqlx::query(
                "DELETE FROM repairs r
                 USING UNNEST($1::bytea[], $2::smallint[], $3::bytea[]) AS t (owner, kind, id)
                 WHERE r.owner_id = t.owner AND r.kind = t.kind AND r.object_id = t.id
                   AND NOT r.again",
            )
            .bind(owners)
            .bind(kinds)
            .bind(ids)
            .execute(&mut *self.tx)
            .await?;
        }
        self.tx.commit().await?;
        self.notes.app = None;
        Ok(())
    }

    /// Locks an album this account can see and returns it with the account's role.
    pub async fn lock_album(&mut self, album: Id, account: Id) -> Result<(AlbumRow, Role)> {
        let row: AlbumRow = sqlx::query_as("SELECT * FROM albums WHERE id = $1 FOR NO KEY UPDATE")
            .bind(album)
            .fetch_optional(&mut *self.tx)
            .await?
            .ok_or(Error::NotFound)?;
        let role = album_role(&mut self.tx, album, account).await?;
        Ok((row, role))
    }

    /// Everyone who sees the album learns about `object`.
    pub async fn touch_album(&mut self, album: Id, objects: &[Object]) -> Result<()> {
        for account in album_accounts(&mut self.tx, album).await? {
            for object in objects {
                self.touch(account, *object);
            }
        }
        Ok(())
    }

    /// Locks files of `owner` and the albums they are in. `ids` that this account knows only
    /// as deleted are left out; anything else that is not its file is `NotFound`.
    pub async fn lock_files(db: &PgPool, owner: Id, ids: &[Id]) -> Result<(Self, Vec<FileRow>)> {
        // An album may gain one of the files between finding and locking it. Then start again.
        for _ in 0..10 {
            let mut write = Self::begin(db).await?;
            let albums = albums_of(&mut write.tx, ids).await?;
            sqlx::query("SELECT id FROM albums WHERE id = ANY($1) ORDER BY id FOR NO KEY UPDATE")
                .bind(albums.iter().copied().collect::<Vec<_>>())
                .execute(&mut *write.tx)
                .await?;
            let files: Vec<FileRow> = sqlx::query_as(
                "SELECT * FROM files WHERE id = ANY($1) AND owner_id = $2
                 ORDER BY id FOR NO KEY UPDATE",
            )
            .bind(ids)
            .bind(owner)
            .fetch_all(&mut *write.tx)
            .await?;
            if !albums_of(&mut write.tx, ids).await?.is_subset(&albums) {
                write.tx.rollback().await?;
                continue;
            }
            let found: HashSet<Id> = files.iter().map(|file| file.id).collect();
            let missing: Vec<Id> = ids
                .iter()
                .copied()
                .filter(|id| !found.contains(id))
                .collect();
            if !missing.is_empty() {
                let gone: i64 = sqlx::query_scalar(
                    "SELECT count(*) FROM changes c
                     WHERE account_id = $1 AND kind = 2 AND a = ANY($2)
                       AND NOT EXISTS (SELECT 1 FROM files f WHERE f.id = c.a)",
                )
                .bind(owner)
                .bind(&missing)
                .fetch_one(&mut *write.tx)
                .await?;
                if usize::try_from(gone).ok() != Some(missing.len()) {
                    return Err(Error::NotFound);
                }
            }
            return Ok((write, files));
        }
        Err(Error::internal("the albums of a file keep changing"))
    }

    /// Everyone who sees one of the files learns about it. With `entries` also about its
    /// places in albums, which appear and disappear together with the trash.
    pub async fn touch_files(&mut self, files: &[FileRow], entries: bool) -> Result<()> {
        for file in files {
            self.touch(file.owner_id, Object::File(file.id));
        }
        let ids: Vec<Id> = files.iter().map(|file| file.id).collect();
        let viewers: Vec<(Id, Id, Id)> = sqlx::query_as(
            "SELECT a.account_id, e.album_id, e.file_id
             FROM album_entries e JOIN album_access a ON a.album_id = e.album_id
             WHERE e.file_id = ANY($1)",
        )
        .bind(ids)
        .fetch_all(&mut *self.tx)
        .await?;
        for (account, album, file) in viewers {
            self.touch(account, Object::File(file));
            if entries {
                self.touch(account, Object::Entry { album, file });
            }
        }
        Ok(())
    }

    /// Everything in an album, for someone who joins or leaves it.
    pub async fn touch_whole_album(&mut self, album: Id, accounts: &[Id]) -> Result<()> {
        let files: Vec<Id> = sqlx::query_scalar(
            "SELECT file_id FROM album_entries WHERE album_id = $1 ORDER BY added_at, file_id",
        )
        .bind(album)
        .fetch_all(&mut *self.tx)
        .await?;
        let records: Vec<Id> =
            sqlx::query_scalar("SELECT id FROM records WHERE album_id = $1 ORDER BY id")
                .bind(album)
                .fetch_all(&mut *self.tx)
                .await?;
        for account in accounts {
            self.touch(*account, Object::Album(album));
            for file in &files {
                self.touch(*account, Object::File(*file));
                self.touch(*account, Object::Entry { album, file: *file });
            }
            for record in &records {
                self.touch(
                    *account,
                    Object::AlbumRecord {
                        album,
                        record: *record,
                    },
                );
            }
        }
        Ok(())
    }
}

/// What running uploads will need. The inbox is part of `used_bytes`, because it can hold tens
/// of thousands of them.
async fn reserved(db: &mut PgConnection, account: Id) -> Result<i64> {
    Ok(sqlx::query_scalar(
        "SELECT COALESCE(sum(size), 0)::bigint FROM uploads
         WHERE account_id = $1 AND inbox_id IS NULL",
    )
    .bind(account)
    .fetch_one(db)
    .await?)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    Owner,
    Contributor,
    Viewer,
}

impl Role {
    pub fn require_owner(self) -> Result<()> {
        match self {
            Self::Owner => Ok(()),
            Self::Contributor | Self::Viewer => Err(Error::Forbidden),
        }
    }

    pub fn require_contributor(self) -> Result<()> {
        match self {
            Self::Owner | Self::Contributor => Ok(()),
            Self::Viewer => Err(Error::Forbidden),
        }
    }
}

/// `NotFound` for albums the account does not see, whether they exist or not.
pub async fn album_role(db: &mut PgConnection, album: Id, account: Id) -> Result<Role> {
    let role: Option<String> =
        sqlx::query_scalar("SELECT role FROM album_access WHERE album_id = $1 AND account_id = $2")
            .bind(album)
            .bind(account)
            .fetch_optional(db)
            .await?;
    match role.as_deref() {
        Some("owner") => Ok(Role::Owner),
        Some("contributor") => Ok(Role::Contributor),
        Some("viewer") => Ok(Role::Viewer),
        _ => Err(Error::NotFound),
    }
}

pub async fn album_accounts(db: &mut PgConnection, album: Id) -> Result<Vec<Id>> {
    Ok(
        sqlx::query_scalar("SELECT account_id FROM album_access WHERE album_id = $1")
            .bind(album)
            .fetch_all(db)
            .await?,
    )
}

async fn albums_of(db: &mut PgConnection, files: &[Id]) -> Result<BTreeSet<Id>> {
    let albums: Vec<Id> =
        sqlx::query_scalar("SELECT DISTINCT album_id FROM album_entries WHERE file_id = ANY($1)")
            .bind(files)
            .fetch_all(db)
            .await?;
    Ok(albums.into_iter().collect())
}

pub async fn blobs_of(db: &mut PgConnection, files: &[Id]) -> Result<HashMap<Id, Vec<StoredBlob>>> {
    let rows: Vec<(Id, BlobKind, Id, i64)> = sqlx::query_as(
        "SELECT file_id, kind, blob_id, size FROM blobs WHERE file_id = ANY($1) ORDER BY kind",
    )
    .bind(files)
    .fetch_all(db)
    .await?;
    let mut blobs: HashMap<Id, Vec<StoredBlob>> = HashMap::new();
    for (file, kind, blob_id, size) in rows {
        blobs.entry(file).or_default().push(StoredBlob {
            kind,
            blob_id,
            size,
        });
    }
    Ok(blobs)
}

pub fn file_sidecar(file: &FileRow, blobs: Vec<StoredBlob>) -> FileFile {
    FileFile {
        v: 1,
        id: file.id,
        revision: file.revision,
        content_id: file.content_id.clone(),
        sealed_key: file.sealed_key.clone(),
        sealed_metadata: file.sealed_metadata.clone(),
        blobs,
        created_at: file.created_at,
        trashed_at: file.trashed_at,
    }
}

pub async fn album_sidecar(db: &mut PgConnection, album: &AlbumRow) -> Result<AlbumFile> {
    let members: Vec<(Id, String, SealedKey)> = sqlx::query_as(
        "SELECT account_id, role, shared_key FROM album_members
         WHERE album_id = $1 ORDER BY account_id",
    )
    .bind(album.id)
    .fetch_all(db)
    .await?;
    Ok(AlbumFile {
        v: 1,
        id: album.id,
        revision: album.revision,
        key_id: album.key_id,
        key_revision: album.key_revision,
        sealed_key: album.sealed_key.clone(),
        sealed_metadata: album.sealed_metadata.clone(),
        members: members
            .into_iter()
            .map(|(account_id, role, shared_key)| StoredMember {
                account_id,
                role,
                shared_key,
            })
            .collect(),
        created_at: album.created_at,
    })
}

#[derive(Clone, Debug, Serialize)]
pub struct BlobView {
    pub kind: BlobKind,
    pub size: i64,
}

impl From<StoredBlob> for BlobView {
    fn from(blob: StoredBlob) -> Self {
        Self {
            kind: blob.kind,
            size: blob.size,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct MemberView {
    account_id: Id,
    #[serde(skip_serializing_if = "Option::is_none")]
    email: Option<String>,
    role: String,
    public_identity: IdentityBytes,
}

/// The current state of an object as one account sees it.
#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Change {
    File {
        id: Id,
        owner_id: Id,
        revision: i64,
        #[serde(skip_serializing_if = "Option::is_none")]
        content_id: Option<Bytes32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        sealed_key: Option<SealedKey>,
        sealed_metadata: SealedMetadata,
        blobs: Vec<BlobView>,
        created_at: i64,
        #[serde(skip_serializing_if = "Option::is_none")]
        trashed_at: Option<i64>,
    },
    Album {
        id: Id,
        owner_id: Id,
        #[serde(skip_serializing_if = "Option::is_none")]
        owner_email: Option<String>,
        role: Role,
        revision: i64,
        key_revision: i64,
        #[serde(skip_serializing_if = "Option::is_none")]
        sealed_key: Option<SealedKey>,
        #[serde(skip_serializing_if = "Option::is_none")]
        shared_key: Option<SealedKey>,
        sealed_metadata: SealedMetadata,
        owner_public_identity: IdentityBytes,
        members: Vec<MemberView>,
    },
    Entry {
        album_id: Id,
        file_id: Id,
        sealed_file_key: SealedKey,
        added_at: i64,
    },
    Record {
        id: Id,
        #[serde(skip_serializing_if = "Option::is_none")]
        album_id: Option<Id>,
        #[serde(skip_serializing_if = "Option::is_none")]
        author_id: Option<Id>,
        revision: i64,
        sealed: SealedRecord,
    },
    #[serde(untagged)]
    Deleted(Deleted),
}

#[derive(Debug, Serialize)]
pub struct Deleted {
    r#type: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<Id>,
    #[serde(skip_serializing_if = "Option::is_none")]
    album_id: Option<Id>,
    #[serde(skip_serializing_if = "Option::is_none")]
    file_id: Option<Id>,
    /// Only for records. Creating one again continues from here.
    #[serde(skip_serializing_if = "Option::is_none")]
    revision: Option<i64>,
    deleted: bool,
}

impl Deleted {
    fn new(object: Object) -> Self {
        let empty = Self {
            r#type: "",
            id: None,
            album_id: None,
            file_id: None,
            revision: None,
            deleted: true,
        };
        match object {
            Object::Album(id) => Self {
                r#type: "album",
                id: Some(id),
                ..empty
            },
            Object::File(id) => Self {
                r#type: "file",
                id: Some(id),
                ..empty
            },
            Object::Entry { album, file } => Self {
                r#type: "entry",
                album_id: Some(album),
                file_id: Some(file),
                ..empty
            },
            Object::Record(id) => Self {
                r#type: "record",
                id: Some(id),
                ..empty
            },
            Object::AlbumRecord { album, record } => Self {
                r#type: "record",
                id: Some(record),
                album_id: Some(album),
                ..empty
            },
        }
    }
}

impl Change {
    fn weight(&self) -> usize {
        200 + match self {
            Self::File {
                sealed_metadata, ..
            } => sealed_metadata.0.len(),
            Self::Album {
                sealed_metadata,
                members,
                ..
            } => sealed_metadata.0.len() + members.len() * 2000,
            Self::Record { sealed, .. } => sealed.0.len(),
            Self::Entry { .. } | Self::Deleted(_) => 0,
        }
    }
}

/// Looks up what `account` may see of each object. What it may not see is reported as deleted.
pub async fn view(db: &mut PgConnection, account: Id, objects: &[Object]) -> Result<Vec<Change>> {
    let mut found: HashMap<Object, Change> = HashMap::new();
    view_files(db, account, objects, &mut found).await?;
    view_albums(db, account, objects, &mut found).await?;
    view_entries(db, account, objects, &mut found).await?;
    view_records(db, account, objects, &mut found).await?;
    Ok(objects
        .iter()
        .map(|object| {
            found
                .remove(object)
                .unwrap_or_else(|| Change::Deleted(Deleted::new(*object)))
        })
        .collect())
}

async fn view_files(
    db: &mut PgConnection,
    account: Id,
    objects: &[Object],
    found: &mut HashMap<Object, Change>,
) -> Result<()> {
    let ids: Vec<Id> = objects
        .iter()
        .filter_map(|object| match object {
            Object::File(id) => Some(*id),
            _ => None,
        })
        .collect();
    if ids.is_empty() {
        return Ok(());
    }
    let rows: Vec<FileRow> = sqlx::query_as(
        "SELECT * FROM files f WHERE id = ANY($1) AND (owner_id = $2 OR EXISTS (
             SELECT 1 FROM shared_file_access s WHERE s.file_id = f.id AND s.account_id = $2))",
    )
    .bind(&ids)
    .bind(account)
    .fetch_all(&mut *db)
    .await?;
    let mut blobs = blobs_of(db, &ids).await?;
    for row in rows {
        let blobs = blobs.remove(&row.id).unwrap_or_default();
        found.insert(Object::File(row.id), file_view(row, blobs, account));
    }
    Ok(())
}

pub fn file_view(row: FileRow, blobs: Vec<StoredBlob>, account: Id) -> Change {
    let own = row.owner_id == account;
    Change::File {
        id: row.id,
        owner_id: row.owner_id,
        revision: row.revision,
        content_id: row.content_id.filter(|_| own),
        sealed_key: own.then_some(row.sealed_key),
        sealed_metadata: row.sealed_metadata,
        blobs: blobs.into_iter().map(BlobView::from).collect(),
        created_at: row.created_at,
        trashed_at: row.trashed_at.filter(|_| own),
    }
}

async fn view_albums(
    db: &mut PgConnection,
    account: Id,
    objects: &[Object],
    found: &mut HashMap<Object, Change>,
) -> Result<()> {
    for object in objects {
        let Object::Album(album) = *object else {
            continue;
        };
        let role = match album_role(db, album, account).await {
            Ok(role) => role,
            Err(Error::NotFound) => continue,
            Err(error) => return Err(error),
        };
        let row: Option<AlbumRow> = sqlx::query_as("SELECT * FROM albums WHERE id = $1")
            .bind(album)
            .fetch_optional(&mut *db)
            .await?;
        let Some(row) = row else { continue };
        let (owner_email, owner_public_identity) =
            sqlx::query_as("SELECT email, public_identity FROM accounts WHERE id = $1")
                .bind(row.owner_id)
                .fetch_one(&mut *db)
                .await?;
        let rows: Vec<(Id, Option<String>, String, IdentityBytes, SealedKey)> = sqlx::query_as(
            "SELECT m.account_id, a.email, m.role, a.public_identity, m.shared_key
             FROM album_members m JOIN accounts a ON a.id = m.account_id
             WHERE m.album_id = $1 ORDER BY a.email, a.id",
        )
        .bind(album)
        .fetch_all(&mut *db)
        .await?;
        let mut shared_key = None;
        let mut members = Vec::with_capacity(rows.len());
        for (account_id, email, role, public_identity, key) in rows {
            if account_id == account {
                shared_key = Some(key);
            }
            members.push(MemberView {
                account_id,
                email,
                role,
                public_identity,
            });
        }
        found.insert(
            *object,
            Change::Album {
                id: album,
                owner_id: row.owner_id,
                owner_email,
                role,
                revision: row.revision,
                key_revision: row.key_revision,
                sealed_key: (role == Role::Owner).then_some(row.sealed_key),
                shared_key,
                sealed_metadata: row.sealed_metadata,
                owner_public_identity,
                members,
            },
        );
    }
    Ok(())
}

async fn view_entries(
    db: &mut PgConnection,
    account: Id,
    objects: &[Object],
    found: &mut HashMap<Object, Change>,
) -> Result<()> {
    let (albums, files): (Vec<Id>, Vec<Id>) = objects
        .iter()
        .filter_map(|object| match object {
            Object::Entry { album, file } => Some((*album, *file)),
            _ => None,
        })
        .unzip();
    if albums.is_empty() {
        return Ok(());
    }
    // Others do not see entries whose file is in the trash.
    let rows: Vec<(Id, Id, SealedKey, i64)> = sqlx::query_as(
        "SELECT e.album_id, e.file_id, e.sealed_file_key, e.added_at
         FROM UNNEST($1::bytea[], $2::bytea[]) AS t (album_id, file_id)
         JOIN album_entries e ON e.album_id = t.album_id AND e.file_id = t.file_id
         JOIN album_access a ON a.album_id = e.album_id AND a.account_id = $3
         JOIN files f ON f.id = e.file_id AND (f.trashed_at IS NULL OR f.owner_id = $3)",
    )
    .bind(albums)
    .bind(files)
    .bind(account)
    .fetch_all(db)
    .await?;
    for (album_id, file_id, sealed_file_key, added_at) in rows {
        found.insert(
            Object::Entry {
                album: album_id,
                file: file_id,
            },
            Change::Entry {
                album_id,
                file_id,
                sealed_file_key,
                added_at,
            },
        );
    }
    Ok(())
}

async fn view_records(
    db: &mut PgConnection,
    account: Id,
    objects: &[Object],
    found: &mut HashMap<Object, Change>,
) -> Result<()> {
    let (containers, ids): (Vec<Id>, Vec<Id>) = objects
        .iter()
        .filter_map(|object| match object {
            Object::Record(id) => Some((account, *id)),
            Object::AlbumRecord { album, record } => Some((*album, *record)),
            _ => None,
        })
        .unzip();
    if ids.is_empty() {
        return Ok(());
    }
    type Row = (Id, Option<Id>, Id, i64, Option<SealedRecord>);
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT r.id, r.album_id, r.author_id, r.revision, r.sealed
         FROM UNNEST($1::bytea[], $2::bytea[]) AS t (container_id, id)
         JOIN records r ON r.container_id = t.container_id AND r.id = t.id
         WHERE (r.account_id = $3 OR EXISTS (
             SELECT 1 FROM album_access a
             WHERE a.album_id = r.album_id AND a.account_id = $3))",
    )
    .bind(containers)
    .bind(ids)
    .bind(account)
    .fetch_all(db)
    .await?;
    for (id, album_id, author_id, revision, sealed) in rows {
        let object = album_id.map_or(Object::Record(id), |album| Object::AlbumRecord {
            album,
            record: id,
        });
        let change = match sealed {
            Some(sealed) => Change::Record {
                id,
                album_id,
                author_id: album_id.map(|_| author_id),
                revision,
                sealed,
            },
            None => Change::Deleted(Deleted {
                revision: Some(revision),
                ..Deleted::new(object)
            }),
        };
        found.insert(object, change);
    }
    Ok(())
}

pub struct Page {
    pub changes: Vec<Change>,
    pub cursor: String,
    pub more: bool,
    pub reset: bool,
}

const MAX_PAGE_BYTES: usize = 8 << 20;

/// `cursor` is `<epoch>-<number>`. The epoch changes when the database was rebuilt. An app
/// that comes with an old one starts over instead of missing something.
pub async fn page(app: &App, account: Id, cursor: Option<&str>, limit: i64) -> Result<Page> {
    let mut db = app.db.acquire().await?;
    let (epoch, last): (Id, i64) =
        sqlx::query_as("SELECT change_epoch, change_seq FROM accounts WHERE id = $1")
            .bind(account)
            .fetch_one(&mut *db)
            .await?;
    let cursor = cursor.filter(|cursor| !cursor.is_empty() && *cursor != "0");
    let after = cursor
        .and_then(|cursor| cursor.split_once('-'))
        .filter(|(found, _)| *found == epoch.to_string())
        .and_then(|(_, seq)| seq.parse::<i64>().ok())
        .filter(|seq| (0..=last).contains(seq));
    let reset = after.is_none();
    let mut position = after.unwrap_or_default();
    let rows: Vec<(i16, Id, Id, i64)> = sqlx::query_as(
        "SELECT kind, a, b, seq FROM changes
         WHERE account_id = $1 AND seq > $2 ORDER BY seq LIMIT $3",
    )
    .bind(account)
    .bind(position)
    .bind(limit)
    .fetch_all(&mut *db)
    .await?;
    let mut more = i64::try_from(rows.len()).ok() == Some(limit);
    let mut changes = Vec::with_capacity(rows.len());
    let mut bytes = 0;
    for chunk in rows.chunks(50) {
        if bytes > MAX_PAGE_BYTES {
            more = true;
            break;
        }
        let objects: Vec<Object> = chunk
            .iter()
            .filter_map(|(kind, a, b, _)| Object::from_columns(*kind, *a, *b))
            .collect();
        let found = view(&mut db, account, &objects).await?;
        bytes += found.iter().map(Change::weight).sum::<usize>();
        changes.extend(found);
        if let Some((.., seq)) = chunk.last() {
            position = *seq;
        }
    }
    Ok(Page {
        changes,
        cursor: format!("{epoch}-{position}"),
        more,
        reset,
    })
}
