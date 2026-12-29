mock_provider "azurerm" {
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = {
      fqdn = "postgres.example.org"
      id   = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/geolens/providers/Microsoft.DBforPostgreSQL/flexibleServers/geolens"
    }
  }
  override_during = plan
}
mock_provider "random" {
  override_during = plan
}

override_resource {
  target          = random_password.db
  override_during = plan
  values          = { result = "synthetic-migration-password-for-tests" }
}

override_resource {
  target          = random_password.runtime
  override_during = plan
  values          = { result = "synthetic-runtime-password-for-tests" }
}

variables {
  subscription_id = "00000000-0000-0000-0000-000000000000"
}

run "shared_login" {
  command = plan

  assert {
    condition     = startswith(azurerm_container_app.worker.template[0].container[0].args[2], "exec ")
    error_message = "The worker shell must hand stop signals to the running process."
  }

  assert {
    condition = (
      length(random_password.runtime) == 0 &&
      length(azurerm_container_app_job.migrate.template[0].init_container) == 0 &&
      alltrue([for app in [azurerm_container_app.app, azurerm_container_app.worker] :
        startswith({ for s in app.secret : s.name => s.value }["database-url-override"], "postgresql+asyncpg://geolens:")
      ])
    )
    error_message = "Keep the shared database login without a bootstrap container unless the operator opts in."
  }
}

run "separate_logins" {
  command = plan
  variables {
    separate_runtime_role = true
  }

  assert {
    condition = alltrue([for app in [azurerm_container_app.app, azurerm_container_app.worker] : (
      { for s in app.secret : s.name => s.value }["database-url-override"] == "postgresql+asyncpg://geolens_app:${random_password.runtime[0].result}@${azurerm_postgresql_flexible_server.this.fqdn}:5432/geolens" &&
      { for s in app.secret : s.name => s.value }["postgres-password"] == random_password.runtime[0].result &&
      !contains([for s in app.secret : s.name], "geolens-runtime-db-password") &&
      one([for c in app.template[0].container : (
        { for e in c.env : e.name => e.value }.POSTGRES_USER == "geolens_app" &&
        { for e in c.env : e.name => e.value }.GEOLENS_RUNTIME_DB_ROLE == "geolens_app" &&
        { for e in c.env : e.name => e.value }.GEOLENS_API_RUN_MIGRATIONS == "false" &&
        { for e in c.env : e.name => e.secret_name }["POSTGRES_PASSWORD"] == "postgres-password" &&
        { for e in c.env : e.name => e.secret_name }["DATABASE_URL_OVERRIDE"] == "database-url-override"
      ) if contains(["api", "worker"], c.name)])
    )])
    error_message = "Both app revisions must use only the runtime login and matching password with startup migrations disabled."
  }

  assert {
    condition = (
      { for s in azurerm_container_app_job.migrate.secret : s.name => s.value }["database-url-override"] == "postgresql+asyncpg://geolens:${random_password.db.result}@${azurerm_postgresql_flexible_server.this.fqdn}:5432/geolens" &&
      { for s in azurerm_container_app_job.migrate.secret : s.name => s.value }["postgres-password"] == random_password.db.result &&
      { for s in azurerm_container_app_job.migrate.secret : s.name => s.value }["geolens-runtime-db-password"] == random_password.runtime[0].result &&
      one([for c in azurerm_container_app_job.migrate.template[0].init_container : (
        c.image == "ghcr.io/geolens-io/geolens-backup:${var.geolens_version}" &&
        { for e in c.env : e.name => e.secret_name }["PGPASSWORD"] == "postgres-password" &&
        { for e in c.env : e.name => e.secret_name }["GEOLENS_RUNTIME_DB_PASSWORD"] == "geolens-runtime-db-password" &&
        { for e in c.env : e.name => e.value }.PGSSLMODE == "require" &&
        { for e in c.env : e.name => e.value }.GEOLENS_RUNTIME_DB_ROLE == "geolens_app" &&
        { for e in c.env : e.name => e.value }.POSTGRES_HOST == azurerm_postgresql_flexible_server.this.fqdn
      )]) &&
      one([for c in azurerm_container_app_job.migrate.template[0].container : (
        { for e in c.env : e.name => e.value }.GEOLENS_MIGRATION_DB_ROLE == "geolens" &&
        { for e in c.env : e.name => e.secret_name }["DATABASE_URL_OVERRIDE"] == "database-url-override" &&
        !contains([for e in c.env : e.name], "GEOLENS_RUNTIME_DB_PASSWORD")
      )])
    )
    error_message = "Only the version-matched job init container needs both passwords. Alembic must run as the database administrator."
  }
}
