-- Photos from guests wait in the inbox until their owner looks at them, which can be tens of
-- thousands. They now count as used, so that only running uploads have to be added up.
UPDATE accounts a SET used_bytes = used_bytes + (
    SELECT COALESCE(sum(size), 0)::bigint FROM uploads u
    WHERE u.account_id = a.id AND u.inbox_id IS NOT NULL);

CREATE INDEX uploads_inbox ON uploads (account_id, inbox_id);
DROP INDEX uploads_account;
