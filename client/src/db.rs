use std::{
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard, PoisonError},
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use zeroize::Zeroizing;

use crate::{ClientError, Result, encoding::Id};

/// Every entry leads to the next version. Never change one that was released.
const MIGRATIONS: [&str; 9] = [
    SCHEMA,
    RETRIES,
    OWNER_STATE,
    HOLDS,
    MEMORY,
    FULL,
    RETURNED,
    FACES,
    EDITS,
];

/// SQLite encrypted with SQLCipher. One connection writes, the other reads at the same time,
/// so that scrolling does not wait for a running sync.
pub struct Database {
    writer: Mutex<Option<Connection>>,
    reader: Mutex<Option<Connection>>,
}

const SCHEMA: &str = "
CREATE TABLE meta (name TEXT PRIMARY KEY, value) WITHOUT ROWID;

-- Only what the timeline needs, so that it can be read quickly. `taken_at` is NULL until the
-- metadata could be decrypted.
CREATE TABLE files (
    id BLOB PRIMARY KEY, owner BLOB NOT NULL, own INTEGER NOT NULL, revision INTEGER NOT NULL,
    created_at INTEGER NOT NULL, trashed_at INTEGER,
    taken_at INTEGER, tz INTEGER, video INTEGER, width INTEGER, height INTEGER,
    duration_ms INTEGER, tiny BLOB, live_role INTEGER, live_file BLOB,
    location_track INTEGER NOT NULL DEFAULT 0, lat REAL, lon REAL
);
CREATE INDEX files_order ON files (taken_at DESC, id);

CREATE TABLE file_data (
    id BLOB PRIMARY KEY REFERENCES files ON DELETE CASCADE,
    content_id BLOB, sealed_key BLOB, sealed_metadata BLOB NOT NULL,
    file_key BLOB, meta TEXT, private TEXT, unreadable INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX file_data_content ON file_data (content_id);
CREATE INDEX file_data_open ON file_data (unreadable) WHERE meta IS NULL;

CREATE TABLE blobs (
    file_id BLOB NOT NULL REFERENCES files ON DELETE CASCADE, kind TEXT NOT NULL,
    size INTEGER NOT NULL, PRIMARY KEY (file_id, kind)
) WITHOUT ROWID;

CREATE TABLE albums (
    id BLOB PRIMARY KEY, owner BLOB NOT NULL, role TEXT NOT NULL, revision INTEGER NOT NULL,
    key_revision INTEGER NOT NULL,
    sealed_key BLOB, shared_key BLOB, sealed_metadata BLOB NOT NULL,
    album_key BLOB, meta TEXT, owner_changed INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE members (
    album_id BLOB NOT NULL REFERENCES albums ON DELETE CASCADE, account_id BLOB NOT NULL,
    role TEXT NOT NULL, PRIMARY KEY (album_id, account_id)
) WITHOUT ROWID;
CREATE TABLE entries (
    album_id BLOB NOT NULL, file_id BLOB NOT NULL, sealed_file_key BLOB NOT NULL,
    added_at INTEGER NOT NULL, PRIMARY KEY (album_id, file_id)
) WITHOUT ROWID;
CREATE INDEX entries_file ON entries (file_id);

-- `json` is NULL until decrypted. `dirty` counts local changes that were not sent yet.
CREATE TABLE records (
    id BLOB NOT NULL, album_id BLOB NOT NULL, author BLOB, revision INTEGER NOT NULL,
    kind TEXT, target BLOB, sealed BLOB, json TEXT,
    dirty INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (album_id, id)
) WITHOUT ROWID;
CREATE INDEX records_kind ON records (album_id, kind, target);
CREATE INDEX records_dirty ON records (dirty) WHERE dirty > 0;
CREATE INDEX records_open ON records (album_id) WHERE json IS NULL;

-- Taken from the `faces` records, to find a person's photos without reading all of them.
CREATE TABLE faces (
    file_id BLOB NOT NULL, face_id TEXT NOT NULL, person BLOB, by_user INTEGER NOT NULL,
    bad INTEGER NOT NULL, PRIMARY KEY (file_id, face_id)
) WITHOUT ROWID;
CREATE INDEX faces_person ON faces (person);

-- While the server sends everything again: what was known before and has not come back yet.
CREATE TABLE unconfirmed (
    kind TEXT NOT NULL, a BLOB NOT NULL, b BLOB NOT NULL, PRIMARY KEY (kind, a, b)
) WITHOUT ROWID;

CREATE TABLE people (
    account_id BLOB PRIMARY KEY, email TEXT NOT NULL, identity BLOB NOT NULL,
    verified INTEGER NOT NULL DEFAULT 0, changed_to BLOB
);
-- Albums with links. `stale` links still contain an old album key.
CREATE TABLE album_links (album_id BLOB PRIMARY KEY, stale INTEGER NOT NULL);

CREATE TABLE local_files (local_id TEXT PRIMARY KEY, file_id BLOB NOT NULL) WITHOUT ROWID;
CREATE INDEX local_files_file ON local_files (file_id);

-- `mode` is 'new', 'album' (only add to albums) or 'blob' (add to an existing file).
CREATE TABLE uploads (
    file_id BLOB PRIMARY KEY, created_at INTEGER NOT NULL, mode TEXT NOT NULL,
    request TEXT NOT NULL, content_id BLOB, file_key BLOB, local_id TEXT,
    state TEXT NOT NULL DEFAULT 'waiting', error TEXT
);
CREATE INDEX uploads_content ON uploads (content_id);
-- `digests` has 16 bytes for every chunk of the source. A part is only encrypted again if
-- they still match, so the same nonce never meets different content.
CREATE TABLE upload_blobs (
    file_id BLOB NOT NULL REFERENCES uploads ON DELETE CASCADE, kind TEXT NOT NULL,
    path TEXT NOT NULL, delete_source INTEGER NOT NULL, plain_size INTEGER NOT NULL,
    stored_size INTEGER NOT NULL, header BLOB NOT NULL, digests BLOB, patches TEXT,
    upload_id BLOB, part_size INTEGER, sent INTEGER NOT NULL DEFAULT 0,
    complete INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (file_id, kind)
) WITHOUT ROWID;
-- Parts the operating system is sending.
CREATE TABLE upload_parts (
    part_id BLOB PRIMARY KEY, file_id BLOB NOT NULL, kind TEXT NOT NULL, n INTEGER NOT NULL,
    handed_at INTEGER NOT NULL, UNIQUE (file_id, kind, n),
    FOREIGN KEY (file_id, kind) REFERENCES upload_blobs ON DELETE CASCADE
);

CREATE TABLE cache (
    file_id BLOB NOT NULL, kind TEXT NOT NULL, size INTEGER NOT NULL, used_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, kind)
) WITHOUT ROWID;
CREATE INDEX cache_used ON cache (used_at);
";

/// When a file may be tried again, and how often it had to wait so far.
const RETRIES: &str = "
ALTER TABLE uploads ADD COLUMN next_at INTEGER;
ALTER TABLE uploads ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0;
";

/// `roster` is the owner's state of an own album. `usable` entries contain the real key of
/// their file. `album_epochs` and `revoked_links` outlive the albums, so that the server
/// cannot bring back what was replaced. Albums come back with the next sync.
const OWNER_STATE: &str = "
DELETE FROM albums; DELETE FROM entries; DELETE FROM files WHERE NOT own;
DELETE FROM meta WHERE name = 'cursor'; DELETE FROM people; DELETE FROM album_links;
UPDATE file_data SET content_id = NULL, meta = NULL;
ALTER TABLE files RENAME COLUMN location_track TO location_removed;
UPDATE files SET location_removed = 0; DELETE FROM uploads; DELETE FROM upload_blobs;
ALTER TABLE albums ADD COLUMN epoch INTEGER;
ALTER TABLE albums ADD COLUMN roster TEXT;
ALTER TABLE entries ADD COLUMN usable INTEGER NOT NULL DEFAULT 0;
CREATE TABLE album_epochs (
    album_id BLOB PRIMARY KEY, epoch INTEGER NOT NULL, digest BLOB NOT NULL,
    version INTEGER NOT NULL, is_saved INTEGER NOT NULL DEFAULT 0,
    is_withheld INTEGER NOT NULL DEFAULT 0
);
-- The last revision of what was deleted, so that it does not come back.
CREATE TABLE gone (
    a BLOB NOT NULL, b BLOB NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY (a, b)
) WITHOUT ROWID;
CREATE TABLE revoked_links (
    link_id BLOB PRIMARY KEY, album_id BLOB NOT NULL, at INTEGER NOT NULL,
    is_mine INTEGER NOT NULL, is_done INTEGER NOT NULL
);
-- `accepted`: 0 what the server said first, 1 shared with, 2 confirmed on purpose.
-- `changed_email` and `moved`: the address belongs to someone else now.
ALTER TABLE people ADD COLUMN accepted INTEGER NOT NULL DEFAULT 0;
ALTER TABLE people ADD COLUMN pinned_at INTEGER NOT NULL DEFAULT 1;
ALTER TABLE people ADD COLUMN changed_email TEXT;
ALTER TABLE people ADD COLUMN moved INTEGER NOT NULL DEFAULT 0;
ALTER TABLE people ADD COLUMN is_saved INTEGER NOT NULL DEFAULT 0;
CREATE INDEX people_email ON people (email);
";

/// `refused_revision` is what the server has now if it does not fit to what is known here.
/// Fetching everything again also finds the albums with links.
const HOLDS: &str = "
ALTER TABLE albums ADD COLUMN refused_revision INTEGER;
DELETE FROM meta WHERE name = 'cursor';
";

/// `album_keys` has the keys an album of someone else had while this account was a member.
/// `is_stale` records were not encrypted with the current key of their album, and `is_old`
/// entries are neither.
const MEMORY: &str = "
ALTER TABLE album_epochs ADD COLUMN owner BLOB;
UPDATE album_epochs SET is_saved = 0,
    owner = (SELECT owner FROM albums WHERE id = album_id AND meta IS NOT NULL);
CREATE TABLE album_keys (
    album_id BLOB NOT NULL, epoch INTEGER NOT NULL, key BLOB NOT NULL,
    PRIMARY KEY (album_id, epoch)
) WITHOUT ROWID;
INSERT INTO album_keys SELECT id, epoch, album_key FROM albums
    WHERE role <> 'owner' AND album_key IS NOT NULL AND epoch IS NOT NULL;
ALTER TABLE records ADD COLUMN is_stale INTEGER NOT NULL DEFAULT 0;
CREATE INDEX records_stale ON records (is_stale) WHERE is_stale;
ALTER TABLE entries ADD COLUMN is_old INTEGER NOT NULL DEFAULT 0;
CREATE INDEX entries_old ON entries (is_old) WHERE is_old;
CREATE TABLE location_checks (file_id BLOB PRIMARY KEY, version INTEGER NOT NULL) WITHOUT ROWID;
";

const FULL: &str = "
CREATE TABLE full_albums (album_id BLOB PRIMARY KEY, noted_at INTEGER NOT NULL) WITHOUT ROWID;
";

/// What was deleted for good and came back with a rebuilt server. `is_checked` files only wait
/// for being reported. The entries and albums wait until nobody else has them anymore.
const RETURNED: &str = "
CREATE TABLE returned_files (
    file_id BLOB PRIMARY KEY, is_checked INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID;
CREATE TABLE returned_entries (
    album_id BLOB NOT NULL, file_id BLOB NOT NULL, PRIMARY KEY (album_id, file_id)
) WITHOUT ROWID;
CREATE TABLE returned_albums (album_id BLOB PRIMARY KEY) WITHOUT ROWID;
";

/// Everything about a face but the numbers it is compared by. `rejected` has ids separated by
/// spaces. `forgotten_files` were deleted or are no longer shared, and their faces go too as
/// soon as it is certain that they do not come back with the same sync.
const FACES: &str = "
DROP TABLE faces;
CREATE TABLE faces (
    file_id BLOB NOT NULL, face_id TEXT NOT NULL, person BLOB, by_user INTEGER NOT NULL,
    bad INTEGER NOT NULL, score REAL NOT NULL, x REAL NOT NULL, y REAL NOT NULL,
    width REAL NOT NULL, height REAL NOT NULL, rejected TEXT, PRIMARY KEY (file_id, face_id)
) WITHOUT ROWID;
CREATE INDEX faces_person ON faces (person);
-- Has everything about people in one place, between the large records of the photos it would
-- take many times as long to find.
CREATE INDEX records_person ON records (album_id, id, json) WHERE kind = 'person' AND deleted = 0;
CREATE TABLE face_scans (file_id BLOB PRIMARY KEY, model TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE forgotten_files (file_id BLOB PRIMARY KEY) WITHOUT ROWID;
INSERT OR IGNORE INTO face_scans SELECT target, coalesce(json_extract(json, '$.model'), '')
    FROM records WHERE kind = 'faces' AND NOT deleted AND json IS NOT NULL AND target IS NOT NULL;
INSERT OR IGNORE INTO faces SELECT target, key,
        CASE WHEN length(unhex(json_extract(face, '$.person.value'))) = 16
             THEN unhex(json_extract(face, '$.person.value')) END,
        coalesce(json_extract(face, '$.by_user.value'), 0),
        coalesce(json_extract(face, '$.bad.value'), 0),
        coalesce(json_extract(face, '$.score'), 0), json_extract(face, '$.box[0]'),
        json_extract(face, '$.box[1]'), json_extract(face, '$.box[2]'),
        json_extract(face, '$.box[3]'),
        (SELECT group_concat(r.key, ' ') FROM json_each(face, '$.rejected') r
         WHERE json_extract(r.value, '$.value'))
    FROM (SELECT target, key, value AS face FROM records, json_each(records.json, '$.faces')
          WHERE kind = 'faces' AND NOT deleted AND records.json IS NOT NULL
              AND target IS NOT NULL);
";

/// `edited_from` is the unchanged original of an edited photo. `late_edits` still have to be
/// written to files whose upload was already finished.
const EDITS: &str = "
ALTER TABLE files ADD COLUMN edited_from BLOB;
CREATE INDEX files_edited ON files (edited_from) WHERE edited_from IS NOT NULL;
CREATE TABLE late_edits (file_id BLOB PRIMARY KEY, edit TEXT NOT NULL) WITHOUT ROWID;
UPDATE files SET edited_from = (SELECT unhex(json_extract(private, '$.edit.original'))
    FROM file_data d WHERE d.id = files.id)
    WHERE own AND id IN (SELECT id FROM file_data
        WHERE length(unhex(json_extract(private, '$.edit.original'))) = 16);
";

impl Database {
    /// `DatabaseDamaged` also means that it belongs to another key.
    pub fn open(path: &Path, key: &[u8; 32]) -> Result<Self> {
        let mut writer = connect(path, key)?;
        writer.pragma_update(None, "journal_mode", "WAL")?;
        writer.pragma_update(None, "synchronous", "NORMAL")?;
        let version: i64 = writer.pragma_query_value(None, "user_version", |row| row.get(0))?;
        let missing = usize::try_from(version)
            .ok()
            .and_then(|version| MIGRATIONS.get(version..))
            .ok_or(ClientError::NewerVersion)?;
        if !missing.is_empty() {
            let transaction = writer.transaction()?;
            for migration in missing {
                transaction.execute_batch(migration)?;
            }
            let newest = i64::try_from(MIGRATIONS.len()).unwrap_or(i64::MAX);
            transaction.pragma_update(None, "user_version", newest)?;
            transaction.commit()?;
        }
        let reader = connect(path, key)?;
        reader.pragma_update(None, "query_only", true)?;
        Ok(Self {
            writer: Mutex::new(Some(writer)),
            reader: Mutex::new(Some(reader)),
        })
    }

    /// Reads everything once. Damage would otherwise only show up later.
    pub fn check(&self) -> Result<()> {
        let answer: String =
            self.read(|c| Ok(c.query_row("PRAGMA quick_check(1)", [], |row| row.get(0))?))?;
        (answer == "ok")
            .then_some(())
            .ok_or(ClientError::DatabaseDamaged)
    }

    /// Waits for what is running. Everything later fails with `Closed`.
    pub fn close(&self) {
        drop(lock(&self.reader).take());
        // The last connection moves everything into the main file.
        drop(lock(&self.writer).take());
    }

    pub fn delete(path: &Path) -> Result<()> {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            match std::fs::remove_file(PathBuf::from(name)) {
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                    return Err(error.into());
                }
                _ => {}
            }
        }
        Ok(())
    }

    pub fn read<T>(&self, work: impl FnOnce(&Connection) -> Result<T>) -> Result<T> {
        work(lock(&self.reader).as_ref().ok_or(ClientError::Closed)?)
    }

    /// Everything in `work` becomes visible at once or not at all.
    pub fn write<T>(&self, work: impl FnOnce(&Transaction<'_>) -> Result<T>) -> Result<T> {
        let mut guard = lock(&self.writer);
        let connection = guard.as_mut().ok_or(ClientError::Closed)?;
        let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let result = work(&transaction)?;
        transaction.commit()?;
        Ok(result)
    }
}

/// A panic elsewhere leaves the connection usable, open transactions are rolled back.
fn lock(connection: &Mutex<Option<Connection>>) -> MutexGuard<'_, Option<Connection>> {
    connection.lock().unwrap_or_else(PoisonError::into_inner)
}

fn connect(path: &Path, key: &[u8; 32]) -> Result<Connection> {
    let connection = Connection::open(path)?;
    let pragma = Zeroizing::new(format!("PRAGMA key = \"x'{}'\"", hex::encode(key)));
    connection.execute_batch(&pragma)?;
    connection.busy_timeout(Duration::from_secs(10))?;
    connection.set_prepared_statement_cache_capacity(64);
    // Fails here if the key is wrong.
    connection.query_row("SELECT count(*) FROM sqlite_master", [], |_| Ok(()))?;
    connection.pragma_update(None, "foreign_keys", true)?;
    connection.pragma_update(None, "cache_size", -16_000)?;
    Ok(connection)
}

pub fn meta(connection: &Connection, name: &str) -> Result<Option<String>> {
    Ok(connection
        .prepare_cached("SELECT value FROM meta WHERE name = ?")?
        .query_row([name], |row| row.get(0))
        .optional()?)
}

pub fn set_meta(connection: &Connection, name: &str, value: &str) -> Result<()> {
    connection
        .prepare_cached("INSERT OR REPLACE INTO meta (name, value) VALUES (?, ?)")?
        .execute(params![name, value])?;
    Ok(())
}

pub fn ids(connection: &Connection, sql: &str, bind: impl rusqlite::Params) -> Result<Vec<Id>> {
    let mut statement = connection.prepare_cached(sql)?;
    let rows = statement.query_map(bind, |row| row.get(0))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn is_encrypted_and_stays_when_the_key_differs() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("library.db");
        let database = Database::open(&path, &[1; 32]).unwrap();
        let secret = "a name nobody may find on disk";
        database.write(|t| set_meta(t, "x", secret)).unwrap();
        assert_eq!(database.read(|c| meta(c, "x")).unwrap().unwrap(), secret);
        let is_encrypted = |suffix: &str| {
            let bytes = std::fs::read(format!("{}{suffix}", path.display())).unwrap_or_default();
            !bytes.windows(secret.len()).any(|w| w == secret.as_bytes())
                && !bytes.starts_with(b"SQLite format 3")
        };
        assert!(is_encrypted("") && is_encrypted("-wal"));
        drop(database);

        let reopened = Database::open(&path, &[1; 32]).unwrap();
        assert_eq!(reopened.read(|c| meta(c, "x")).unwrap().unwrap(), secret);
        reopened.close();
        reopened.close();
        assert!(!directory.path().join("library.db-wal").exists());
        assert_eq!(reopened.read(|_| Ok(())), Err(ClientError::Closed));
        assert_eq!(reopened.write(|_| Ok(())), Err(ClientError::Closed));
        assert_eq!(
            Database::open(&path, &[2; 32]).err(),
            Some(ClientError::DatabaseDamaged)
        );
        let again = Database::open(&path, &[1; 32]).unwrap();
        assert_eq!(again.read(|c| meta(c, "x")).unwrap().unwrap(), secret);
    }

    #[test]
    fn a_database_of_the_first_version_keeps_its_content() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("a.db");
        let old = connect(&path, &[1; 32]).unwrap();
        old.execute_batch(SCHEMA).unwrap();
        old.pragma_update(None, "user_version", 1).unwrap();
        old.execute(
            "INSERT INTO local_files (local_id, file_id) VALUES ('x', ?)",
            [Id::random().unwrap()],
        )
        .unwrap();
        drop(old);
        for _ in 0..2 {
            let database = Database::open(&path, &[1; 32]).unwrap();
            let row: String = database
                .read(
                    |c| Ok(c.query_row("SELECT local_id FROM local_files", [], |row| row.get(0))?),
                )
                .unwrap();
            assert_eq!(row, "x");
        }
        let newer = connect(&path, &[1; 32]).unwrap();
        newer.pragma_update(None, "user_version", 99).unwrap();
        drop(newer);
        assert!(matches!(
            Database::open(&path, &[1; 32]),
            Err(ClientError::NewerVersion)
        ));
    }

    #[test]
    fn edits_a_newer_version_has_written_are_found_after_the_update() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("a.db");
        let old = connect(&path, &[1; 32]).unwrap();
        for migration in &MIGRATIONS[..8] {
            old.execute_batch(migration).unwrap();
        }
        old.pragma_update(None, "user_version", 8).unwrap();
        let original = Id::random().unwrap();
        let edited = format!(r#"{{"v":1,"edit":{{"data":"x","original":"{original}"}}}}"#);
        let texts = [Some(edited.as_str()), Some(r#"{"v":1}"#), None];
        for (n, text) in (0_i64..).zip(texts) {
            let id = Id::random().unwrap();
            old.execute(
                "INSERT INTO files (id, owner, own, revision, created_at) VALUES (?1, ?1, 1, 1, ?2)",
                rusqlite::params![id, n],
            )
            .unwrap();
            old.execute(
                "INSERT INTO file_data (id, private, sealed_metadata) VALUES (?, ?, x'')",
                rusqlite::params![id, text],
            )
            .unwrap();
        }
        drop(old);
        let database = Database::open(&path, &[1; 32]).unwrap();
        let found: Vec<Option<Id>> = database
            .read(|c| {
                let mut rows = c.prepare("SELECT edited_from FROM files ORDER BY created_at")?;
                let rows = rows.query_map([], |row| row.get(0))?;
                Ok(rows.collect::<rusqlite::Result<_>>()?)
            })
            .unwrap();
        assert_eq!(found, [Some(original), None, None]);
    }

    #[test]
    fn faces_from_before_are_still_there() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("a.db");
        let old = connect(&path, &[1; 32]).unwrap();
        for migration in &MIGRATIONS[..7] {
            old.execute_batch(migration).unwrap();
        }
        old.pragma_update(None, "user_version", 7).unwrap();
        let (file, anna, ben) = (
            Id::random().unwrap(),
            Id::random().unwrap(),
            Id::random().unwrap(),
        );
        let record = serde_json::json!({
            "v": 1, "kind": "faces", "file_id": file.to_string(), "model": "m1", "scanned_at": 1,
            "faces": {
                "a": {"box": [0.1, 0.2, 0.3, 0.4], "score": 0.5, "embedding": "AAAA",
                    "person": {"value": anna.to_string(), "at": 1},
                    "by_user": {"value": true, "at": 1}, "bad": {"value": true, "at": 1},
                    "rejected": {ben.to_string(): {"value": true, "at": 1},
                        anna.to_string(): {"value": false, "at": 1}}},
                "b": {"box": [0.5, 0.2, 0.3, 0.4], "score": 0.5},
            },
        });
        old.execute(
            "INSERT INTO records (id, album_id, revision, kind, target, json)
             VALUES (?, zeroblob(16), 1, 'faces', ?, ?)",
            rusqlite::params![Id::random().unwrap(), file, record.to_string()],
        )
        .unwrap();
        drop(old);
        let database = Database::open(&path, &[1; 32]).unwrap();
        type Row = (Id, String, Option<Id>, bool, bool, f64, f64, Option<String>);
        let rows: Vec<Row> = database
            .read(|c| {
                let mut rows = c.prepare(
                    "SELECT file_id, face_id, person, by_user, bad, score, height, rejected
                     FROM faces ORDER BY face_id",
                )?;
                let rows = rows.query_map([], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                        row.get(7)?,
                    ))
                })?;
                Ok(rows.collect::<rusqlite::Result<_>>()?)
            })
            .unwrap();
        let (a, b) = ("a".to_owned(), "b".to_owned());
        let rejected = Some(ben.to_string());
        assert_eq!(
            rows,
            [
                (file, a, Some(anna), true, true, 0.5, 0.4, rejected),
                (file, b, None, false, false, 0.5, 0.4, None),
            ]
        );
        let model: String = database
            .read(|c| Ok(c.query_row("SELECT model FROM face_scans", [], |row| row.get(0))?))
            .unwrap();
        assert_eq!(model, "m1");
    }

    #[test]
    fn a_failed_write_leaves_nothing_behind() {
        let directory = tempfile::tempdir().unwrap();
        let database = Database::open(&directory.path().join("a.db"), &[1; 32]).unwrap();
        let result: Result<()> = database.write(|t| {
            set_meta(t, "x", "1")?;
            Err(ClientError::NotFound)
        });
        assert!(result.is_err());
        assert_eq!(database.read(|c| meta(c, "x")).unwrap(), None);
    }
}
