-- When the oldest open note was left. A failed write can only have left newer files.
ALTER TABLE repairs ADD COLUMN noted_at bigint;
UPDATE repairs SET noted_at = created_at;
ALTER TABLE repairs ALTER COLUMN noted_at SET NOT NULL;

-- What this server deleted from the storage on purpose. Without an entry here a file that is
-- only in the second copy counts as lost, not as deleted. Kept until the copy has seen it.
CREATE TABLE deleted_files (
    path text PRIMARY KEY,
    deleted_at bigint NOT NULL
);

-- The code itself can be derived again from the seed, so that asking twice does not make the
-- first mail useless.
DELETE FROM email_codes;
ALTER TABLE email_codes DROP COLUMN code_hash, ADD COLUMN seed bytea NOT NULL;

-- Where an account was used before, as a keyed hash of the address. Someone else's wrong
-- passwords do not lock these out.
CREATE TABLE known_networks (
    account_id bytea NOT NULL REFERENCES accounts ON DELETE CASCADE,
    network_hash bytea NOT NULL,
    last_used_at bigint NOT NULL,
    PRIMARY KEY (account_id, network_hash)
);
CREATE INDEX known_networks_last_used ON known_networks (last_used_at);

-- Once the contact has fetched the recovery key, refusing the request comes too late.
ALTER TABLE trusted_contacts ADD COLUMN claimed_at bigint;

-- The owner does not want SSO to open this account.
ALTER TABLE accounts ADD COLUMN sso_refused boolean NOT NULL DEFAULT false;

CREATE INDEX inbox_order ON inbox (owner_id, created_at, id);
