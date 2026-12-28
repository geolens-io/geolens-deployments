locals {
  # Container Apps names an app <app>.<environment domain>, so the public
  # address is known before the app exists and can go into its own env.
  public_app_url = var.public_app_url != "" ? trimsuffix(var.public_app_url, "/") : "https://${var.name}-app.${azurerm_container_app_environment.this.default_domain}"

  # The backend reads DATABASE_URL_OVERRIDE verbatim, so anything that needs
  # percent-encoding in the password breaks the DSN. Generating without special
  # characters avoids the encoding step entirely.
  database_endpoint = "${azurerm_postgresql_flexible_server.this.fqdn}:5432/geolens"
  migration_url     = "postgresql+asyncpg://geolens:${random_password.db.result}@${local.database_endpoint}"
  runtime_user      = "geolens_app"
  runtime_url       = var.separate_runtime_role ? "postgresql+asyncpg://${local.runtime_user}:${random_password.runtime[0].result}@${local.database_endpoint}" : local.migration_url

  # Access keys are base64, and a / in one reads as the start of a URL path,
  # so the key is percent-encoded before it goes in as the password.
  redis_url = var.cache_enabled ? format(
    "rediss://:%s@%s:%d/0",
    urlencode(azurerm_managed_redis.this[0].default_database[0].primary_access_key),
    azurerm_managed_redis.this[0].hostname,
    azurerm_managed_redis.this[0].default_database[0].port,
  ) : ""

  # Containers reference a secret named after each environment variable
  # (DATABASE_URL_OVERRIDE becomes database-url-override).
  # ponytail: Container Apps secrets and Terraform state, not Key Vault. Key
  # Vault references are the upgrade when rotation or auditing has to happen
  # outside Terraform.
  app_secrets = merge(
    {
      DATABASE_URL_OVERRIDE     = local.runtime_url
      JWT_SECRET_KEY            = random_password.jwt.result
      GEOLENS_ADMIN_USERNAME    = var.admin_username
      GEOLENS_ADMIN_PASSWORD    = var.admin_password != "" ? var.admin_password : random_password.admin.result
      SECRET_ENCRYPTION_KEY     = replace(replace(random_bytes.secret_encryption_key.base64, "+", "-"), "/", "_")
      AZURE_STORAGE_ACCOUNT_KEY = azurerm_storage_account.this.primary_access_key
    },
    var.cache_enabled ? { REDIS_URL = local.redis_url } : {},
    # GeoLens verifies the runtime password against the URL at startup.
    var.separate_runtime_role ? { POSTGRES_PASSWORD = random_password.runtime[0].result } : {},
    var.extra_secrets,
  )

  job_secrets = merge(
    local.app_secrets,
    { DATABASE_URL_OVERRIDE = local.migration_url },
    var.separate_runtime_role ? {
      POSTGRES_PASSWORD           = random_password.db.result
      GEOLENS_RUNTIME_DB_PASSWORD = random_password.runtime[0].result
    } : {},
  )
}

# Storage accounts, database servers and caches share global namespaces.
resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

# Flexible Server wants three of four character classes, so each is forced.
resource "random_password" "db" {
  length      = 32
  special     = false
  min_upper   = 1
  min_lower   = 1
  min_numeric = 1
}

resource "random_password" "runtime" {
  count   = var.separate_runtime_role ? 1 : 0
  length  = 48
  special = false
}

resource "random_password" "jwt" {
  length  = 64
  special = false
}

# GeoLens holds passwords to three character classes, and a plain
# alphanumeric draw skips a class often enough to matter (about 1.5% of
# 24-character draws have no digit), so each class is forced.
resource "random_password" "admin" {
  length      = 24
  special     = false
  min_upper   = 1
  min_lower   = 1
  min_numeric = 1
}

# A dedicated key for stored SSO secrets, so a JWT rotation cannot strand
# them. The app keeps the JWT-derived key as its last fallback; replacing this
# key strands what it wrote.
resource "random_bytes" "secret_encryption_key" {
  length = 32
}

# ponytail: the apps use the administrator until separate_runtime_role is
# enabled in a maintenance window to transfer ownership of existing data.
# ponytail: no standby unless db_high_availability is set, so a zone outage or
# maintenance takes the database offline. High availability needs a General
# Purpose SKU and doubles compute.
resource "azurerm_postgresql_flexible_server" "this" {
  name                = "${var.name}-${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  version             = "17"
  sku_name            = var.db_sku_name
  storage_mb          = var.db_storage_mb
  auto_grow_enabled   = true

  administrator_login    = "geolens"
  administrator_password = random_password.db.result

  delegated_subnet_id           = azurerm_subnet.database.id
  private_dns_zone_id           = azurerm_private_dns_zone.postgres.id
  public_network_access_enabled = false

  backup_retention_days = var.backup_retention_days
  tags                  = local.tags

  dynamic "high_availability" {
    for_each = var.db_high_availability ? [1] : []
    content {
      mode = "ZoneRedundant"
    }
  }

  # Azure picks the zones when none are given and reports them afterwards. A
  # failover swaps them, and an apply must not fail back on its own.
  # Auto-grow owns the size after creation.
  lifecycle {
    ignore_changes = [zone, high_availability[0].standby_availability_zone, storage_mb]
  }

  depends_on = [azurerm_private_dns_zone_virtual_network_link.postgres]
}

# Flexible Server refuses CREATE EXTENSION for anything missing from this
# list, whatever the role's privileges, and the error reads like a
# permissions problem. Both bootstrap paths need all four.
resource "azurerm_postgresql_flexible_server_configuration" "extensions" {
  name      = "azure.extensions"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = "POSTGIS,VECTOR,PG_TRGM,UNACCENT"
}

# A new server has only the postgres database.
resource "azurerm_postgresql_flexible_server_database" "geolens" {
  name      = "geolens"
  server_id = azurerm_postgresql_flexible_server.this.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# The app authenticates with the account key (it ships without azure-identity,
# so managed identity is not an option), and only the Container Apps subnet
# may reach the account at all: presigned uploads are S3-only, so no browser
# ever talks to Blob Storage directly.
# ponytail: LRS keeps three copies in one datacenter. ZRS or GZRS when losing a
# zone or region must not lose uploads.
resource "azurerm_storage_account" "this" {
  name                            = "${substr(replace(var.name, "-", ""), 0, 18)}${random_string.suffix.result}"
  resource_group_name             = azurerm_resource_group.this.name
  location                        = azurerm_resource_group.this.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  tags                            = local.tags

  network_rules {
    default_action             = "Deny"
    virtual_network_subnet_ids = [azurerm_subnet.apps.id]
    # Left out, bypass keeps Azure's AzureServices default, which also lets the
    # trusted Microsoft services past this rule.
    bypass = ["None"]
  }
}

resource "azurerm_storage_container" "uploads" {
  name                  = "geolens-uploads"
  storage_account_id    = azurerm_storage_account.this.id
  container_access_type = "private"
}

# Only STORAGE_PROVIDER=s3 hands an upload to the worker through the bucket.
# With azure the api writes it to /app/staging and the worker reads the same
# path, so the two apps share this file share there, as the Helm chart's
# staging claim does. Billed by the GiB used; the quota is only a ceiling.
# ponytail: SMB on a standard account, so raster conversions write over the
# network. A premium NFS share is the upgrade when ingest throughput matters.
resource "azurerm_storage_share" "staging" {
  name               = "staging"
  storage_account_id = azurerm_storage_account.this.id
  quota              = 100
}

# ponytail: one node on a public endpoint with TLS and key authentication, as
# the cache page describes. Turn on high availability and add a private
# endpoint when the cache holds anything worth more than a rebuild.
resource "azurerm_managed_redis" "this" {
  count = var.cache_enabled ? 1 : 0

  name                      = "${var.name}-${random_string.suffix.result}"
  resource_group_name       = azurerm_resource_group.this.name
  location                  = azurerm_resource_group.this.location
  sku_name                  = "Balanced_B0"
  high_availability_enabled = false
  tags                      = local.tags

  default_database {
    access_keys_authentication_enabled = true
    client_protocol                    = "Encrypted"
  }
}
