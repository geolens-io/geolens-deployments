#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

assert_profile_valid() {
  local name=${1:-valid production profile}
  shift || true

  local output normalized_output
  output=$(terraform console -no-color -var-file=production.tfvars.example "$@" <<< 'var.production_profile' 2>&1)
  normalized_output=$(printf '%s' "$output" | tr '\n' ' ' | awk '{$1=$1; print}')
  if [[ "$normalized_output" != "true" ]]; then
    printf 'FAIL: %s was rejected:\n%s\n' "$name" "$output" >&2
    return 1
  fi
  printf 'PASS: %s\n' "$name"
}

assert_profile_rejected() {
  local name=$1
  local expected=$2
  shift 2

  local output normalized_output
  output=$(terraform console -no-color -var-file=production.tfvars.example "$@" <<< 'var.production_profile' 2>&1 || true)
  normalized_output=$(printf '%s' "$output" | tr '\n' ' ' | awk '{$1=$1; print}')
  if [[ "$normalized_output" != *"$expected"* ]]; then
    printf 'FAIL: %s did not produce the expected validation error:\n%s\n' "$name" "$output" >&2
    return 1
  fi
  printf 'PASS: %s\n' "$name"
}

assert_profile_valid

assert_profile_valid 'a previous release with the original login' -var=geolens_version=1.36.0
assert_profile_valid 'separate runtime login on the pinned release' -var=separate_runtime_role=true
for version in 1.36.9 1.37.0-rc1 latest; do
  assert_profile_rejected "unsupported backup image $version" \
    'separate_runtime_role requires a stable GeoLens release' \
    -var=separate_runtime_role=true "-var=geolens_version=$version"
done
assert_profile_rejected 'runtime login requires single tenancy' \
  'separate_runtime_role requires single_tenant' -var=separate_runtime_role=true \
  '-var=extra_env={GEOLENS_TENANCY_MODE="multi_tenant"}'
for key in GEOLENS_MIGRATION_DB_ROLE GEOLENS_RUNTIME_DB_ROLE geolens_runtime_db_role \
  POSTGRES_USER POSTGRES_PASSWORD GEOLENS_RUNTIME_DB_PASSWORD MIGRATION_DATABASE_URL_OVERRIDE \
  TILE_DATABASE_URL_OVERRIDE Tile_Database_Url_Override PGPASSWORD PgPassword \
  GEOLENS_RUNTIME_DB_ROLE_ADOPT_EXISTING GeoLens_Runtime_Db_Role_Adopt_Existing; do
  assert_profile_rejected "extra_env cannot supply $key" \
    'extra_env cannot set any of' -var=separate_runtime_role=true "-var=extra_env={$key=\"other\"}"
  assert_profile_rejected "extra_secrets cannot supply $key" \
    'extra_secrets cannot redefine any of' -var=separate_runtime_role=true \
    "-var=extra_secrets={$key=\"arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/key-AbCdEf\"}"
done
assert_profile_rejected 'tenancy must be known when planning' \
  'separate_runtime_role requires single_tenant' -var=separate_runtime_role=true \
  '-var=extra_secrets={GEOLENS_TENANCY_MODE="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/key-AbCdEf"}'
assert_profile_rejected 'extra secrets cannot grant access to a master DSN' \
  'extra_secrets cannot reference the migration secret' -var=separate_runtime_role=true \
  '-var=extra_secrets={OTHER="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/app-2026101809000012340000000a-AbCdEf:DATABASE_URL_OVERRIDE::"}'

assert_profile_valid 'a null runtime flag keeps the original login' -var=geolens_version=1.36.0 \
  -var-file=<(printf 'separate_runtime_role = null\n')
assert_profile_valid 'unrelated app credentials remain usable' -var=separate_runtime_role=true \
  '-var=extra_secrets={OTHER="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/app-openai-AbCdEf"}'

assert_profile_valid 'an unrelated app-db secret remains usable' -var=separate_runtime_role=true \
  '-var=extra_secrets={OTHER="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/app-db-AbCdEf"}'

# Token-protected service imports answer 503 without the cache.
cache_enabled=$(terraform console -no-color -var-file=production.tfvars.example <<< 'var.cache_enabled' 2>&1)
if [[ "$cache_enabled" != "true" ]]; then
  printf 'FAIL: the production example turns the cache off:\n%s\n' "$cache_enabled" >&2
  exit 1
fi
printf 'PASS: the production example keeps the cache on\n'

assert_profile_rejected \
  'deletion protection is required' \
  'production_profile requires a geolens-<org-slug> name' \
  -var=deletion_protection=false
assert_profile_rejected \
  'production profile requires HTTPS' \
  'With acm_certificate_arn set, public_app_url must be HTTPS' \
  -var=public_app_url=http://maps.example.org
assert_profile_valid 'origin with a trailing slash' -var=public_app_url=https://geo-1.example.org/
for host in 192.0.2.1 geo..example.org geo.-example.org geo-.example.org "$(printf '%064d' 0).example.org" "$(printf '%060d.' 1 2 3 4 5)com"; do
  assert_profile_rejected 'invalid production hostname' \
    'production_profile also requires a public hostname' "-var=public_app_url=https://$host"
done
assert_profile_rejected 'a path is not part of the origin' \
  'production_profile also requires a public hostname' -var=public_app_url=https://geo.example.org/app
assert_profile_rejected \
  'S3 versioning is required' \
  'production_profile requires a geolens-<org-slug> name' \
  -var=s3_versioning_enabled=false
assert_profile_rejected \
  'reserved storage environment variables cannot be overridden' \
  'extra_env cannot set any of' \
  '-var=extra_env={S3_BUCKET="another-org-bucket"}'
assert_profile_rejected \
  'titiler cannot lose the api relay' \
  'extra_env cannot set any of' \
  '-var=extra_env={REMOTE_RASTER_RELAY_BASE_URL="http://api:8000"}'
assert_profile_rejected \
  'a reserved name cannot come in through extra_secrets either' \
  'extra_secrets cannot redefine any of' \
  '-var=extra_secrets={STORAGE_PROVIDER="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/storage-AbCdEf"}'
assert_profile_rejected \
  'extra_env cannot set a recipe-generated secret' \
  'extra_env cannot set any of' \
  '-var=extra_env={JWT_SECRET_KEY="weak"}'
assert_profile_rejected \
  'extra_secrets cannot redefine a recipe-generated secret' \
  'extra_secrets cannot redefine any of' \
  '-var=extra_secrets={SECRET_ENCRYPTION_KEY="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/key-AbCdEf"}'
assert_profile_rejected \
  'one name cannot be both plain and secret' \
  'A name cannot be in both extra_env and extra_secrets' \
  '-var=extra_env={SMTP_PASSWORD="plain"}' \
  '-var=extra_secrets={SMTP_PASSWORD="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/smtp-AbCdEf"}'
assert_profile_rejected \
  'cpu_architecture takes only Fargate values' \
  'cpu_architecture must be ARM64 or X86_64' \
  -var=cpu_architecture=amd64
assert_profile_rejected \
  'extra secrets must use the deployment-specific path' \
  'under the stack-specific Secrets Manager path <name>/' \
  '-var=extra_secrets={OPENAI_API_KEY="arn:aws:secretsmanager:us-east-1:111111111111:secret:other/ai-AbCdEf"}'
# Outside the production profile too: the recipe's own wiring and an admin
# credential GeoLens would refuse at boot.
assert_profile_rejected \
  'migrations cannot move back into the api' \
  'extra_env cannot set any of' \
  '-var=extra_env={GEOLENS_API_RUN_MIGRATIONS="true"}'
assert_profile_rejected \
  'the api metrics directory cannot reach the worker' \
  'extra_env cannot set any of' \
  '-var=extra_env={PROMETHEUS_MULTIPROC_DIR="/tmp/prometheus-multiproc"}'
assert_profile_rejected \
  "GDAL cannot be sent to another region than the bucket's" \
  'extra_env cannot set any of' \
  '-var=extra_env={AWS_DEFAULT_REGION="eu-west-1"}'
assert_profile_rejected \
  'a static S3 key cannot bypass the task role' \
  'extra_secrets cannot redefine any of' \
  '-var=extra_secrets={S3_ACCESS_KEY_ID="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/s3-AbCdEf"}'
assert_profile_rejected \
  'a blank admin username' \
  'admin_username must not be blank' \
  '-var=admin_username= '
assert_profile_valid 'a supplied admin password that meets the policy' '-var=admin_password=Str0ng-enough-pw'
assert_profile_rejected \
  'a short admin password' \
  'admin_password must be empty' \
  '-var=admin_password=Short1!'
assert_profile_rejected \
  'an admin password over 72 bytes' \
  'admin_password must be empty' \
  "-var=admin_password=Aa1$(printf '%070d' 0)"

# Scaling inputs. The app and the worker may run several tasks; the api keeps
# per-process caches, so more than one app task needs the shared cache.
assert_profile_rejected \
  'several app tasks need the cache' \
  'app_desired_count above 1 needs cache_enabled' \
  -var=production_profile=false -var=cache_enabled=false -var=app_desired_count=2
assert_profile_rejected \
  'autoscaling above one task needs the cache' \
  'app_autoscaling with max above 1 needs cache_enabled' \
  -var=production_profile=false -var=cache_enabled=false '-var=app_autoscaling={min=1,max=3}'
assert_profile_rejected \
  'autoscaling min cannot exceed max' \
  'app_autoscaling needs whole numbers' \
  -var=production_profile=false '-var=app_autoscaling={min=3,max=2}'
assert_profile_rejected \
  'autoscaling cpu_target stays in range' \
  'app_autoscaling needs whole numbers' \
  -var=production_profile=false '-var=app_autoscaling={min=1,max=3,cpu_target=95}'
assert_profile_rejected \
  'at least one worker task' \
  'worker_desired_count must be a positive whole number' \
  -var=production_profile=false -var=worker_desired_count=0
assert_profile_rejected \
  'the storage ceiling cannot sit below the initial size' \
  'db_max_allocated_storage_gb must be 0' \
  -var=production_profile=false -var=db_allocated_storage_gb=50 -var=db_max_allocated_storage_gb=40
assert_profile_rejected \
  'the storage ceiling must sit at least 10 percent above the initial size' \
  'db_max_allocated_storage_gb must be 0' \
  -var=production_profile=false -var=db_allocated_storage_gb=50 -var=db_max_allocated_storage_gb=54
assert_profile_rejected \
  'the production profile keeps the app at one fixed task' \
  'production_profile requires a geolens-<org-slug> name' \
  '-var=app_autoscaling={min=1,max=3}'
assert_profile_rejected \
  'the production profile keeps one worker task' \
  'production_profile requires a geolens-<org-slug> name' \
  -var=worker_desired_count=2
assert_profile_rejected 'the production profile keeps one job slot' \
  'production_profile requires a geolens-<org-slug> name' -var=worker_concurrency=2
if ! slots=$(terraform console -no-color -var=worker_concurrency=2 <<< 'var.worker_concurrency' 2>&1) ||
   [[ "$slots" != 2 ]]; then
  printf 'FAIL: the generic profile rejected two worker slots:\n%s\n' "$slots" >&2
  exit 1
fi
echo 'PASS: the generic profile accepts two worker slots'
assert_profile_rejected 'worker slots come from worker_concurrency' \
  'extra_env cannot set any of' '-var=extra_env={WORKER_CONCURRENCY="4"}'
assert_profile_rejected 'a secret cannot replace the validated job slots' \
  'extra_secrets cannot redefine any of' \
  '-var=extra_secrets={WORKER_CONCURRENCY="arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens-org-slug/slots-AbCdEf"}'

for task in app_task worker_task; do
  for pair in 256:1536 512:512 1024:1024 1024:2048.5 2048:17408 4096:31744 8192:18432 16384:36864 32768:65536 1234:2048; do
    assert_profile_rejected "$task rejects $pair" "$task must use a supported Fargate" \
      "-var=$task={cpu=${pair%:*},memory=${pair#*:}}"
  done
done
for pair in 256:512 512:4096 1024:2048 2048:16384 4096:30720 8192:61440 16384:122880 32768:249856; do
  assert_profile_valid "supported task pair $pair" \
    "-var=app_task={cpu=${pair%:*},memory=${pair#*:}}" "-var=worker_task={cpu=${pair%:*},memory=${pair#*:}}"
done
assert_profile_valid 'storage autoscaling turned off' -var=db_max_allocated_storage_gb=0
assert_profile_valid 'a storage ceiling exactly 10 percent above the initial size' \
  -var=db_allocated_storage_gb=50 -var=db_max_allocated_storage_gb=55
