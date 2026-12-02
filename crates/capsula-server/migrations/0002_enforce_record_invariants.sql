-- A login token is tied to the SSH key of the user it authenticates.
ALTER TABLE ssh_keys
    ADD CONSTRAINT ssh_keys_user_key_unique UNIQUE (user_id, id);

ALTER TABLE api_tokens
    DROP CONSTRAINT api_tokens_ssh_key_id_fkey,
    ADD CONSTRAINT api_tokens_own_key
        FOREIGN KEY (user_id, ssh_key_id) REFERENCES ssh_keys (user_id, id) ON DELETE CASCADE,
    ADD CONSTRAINT api_tokens_kind_credentials_check CHECK (
        (kind = 'login' AND ssh_key_id IS NOT NULL AND expires_at IS NOT NULL)
        OR (kind = 'manual' AND ssh_key_id IS NULL)
    );

-- Support cascading from SSH keys without scanning a user's manual tokens.
CREATE INDEX idx_api_tokens_ssh_key ON api_tokens (user_id, ssh_key_id)
    WHERE ssh_key_id IS NOT NULL;

ALTER TABLE invitations
    ADD CONSTRAINT invitations_use_limit_check CHECK (
        uses >= 0 AND (max_uses IS NULL OR (max_uses > 0 AND uses <= max_uses))
    );

ALTER TABLE run_outputs
    ADD CONSTRAINT run_outputs_hook_index_check CHECK (hook_index >= 0);

-- The key and digest must describe the same blob in the row's organization.
ALTER TABLE captured_files
    ADD CONSTRAINT captured_files_size_check CHECK (size >= 0),
    ADD CONSTRAINT captured_files_blob_key_check CHECK (
        hash ~ '^[0-9a-f]{64}$'
        AND storage_key = org_id::text || '/sha256/' || substr(hash, 1, 2)
            || '/' || substr(hash, 3, 2) || '/' || hash
    );

-- Serialize owner reductions on the active team row. Updating the row also
-- forces a serialization failure for conflicting repeatable-read transactions.
CREATE FUNCTION enforce_team_owner() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.role <> 'owner' THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.role = 'owner' THEN
        RETURN NULL;
    END IF;

    UPDATE organizations
    SET deleted_at = NULL
    WHERE id = OLD.org_id AND kind = 'team' AND deleted_at IS NULL;

    IF FOUND AND NOT EXISTS (
        SELECT 1 FROM memberships WHERE org_id = OLD.org_id AND role = 'owner'
    ) THEN
        RAISE EXCEPTION 'an active team must keep an owner'
            USING ERRCODE = 'check_violation', CONSTRAINT = 'memberships_last_team_owner';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER memberships_preserve_team_owner
AFTER DELETE OR UPDATE OF role ON memberships
FOR EACH ROW EXECUTE FUNCTION enforce_team_owner();
