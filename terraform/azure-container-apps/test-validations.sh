#!/usr/bin/env bash
# The variable validations that stop a plan before anything is created.
# terraform console runs them without Azure credentials, so CI calls this after
# init -backend=false.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

subscription='-var=subscription_id=00000000-0000-0000-0000-000000000000'

accepted() {
  local name=$1 output
  shift
  # Terraform can emit validation errors, print the value and still exit zero.
  if ! output=$(terraform console -no-color "$subscription" "$@" <<< 'var.name != ""' 2>&1) ||
     [[ "$output" != true ]]; then
    printf 'FAIL: %s was rejected:\n%s\n' "$name" "$output" >&2
    return 1
  fi
  printf 'PASS: %s\n' "$name"
}

rejected() {
  local name=$1 expected=$2 output
  shift 2
  output=$(terraform console -no-color "$subscription" "$@" <<< 'var.name' 2>&1 || true)
  if [[ "$(printf '%s' "$output" | tr '\n' ' ' | awk '{$1=$1; print}')" != *"$expected"* ]]; then
    printf 'FAIL: %s did not fail with "%s":\n%s\n' "$name" "$expected" "$output" >&2
    return 1
  fi
  printf 'PASS: %s\n' "$name"
}

accepted 'the defaults'
accepted 'a custom stack name' -var=name=team-geolens
if accepted 'invalid positive control' -var=worker_concurrency=4 >/dev/null 2>&1; then
  echo 'FAIL: a console diagnostic passed as an accepted input' >&2
  exit 1
fi
echo 'PASS: a diagnostic and a value together fail the positive check'
accepted 'ordinary names in both escape hatches' \
  '-var=extra_env={REGISTRATION_ENABLED="true"}' '-var=extra_secrets={OPENAI_API_KEY="sk-test"}'
rejected 'a name with consecutive hyphens' 'name must be 3 to 20' '-var=name=team--geolens'
rejected 'extra_env cannot set a generated secret' 'extra_env cannot set' '-var=extra_env={JWT_SECRET_KEY="weak"}'
rejected 'extra_env cannot pin the secrets digest' 'extra_env cannot set' '-var=extra_env={SECRETS_REVISION="pinned"}'
rejected 'extra_secrets cannot replace the migrate bootstrap' 'extra_secrets cannot redefine' \
  '-var=extra_secrets={GEOLENS_BOOTSTRAP_B64="x"}'
rejected 'migrations cannot move back into the api' 'extra_env cannot set' '-var=extra_env={GEOLENS_API_RUN_MIGRATIONS="true"}'
rejected 'the staging path cannot move off the share' 'extra_secrets cannot redefine' '-var=extra_secrets={UPLOAD_STAGING_DIR="/tmp/staging"}'
rejected 'the api metrics directory cannot reach the worker' 'extra_env cannot set' '-var=extra_env={PROMETHEUS_MULTIPROC_DIR="/tmp/prometheus-multiproc"}'
rejected 'the upload limit comes from its variable' 'extra_secrets cannot redefine' '-var=extra_secrets={UPLOAD_MAX_SIZE_MB="2000"}'
rejected 'storage cannot switch away from what titiler reads' 'extra_env cannot set' '-var=extra_env={STORAGE_PROVIDER="s3"}'
rejected 'a connection string cannot move the api to another account' 'extra_secrets cannot redefine' '-var=extra_secrets={AZURE_STORAGE_CONNECTION_STRING="DefaultEndpointsProtocol=https;AccountName=other"}'
rejected 'the api cannot lose its titiler sidecar' 'extra_env cannot set' '-var=extra_env={TITILER_BASE_URL="http://titiler:8000"}'
rejected 'titiler cannot lose the api relay' 'extra_env cannot set' '-var=extra_env={REMOTE_RASTER_RELAY_BASE_URL="http://api:8000"}'
rejected 'the database TLS mode is pinned' 'extra_env cannot set' '-var=extra_env={DATABASE_SSL_MODE="disable"}'
rejected 'the migration role stays the administrator' 'extra_secrets cannot redefine' '-var=extra_secrets={GEOLENS_MIGRATION_DB_ROLE="other"}'
split=-var=separate_runtime_role=true
accepted 'the first release with the runtime bootstrap' "$split" -var=geolens_version=1.37.0
accepted 'a later major with the runtime bootstrap' "$split" -var=geolens_version=2.0.0
accepted 'older images keep the shared login' -var=geolens_version=1.36.0
accepted 'the default keeps custom tags available' -var=geolens_version=v1.37.0
for version in 0.99.0 1.36.9 1.37.0-rc1 latest v1.37.0 01.37.0 1.037.0 1.37.00; do
  rejected "no runtime bootstrap on $version" 'separate_runtime_role requires' "$split" "-var=geolens_version=$version"
done
for key in POSTGRES_USER POSTGRES_PASSWORD PGPASSWORD GEOLENS_RUNTIME_DB_PASSWORD \
    GEOLENS_RUNTIME_DB_ROLE_ADOPT_EXISTING MIGRATION_DATABASE_URL_OVERRIDE \
    TILE_DATABASE_URL_OVERRIDE GEOLENS_TENANCY_MODE; do
  rejected "plain $key cannot override the runtime setup" 'extra_env cannot set' "$split" "-var=extra_env={$key=\"multi_tenant\"}"
  rejected "secret $key cannot override the runtime setup" 'extra_secrets cannot redefine' "$split" "-var=extra_secrets={$key=\"multi_tenant\"}"
done
rejected 'mixed-case database settings cannot override the runtime setup' 'extra_env cannot set' "$split" '-var=extra_env={Postgres_User="other"}'
rejected 'a secret key ending in an underscore' 'extra_secrets keys must be' '-var=extra_secrets={SMTP_PASSWORD_="x"}'
rejected 'one name cannot be both plain and secret' 'A name cannot be in both' \
  '-var=extra_env={SMTP_PASSWORD="a"}' '-var=extra_secrets={SMTP_PASSWORD="b"}'
rejected 'an IPv6 address space' 'vnet_cidr must be an IPv4 CIDR' '-var=vnet_cidr=2001:db8::/16'
rejected 'an address space larger than Azure takes' 'vnet_cidr must be an IPv4 CIDR' '-var=vnet_cidr=0.0.0.0/1'
rejected 'a blank admin username' 'admin_username must not be blank' '-var=admin_username= '
accepted 'a supplied admin password that meets the policy' '-var=admin_password=Str0ng-enough-pw'
rejected 'a short admin password' 'admin_password must be empty' '-var=admin_password=Short1!'
rejected 'an admin password with two character classes' 'admin_password must be empty' '-var=admin_password=alllowercase123'
rejected 'an admin password over 72 bytes' 'admin_password must be empty' "-var=admin_password=Aa1$(printf '%070d' 0)"
accepted 'high availability on a General Purpose SKU' '-var=db_high_availability=true' '-var=db_sku_name=GP_Standard_D2ds_v5'
rejected 'high availability on a Burstable SKU' 'db_high_availability needs a General Purpose' '-var=db_high_availability=true'
rejected 'high availability on a SKU outside the GP_ and MO_ tiers' 'db_high_availability needs a General Purpose' '-var=db_high_availability=true' '-var=db_sku_name=X_Standard_D2ds_v5'
accepted 'high availability on a Memory Optimized SKU' '-var=db_high_availability=true' '-var=db_sku_name=MO_Standard_E2ds_v5'
rejected 'a network address with host bits set' 'vnet_cidr must be an IPv4 CIDR' '-var=vnet_cidr=10.30.1.0/16'
rejected 'a link-local network' 'vnet_cidr must not overlap' '-var=vnet_cidr=169.254.0.0/16'
rejected 'an apps subnet inside a Container Apps reserved range' 'Container Apps subnet and must not overlap' '-var=vnet_cidr=172.31.0.0/16'
accepted 'a network around a reserved range whose apps subnet avoids it' '-var=vnet_cidr=172.16.0.0/12'
accepted 'a custom domain origin' '-var=public_app_url=https://geolens.example.com/'
rejected 'a hostname with an empty label' 'public_app_url must be empty' '-var=public_app_url=https://geo..example.com'
rejected 'a hostname past the DNS length limit' 'public_app_url must be empty' "-var=public_app_url=https://$(printf '%060d.' 1 2 3 4 5)com"
rejected 'a label that starts with a hyphen' 'public_app_url must be empty' '-var=public_app_url=https://geo.-example.com'
rejected 'more than one app replica needs the cache' 'app_replicas above 1 needs cache_enabled' '-var=app_replicas=2'
accepted 'autoscaling with a shared cache on a larger SKU' '-var=app_max_replicas=3' '-var=cache_enabled=true' '-var=db_sku_name=GP_Standard_D2ds_v5'
accepted 'a maximum equal to the minimum' '-var=app_replicas=2' '-var=app_max_replicas=2' '-var=cache_enabled=true' '-var=db_sku_name=GP_Standard_D2ds_v5'
rejected 'a maximum below the minimum' 'app_max_replicas must be empty or a whole number of at least app_replicas' \
  '-var=app_replicas=2' '-var=app_max_replicas=1' '-var=cache_enabled=true'
rejected 'a fractional maximum' 'app_max_replicas must be empty or a whole number' '-var=app_max_replicas=2.5' '-var=cache_enabled=true'
rejected 'autoscaling past one replica needs the cache' 'app_max_replicas above 1 needs cache_enabled' '-var=app_max_replicas=3'
accepted 'two workers on a larger SKU' '-var=worker_replicas=2' '-var=db_sku_name=GP_Standard_D2ds_v5'
rejected 'no workers' 'worker_replicas must be a positive whole number' '-var=worker_replicas=0'
rejected 'a fractional worker count' 'worker_replicas must be a positive whole number' '-var=worker_replicas=1.5'
rejected 'autoscaling on B1ms' 'B_Standard_B1ms has connections for one app replica only' '-var=app_max_replicas=3' '-var=cache_enabled=true'
rejected 'two fixed app replicas on B1ms' 'B_Standard_B1ms has connections for one app replica only' '-var=app_replicas=2' '-var=cache_enabled=true'
rejected 'two workers on B1ms' 'B_Standard_B1ms has connections for one worker only' '-var=worker_replicas=2'
accepted 'two workers on a Burstable SKU with more connections' '-var=worker_replicas=2' '-var=db_sku_name=B_Standard_B2s'
rejected 'two job slots on B1ms' 'B_Standard_B1ms has connections for one job slot only' '-var=worker_concurrency=2'
rejected 'plain environment cannot replace worker slots' 'extra_env cannot set' '-var=extra_env={WORKER_CONCURRENCY="4"}'
rejected 'a secret cannot replace worker slots' 'extra_secrets cannot redefine' '-var=extra_secrets={WORKER_CONCURRENCY="4"}'
accepted 'two job slots on a larger SKU' '-var=worker_concurrency=2' '-var=db_sku_name=GP_Standard_D2ds_v5'
accepted 'one api process on B1ms, set explicitly' '-var=extra_env={UVICORN_WORKERS="1"}'
rejected 'two api processes on B1ms' 'B_Standard_B1ms has connections for one api process only' '-var=extra_env={UVICORN_WORKERS="2"}'
rejected 'two api processes on B1ms through a secret' 'B_Standard_B1ms runs one api process' '-var=extra_secrets={UVICORN_WORKERS="2"}'
rejected 'a request limit on B1ms' 'B_Standard_B1ms runs one api process' '-var=extra_env={UVICORN_MAX_REQUESTS="10000"}'
rejected 'a request limit on B1ms through a secret' 'B_Standard_B1ms runs one api process' '-var=extra_secrets={UVICORN_MAX_REQUESTS="10000"}'
accepted 'a request limit on a larger SKU' '-var=extra_env={UVICORN_MAX_REQUESTS="5000"}' '-var=db_sku_name=GP_Standard_D2ds_v5'
accepted 'four api processes on a larger SKU' '-var=extra_env={UVICORN_WORKERS="4"}' '-var=db_sku_name=GP_Standard_D2ds_v5'
