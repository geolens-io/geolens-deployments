#!/usr/bin/env bash
set -euo pipefail

psql_admin() {
  psql -X -v ON_ERROR_STOP=1 -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" \
    -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"
}

# Upstream init-db.sh attempts pg_stat_statements if the server lists it,
# even if Azure hasn't allowed it. Prepare only the four required extensions.
psql_admin <<'SQL'
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS unaccent;
CREATE SCHEMA IF NOT EXISTS catalog;
CREATE SCHEMA IF NOT EXISTS data;
SQL

# On an existing database the reconciler repairs the ACLs of functions
# owned by the provisioner. Return membership before the next container,
# even when the reconciler aborts.
provisioner=$(psql_admin -Atc "SELECT 1 FROM pg_roles WHERE rolname = 'geolens_tenant_provisioner'")
if [[ $provisioner == 1 ]]; then
  trap 'psql_admin -c "REVOKE geolens_tenant_provisioner FROM CURRENT_USER" || exit 1' EXIT
  psql_admin -c 'GRANT geolens_tenant_provisioner TO CURRENT_USER WITH INHERIT TRUE, SET TRUE'
fi

bash /scripts/lib/configure-runtime-db-role.sh
