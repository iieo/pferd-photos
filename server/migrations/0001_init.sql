-- IDs are 16 random bytes, times are Unix milliseconds. Columns named sealed_* are opaque
-- to the server.

CREATE TABLE settings (
    name text PRIMARY KEY,
    value bytea NOT NULL
);

CREATE TABLE accounts (
    id bytea PRIMARY KEY CHECK (octet_length(id) = 16),
    -- NULL after `server recover`, until someone proves the recovery key.
    email text UNIQUE,
    login_hash bytea,
    password_slot jsonb,
    storage_record jsonb NOT NULL,
    public_identity bytea NOT NULL,
    oidc_issuer text,
    oidc_subject text,
    quota_bytes bigint CHECK (quota_bytes >= 0),
    used_bytes bigint NOT NULL DEFAULT 0,
    change_seq bigint NOT NULL DEFAULT 0,
    change_epoch bytea NOT NULL,
    created_at bigint NOT NULL,
    CHECK ((email IS NULL) = (login_hash IS NULL) AND (email IS NULL) = (password_slot IS NULL)),
    UNIQUE (oidc_issuer, oidc_subject)
);

CREATE TABLE invites (
    code_hash bytea PRIMARY KEY,
    email text NOT NULL UNIQUE,
    expires_at bigint NOT NULL
);

CREATE TABLE email_codes (
    email text NOT NULL,
    purpose text NOT NULL,
    -- Set when the operator made the code for one particular account.
    account_id bytea,
    code_hash bytea NOT NULL,
    attempts_left integer NOT NULL,
    expires_at bigint NOT NULL,
    PRIMARY KEY (email, purpose)
);

CREATE TABLE sessions (
    id bytea PRIMARY KEY,
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    token_hash bytea NOT NULL UNIQUE,
    device_name text NOT NULL,
    created_at bigint NOT NULL,
    last_used_at bigint NOT NULL,
    fresh_until bigint NOT NULL
);
CREATE INDEX sessions_account ON sessions (account_id);
CREATE INDEX sessions_last_used ON sessions (last_used_at);

CREATE TABLE passkeys (
    id bytea PRIMARY KEY,
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    name text NOT NULL,
    credential jsonb NOT NULL,
    created_at bigint NOT NULL
);
CREATE INDEX passkeys_account ON passkeys (account_id);

-- One-time state between two requests: passkeys, recovery and SSO.
CREATE TABLE challenges (
    id_hash bytea PRIMARY KEY,
    kind text NOT NULL,
    account_id bytea REFERENCES accounts ON DELETE CASCADE,
    state jsonb NOT NULL,
    expires_at bigint NOT NULL
);
CREATE INDEX challenges_expires ON challenges (expires_at);

-- Objects whose files in storage may be ahead of or behind the database, see repair.rs.
-- Leave it out of backups: an old note could make the server remove newer files.
CREATE TABLE repairs (
    owner_id bytea NOT NULL,
    kind smallint NOT NULL,
    object_id bytea NOT NULL,
    careful boolean NOT NULL DEFAULT false,
    -- Left while an older note was still open. It outlives the next commit.
    again boolean NOT NULL DEFAULT false,
    -- The object itself was to be deleted.
    removed boolean NOT NULL DEFAULT false,
    created_at bigint NOT NULL,
    PRIMARY KEY (owner_id, kind, object_id)
);

CREATE TABLE changes (
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    kind smallint NOT NULL,
    a bytea NOT NULL,
    b bytea NOT NULL,
    seq bigint NOT NULL,
    PRIMARY KEY (account_id, kind, a, b)
);
CREATE UNIQUE INDEX changes_seq ON changes (account_id, seq);

CREATE TABLE files (
    id bytea PRIMARY KEY,
    owner_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    revision bigint NOT NULL,
    content_id bytea,
    sealed_key bytea NOT NULL,
    sealed_metadata bytea NOT NULL,
    created_at bigint NOT NULL,
    trashed_at bigint
);
CREATE UNIQUE INDEX files_content ON files (owner_id, content_id) WHERE trashed_at IS NULL;
CREATE INDEX files_trashed ON files (trashed_at) WHERE trashed_at IS NOT NULL;

CREATE TABLE blobs (
    file_id bytea NOT NULL REFERENCES files ON DELETE CASCADE,
    kind text NOT NULL,
    blob_id bytea NOT NULL,
    size bigint NOT NULL,
    PRIMARY KEY (file_id, kind)
);

CREATE TABLE albums (
    id bytea PRIMARY KEY,
    owner_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    revision bigint NOT NULL,
    -- Names the album key in storage, so that an interrupted key change is not half visible.
    key_id bytea NOT NULL,
    -- The album revision that introduced the current key.
    key_revision bigint NOT NULL,
    sealed_key bytea NOT NULL,
    sealed_metadata bytea NOT NULL,
    created_at bigint NOT NULL
);
CREATE INDEX albums_owner ON albums (owner_id);

CREATE TABLE album_members (
    album_id bytea NOT NULL REFERENCES albums ON DELETE CASCADE,
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    role text NOT NULL CHECK (role IN ('viewer', 'contributor')),
    shared_key bytea NOT NULL,
    PRIMARY KEY (album_id, account_id)
);
CREATE INDEX album_members_account ON album_members (account_id);

CREATE TABLE album_entries (
    album_id bytea NOT NULL REFERENCES albums ON DELETE CASCADE,
    file_id bytea NOT NULL REFERENCES files ON DELETE CASCADE,
    sealed_file_key bytea NOT NULL,
    added_at bigint NOT NULL,
    PRIMARY KEY (album_id, file_id)
);
CREATE INDEX album_entries_file ON album_entries (file_id);
CREATE INDEX album_entries_order ON album_entries (album_id, added_at, file_id);

-- Who may see what. Every permission check goes through these two views.
CREATE VIEW album_access AS
    SELECT id AS album_id, owner_id AS account_id, 'owner' AS role FROM albums
    UNION ALL
    SELECT album_id, account_id, role FROM album_members;

CREATE VIEW shared_file_access AS
    SELECT e.file_id, a.account_id, e.album_id
    FROM album_entries e
    JOIN album_access a ON a.album_id = e.album_id
    JOIN files f ON f.id = e.file_id AND f.trashed_at IS NULL;

CREATE TABLE records (
    -- The account for private records, otherwise the album.
    container_id bytea NOT NULL,
    id bytea NOT NULL,
    account_id bytea REFERENCES accounts ON DELETE CASCADE,
    album_id bytea REFERENCES albums ON DELETE CASCADE,
    author_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    revision bigint NOT NULL,
    -- NULL once deleted.
    sealed bytea,
    PRIMARY KEY (container_id, id),
    CHECK ((account_id IS NULL) <> (album_id IS NULL))
);
CREATE INDEX records_album ON records (album_id);
CREATE INDEX records_author ON records (author_id);
CREATE INDEX records_account ON records (account_id);

CREATE TABLE links (
    id bytea PRIMARY KEY,
    album_id bytea NOT NULL REFERENCES albums ON DELETE CASCADE,
    sealed_label bytea NOT NULL,
    sealed_secret bytea NOT NULL,
    sealed_album_key bytea NOT NULL,
    password jsonb,
    access_hash bytea NOT NULL,
    expires_at bigint,
    allow_upload boolean NOT NULL,
    upload_limit integer,
    uploads_used integer NOT NULL DEFAULT 0,
    views bigint NOT NULL DEFAULT 0,
    created_at bigint NOT NULL
);
CREATE INDEX links_album ON links (album_id);

CREATE TABLE link_sessions (
    token_hash bytea PRIMARY KEY,
    link_id bytea NOT NULL REFERENCES links ON DELETE CASCADE,
    expires_at bigint NOT NULL
);

CREATE TABLE inbox (
    owner_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    id bytea NOT NULL,
    link_id bytea NOT NULL,
    album_id bytea NOT NULL,
    guest_key bytea NOT NULL,
    sealed_metadata bytea NOT NULL,
    created_at bigint NOT NULL,
    PRIMARY KEY (owner_id, id)
);

CREATE TABLE uploads (
    id bytea PRIMARY KEY,
    -- Whose quota it counts against. For guests that is the owner of the link.
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    link_id bytea,
    size bigint NOT NULL CHECK (size > 0),
    completed boolean NOT NULL DEFAULT false,
    inbox_id bytea,
    inbox_kind text,
    created_at bigint NOT NULL,
    -- When the last part arrived.
    active_at bigint NOT NULL,
    FOREIGN KEY (account_id, inbox_id) REFERENCES inbox (owner_id, id)
);
CREATE INDEX uploads_account ON uploads (account_id);
CREATE INDEX uploads_link ON uploads (link_id) WHERE link_id IS NOT NULL;

CREATE TABLE upload_parts (
    upload_id bytea NOT NULL REFERENCES uploads ON DELETE CASCADE,
    n integer NOT NULL,
    PRIMARY KEY (upload_id, n)
);

CREATE TABLE trusted_contacts (
    owner_id bytea PRIMARY KEY REFERENCES accounts ON DELETE CASCADE,
    contact_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    wait_days integer NOT NULL CHECK (wait_days BETWEEN 7 AND 60),
    shared_recovery_key bytea NOT NULL,
    requested_at bigint,
    reminded_at bigint,
    rejected_at bigint,
    CHECK (owner_id <> contact_id)
);
CREATE INDEX trusted_contacts_contact ON trusted_contacts (contact_id);

CREATE TABLE tv_sessions (
    code text PRIMARY KEY,
    token_hash bytea NOT NULL UNIQUE,
    public_key bytea NOT NULL,
    account_id bytea REFERENCES accounts ON DELETE CASCADE,
    album_id bytea REFERENCES albums ON DELETE CASCADE,
    sealed_album_key bytea,
    expires_at bigint NOT NULL
);
