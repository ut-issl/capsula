//! The tenancy migration on an empty database and on a database with API v1 data.
#![cfg(test)]

use capsula_server::{LOCAL_ORG_ID, create_pool, migrator};
use sqlx::PgPool;
use testcontainers_modules::{
    postgres::Postgres,
    testcontainers::{ContainerAsync, ImageExt, runners::AsyncRunner},
};
use uuid::Uuid;

/// The last migration of the single-tenant server.
const LAST_V1_MIGRATION: i64 = 20_260_722_063_602;

/// Every table after the tenancy migration.
const TABLES: &[&str] = &[
    "users",
    "identities",
    "organizations",
    "memberships",
    "invitations",
    "ssh_keys",
    "auth_challenges",
    "api_tokens",
    "sessions",
    "vaults",
    "runs",
    "run_outputs",
    "captured_files",
    "audit_logs",
];

async fn empty_database() -> (ContainerAsync<Postgres>, PgPool) {
    let container = Postgres::default()
        .with_tag("18")
        .with_env_var("POSTGRES_USER", "capsula")
        .with_env_var("POSTGRES_PASSWORD", "capsula_dev")
        .with_env_var("POSTGRES_DB", "capsula")
        .start()
        .await
        .unwrap();
    let host = container.get_host().await.unwrap();
    let port = container.get_host_port_ipv4(5432).await.unwrap();
    let database_url =
        format!("postgres://capsula:capsula_dev@{host}:{port}/capsula?sslmode=disable");
    let pool = create_pool(&database_url, 5).await.unwrap();
    (container, pool)
}

async fn table_names(pool: &PgPool) -> Vec<String> {
    let mut tables: Vec<String> = sqlx::query_scalar(
        "SELECT table_name::text FROM information_schema.tables \
         WHERE table_schema = 'public' AND table_type = 'BASE TABLE' \
         AND table_name <> '_sqlx_migrations'",
    )
    .fetch_all(pool)
    .await
    .unwrap();
    tables.sort_unstable();
    tables
}

#[tokio::test]
async fn migrations_create_every_table_and_seed_the_local_organization() {
    let (_container, pool) = empty_database().await;
    migrator().run(&pool).await.unwrap();

    let mut expected: Vec<String> = TABLES.iter().map(|t| (*t).to_owned()).collect();
    expected.sort_unstable();
    assert_eq!(table_names(&pool).await, expected);

    let (slug, kind): (String, String) =
        sqlx::query_as("SELECT slug, kind FROM organizations WHERE id = $1")
            .bind(LOCAL_ORG_ID)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!((slug.as_str(), kind.as_str()), ("local", "team"));

    // Running the migrator again is a no-op.
    migrator().run(&pool).await.unwrap();
}

#[tokio::test]
async fn existing_v1_data_is_attached_to_the_local_organization() {
    let (_container, pool) = empty_database().await;
    migrator().run_to(LAST_V1_MIGRATION, &pool).await.unwrap();

    // Data written by the single-tenant server: two runs in two vaults with
    // hook outputs and a file on local disk.
    for (id, vault) in [("01A", "proj"), ("01B", "proj"), ("01C", "other")] {
        sqlx::query(
            "INSERT INTO runs (id, name, timestamp, command, vault, project_root) \
             VALUES ($1, $1, NOW(), '[\"true\"]', $2, '/p')",
        )
        .bind(id)
        .bind(vault)
        .execute(&pool)
        .await
        .unwrap();
    }
    sqlx::query(
        "INSERT INTO run_outputs (run_id, phase, hook_id, output, success, hook_index) \
         VALUES ('01A', 'pre', 'capture-cwd', '{}', TRUE, 0)",
    )
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO captured_files (run_id, path, size, hash, storage_path) \
         VALUES ('01A', 'out.txt', 3, 'abc', '/srv/storage/ab/abc')",
    )
    .execute(&pool)
    .await
    .unwrap();

    migrator().run(&pool).await.unwrap();

    // One vault per distinct name, all in the local organization.
    let vaults: Vec<(Uuid, String)> =
        sqlx::query_as("SELECT org_id, name FROM vaults ORDER BY name")
            .fetch_all(&pool)
            .await
            .unwrap();
    assert_eq!(
        vaults,
        vec![
            (LOCAL_ORG_ID, "other".to_owned()),
            (LOCAL_ORG_ID, "proj".to_owned())
        ]
    );

    // Every run points at the vault of its legacy name.
    let runs: Vec<(String, Uuid, String, String)> = sqlx::query_as(
        "SELECT r.id, r.org_id, r.vault, v.name FROM runs r \
         JOIN vaults v ON v.id = r.vault_id ORDER BY r.id",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(runs.len(), 3);
    for (_, org_id, legacy_name, vault_name) in &runs {
        assert_eq!(*org_id, LOCAL_ORG_ID);
        assert_eq!(legacy_name, vault_name);
    }

    // Child rows keep their data and gain the organization.
    let (org_id, storage_path, storage_key): (Uuid, Option<String>, Option<String>) =
        sqlx::query_as("SELECT org_id, storage_path, storage_key FROM captured_files")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(org_id, LOCAL_ORG_ID);
    assert_eq!(storage_path.as_deref(), Some("/srv/storage/ab/abc"));
    assert_eq!(storage_key, None);
    // Row ids are 64-bit after the migration.
    let id_types: Vec<String> = sqlx::query_scalar(
        "SELECT data_type::text FROM information_schema.columns \
         WHERE table_name IN ('run_outputs', 'captured_files') AND column_name = 'id'",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(id_types, ["bigint", "bigint"]);
    let outputs: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM run_outputs WHERE org_id = $1 AND run_id = '01A'")
            .bind(LOCAL_ORG_ID)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(outputs, 1);
}

#[tokio::test]
async fn the_vault_sync_trigger_serves_both_apis() {
    let (_container, pool) = empty_database().await;
    migrator().run(&pool).await.unwrap();

    // API v1 supplies the vault name: the vault is created on first use.
    sqlx::query(
        "INSERT INTO runs (id, name, timestamp, command, vault, project_root) \
         VALUES ('01A', 'a', NOW(), '[]', 'proj', '/p')",
    )
    .execute(&pool)
    .await
    .unwrap();
    let (vault_id, org_id): (Uuid, Uuid) =
        sqlx::query_as("SELECT vault_id, org_id FROM runs WHERE id = '01A'")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(org_id, LOCAL_ORG_ID);
    let name: String = sqlx::query_scalar("SELECT name FROM vaults WHERE id = $1")
        .bind(vault_id)
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(name, "proj");

    // API v2 supplies the vault id: the legacy name is filled in.
    sqlx::query(
        "INSERT INTO runs (org_id, id, vault_id, name, timestamp, command, project_root) \
         VALUES ($1, '01B', $2, 'b', NOW(), '[]', '/p')",
    )
    .bind(LOCAL_ORG_ID)
    .bind(vault_id)
    .execute(&pool)
    .await
    .unwrap();
    let legacy: String = sqlx::query_scalar("SELECT vault FROM runs WHERE id = '01B'")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(legacy, "proj");

    // A vault of another organization is rejected as a foreign-key violation.
    let other = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO organizations (id, slug, name, kind) VALUES ($1, 'other', 'Other', 'team')",
    )
    .bind(other)
    .execute(&pool)
    .await
    .unwrap();
    let err = sqlx::query(
        "INSERT INTO runs (org_id, id, vault_id, name, timestamp, command, project_root) \
         VALUES ($1, '01C', $2, 'c', NOW(), '[]', '/p')",
    )
    .bind(other)
    .bind(vault_id)
    .execute(&pool)
    .await
    .unwrap_err();
    assert!(
        matches!(err, sqlx::Error::Database(ref e) if e.is_foreign_key_violation()),
        "{err}"
    );

    // Child rows of a run must name the run's organization.
    let err = sqlx::query(
        "INSERT INTO run_outputs (org_id, run_id, phase, hook_id, output, success, hook_index) \
         VALUES ($1, '01A', 'pre', 'x', '{}', TRUE, 0)",
    )
    .bind(other)
    .execute(&pool)
    .await
    .unwrap_err();
    assert!(
        matches!(err, sqlx::Error::Database(ref e) if e.is_foreign_key_violation()),
        "{err}"
    );
}
