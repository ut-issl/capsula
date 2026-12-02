# Capsula Server

A web server for storing, browsing, and managing Capsula runs with a PostgreSQL database backend.

## Features

- Web UI for browsing runs and vaults
- REST API for programmatic access
- File upload and storage for captured files
- Hook output storage (pre-run and post-run)
- Vault organization
- Pagination support

## Prerequisites

- PostgreSQL 13 or higher
- Rust 1.91 or higher (for building from source)

## Database Setup

1. Create a PostgreSQL database:

```bash
createdb capsula
```

2. The server will automatically run migrations on startup to create the required tables.

## Running the Server

### From Source

```bash
# Basic usage with database URL
cargo run -p capsula-server -- --database-url "postgresql://localhost/capsula"

# Or use environment variable
export DATABASE_URL="postgresql://localhost/capsula"
cargo run -p capsula-server

# Custom host and port
cargo run -p capsula-server -- \
  --host 0.0.0.0 \
  --port 8080 \
  --database-url "postgresql://localhost/capsula"

# All options
cargo run -p capsula-server -- \
  --host 0.0.0.0 \
  --port 8080 \
  --database-url "postgresql://localhost/capsula" \
  --storage-path /var/lib/capsula/storage \
  --max-connections 10 \
  --log-level debug
```

The server will start on `http://127.0.0.1:8500` by default.

### Local development with Docker Compose

`compose.yaml` at the repository root defines the services the server depends on:

- `postgres`: PostgreSQL.
- `s3`: an S3-compatible object storage ([versitygw](https://github.com/versity/versitygw)) serving a Docker volume. The bucket named by `S3_BUCKET` is created when the service starts. This service is for development and tests only; use a managed S3-compatible service in production.
- `app`: the server itself, built from `Dockerfile`.

The `just` recipes read their settings from `.env.server`, which is ignored by Git:

```bash
cp .env.server.example .env.server   # adjust ports and credentials if needed
just start-deps                      # PostgreSQL + object storage, waits until healthy
just serve                           # cargo run -p capsula-server with .env.server loaded
just stop-deps                       # stop every compose service
```

`just start-deps` requires [`dotenvx`](https://dotenvx.com/) and Docker. The object storage listens on `S3_PORT` (default `7070`) and accepts the credentials from `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`; `.env.server.example` points `AWS_ENDPOINT_URL` at it and sets `AWS_ALLOW_HTTP=true`, which is only acceptable locally.

Without `just`, the same can be done with Docker Compose directly:

```bash
docker compose --env-file .env.server up postgres s3 --detach --wait
dotenvx run -f .env.server -- cargo run -p capsula-server -- \
  --database-url "postgresql://capsula:capsula_dev@localhost:5432/capsula"
```

## Command Line Options

You can view all available options with `--help` (`-h` for the short form):

```bash
cargo run -p capsula-server -- -h
```

```
Web server for managing and viewing Capsula runs

Usage: capsula-server [OPTIONS] --database-url <DATABASE_URL>

Options:
  -H, --host <HOST>
          Host to bind to [env: CAPSULA_HOST=] [default: 127.0.0.1]
  -p, --port <PORT>
          Port to bind to [env: CAPSULA_PORT=] [default: 8500]
      --public-url <PUBLIC_URL>
          Public base URL of this server, used for OAuth callbacks and absolute links (for example `https://capsula.example.com`). Required with `--auth-mode oidc` [env: CAPSULA_PUBLIC_URL=]
  -d, --database-url <DATABASE_URL>
          PostgreSQL connection string [env: DATABASE_URL]
      --max-connections <MAX_CONNECTIONS>
          Maximum database connections [env: CAPSULA_MAX_CONNECTIONS=] [default: 5]
  -s, --storage-path <STORAGE_PATH>
          Storage directory for files uploaded through API v1 [env: STORAGE_PATH=] [default: ./storage]
      --storage-url <STORAGE_URL>
          Object storage for files uploaded through API v2: `s3://bucket[/prefix]` (settings from the `AWS_*` environment variables) or `file:///path` (development and tests only) [env: CAPSULA_STORAGE_URL=]
      --auth-mode <AUTH_MODE>
          How callers are authenticated [env: CAPSULA_AUTH_MODE=] [default: dev] [possible values: dev, oidc]
      --oidc-issuer-url <OIDC_ISSUER_URL>
          OIDC issuer URL for browser login (for example `https://accounts.google.com`) [env: CAPSULA_OIDC_ISSUER_URL=]
      --oidc-client-id <OIDC_CLIENT_ID>
          OIDC client id [env: CAPSULA_OIDC_CLIENT_ID=]
      --oidc-client-secret <OIDC_CLIENT_SECRET>
          OIDC client secret [env: CAPSULA_OIDC_CLIENT_SECRET]
      --github-client-id <GITHUB_CLIENT_ID>
          GitHub OAuth App client id [env: CAPSULA_GITHUB_CLIENT_ID=]
      --github-client-secret <GITHUB_CLIENT_SECRET>
          GitHub OAuth App client secret [env: CAPSULA_GITHUB_CLIENT_SECRET]
  -l, --log-level <LOG_LEVEL>
          Log level (error, warn, info, debug, trace) [env: RUST_LOG=] [default: info]
      --max-body-size <MAX_BODY_SIZE>
          Maximum body size for uploads in bytes (default: 100MB) [env: CAPSULA_MAX_BODY_SIZE=] [default: 104857600]
  -h, --help
          Print help (see more with '--help')
  -V, --version
          Print version
```

## Configuration

The server can be configured via **command-line flags** or **environment variables**. Command-line flags take precedence over environment variables.

**Priority order:** CLI flags > Environment variables > Default values

### Configuration Options

| CLI Flag | Short | Environment Variable | Default | Description |
|----------|-------|---------------------|---------|-------------|
| `--host` | `-H` | `CAPSULA_HOST` | `127.0.0.1` | Host to bind to |
| `--port` | `-p` | `CAPSULA_PORT` | `8500` | Port to bind to |
| `--public-url` | | `CAPSULA_PUBLIC_URL` | (none) | Public base URL of the server (`https://capsula.example.com`), used for OAuth callbacks and absolute links. Required with `--auth-mode oidc` |
| `--database-url` | `-d` | `DATABASE_URL` | (required) | PostgreSQL connection string |
| `--max-connections` | | `CAPSULA_MAX_CONNECTIONS` | `5` | Database connection pool size (at least 1) |
| `--storage-path` | `-s` | `STORAGE_PATH` | `./storage` | Directory for files uploaded through API v1 |
| `--storage-url` | | `CAPSULA_STORAGE_URL` | (none) | Object storage for files uploaded through API v2: `s3://bucket[/prefix]` or `file:///path` (development and tests only). See [Object Storage](#object-storage) |
| `--auth-mode` | | `CAPSULA_AUTH_MODE` | `dev` | `dev` (no authentication, today's behavior) or `oidc` (browser login + Bearer tokens; not available yet, the server refuses to start) |
| `--oidc-issuer-url` | | `CAPSULA_OIDC_ISSUER_URL` | (none) | OIDC issuer for browser login, for example `https://accounts.google.com`. Set together with the OIDC client id and secret |
| `--oidc-client-id` | | `CAPSULA_OIDC_CLIENT_ID` | (none) | OIDC client id |
| `--oidc-client-secret` | | `CAPSULA_OIDC_CLIENT_SECRET` | (none) | OIDC client secret |
| `--github-client-id` | | `CAPSULA_GITHUB_CLIENT_ID` | (none) | GitHub OAuth App client id. Set together with the secret |
| `--github-client-secret` | | `CAPSULA_GITHUB_CLIENT_SECRET` | (none) | GitHub OAuth App client secret |
| `--log-level` | `-l` | `RUST_LOG` | `info` | Logging level |
| `--max-body-size` | | `CAPSULA_MAX_BODY_SIZE` | `104857600` | Maximum upload body size in bytes (default: 100MB) |

The options for API v2 (`--storage-url`, `--auth-mode`, `--public-url` and the identity providers) are parsed and validated ahead of the multi-tenant server ([ut-issl/capsula#1352](https://github.com/ut-issl/capsula/issues/1352)); the current API v1 only uses `--storage-path`. In `oidc` mode `--public-url` and at least one identity provider (all three `CAPSULA_OIDC_*` variables, or both `CAPSULA_GITHUB_*` variables) are required, and a partially configured provider is rejected in every mode. Secrets are never printed: `--help` hides their values and the `Debug` output of the configuration redacts them.

### Configuration Examples

**Using CLI flags only:**

```bash
capsula-server \
  --host 0.0.0.0 \
  --port 8080 \
  --database-url "postgresql://localhost/capsula" \
  --storage-path /data/storage \
  --log-level debug \
  --max-body-size 209715200  # 200MB
```

**Using environment variables only:**

```bash
export DATABASE_URL="postgresql://localhost/capsula"
export CAPSULA_HOST="0.0.0.0"
export CAPSULA_PORT="8080"
export STORAGE_PATH="/data/storage"
export RUST_LOG="debug"
export CAPSULA_MAX_BODY_SIZE="209715200"  # 200MB
capsula-server
```

**Mixed (CLI overrides environment):**

```bash
export DATABASE_URL="postgresql://localhost/capsula"
export CAPSULA_PORT="8080"
# Override port with CLI flag
capsula-server --port 9000  # Will use port 9000, not 8080
```

## Object Storage

Captured files are stored in an object store through the [`object_store`](https://docs.rs/object_store) crate. The backend is selected by `CAPSULA_STORAGE_URL` / `--storage-url`. API v1 keeps writing to `STORAGE_PATH`; the object store is used by API v2, which is added behind a flag in later changes:

| URL | Backend | Use |
|-----|---------|-----|
| `s3://bucket` or `s3://bucket/prefix` | Any S3-compatible service (AWS S3, Cloudflare R2, Google Cloud Storage in S3 mode, versitygw, ...) | Production |
| `file:///absolute/path` | A local directory, created if missing | Development and tests only; not supported in production |

S3 settings come from the standard AWS SDK environment variables, read by `object_store`: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`, `AWS_ENDPOINT_URL`, and `AWS_ALLOW_HTTP` (set to `true` only for local plain-HTTP endpoints). When no static credentials are set, the instance metadata service (IAM roles) and web identity tokens (`AWS_WEB_IDENTITY_TOKEN_FILE`) are used. Profile files under `~/.aws/` are not read.

Captured files are stored content-addressed per organization under the key `{org_id}/sha256/{hash[0..2]}/{hash[2..4]}/{hash}`, where `hash` is the lowercase hex SHA-256 of the content. Identical content uploaded by two organizations is stored twice: deduplication never crosses an organization. A `s3://bucket/prefix` URL prepends `prefix/` to every key.

## API Endpoints

### Runs

- `GET /api/v1/runs` - List all runs
  - Query params: `vault`, `limit`, `offset`
- `POST /api/v1/runs` - Create a new run
- `GET /api/v1/runs/{id}` - Get run details
- `GET /api/v1/runs/{id}/files/{path}` - Download captured file
- `POST /api/v1/upload` - Upload files and hook outputs for a run

### Vaults

- `GET /api/v1/vaults` - List all vaults
- `GET /api/v1/vaults/{name}` - Get vault info

### Health Check

- `GET /health` - Database health check (HTTP 200 when reachable, HTTP 503 on failure)

## Web UI

- `/` - Home page
- `/vaults` - List all vaults
- `/runs` - List all runs
  - Query params: `vault`, `page`
- `/runs/{id}` - View run details

## CLI Integration

Configure the Capsula CLI to push runs to the server:

1. Add server URL to `capsula.toml`:

```toml
[vault]
name = "my-project"

server = "http://localhost:8500"
```

2. Or use environment variable:

```bash
export CAPSULA_SERVER_URL="http://localhost:8500"
```

3. Push a run:

```bash
# By run ID
capsula push 01HQXYZ...

# By run name
capsula push chubby-back
```

4. List vaults on the server:

```bash
capsula vaults list
```

## Database Schema

Migrations are embedded in the binary and applied on startup; existing databases migrate in place.

The schema is becoming multi-tenant ([ut-issl/capsula#1352](https://github.com/ut-issl/capsula/issues/1352)): an organization (a lab or a personal space) owns vaults (projects), vaults own runs. The tenancy migration adds the new tables next to the existing ones and attaches all data stored so far to a seeded `local` organization (id `00000000-0000-0000-0000-000000000001`), which is the only organization API v1 reads and writes.

| Table | Purpose |
|-------|---------|
| `users`, `identities` | Accounts and the Google / GitHub identities linked to them |
| `organizations`, `memberships`, `invitations` | Labs and personal spaces, who belongs to them with which role, invitation links. A database trigger keeps at least one owner in every active team |
| `ssh_keys`, `auth_challenges`, `api_tokens`, `sessions` | Credentials: registered SSH public keys, login nonces, Bearer tokens (a `login` token is tied to one of the user's keys), browser sessions |
| `vaults` | Projects within an organization (`UNIQUE (org_id, name)`). Created on first use |
| `runs` | Run metadata. `org_id` and `vault_id` reference the vault; the legacy `vault` name column is kept in sync by a trigger for API v1 |
| `run_outputs` | Pre/post hook outputs of a run, one row per hook invocation (`UNIQUE (org_id, run_id, phase, hook_index)`) |
| `captured_files` | Captured files of a run. API v1 stores the content under `storage_path` on local disk, API v2 under `storage_key` in object storage |
| `audit_logs` | Who did what in which organization |

`run_outputs` and `captured_files` reference `runs` through composite foreign keys that include `org_id`, so rows below a run can never point into another organization. `runs.id` stays the primary key while API v1 exists; the unique key `(org_id, id)` becomes the primary key, and the legacy `vault` and `storage_path` columns are dropped, once API v1 is removed.

## Development

### Running Tests

```bash
# Run all tests
cargo test -p capsula-server

# Run with output
cargo test -p capsula-server -- --nocapture
```

### Database Migrations

Migrations are embedded in the binary and run automatically on startup. See `crates/capsula-server/migrations/` for migration files.

### Linting

```bash
# Run all lints
just lint

# Or individually
cargo clippy -p capsula-server
cargo fmt --check
```

## Troubleshooting

### Database Connection Issues

If you see connection errors:

1. Verify PostgreSQL is running:

   ```bash
   pg_isready
   ```

2. Check the DATABASE_URL format:

   ```
   postgresql://[user[:password]@][host][:port][/database]
   ```

3. Verify database exists:

   ```bash
   psql -l | grep capsula
   ```

### Port Already in Use

If port 8500 is already in use, set a different port:

```bash
capsula-server --port 8080 --database-url "postgresql://localhost/capsula"
# Or with environment variable
CAPSULA_PORT=8080 capsula-server --database-url "postgresql://localhost/capsula"
```

### Migration Errors

If migrations fail, you can reset the database:

```bash
dropdb capsula
createdb capsula
cargo run -p capsula-server  # Will run migrations
```

## License

MIT OR Apache-2.0
