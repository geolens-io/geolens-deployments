# GeoLens on AWS ECS Fargate

Terraform for running [GeoLens](https://github.com/geolens-io/geolens) on AWS
with managed services only. There is no cluster to operate and no server to
patch, and it pulls the published images straight from ghcr.io.

This is a community recipe, maintained on a best-effort basis like the Helm
chart. Docker Compose is still the primary documented install path.

For an existing installation, [check the upgrade path](#upgrading-geolens)
before applying. Keep 1.37 pinned. This recipe cannot safely install the
unreleased 1.38 over a running 1.37 stack.

## What it deploys

```
                    internet
                       |
              Application Load Balancer  :80 (:443 with a certificate)
                       |
   +-------------------+------------------- ECS Fargate ------------+
   |  app service (1 task, 1 vCPU / 3 GB)                           |
   |    frontend  nginx :8080   <- the load balancer target         |
   |    api       uvicorn :8000 <- reached over 127.0.0.1           |
   |    titiler   uvicorn :8081 <- reached over 127.0.0.1           |
   |                                                                |
   |  worker service (1 task, 1 vCPU / 4 GB)                        |
   +----------------------------------------------------------------+
                       |
     RDS PostgreSQL 17     ElastiCache Valkey      S3 bucket
     (private subnets)     (private subnets)       (datasets, rasters)
```

The frontend container is the application edge. It serves the single-page app,
proxies `/api` and `/raster-tiles` to the api, blocks `/api/metrics`, and rate
limits anonymous raster traffic. The load balancer sends everything to it and
never reaches the api directly.

A one-shot migrate task creates the extensions, schemas and reader role, then
runs `alembic upgrade heads`. It runs before the services start.

Tasks run on ARM64 (Graviton) by default. The bucket refuses plain-HTTP
requests, and the load balancer drops headers whose names are not valid HTTP
tokens.

As in the Helm chart, every container has a read-only root filesystem and no
Linux capabilities, and titiler runs as UID 1001. Each container writes only
to the task volumes mounted at its scratch paths. Fargate creates those
volumes owned by root, so a short `volume-init` container in each task opens
them before the others start.

## Prerequisites

- Terraform 1.9 or newer
- AWS CLI v2, on the machine running Terraform. The migrate step shells out to
  it, using the same credentials Terraform has.
- `jq`, which the `admin_password_command` output pipes the secret through
- An AWS account and credentials with permission to create VPC, ECS, RDS,
  ElastiCache, S3, IAM and Secrets Manager resources
- A remote state backend before storing real data. The module declares
  none by default; its state holds the database password, JWT secret,
  stored-secret encryption key and admin password, generated or supplied.

## Production profile

Use [production.tfvars.example](production.tfvars.example) for one organization at a time.
Each invocation creates its own VPC, ECS services, RDS instance, S3 bucket,
Secrets Manager credentials, IAM roles and optional cache. Give each organization a
unique `name` such as `geolens-city-gis` and a distinct remote-state key. This
recipe does not accept a shared/external RDS endpoint. Do not point multiple
organizations at one database; PostgreSQL roles are cluster-wide and the
recipe does not configure the database boundaries needed to share a cluster.

The opt-in `production_profile` validation requires a `geolens-<org-slug>` name, a
public HTTPS hostname and an ACM certificate ARN in the configured region,
RDS deletion protection, a final snapshot, at least seven days of automated
backups, versioned S3 with at least 30-day noncurrent-version retention, and
one app task, one worker task and one job slot. Before applying, verify in ACM that the
certificate is `ISSUED` and covers the hostname, and create the DNS alias after
Terraform reports the load balancer name. Terraform can validate the supplied
values; it cannot prove the DNS record or certificate coverage.

### Remote state prerequisite

Provision the state bucket separately from the application bucket. Before the
first `terraform init`, require S3 versioning, SSE-KMS encryption, Block Public
Access, a TLS-only bucket policy, state locking and access limited to the
operators or deployment role. Use a distinct object key for each
organization. The state contains the database passwords, JWT key,
stored-secret encryption key and admin password, so state versions need the
same access and retention review as application data. Terraform 1.10 or newer is required for S3 `use_lockfile`.

From a clean copy of this module, copy and edit the example files:

```sh
cp production.tfvars.example terraform.tfvars
cp production.backend.tf.example backend.tf
cp production.backend.hcl.example production.backend.hcl
```

Replace the example hostname, certificate ARN, account ID, state bucket, KMS
key and organization slug. Give each organization's backend file a different
`key`, then initialize and review the plan:

```sh
terraform init -backend-config=production.backend.hcl
terraform plan -out=production.plan
terraform show -no-color production.plan
```

Keep `backend.tf`, `production.backend.hcl`, plan files and state out of source
control. Apply only after a reviewer confirms the target account, region,
hostname, per-organization state key and deletion controls. After apply, point
the hostname to `load_balancer_dns_name`, then verify the HTTPS URL and
`/api/health` before sending users to it.

The profile gives each stack its own S3 bucket and task IAM policy, and each
stack's generated application secret is named under its `name/` path. Extra
Secrets Manager ARNs in the profile must also use that path. In the profile,
neither `extra_env` nor `extra_secrets` may set the database,
migration/runtime-role, TLS, admin, JWT, encryption-key, AWS credential or S3
settings. Use provider keys only when needed, store a separate key for each
organization, and set the provider's own spend limits.

The example sets one app task, one worker slot, the cache, a 500 MB per-file
upload limit, 50 GiB of RDS storage that grows to 100 GiB, and 50 GiB of worker
scratch. The
cache stays on because token-protected service imports need it (see Upgrading
GeoLens). S3 has no total bucket quota in this recipe, and a per-resource AWS
Budget is an alert rather than a hard stop. Activate the `Deployment`
cost-allocation tag, set S3, database, egress and AI limits for the
organization, and configure AWS Budgets and provider-side alerts before
accepting data.

### Database logins

By default, the API, worker and migration task all connect as the RDS master
user `geolens`, including with `production_profile`. Record acceptance of that
access in the plan review if you keep it. Restrict Terraform state, AWS
credentials and the master password to operators.

Set `separate_runtime_role = true` for a dedicated `geolens_app` login on a
single-tenant stack. Keep each organization on its own RDS instance. The
GeoLens 1.35 and 1.36 backup images include the role helper, but this recipe
requires a stable release of 1.37.0 or later to enable the flag.

On a fresh install, set the flag before the first apply. The migrate task
runs `/scripts/init-db.sh` from the matching `geolens-backup` image against
the private RDS endpoint over TLS. It creates the extensions and schemas
and runs the
[role reconciler](https://github.com/geolens-io/geolens/blob/v1.37.0/RUNBOOK.md#single-tenant-least-privilege-database-runtime-role).
Alembic runs as `geolens` only after bootstrap succeeds.

The API and worker use a new secret under `<name>/runtime-`. The tile
connection pool uses the same runtime DSN. The `secret_arn` and
`admin_password_command` outputs follow the new secret. Of the ECS roles,
only the migration task's execution role can read the original `<name>/app-`
secret. Review any operator grants that still point at the old ARN.
Keep both secrets out of `extra_secrets`.

#### Switching an existing stack

1. Upgrade to a supported release first. Pause new work, drain requests and
   jobs, then [stop writers](#backups-and-restore) as in restore step 1.
   Record the UTC recovery point and matching S3 object versions. Copy the
   objects separately if the bucket is unversioned. Wait for RDS
   `LatestRestorableTime` to reach that point and verify you can restore
   both the database and the objects. Use `worker_hold_override.tf` from
   restore step 4 to keep the worker stopped during the apply.
   The reconciler transfers ownership of existing `data` relations and
   revokes database `CONNECT` from `PUBLIC`. Grant any other required logins
   explicit access first. It refuses to adopt an unmarked `geolens_app`.
2. Enable the flag and review the plan. Expect a new secret and execution
   role and revisions of all three task definitions. Reject any RDS
   replacement or change to the app scaling target. Both services must
   stay at zero tasks. Apply and check that `bootstrap` and `migrate` both exited
   zero. If either fails, keep writers stopped and inspect
   `/ecs/<cluster>-migrate` before retrying.
3. Move `worker_hold_override.tf` outside the recipe. Restore both saved
   counts in ECS and resume the scaling policies. Verify both services
   run the new revisions. Check `pg_stat_activity` as
   an operator while ingesting a test file. API and worker sessions should
   use `geolens_app`. Check the original features and raster tile too.

Before rotating the runtime password or restoring a separate-login backup
to the same endpoint, repeat the shutdown and backup precautions in step 1.
Keep or recreate `worker_hold_override.tf` before planning. Without it,
Terraform restores the configured worker count during the apply.

- For password rotation, run
  `terraform plan -replace='random_password.runtime[0]' -out=rotate.tfplan`.
  The new secret version reruns reconciliation and replaces the service
  task definitions.
- For a logical restore to the same endpoint, match `geolens_version`,
  `titiler_version` and `separate_runtime_role` to the backup before
  planning. Restore the [dump, roles and grants](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md#back-up-an-external-database)
  and matching S3 objects before running
  `terraform plan -replace=terraform_data.migrate -out=restore.tfplan`
  to rerun bootstrap and migrations on apply.

Reject any plan that replaces RDS or either service, changes the app scaling
target or starts tasks in either service. Apply the reviewed plan. Keep both
services at zero until you verify that `bootstrap` and `migrate` both exited
zero. For password rotation only, resume at step 3.

After a restore, follow [restore step 6](#backups-and-restore). Check the
endpoint, logins and [caches](../../clouds/README.md#cache-checks-after-a-restore)
before starting the app with access restricted to the operator. Keep
`worker_hold_override.tf` in place and the worker count at zero until
you [review retention and queued jobs](../../clouds/README.md#before-starting-workers-after-a-restore)
and confirm they can run safely.

To roll back the login change, keep writers stopped. Restore the verified
pre-switch backup and matching objects using the [cutover](#backups-and-restore)
with the flag off. Account for any writes since that backup first. Turning
the flag off alone leaves ownership changes in place. Never drop
`geolens_app` while it owns data.

## Quick start for a trial

```sh
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform apply
```

The first apply takes eight to ten minutes, most of it waiting for RDS.

Then read the generated admin password and open the app:

```sh
eval "$(terraform output -raw admin_password_command)"
terraform output app_url
```

Log in as the user in `admin_username`, default `admin`.

The default path uses local Terraform state and can serve plain HTTP. Use it
only with disposable trial data. Real data uses the profile
above, including remote state and HTTPS.

Plain HTTP is enough for an API or CLI smoke test, not for trying the web UI.
The browser drops the app's Secure session cookies on an `http://` origin, so a
sign-in ends when its access token expires, and the import form fails outright
because it calls `crypto.randomUUID`, which browsers only provide to HTTPS
pages. Upload through the API or the GeoLens CLI instead, or set up the
certificate below.

## Custom domain and TLS

Request an ACM certificate in the same region, then set both of these:

```hcl
acm_certificate_arn = "arn:aws:acm:us-east-1:111122223333:certificate/..."
public_app_url      = "https://geolens.example.com"
```

Both are required together: the module refuses a certificate without an
`https://` public URL. Apply, then point an alias record for your domain at the
`load_balancer_dns_name` output. Port 80 becomes a redirect to 443. Set
`public_app_url` in the same apply: it drives the S3 CORS origin and the URLs
the api hands out, and a mismatch breaks browser uploads.

## Updating the recipe

The worker command now uses `exec`. Applying this recipe to an existing
stack replaces the running worker even if image tags and database logins
stay the same. Drain its queue first.

## Upgrading GeoLens

Upgrading to 1.38 (unreleased) is blocked. Do not override
`geolens_version`. `worker_desired_count` must be at least one and the
migrate task runs before ECS replaces the worker service. The circuit
breaker can restore the old task definition.
Wait until the recipe can verify that every old worker has stopped and
passes the [upgrade checks](../../clouds/README.md#before-a-138-upgrade)
on a real account.

For supported releases through 1.37, read the target version's notes.
Take a 1.26 stack through 1.27.1 before any later release (see the
1.29.0 note below). Pin `geolens_version` in `terraform.tfvars` before
applying, or the next apply picks up the recipe default.

The migrate task definition changes, so the
migration runs again against the new image, and only then do the services roll.
The circuit breaker rolls a failed deployment back to the previous task
definition.

Upgrading to 1.22.0 from an earlier release: file replacements use a new
worker task. A replacement submitted while a worker from the previous release
is still running can fail as an unknown task. Nothing is published when that
happens, so submit the replacement again once every worker runs 1.22.0.

Upgrading to 1.23.0: importing, re-uploading or refreshing a service that
needs a token now requires a cache the api and worker share. With `cache_enabled = false`
those requests answer 503 `credential_store_unavailable`. Services without a
token are unaffected.

Upgrading to 1.25 from an earlier release (1.25.1 is the first with api and
worker images): migration 0083 builds its indexes on `ingest_jobs` and
`records` with `CREATE INDEX CONCURRENTLY`, which waits for open
transactions to finish and takes longer on a large catalog. The apply
waits up to an hour for the migrate task while the previous release keeps
serving. If the task fails, apply again; 0083 drops and rebuilds the invalid
index an interrupted build leaves behind. If the apply gives up after the
hour, wait for the task to stop before applying again, so two migrations
never overlap. After 10 failed password sign-ins within an hour, an account
answers 429 to browsers it doesn't know; the example under
[Running one-off commands](#running-one-off-commands) lets an admin back in.
The [chart's notes](../../helm/geolens/README.md#migrations-and-upgrades)
on private certificate authorities and Cloudflare Web Analytics need a mounted CA bundle or frontend env, which this recipe does
not expose.

Upgrading to 1.26.0: migrations 0084 to 0086 are additive. 0085 waits at most
5 seconds for its lock on `catalog.datasets` instead of queueing behind other
writes, so on a busy catalog the migrate task can fail with a lock timeout.
The apply then stops before the services roll, and the previous release keeps
serving. Apply again.

Upgrading to 1.27.1: from 1.26, upgrade straight to 1.27.1 rather than 1.27.0.
1.27.0's migration 0088 drops columns that 1.26 reads, so 1.26 tasks still
serving during the rollout fail dataset requests and jobs until they are
replaced; 1.27.1 keeps those columns. Migrations 0087 to 0094 run. 0088 and
0091 to 0094 wait at most 5 seconds for their locks instead of queueing behind
other writes, so on a busy catalog the migrate task can fail with a lock
timeout. The apply then stops before the services roll, and the previous
release keeps serving. Apply again. 0088 moves each dataset's kept previous
version onto its version row, so rolling back below 1.27 refuses while any
dataset keeps more than one previous version. From 1.27.0, no migration runs.

Upgrading to 1.28.0: migrations 0095 and 0096 only add tables and a nullable
column, so 1.27 tasks keep serving during the rollout. Both wait at most 5
seconds for their locks on the users and maps tables instead of queueing
behind other writes, so on a busy catalog the migrate task can fail with a
lock timeout. The apply then stops before the services roll, and the previous
release keeps serving. Apply again.

Upgrading to 1.29.0: migrations 0097, 0099 and 0100 only add tables and
columns. 0101 drops the four `catalog.datasets.previous_version_*` columns,
which have been empty since 1.27 and which neither 1.27 nor 1.28 reads, so
1.28 tasks keep serving during the rollout. Coming from 1.26, upgrade to
1.27.1 first. Each migration waits at most 5 seconds for its locks, so on a
busy catalog the migrate task can fail with a lock timeout. The apply then stops before
the services roll, and the previous release keeps serving. Apply again.

Upgrading to 1.30.0: migration 0102 only widens the check constraint on
`catalog.dataset_assets.key` to allow the new `vrt_overview` asset, which 1.29
tasks never write, so they keep serving during the rollout. It drops and re-adds
the constraint in one transaction and validates it afterwards without blocking
reads or writes. The migration waits at most 5 seconds for its lock, so on a busy
catalog the migrate task can fail with a lock timeout. The apply then stops before
the services roll, and the previous release keeps serving. Apply again.

Upgrading to 1.31.0: migration 0103 only widens the check constraints on
`catalog.datasets.source_format` and the refresh run origin kind to allow
`database`, which 1.30.1 and 1.29.2 tasks never write, so they keep serving during
the rollout. Nothing changes beyond the usual migration step. SQL Server import
stays off until you set `DATABASE_SOURCES`; set it only after every worker runs 1.31.0,
because an older worker does not know the import task and leaves the job pending.
Use a read-only login granted only the schemas and tables users should see, since
any user who can create datasets can list and import what it can read. Leave it
empty in `multi_tenant` mode, which refuses to start with it set. The migration waits at most 5 seconds
for its lock, so on a busy catalog the migrate task can fail with a lock timeout. The apply then stops before
the services roll, and the previous release keeps serving. Apply again.
Once 0103 has run, a restarted task on 1.30.1 or 1.29.2 refuses to start because the
database is ahead of its migrations (tasks already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.32.0: migrations 0104 and 0105 add two nullable columns (the API
key that created a map, and a dataset version's geometry columns) and widen the API
key scope check to allow `map_author`. 1.31.0 tasks read none of them, so they keep
serving during the rollout, though they refuse a `map_author` key. Both migrations wait at most 5 seconds for their locks, so on a busy catalog the
migration can fail with a lock timeout. Leave the services on the previous release
and run the migrate task again before rolling them onto 1.32.0.
While both releases run, a 1.31.0 task answers 403 to a tile URL that a 1.32.0
task signed for an embedded map, so embedded maps can miss tiles until the rollout
finishes; a reload recovers. An admin transfer of a map now revokes its embed tokens.
Anonymous OGC API, STAC and catalog search reads stop after 30 seconds of database
time and answer 503 (`DB_ANONYMOUS_READ_TIMEOUT_SECONDS`). `SESSION_SECRET_KEY` is
optional and falls back to `JWT_SECRET_KEY`; if you set it, use at least 32
characters that differ from the JWT and tile signing secrets, and the same value on
every API task. 1.32.0 logs a warning for a `TILE_SIGNING_SECRET` shorter than 32
characters or equal to a published example, and for the database password
`geolens`; the first release on or after 2027-02-10 refuses to start with
either, so change them before then.
Once 0104 has run, a restarted task on 1.31.0 refuses to start because the
database is ahead of its migrations (tasks already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.34.0: migration 0106 adds a nullable `bookmarks` column to maps, and
0107 adds a nullable `manifest_key` column to maps and to map layers, each with a
partial unique index. Both only add, so tasks still on 1.33.0 keep serving during
the rollout. Map requests can wait briefly while the migrations hold their locks on the maps
tables; a migration that can't take a lock within 5 seconds stops, and you run the
upgrade again. Publish manifest version 2 is a preview: finish upgrading every worker
before you send a version 2 publish, because a worker still on 1.33.0 that takes a
version 2 job leaves it to fail. Version 1 is unchanged. No new
recipe input is required. Overlays now use `EXTENSION_API_VERSION=26`.
Once 0106 has run, a restarted task on 1.33.0 refuses to start because the
database is ahead of its migrations (tasks already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout. Stop the api and worker first, so nothing new is
written while you work, then record those changes before restoring and apply them
again afterwards.

Upgrading to 1.35.0: migration 0108 replaces the worker's job-fetch function in place.
Its signature and result are unchanged, so tasks still on 1.34.0 keep fetching jobs
during the rollout. Finish upgrading every api and worker task before you republish a
raster through a publish manifest, version 1 or 2, or send a version 2 publish that
names `groups`. An api still on 1.34.0 refuses a publish that names `groups`. A worker
still on 1.34.0 leaves the raster job to fail and ignores `groups`: a new dataset
publishes without being shared, and a replacement that drops a group (`groups: []`)
still reaches the groups the dataset already has, so check the grants on any dataset
republished during the rollout. Upgrade the Python SDK and CLI to 1.35 before you read
the status of a version 2 job with them, because the 1.34 SDK raises on the new
`manifest_groups_left_off` and `manifest_widening_kept` warnings. Uploads here are
handed over through the bucket, where a finished upload that nothing has imported
already waited 24 hours, so the longer wait 1.35.0 gives a staged file changes nothing
in this setup.

Check saved export links and scripts before upgrading. The `where` filter
accepts a single condition in the
[1.35 filter language](https://github.com/geolens-io/geolens/blob/v1.35.0/UPGRADING.md?plain=1#L198-L207).
For example, `population > 1000` works. A function call such as
`lower(city) = 'york'` returns HTTP 400 immediately.

A table registered on 1.35.0, or refreshed on it
while its `geom_4326` column is missing, gets `geom_4326` as a stored generated column,
unless the table already has a plain `geom_4326` or its `geom` is itself generated.
1.34.0 can't add features to such a table or change their geometry (attribute edits and
deletes still work), so finish upgrading every task before you register or refresh
tables. A load from outside GeoLens that names `geom_4326` in a COPY fails on such a
table, and `ogr2ogr -append` does that by default: leave the column out or set
`PG_USE_COPY=NO`. The bundled frontend proxy now accepts a 16 KiB request line, so a map
whose layers read many columns keeps working at the edge. No new
recipe input is required. Overlays now use `EXTENSION_API_VERSION=28`.
Once 0108 has run, a restarted task on 1.34.0 refuses to start because the database is ahead of
its migrations (tasks already running keep serving), so roll back from the pre-upgrade
backup. The restore loses every write made after that backup, including writes the
previous release accepted during the rollout. Stop the api and worker first, so nothing
new is written while you work, then record those changes before restoring and apply them
again afterwards. A manifest raster republish replaces the raster and removes the old
file once the new one serves, and the database backup holds no raster files. A restore
after such a republish points the dataset at a file that is gone, so hold manifest
raster republishes until you no longer need the rollback, or take the raster storage
backup at the same point as the database backup and restore both together.

Upgrading to 1.36.0: migrations 0109 to 0111 only add columns and a check
constraint, so tasks still on 1.35.0 keep serving while they run. 0110 and 0111 wait at most 5 seconds for their locks, so on a busy catalog the migration can fail with a lock timeout. Leave the services on the previous release and run the migrate task again before rolling them onto 1.36.0. Migrations only move forward, so
roll back from the pre-upgrade backup, not with a downgrade. Finish the rollout before you send publish manifests that remove map layers.
Before you upgrade, check the Auth tab of the admin settings: an enabled
generic OIDC provider now needs a discovery URL or an authorization endpoint,
and one saved with neither no longer shows on the sign-in page, and a
configuration export that holds it no longer imports. Once every task is on
1.36.0, clear the stored map thumbnails and share images once, because those
stored before 1.36 don't record their datasets and keep being served after the
datasets change: run `/app/.venv/bin/python -m app.modules.catalog.maps.clear_unstamped_images`
as a one-off task, as in the section below. On a single-organization deployment, also run
`/app/.venv/bin/python -m scripts.repair_restored_bindings` and
`/app/.venv/bin/python -m app.processing.ingest.gid_uniqueness` once the same way. The first
binds a table you registered, replaced from a file and restored to its registered
version on 1.35 or earlier, as registered again. The second flags registered
views whose `gid` repeats or is missing, which a refresh now flags too. Each
exits 1 when something was locked or failed, so run it again; for a failed repair check the logged exception first, and see GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.36.0/UPGRADING.md#upgrade) for the skips that need your decision. `MAX_RASTER_UNCOMPRESSED_MB`
is new, default 20480: a raster that comes to more than that many megabytes
uncompressed is refused with `raster_too_large`. The api and the worker both read it,
so put it in `extra_env`, which both get, if you change it, and raise it too if you raise `UPLOAD_MAX_SIZE_MB` well past its default.
An account can run at most two file or service previews at once, and a third
answers 429. The api tasks share that count only when they share a `REDIS_URL`: `cache_enabled` sets one, or pass your own through `extra_env` or `extra_secrets`; without it each api process counts on its own.
The first sign-in password change applies only to an admin password that
`install.sh` generated, and the recipe sets none of that. Overlay authors:
`EXTENSION_API_VERSION` is now 29.

Upgrading to 1.37.0: migration 0112 adds one small table. Migration 0113 makes user names and emails unique regardless of letter case, and it stops the upgrade, changing nothing, when two accounts differ only in case, such as `Alice` and `alice`. Tasks still on the previous release keep serving while both run, though sign-ups and account changes wait while 0113 builds its indexes. Before you upgrade, look for such accounts. Run it with `psql` against the RDS instance, from a host in the VPC that can reach it.

```sql
SELECT 'username' AS field, tenant_id, lower(username) AS name,
       array_agg(id ORDER BY created_at) AS ids,
       array_agg(username ORDER BY created_at) AS spellings
FROM catalog.users
GROUP BY tenant_id, lower(username) HAVING count(*) > 1
UNION ALL
SELECT 'email', tenant_id, lower(email),
       array_agg(id ORDER BY created_at),
       array_agg(email ORDER BY created_at)
FROM catalog.users
WHERE email IS NOT NULL
GROUP BY tenant_id, lower(email) HAVING count(*) > 1;
```

No rows means 0113 won't stop. For each row, decide which account keeps the name and change the others: an email on the admin Users page, a user name with SQL; GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.37.0/UPGRADING.md#accounts-whose-names-differ-only-in-case) has the statements. If 0113 stops anyway, the migrate task exits nonzero and `terraform apply` stops before the services roll, so the tasks on the previous release keep serving. The task's log, in the `/ecs/<cluster>-migrate` group, lists the accounts. Fix them as above, then apply again. Migrations only move forward, so roll back from the pre-upgrade backup, not with a downgrade.

The defaults are GeoLens 1.37.0 and TiTiler 2.5.1. Update
`geolens_version` and `titiler_version` together if your inputs pin them.
The recipe no longer sets `MALLOC_ARENA_MAX` on TiTiler. Check any custom
container definitions for a leftover cap of 2.

Pause new work and [drain requests and jobs](../../clouds/README.md#before-running-more-than-one-replica)
before replacing 1.37.0 containers. The API can still miss the stop signal
even though the recipe uses `exec` for the worker. Workers launched by older
recipes can miss it too. If you supply the worker command through `sh -c`,
use `exec uv run --no-dev python -m app.worker` so the shell hands the
signal to the worker.

`AWS_USE_INSTANCE_PROFILE` is for a single EC2 host. The task role already supplies S3 credentials, so leave it unset.

Overlay authors: `EXTENSION_API_VERSION` is now 31.

## Running one-off commands

The services have no ECS Exec. Run a GeoLens maintenance script as a one-off
task instead: the migrate task definition with its command replaced, on the
app service's network. With `separate_runtime_role = true`, also add
`{"name":"bootstrap","command":["-c","true"]}` to the `containerOverrides`
array so a maintenance command skips role reconciliation. Run these with
the stack's region as your AWS CLI region.

```sh
cluster=$(terraform output -raw cluster_name)
network=$(aws ecs describe-services --cluster "$cluster" --services "$cluster-app" \
  --query 'services[0].networkConfiguration' --output json)
task=$(aws ecs run-task --cluster "$cluster" --task-definition "$cluster-migrate" \
  --launch-type FARGATE --network-configuration "$network" \
  --overrides '{"containerOverrides":[{"name":"migrate","command":["/app/.venv/bin/python","-m","scripts.trust_login_device","<username>"]}]}' \
  --query 'tasks[0].taskArn' --output text)
case $task in arn:*) ;; *) echo "run-task started no task: $task" >&2; false ;; esac &&
aws ecs wait tasks-stopped --cluster "$cluster" --tasks "$task" &&
aws logs tail "/ecs/$cluster-migrate" --log-stream-names "migrate/migrate/${task##*/}" --format short &&
code=$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task" \
  --query "tasks[0].containers[?name=='migrate'] | [0].exitCode" --output text) &&
{ [ "$code" = 0 ] || { echo "the command failed with exit code $code" >&2; false; }; }
```

The block stops at the first step that fails and leaves a nonzero status, so
a failed run never reads as done; it uses `false` rather than `exit` so a
pasted copy doesn't close your shell.

That example is the lockout recovery from section 12 of the GeoLens
[RUNBOOK](https://github.com/geolens-io/geolens/blob/v1.37.0/RUNBOOK.md). Its
single-use link lands in the migrate log group, which keeps it for 14 days;
the link expires 10 minutes after it is printed. For the section 11 key
rotation, the command is
`["/app/.venv/bin/python","-m","scripts.rotate_secrets","--dry-run"]`, then
the same without `--dry-run`.

## Configuration

The variables cover the infrastructure and the application settings that a
first install usually changes. Everything else GeoLens reads from the
environment goes through two escape hatches, the same way the Helm chart's
`extraEnv` and `existingSecret` work.

`extra_env` is a map of plain settings applied to the api, worker and migrate
containers. An entry overrides a default of the same name. `extra_secrets`
maps an env name to an ECS `valueFrom`: a Secrets Manager ARN, with an
optional `:json-key::` suffix to pick one key out of a JSON secret. The
execution role is granted read on each secret you list.

```hcl
extra_env = {
  REGISTRATION_ENABLED = "true"
  OPENAI_MODEL         = "gpt-4o"
  SMTP_HOST            = "email-smtp.us-east-1.amazonaws.com"
  SMTP_FROM_ADDRESS    = "geolens@example.com"
}

extra_secrets = {
  OPENAI_API_KEY = "arn:aws:secretsmanager:us-east-1:111122223333:secret:geolens/ai-AbCdEf:OPENAI_API_KEY::"
  SMTP_PASSWORD  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:geolens/smtp-XyZ123"
}
```

The [configuration reference](https://docs.getgeolens.com/guides/quickstart/configuration/)
lists every setting. A few names are off limits in both maps, and the plan
fails on any of them (`reserved_env` in `variables.tf` has the full list):

- The secrets the recipe generates: `DATABASE_URL_OVERRIDE`, `JWT_SECRET_KEY`,
  `SECRET_ENCRYPTION_KEY` and the two `GEOLENS_ADMIN_*` values.
- `WORKER_CONCURRENCY` comes from `worker_concurrency`. If you previously
  set it in either map, move the value to that input before upgrading.
- Its own wiring: `EXTRA_SECRETS_REVISION`, `GEOLENS_BOOTSTRAP_B64`,
  `GEOLENS_API_RUN_MIGRATIONS`, `WORKER_SHUTDOWN_TIMEOUT` and the api-only
  `PROMETHEUS_MULTIPROC_DIR`.
- What the app, titiler and GDAL are wired to: `STORAGE_PROVIDER`,
  `TITILER_BASE_URL`, `REMOTE_RASTER_RELAY_BASE_URL`, `S3_BUCKET`, `S3_REGION`, `S3_ENDPOINT`,
  `AWS_DEFAULT_REGION` (GDAL would read the bucket in that region instead), and
  static keys (`S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `AWS_ACCESS_KEY_ID`,
  `AWS_SECRET_ACCESS_KEY`), which would also win over the task role and defeat
  the keyless setup.
- The recipe sets `DATABASE_SSL_MODE` and reserves `GEOLENS_MIGRATION_DB_ROLE`
  and `GEOLENS_RUNTIME_DB_ROLE`. With separate logins it also reserves
  `POSTGRES_USER`, `POSTGRES_PASSWORD`, `PGPASSWORD`,
  `GEOLENS_RUNTIME_DB_PASSWORD`, `GEOLENS_RUNTIME_DB_ROLE_ADOPT_EXISTING`,
  `MIGRATION_DATABASE_URL_OVERRIDE` and `TILE_DATABASE_URL_OVERRIDE`.
  Leave `GEOLENS_TENANCY_MODE` unset or set it to `single_tenant` in
  `extra_env`.
- `PUBLIC_APP_URL`, `PUBLIC_API_URL` and `UPLOAD_MAX_SIZE_MB`, which come from
  `public_app_url` and `upload_max_size_mb` because the frontend edge needs
  them too.

No name may appear in both maps either. An `extra_secrets` entry replaces a
plain default of the same name.

The recipe generates `SECRET_ENCRYPTION_KEY`, the dedicated key for the
secrets GeoLens stores such as SSO client secrets, so rotating the JWT secret
no longer makes them unreadable. Adding it to a running stack is safe: the app
still falls back to the JWT-derived key for anything written before. Do not
replace `random_bytes.secret_encryption_key` to rotate it; that strands what it
encrypted. Follow section 11 of the GeoLens
[RUNBOOK](https://github.com/geolens-io/geolens/blob/v1.37.0/RUNBOOK.md)
instead, running its script as described in
[Running one-off commands](#running-one-off-commands).

Secrets are read when a task starts. After rotating a secret named in
`extra_secrets`, bump `extra_secrets_revision` and apply: that changes every
task definition and rolls the services onto the new value. The recipe pins
its own secret versions into the task definitions, so they need no bump. A
secret under a customer-managed KMS key works too; the execution role is
granted decrypt on that key.

`upload_max_size_mb` is rendered into both the api and the frontend edge, so
the two limits cannot drift apart.

## Scaling

- `app_desired_count` sets the number of app tasks behind the load balancer.
  More than one needs `cache_enabled`, since each api task otherwise keeps its
  own cache. The api is stateless, so this scales reads.
- `app_autoscaling = { min = 1, max = 4, cpu_target = 60 }` scales the app
  service on average CPU. It is off by default. The recipe always registers an
  Application Auto Scaling target and ignores `desired_count` in Terraform, so
  the target owns the count: with autoscaling off it pins `app_desired_count`.
  A resize takes effect within a minute or two of the apply. Terraform no
  longer sees the service's running count, so change it through these
  variables: a count set in the console stays until the next change to the
  target.
- `worker_desired_count` runs several worker tasks, each with
  `worker_concurrency` job slots. Jobs are safe to share between workers. The
  count is fixed: CPU does not track queue depth, so scale on
  `catalog.procrastinate_jobs` depth outside this recipe if you need that.
- `app_task` and `worker_task` take a [supported Fargate pair](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-cpu-memory-error.html)
  of CPU units and MiB. The worker defaults to 4 GiB for large raster imports.
- `db_high_availability` runs RDS Multi-AZ: a synchronous standby in a second
  zone and automatic failover, for about twice the instance cost. Connections
  drop during a failover, so requests in flight fail. It is off by default.
- `db_instance_class` sizes the database. Check the [connection
  budget](#connections-during-a-deploy) before adding even a second app
  task or increasing `UVICORN_WORKERS`.
- `db_allocated_storage_gb` is the initial encrypted RDS storage, and
  `db_max_allocated_storage_gb` (default 100) lets RDS grow it up to that
  ceiling, which RDS requires to be at least 10% above the initial size. RDS
  never shrinks storage again, and a volume can be modified only once every
  six hours. Set it to 0 to keep storage fixed. If RDS has already grown the
  volume, first set `db_allocated_storage_gb` to its current size and apply,
  or the apply asks RDS to shrink it and fails.
- `worker_ephemeral_storage_gb` is the worker's scratch disk. With S3 storage
  the api never keeps an upload, but the worker pulls a raster down to convert
  it, so a large GeoTIFF plus its COG must fit; Fargate allows up to 200 GiB.
- `cpu_architecture` is `ARM64` by default, about 20% cheaper per vCPU-hour
  than `X86_64`. Every image the recipe runs is published for both; pick
  `X86_64` in a region without Graviton Fargate.
- Container Insights follows the account setting, and the recipe leaves the
  cluster's setting alone. For CPU and memory per container inside the shared
  app task, which is billed per metric and log observation, run
  `aws ecs update-cluster-settings --cluster <name> --settings name=containerInsights,value=enhanced`.

### Connections during a deploy

The recipe runs two api processes per app task. With the
[1.37 defaults](../../clouds/README.md#database-connections), pools,
queues and probes account for up to 27 connections per api process
and 18 per worker. One app task and one worker can reach 72. Two app
tasks and one worker can reach 126. Overlapping both services doubles
the initial 72 to 144, before direct clients and operations.

For 1.38 (unreleased), [budget for direct clients and the export listener](../../clouds/README.md#planning-for-138-unreleased).
With one import and both listeners, one app and one worker need
`2 × 25 + 20 = 70` slots, or 72 with operations. Two fully active 1.38
copies of both services would need 142 with operations, before other
clients. This is a planning estimate. Avoid that overlap or increase
capacity before testing the new images.

Use `SHOW max_connections` on the target instance. Reserve capacity for
migrations and administration, and size for the maximum task counts during
a rollout. The PostgreSQL 17 `db.t4g.micro` in the restore rehearsal
reported 79 connections, leaving little room even at 72. Reduce the
pools in `extra_env` or use a larger instance
before a busy rollout. RDS Proxy has not been validated here.

### Alarms worth setting

The recipe creates no alarms. At least:

- RDS `DatabaseConnections` close to the class limit, and `FreeStorageSpace`
  falling toward the autoscaling ceiling.
- ALB `HTTPCode_Target_5XX_Count` above zero for several minutes, and
  `TargetResponseTime` p95 above your tile latency budget.
- ECS `CPUUtilization` for the app service above 80% when autoscaling is off,
  or sitting at `max` when it is on.

### Cache

The cache is one node with no failover; the `# ponytail:` comment on it in
`data.tf` says how to add a replica.

## What is deliberately simplified

Every shortcut is marked with a `# ponytail:` comment naming its ceiling.

- The frontend, api and titiler run in one task. They share a network
  namespace and talk over loopback, so there is no service discovery to run,
  but they cannot scale independently. Split them into separate services with
  ECS Service Connect when that matters.
- There is no NAT gateway. Tasks run in public subnets with a public IP so they
  can pull images from ghcr.io, and their security group only accepts port 8080
  from the load balancer. A NAT gateway costs about $32 a month and buys you
  private task IPs.
- The RDS master runs migrations. It also runs the application unless you
  [enable a separate login](#database-logins).
- One task role is shared by every container, which lets titiler write to the
  bucket even though it only reads.
- The database is single-AZ unless `db_high_availability` is set, and the cache
  is one node with no failover. Bucket versioning stays
  off on the generic path; the production profile enables it and expires
  noncurrent versions after the configured number of days.
- Workers run a fixed `worker_desired_count` tasks, `worker_concurrency` jobs
  at a time each, with no queue-based scaling.

## Cost

Roughly $120 a month at the defaults in us-east-1, at on-demand prices from
the AWS Price List API in September 2026: about $65 for 2 vCPU and 7 GB of
Fargate on ARM64 ($82 on X86_64), $16 and up for the load balancer, $15 for
four public IPv4 addresses (the two tasks and two load balancer nodes), $14 for
RDS with its 20 GiB, $9 for the Valkey node, and a few dollars for S3 and logs.
A NAT gateway would add about $32 a month and save the two task addresses.

## Backups and restore

The generic path keeps seven days of RDS automated backups and has no S3
versioning. The production profile sets 14 days of RDS automated backups and enables
S3 versions, with noncurrent versions eligible for lifecycle expiration after
30 days by default. S3 lifecycle runs asynchronously; a 30-day rule is not an
exact-time erasure promise. A delete in a versioned bucket creates a delete
marker and leaves prior data versions until lifecycle removes them. The
current S3 objects do not expire automatically.

Rehearse the [cutover and rollback](../README.md#rehearsing-a-database-cutover)
with synthetic data before relying on a backup. Section 3 of the
[GeoLens runbook](https://github.com/geolens-io/geolens/blob/v1.37.0/RUNBOOK.md)
covers managed PostgreSQL. The steps below keep Terraform and ECS on the
restored database.

1. Record the source's image tags and `separate_runtime_role` setting
   alongside the recovery point. Record both services' desired counts and
   suspend any scaling policies. Block incoming writes and stop tile seeders.
   After draining jobs, record the app and worker task ARNs, including
   standalone tasks and any already stopping. Set both service counts to
   zero and stop standalone tasks. Wait for both services to stabilize.
   Check `DescribeTasks` for `lastStatus=STOPPED` on every recorded ARN.
   A lookup failure or missing task blocks the cutover. List tasks again
   to catch replacements and repeat the checks for any you find. Confirm
   that no other writers remain before recording the recovery time in UTC.
   In a real incident, choose a point before the loss and account for
   every later write.

   Before changing the binding, save the source inventory in the private
   `$scratch` directory from the [validation procedure](../README.md#validating-a-recipe-change).
   Use its reviewed `$ci` scripts. From RDS, record the source's
   `DBInstanceIdentifier` as `source`, its `DbiResourceId` as
   `source_resource_id` and its endpoint. Stop if the filter fails or
   the resource ID doesn't match. The JSON contains secrets.

   ```bash
   set -eo pipefail
   terraform show -json | jq -er -f "$ci/aws-inventory.jq" > "$scratch/aws-source.tsv"
   grep -Fqx $'aws_db_instance\t'"${source_resource_id:?}" "$scratch/aws-source.tsv"
   ```

2. Wait until RDS reports a `LatestRestorableTime` at or after that time.
   [Restore into a new instance](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PIT.html)
   in the same private DB subnet group with the data security group.
   Match the source's class, encryption, availability and retention
   settings. For the single-AZ trial, use the following with the source
   identifier, new identifier, UTC point, subnet group and security group
   taken from your private inventory. For the production example, add
   `--deletion-protection --backup-retention-period 14 --copy-tags-to-snapshot`
   to the restore command. Verify the restored instance's `Deployment` tag
   and protection settings before changing the binding.

   ```bash
   aws rds restore-db-instance-to-point-in-time \
     --source-db-instance-identifier "$source" \
     --target-db-instance-identifier "$restored" --restore-time "$point" \
     --db-instance-class db.t4g.micro --storage-type gp3 \
     --db-subnet-group-name "$subnet_group" --vpc-security-group-ids "$data_sg" \
     --no-publicly-accessible --no-multi-az
   aws rds wait db-instance-available --db-instance-identifier "$restored"
   ```

3. Record the new endpoint and `DbiResourceId`. Verify the network and
   extensions. Restore matching object versions under their original keys.
   Preserve delete markers for objects absent at that point. Compare
   checksums with the backup. An unversioned bucket needs an independent
   copy. Keep the original instance and object versions for rollback.
4. Match `separate_runtime_role` and the image tags to the selected backup
   before planning. For a backup taken before the login switch, set the
   flag to `false`. Save any existing `recovery_override.tf` outside the
   recipe. In the recovery copy, create or update it with the restored instance's
   `DBInstanceIdentifier`. If `skip_final_snapshot = false`, choose a
   unique final snapshot name unused in this account and region. Keep
   that name fixed across runs. RDS has no future snapshot name to import,
   and the recipe normally ignores changes to it. Override `ignore_changes`
   so Terraform records the name in state for deletion.

   ```hcl
   resource "aws_db_instance" "this" {
     identifier_prefix         = null
     identifier                = "<restored-identifier>"
     final_snapshot_identifier = var.skip_final_snapshot ? null : "<unused-final-snapshot-name>"

     lifecycle {
       prevent_destroy = true
       ignore_changes  = [engine_version]
     }
   }
   ```

   In a separate `recovery_import.tf`, use the same new identifier.
   The standalone `terraform import` command can fail to resolve the
   KMS key lookup in `iam.tf`. An import block lets the normal plan
   resolve it and show the import alongside the endpoint changes.

   ```hcl
   import {
     to = aws_db_instance.this
     id = "<restored-identifier>"
   }
   ```

   Terraform ignores the existing app service's desired count. Its
   Application Auto Scaling target controls the count even when the
   configured minimum and maximum are equal. Leave that target unchanged
   and keep scaling policies suspended. Terraform reconciles the worker
   count on every apply, so keep the worker stopped with this temporary
   `worker_hold_override.tf` in the same directory.

   ```hcl
   resource "aws_ecs_service" "worker" {
     desired_count = 0
   }
   ```

   After backing up the state, check that the dry run selects only
   the original DB. Remove that binding and plan the import.

   ```bash
   terraform state rm -dry-run aws_db_instance.this
   terraform state rm aws_db_instance.this
   terraform plan -out=cutover.tfplan
   ```

5. Require one import of the restored instance. Stop if the plan would
   create, replace or delete a database, bucket or network. Verify any
   password and storage autoscaling changes on the restored instance.
   Check that the plan sets `final_snapshot_identifier` to the chosen
   name when taking a final snapshot and leaves it unset when skipping it.
   Both services must stay at zero until you resume them. Stop if the plan
   replaces a service or changes the app scaling target.
   The new endpoint must update each generated secret version, replace
   the three task definitions and rerun the migration. Check the image
   tags and, with separate logins, the bootstrap container's RDS host
   and backup image tag. Apply only the reviewed plan with
   `terraform apply cutover.tfplan`. Confirm the migration exited zero.
   Move `recovery_import.tf` outside the recipe once the import succeeds.
   Keep `recovery_override.tf` in place.
6. Check the migration log. Confirm both services still have zero desired,
   running and pending tasks. Repeat the task checks in step 1 for any new
   app or worker task and account for any writes it made. Match
   `terraform output -raw database_endpoint` to the selected RDS address.
   Check the host and login in each pinned secret version without printing
   the DSNs. The migrate task uses `geolens`. With separate logins, verify
   that `bootstrap` exited zero on this instance and that the app and
   worker use `geolens_app`. Otherwise both use `geolens`.
   Complete the [cache checks](../../clouds/README.md#cache-checks-after-a-restore).
   Restrict access to the operator and restore only the app's saved count
   in ECS. Once the app is healthy, [review restored retention rules and
   queued jobs](../../clouds/README.md#before-starting-workers-after-a-restore).
   Then move `worker_hold_override.tf` outside the recipe, restore the
   worker count and resume the scaling policies. Wait for both
   services to stabilize, then check
   the task revisions and the original features and tile. Finish the
   [cutover checks](../README.md#rehearsing-a-database-cutover) before
   releasing traffic or retiring either instance.

### Returning to the source

If the import stops partway or checks fail before traffic opens, keep
ingress closed. Repeat step 1's shutdown, wait for any migration to finish
and put `worker_hold_override.tf` back if you moved it. Switch back only
if the source is healthy and no new writes would be lost. If the restore
accepted writes, including test uploads, preserve both databases and
reconcile the writes and their files first. Restore the object versions
and delete markers that match the source. Verify the object checksums.

1. Back up the current state. Use `terraform state list` and, if bound,
   `terraform state show aws_db_instance.this` to compare `resource_id`
   with the recorded RDS IDs. If it still points to the source, leave
   the binding alone. If it points to the restored instance, repeat only
   the dry run and removal in step 4 for that binding. Stop on any
   unexpected ID. Never replace the current state with the old backup.
2. Move `recovery_import.tf` outside the recipe if still present. Restore
   the previous `recovery_override.tf` or remove the new one if none existed.
   If the address is unbound, use step 4's import block and override
   with the source `DBInstanceIdentifier` in both. Even in a saved
   override, set `ignore_changes = [engine_version]` and pin a separate,
   unused final snapshot name for the source (`null` when skipping
   snapshots). Keep the override on future runs.
3. Restore the original instance's recorded `separate_runtime_role` setting
   and image tags before running `terraform plan -out=rollback.tfplan`.
   Require exactly one source import if unbound, otherwise none.
   Keep both counts at zero and reject
   any database, bucket or network creation, replacement or deletion.
   Check the source's final snapshot setting as in step 5. Review
   password and storage changes. An endpoint change must update
   all pinned DSNs and task definitions and rerun the migration.
   Run `terraform apply rollback.tfplan` only after review. Move any
   completed import file out. For a source with separate logins, confirm
   that the reconciler succeeded against the source endpoint and that the
   app and worker use `geolens_app`. Verify migration success and repeat
   step 6 against the source before reopening traffic.

Record who will retire the instance outside Terraform and when. After
checks pass, verify its `DbiResourceId` and retire it separately. Wait
until RDS releases the shared subnet and security groups before destroying
the stack. If you need to keep that instance, keep the whole stack and
state. Follow the [sweep procedure](../README.md#validating-a-recipe-change)
for both inventories. After rollback, also check the restored instance by
its recorded ID since neither inventory may include it.

Rehearse recovery with your own storage, DNS and state backend before
accepting real data. Test exports separately by importing them into an
empty installation. The [GeoJSON check](#validated) preserved feature
names and coordinates and assigned a new dataset ID. Use a database
backup and matching files to recover the application.

### Retention and deletion

- Automated RDS backups retain 14 days while the instance exists. Destroying
  the instance creates a final snapshot because `skip_final_snapshot` is false;
  that snapshot has no automatic expiration and must be reviewed and deleted
  separately when your retention policy permits. RDS retained automated backups
  are a separate setting to inspect at deletion.
- S3 noncurrent versions become eligible for lifecycle deletion after 30 days;
  lifecycle processing is asynchronous. Current objects remain until an
  operator or the application deletes them. `s3_force_destroy` remains false,
  so versioned objects and delete markers must be removed deliberately before
  Terraform can delete the bucket.
- CloudWatch logs retain 14 days. Secrets Manager uses a seven-day recovery
  window after secret deletion.
- The Terraform state bucket keeps its own version history and retention. It
  can contain old copies of generated credentials even after a stack is gone.

The recipe provides no automatic whole-account backup erasure guarantee.
Before stating a deletion date to a user, account for RDS snapshots and
retained automated backups, S3 versions and delete markers, state-bucket
versions, support exports and any copies held outside this stack. Record each
deletion.

## Teardown

After importing either database, use the recovery directory. Before removing
`prevent_destroy`, run `terraform state show aws_db_instance.this`. Stop
unless `resource_id` matches the active instance's `DbiResourceId` and
`skip_final_snapshot` matches the stack inputs. If taking a final snapshot,
verify that `final_snapshot_identifier` matches the pinned name and that
the name is still unused in RDS. If skipping it, expect no snapshot name.
Correct any snapshot name mismatch in the override, review and apply the
change, then recheck state. Require `terraform plan -detailed-exitcode`
to exit 0.

Follow the [cutover checklist](../README.md#rehearsing-a-database-cutover).
Remove only `prevent_destroy` from `recovery_override.tf`. Keep both
identifiers and `ignore_changes` in place. Review `terraform plan -destroy`
against the inventory before proceeding.

```sh
terraform destroy
```

What the defaults do on destroy: RDS takes a final snapshot and is then
deleted (`skip_final_snapshot = true` skips the snapshot), the bucket is
deleted only if it is empty (`s3_force_destroy = true` deletes it with its
objects), and each Secrets Manager secret enters a seven-day recovery window.
Nothing stops the database from going. On an install you care about, set
`deletion_protection = true` so destroy refuses the database until you turn
it off.

For the production profile, teardown is a reviewed operation: export the
data, verify the export, stop app and worker access, and wait for the retention
window before deleting stored copies. The profile's RDS deletion protection
blocks destroy until it is deliberately disabled. Empty the versioned
application bucket, including noncurrent versions and delete markers, before
destroy; `s3_force_destroy` stays false. Preserve the final RDS snapshot for as long
as you need it, then remove it and any retained automated backups separately.
Apply the state bucket's retention policy to every state version as well.

## Validated

### Separate database login

On 2026-12-28 in us-east-1, a disposable stack used the production profile
with GeoLens 1.37.0, TiTiler 2.5.1 and private RDS PostgreSQL 17.9. The
load balancer accepted only the operator's address. HTTP redirected to
HTTPS with a 301. The trial used an imported test certificate, local
hostname resolution and private local Terraform state. Public DNS and
the remote state backend remain untested.

With both services stopped, the trial verified a point-in-time restore
and seven S3 objects before enabling `separate_runtime_role` in place.
Bootstrap and Alembic both exited zero. Both services stayed at zero
tasks until explicitly restarted. The first failed health sample and
the next 200 were 25 minutes 50 seconds apart, including the restore.
All 15 application sessions used `geolens_app` and their addresses matched
the API and worker tasks. The original features and tile still served,
fresh ingestion passed and the next plan proposed no changes. Importing
the GeoJSON export into an empty Azure catalog preserved both point
locations and names under a new dataset ID.

The next rehearsal restored 16 S3 objects and a second point-in-time
copy of RDS. With writers stopped, the trial rotated only the runtime
password, then switched to the copy. After verifying fresh uploads, it
removed those two test datasets and checked every original object and
delete marker before returning to the source. Both switches kept the
same image versions and separate logins. On each database, bootstrap
and Alembic exited zero, the API and worker connected as `geolens_app`,
old and new layers served through the edge and the next plan was empty.
The health interruptions lasted 30 minutes 50 seconds for the restore
and rotation and 11 minutes 10 seconds for the return. These times
include the rehearsal checks.

The revised idle worker exited zero on all three stops in 25 to 28
seconds. The previous worker exited 137 after 61 seconds. The API
exited 137 on all four stops, so drain requests before replacing it.

Teardown removed the two detached copies and the source. All three
encrypted final snapshots reached 100%. After matching each snapshot to
its database ID, the trial removed those synthetic snapshots and the
dedicated test certificate. Terraform state was empty. Sweeps against
the cutover, return and combined inventories found only the two secrets
scheduled for deletion after their seven-day recovery windows.

### Earlier shared-login runs

Deployed, smoke tested and destroyed against a real AWS account three times
on 2026-09-07 with GeoLens 1.18.1. The first run proved the data path: dataset
upload through the CLI, ingestion by the worker, objects written to S3, and
features read back from the collection items endpoint. The last run, on the
final module, saw the api, titiler and worker containers pass their health
checks, both deployments complete without a rollback, and a browser sign-in
whose admin overview reported the external database, S3 storage and Redis
cache all healthy.

Deployed again on 2026-09-22 with GeoLens 1.20.0, then destroyed. A raster
uploaded through the api was converted by the worker and drawn in the browser
from titiler tiles read out of S3 with the task role. The same run found two
faults and checked their fixes live (#52). The worker did not subscribe to the
`download` queue, so URL imports never started; after the fix, the import that
had waited half an hour ran at once. And with S3 access removed from the task
role, the load balancer's deep health check failed until ECS stopped the task;
on `/api/health/live` the same outage left the task running and still serving
the catalog.

On 2026-09-23 a stack applied from that version was upgraded in place to the
next (#53). The tasks moved to ARM64 and came back healthy, the api accepted
the generated `SECRET_ENCRYPTION_KEY` at boot, a vector and a raster dataset
ingested through the load balancer and the raster rendered in the browser,
and the bucket refused a plain-HTTP request while serving HTTPS. The stack
was then destroyed.

On 2026-10-16 in us-east-1, with the cache on, a stack applied from the
previous recipe at GeoLens 1.24.0 was upgraded in place to this one at
1.25.1. The baseline reported the database, S3 and cache healthy and passed
`ingest-smoke.sh`. The upgrade's migrate task ran 0082 and 0083, and both
services completed their rollout with every container on a read-only root and
no capabilities, titiler as 1001:1001. Health reported 1.25.1 with all three
providers healthy. The 1.24.0 datasets still listed, served their collection
items and drew their raster tile, and `ingest-smoke.sh` passed again. A
Sentinel-2 COG registered by reference from Earth Search through
`/api/services/stac/import` served 200 PNG tiles through the edge, and the api
logged titiler's `/internal/raster-relay/` requests; nothing was copied into
the bucket. The one-off command path ran `scripts.rotate_secrets --dry-run`
(exit 0) and `scripts.trust_login_device` for an unknown user (exit 1, as it
should), and a probe in the same task showed the root read-only, its
scratch paths writable and no effective capabilities. The stack was then
destroyed; a sweep found nothing left but deregistered task definitions and
the secret in its seven-day recovery window.

On 2026-10-18 in us-east-1, with the cache on, this recipe applied GeoLens
1.25.1 and was then upgraded in place to 1.26.0. The baseline reported the
database, S3 and cache healthy and passed `ingest-smoke.sh`. The upgrade's
migrate task ran 0084 to 0086. `/api/health` answered 200 at every check
during the rollout, ten seconds apart, and then reported 1.26.0 with all three
providers healthy. The 1.25.1 datasets still served their collection items and
raster tile, and `ingest-smoke.sh` passed again. An append-only key minted for
the 1.25.1 vector dataset added a feature through the edge (201) and was
refused a read (401). The stack was then destroyed in one run; a sweep found
nothing left but the secret in its recovery window.

On 2026-10-19 in us-east-1, a stack applied from the previous recipe at
GeoLens 1.26.0 with the defaults was switched in place to this one with
`db_high_availability = true`. The baseline passed `ingest-smoke.sh`. RDS
converted the instance to Multi-AZ online in about seven minutes, and
`/api/health` answered 200 at every check during the apply, ten seconds apart.
The baseline datasets still served their collection items and raster tile,
and `ingest-smoke.sh` passed again. A forced failover
(`aws rds reboot-db-instance --force-failover`) completed in about 40 seconds,
with one health check in that window answering 503, and a plan afterwards
proposed no database change. The stack was then destroyed in one run. A sweep
right after it listed the instance's automated snapshot, which RDS removed a
minute later, and then found nothing left but the secret in its recovery
window.

On 2026-10-20 in us-east-1, a stack applied from the previous recipe at
GeoLens 1.26.0 planned to replace all three task definitions straight after
its own apply. This recipe planned no changes against the same state, so the
upgrade applied nothing and both services stayed on their task definitions.
Task definitions recreated from this recipe with `-replace` rolled both
services with `/api/health` answering 200 at every check, ten seconds apart,
and the next plan again proposed no changes. The baseline datasets still
served their collection items and raster tile, and `ingest-smoke.sh` passed
before and after. The stack was then destroyed in one run, and a sweep found
nothing left but the secret in its recovery window.

In a second run that day, a stack applied at GeoLens 1.26.0 from the recipe
before the #98 fix was upgraded in place to this one, which includes it. The
upgrade created the Application Auto Scaling target pinned at one task,
replaced the app task definition to add the 35-second stop timeouts, and
changed the target group (60-second deregistration delay, checks every 15
seconds) and the RDS storage ceiling (100 GiB) in place. `/api/health` answered
200 at every check, ten seconds apart, and the next plan proposed no changes.
The baseline datasets still served their collection items and raster tile, and
`ingest-smoke.sh` passed again. Raising `app_desired_count` to 2 changed only
the scalable target, ECS started the second task on its own, and the plan
stayed clean; `worker_desired_count = 2` ran two workers. Turning on
`app_autoscaling` (2 to 4 tasks, CPU target 60) added the target-tracking
policy, again with a clean plan afterwards. The stack was then destroyed in one run. A sweep 90
seconds later still listed the instance's automated snapshot, which RDS removed
within two more minutes, and then found nothing left but the secret in its
recovery window.

On 2026-10-24 in us-east-1, this recipe applied GeoLens 1.26.0 (9 minutes 50
seconds) and was then upgraded in place to 1.27.1 on the same state. The
baseline answered `/api/health` 200 and passed `ingest-smoke.sh`. The upgrade
applied in 3 minutes 17 seconds: the migrate task took 1 minute 12 seconds, the
worker rolled 1 minute 48 seconds in and the app after 1 minute 58 seconds.
During the rollout 41 health checks, ten seconds apart, all answered 200, and a
dataset request and an OGC items request every 5 seconds (164 requests) all
answered 200. An ingest started when the migrate task finished ran on the
1.26.0 tasks against the migrated schema and passed. Migrations 0087 to 0094
ran. The baseline vector and raster tile still served, a second
`ingest-smoke.sh` passed, and a group probe returned 200 `restricted` to a
member and 404 to a non-member. The stack was destroyed in one run (47
resources, 8 minutes 42 seconds); the app secret needed a force delete, and a
sweep found nothing else left.

On 2026-11-07 in us-east-1, this recipe applied GeoLens 1.27.1 (11 minutes 57
seconds) and was then upgraded in place to 1.30.0 on the same state. The
baseline answered `/api/health` 200 and passed `ingest-smoke.sh`. The upgrade
applied in 5 minutes 12 seconds: the migrate task took 1 minute 15 seconds, the
worker rolled 2 minutes 9 seconds in and the app after 3 minutes 52 seconds.
ECS could not place the first new app task because a GHCR manifest request for
the titiler sidecar image timed out (`CannotPullContainerError`); it placed the
task on its own 32 seconds later, and the load balancer served 1.30.0 4 minutes
47 seconds after the apply began. Over the 25 minutes around the rollout, 141
health checks, ten seconds apart, all answered 200, and a dataset request and an
OGC items request every 5 seconds (562 requests) all answered 200. An ingest
started while the app service was still rolling ran on the 1.27.1 tasks against
the migrated schema and passed. Migrations 0095 to 0102 ran, as the migrate
task's CloudWatch log showed. The baseline vector and raster tile still served,
a second `ingest-smoke.sh` passed, a dataset set to `restricted` answered 200 to
the admin and 404 to an anonymous caller, and a plan afterwards proposed no
changes. The stack was destroyed in one run (47 resources, 8 minutes 52
seconds); a sweep 90 seconds later found nothing left but the app secret in
its recovery window, which a force delete then removed.

On 2026-11-28 in us-east-1, this recipe applied GeoLens 1.30.0 (11 minutes 50
seconds) and was then upgraded in place to 1.35.0 on the same state. The
baseline answered `/api/health` 200 and passed `ingest-smoke.sh`. The upgrade
applied in 3 minutes 19 seconds, of which the migrate task took 1 minute 17
seconds, and the load balancer first answered 1.35.0 3 minutes 11 seconds
after the apply began. Over the eight and a half minutes around the upgrade,
from just before the apply to 5 minutes after it, 51 health checks, ten
seconds apart, all answered 200, and a dataset request and an OGC items
request every 5 seconds (196 requests) all answered 200. An `ingest-smoke.sh`
run started after the migrate task had finished, while the load balancer still
answered 1.30.0, and passed; which worker revision ran its jobs was not
recorded. Migrations 0103 to 0108 ran, as the migrate task's CloudWatch log showed. The
baseline vector and raster tile still served and a second `ingest-smoke.sh`
passed. On 1.35.0 a dataset export with one comparison in `where` answered 200
and one with a function call answered 400. A plan afterwards proposed no
changes. The stack was destroyed in one run (47 resources); the sweep found
nothing left but the app secret in its recovery window, which a force delete
then removed.

On 2026-12-27 in us-east-1, a disposable ARM64 trial stack with Valkey
and S3 versioning upgraded from GeoLens 1.35.0 to 1.37.0 and TiTiler 2.2.1
to 2.5.1. The 0113 preflight found no conflicts. Migrations 0109 through
0113 and the three 1.36 maintenance commands completed. The apply took
194 seconds. All 33 health checks during and after the upgrade returned
200. The load balancer first served 1.37.0 after 170 seconds. Both original
features and the raster tile still served. Fresh ingestion passed, and a
plan using the new defaults showed no changes.

With both services paused, RDS restored the database to 20:02:22 UTC
on a new private instance. The restore took 11 minutes 8 seconds from
the API request. All 12 objects restored from S3 versions matched their
checksums. An import block rebound the database, and the cutover apply
took 277 seconds. Terraform brought the worker back during that apply.
A separate plan against the paused state confirmed that the temporary
worker override keeps its desired count at zero. Both pairs of datasets
served after the switch, the exported point names and coordinates matched,
and a new upload passed. The follow-up plan showed no changes.

The trial used `skip_final_snapshot = true`. It did not exercise a final
snapshot on deletion or the reverse import. After verification, the
source instance was retired and one destroy
removed all 48 managed resources in 7 minutes 46 seconds. An automated
RDS snapshot in the first sweep disappeared on its own. The second
sweep found only the app secret in its seven-day recovery window.
