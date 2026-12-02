-- Multi-tenant foundations next to the single-tenant API v1 (expand phase).
--
-- Adds the accounts, organizations, credentials, vaults and audit tables of
-- the multi-tenant server and attaches the existing run data to a seeded
-- `local` organization. Nothing is removed: API v1 keeps reading and writing
-- `runs.vault` and `captured_files.storage_path`; API v2 (added behind a flag
-- in later changes) uses `vault_id` and `storage_key`. The legacy columns, the
-- sync trigger and the `runs.id` primary key move to `(org_id, id)` in the
-- contract step once v1 is removed. See ut-issl/capsula#1352.
--
-- Tenancy model: an organization (lab or personal space) owns vaults
-- (projects), vaults own runs. Every org-scoped row carries `org_id`, and the
-- rows below a run are tied to it through composite foreign keys that include
-- `org_id`, so a run can never reference data of another organization.

-- Accounts ------------------------------------------------------------------

CREATE TABLE users (
    id UUID PRIMARY KEY,
    -- Also the slug of the user's personal organization.
    slug TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL,
    primary_email TEXT,
    accepted_terms_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- One row per identity-provider account linked to a user.
CREATE TABLE identities (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    provider TEXT NOT NULL CHECK (provider IN ('google', 'github')),
    subject TEXT NOT NULL,
    email TEXT,
    email_verified BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (provider, subject)
);

CREATE INDEX idx_identities_user ON identities(user_id);

-- Organizations and membership ----------------------------------------------

CREATE TABLE organizations (
    id UUID PRIMARY KEY,
    slug TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('personal', 'team')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at TIMESTAMPTZ
);

-- The organization that owns everything API v1 stores. In `dev` auth mode
-- every caller is its owner. The id is fixed so that code can refer to it.
INSERT INTO organizations (id, slug, name, kind)
VALUES ('00000000-0000-0000-0000-000000000001', 'local', 'Local', 'team');

-- Access to an organization is decided only by this table.
CREATE TABLE memberships (
    org_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role TEXT NOT NULL CHECK (role IN ('owner', 'member')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (org_id, user_id)
);

CREATE INDEX idx_memberships_user ON memberships(user_id);

-- Serialize owner reductions on the active team row so that concurrent
-- removals or demotions cannot leave a team without an owner. Updating the
-- row also forces a serialization failure for conflicting repeatable-read
-- transactions. Personal and soft-deleted organizations are exempt so that
-- accounts and organizations can be cleaned up.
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
    WHERE id = OLD.org_id AND kind = 'team' AND deleted_at IS NULL
      AND id <> '00000000-0000-0000-0000-000000000001';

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

-- Invitation links. Only the hash of the code is stored.
CREATE TABLE invitations (
    id UUID PRIMARY KEY,
    org_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    created_by UUID REFERENCES users(id) ON DELETE SET NULL,
    code_hash TEXT NOT NULL UNIQUE,
    expires_at TIMESTAMPTZ NOT NULL,
    max_uses INTEGER,
    uses INTEGER NOT NULL DEFAULT 0,
    revoked_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT invitations_use_limit_check CHECK (
        uses >= 0 AND (max_uses IS NULL OR (max_uses > 0 AND uses <= max_uses))
    )
);

CREATE INDEX idx_invitations_org ON invitations(org_id);

-- Credentials ---------------------------------------------------------------

-- SSH public keys registered for `capsula login`.
CREATE TABLE ssh_keys (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    -- SHA-256 fingerprint (`SHA256:...`). A key belongs to at most one user.
    fingerprint TEXT NOT NULL UNIQUE,
    public_key TEXT NOT NULL,
    title TEXT NOT NULL,
    source TEXT NOT NULL CHECK (source IN ('manual', 'github')),
    last_used_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- Lets `api_tokens` reference a key together with its owner.
    CONSTRAINT ssh_keys_user_key_unique UNIQUE (user_id, id)
);

CREATE INDEX idx_ssh_keys_user ON ssh_keys(user_id);

-- Single-use nonces issued by `POST /api/v2/auth/ssh/challenge`.
CREATE TABLE auth_challenges (
    nonce TEXT PRIMARY KEY,
    fingerprint TEXT NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    used_at TIMESTAMPTZ
);

-- Bearer tokens. `login` tokens are short-lived and issued through an SSH key
-- of the same user (deleting the key revokes them through the cascade);
-- `manual` tokens are long-lived tokens created in the web UI for CI and
-- scripts.
CREATE TABLE api_tokens (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('login', 'manual')),
    ssh_key_id UUID,
    name TEXT NOT NULL,
    -- Public, non-secret prefix shown in the UI to identify the token.
    prefix TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    last_used_at TIMESTAMPTZ,
    expires_at TIMESTAMPTZ,
    revoked_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT api_tokens_own_key
        FOREIGN KEY (user_id, ssh_key_id) REFERENCES ssh_keys (user_id, id) ON DELETE CASCADE,
    CONSTRAINT api_tokens_kind_credentials_check CHECK (
        (kind = 'login' AND ssh_key_id IS NOT NULL AND expires_at IS NOT NULL)
        OR (kind = 'manual' AND ssh_key_id IS NULL)
    )
);

CREATE INDEX idx_api_tokens_user ON api_tokens(user_id);
-- Support cascading from SSH keys without scanning a user's manual tokens.
CREATE INDEX idx_api_tokens_ssh_key ON api_tokens (user_id, ssh_key_id)
    WHERE ssh_key_id IS NOT NULL;

-- Browser sessions.
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_sessions_user ON sessions(user_id);

-- Vaults --------------------------------------------------------------------

CREATE TABLE vaults (
    id UUID PRIMARY KEY,
    org_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (org_id, name),
    -- Lets `runs` reference the vault together with its org.
    UNIQUE (org_id, id)
);

-- Every vault name API v1 has stored so far becomes a vault of `local`.
INSERT INTO vaults (id, org_id, name)
SELECT gen_random_uuid(), '00000000-0000-0000-0000-000000000001', vault
FROM (SELECT DISTINCT vault FROM runs) AS existing;

-- Runs ----------------------------------------------------------------------

ALTER TABLE runs
    ADD COLUMN org_id UUID NOT NULL
        DEFAULT '00000000-0000-0000-0000-000000000001'
        REFERENCES organizations(id) ON DELETE CASCADE,
    ADD COLUMN vault_id UUID,
    ADD COLUMN pushed_by_user_id UUID REFERENCES users(id) ON DELETE SET NULL;

UPDATE runs r
SET vault_id = v.id
FROM vaults v
WHERE v.org_id = r.org_id AND v.name = r.vault;

ALTER TABLE runs
    ALTER COLUMN vault_id SET NOT NULL,
    -- `runs.id` stays the primary key while API v1 exists; this unique key is
    -- what the composite foreign keys below reference and what becomes the
    -- primary key in the contract step.
    ADD CONSTRAINT runs_org_id_id_unique UNIQUE (org_id, id),
    ADD CONSTRAINT runs_org_vault_fkey
        FOREIGN KEY (org_id, vault_id) REFERENCES vaults(org_id, id) ON DELETE CASCADE;

CREATE INDEX idx_runs_org_timestamp ON runs(org_id, timestamp DESC);
CREATE INDEX idx_runs_vault_id_timestamp ON runs(vault_id, timestamp DESC);
CREATE INDEX idx_runs_pushed_by ON runs(pushed_by_user_id);

-- Keep the legacy `vault` name and the `vault_id` reference consistent while
-- both APIs write runs: API v1 supplies the name (the vault is created on
-- first use), API v2 supplies the id. Removed in the contract step.
CREATE FUNCTION runs_sync_vault() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.vault_id IS NULL THEN
        IF NEW.vault IS NULL THEN
            RAISE EXCEPTION 'runs.vault or runs.vault_id must be set'
                USING ERRCODE = 'not_null_violation', COLUMN = 'vault_id';
        END IF;
        INSERT INTO vaults (id, org_id, name)
        VALUES (gen_random_uuid(), NEW.org_id, NEW.vault)
        ON CONFLICT (org_id, name) DO UPDATE SET name = EXCLUDED.name
        RETURNING id INTO NEW.vault_id;
    ELSE
        SELECT name INTO NEW.vault
        FROM vaults
        WHERE org_id = NEW.org_id AND id = NEW.vault_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'vault % does not belong to organization %', NEW.vault_id, NEW.org_id
                USING ERRCODE = 'foreign_key_violation', CONSTRAINT = 'runs_org_vault_fkey';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER runs_sync_vault
BEFORE INSERT OR UPDATE OF vault, vault_id, org_id ON runs
FOR EACH ROW EXECUTE FUNCTION runs_sync_vault();

-- Hook outputs --------------------------------------------------------------

-- Row ids become 64-bit, as in the target data model.
ALTER TABLE run_outputs ALTER COLUMN id TYPE BIGINT;
ALTER SEQUENCE run_outputs_id_seq AS BIGINT;

ALTER TABLE run_outputs
    ADD COLUMN org_id UUID NOT NULL DEFAULT '00000000-0000-0000-0000-000000000001',
    ADD CONSTRAINT run_outputs_org_run_fkey
        FOREIGN KEY (org_id, run_id) REFERENCES runs(org_id, id) ON DELETE CASCADE,
    ADD CONSTRAINT run_outputs_org_run_phase_hook_index_unique
        UNIQUE (org_id, run_id, phase, hook_index),
    ADD CONSTRAINT run_outputs_hook_index_check CHECK (hook_index >= 0);

CREATE INDEX idx_run_outputs_org_hook ON run_outputs(org_id, hook_id);

-- Captured files --------------------------------------------------------------

-- API v1 stores the content under `storage_path` on the server's disk; API v2
-- stores it in object storage under `storage_key`
-- (`{org_id}/sha256/{hash[0..2]}/{hash[2..4]}/{hash}`). A row has one of the
-- two until the contract step drops `storage_path`.
ALTER TABLE captured_files ALTER COLUMN id TYPE BIGINT;
ALTER SEQUENCE captured_files_id_seq AS BIGINT;

ALTER TABLE captured_files
    ADD COLUMN org_id UUID NOT NULL DEFAULT '00000000-0000-0000-0000-000000000001',
    ADD COLUMN storage_key TEXT,
    ALTER COLUMN storage_path DROP NOT NULL,
    ADD CONSTRAINT captured_files_org_run_fkey
        FOREIGN KEY (org_id, run_id) REFERENCES runs(org_id, id) ON DELETE CASCADE,
    ADD CONSTRAINT captured_files_org_run_path_unique UNIQUE (org_id, run_id, path),
    ADD CONSTRAINT captured_files_size_check CHECK (size >= 0),
    ADD CONSTRAINT captured_files_location_check CHECK (
        storage_key IS NOT NULL OR storage_path IS NOT NULL
    ),
    -- The key and digest must describe the same blob in the row's organization.
    ADD CONSTRAINT captured_files_blob_key_check CHECK (
        storage_key IS NULL OR (
            hash ~ '^[0-9a-f]{64}$'
            AND storage_key = org_id::text || '/sha256/' || substr(hash, 1, 2)
                || '/' || substr(hash, 3, 2) || '/' || hash
        )
    );

-- Finding the other runs that still reference an object before deleting it.
CREATE INDEX idx_captured_files_org_storage_key ON captured_files(org_id, storage_key)
    WHERE storage_key IS NOT NULL;

-- Audit log -----------------------------------------------------------------

-- Rows outlive the org or user they refer to; the references become NULL and
-- `detail` keeps what is needed to read the entry.
CREATE TABLE audit_logs (
    id BIGSERIAL PRIMARY KEY,
    org_id UUID REFERENCES organizations(id) ON DELETE SET NULL,
    actor_user_id UUID REFERENCES users(id) ON DELETE SET NULL,
    action TEXT NOT NULL,
    target TEXT,
    detail JSONB,
    at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_audit_logs_org_at ON audit_logs(org_id, at DESC);
