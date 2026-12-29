# GeoLens on Azure Container Apps

Terraform for running [GeoLens](https://github.com/geolens-io/geolens) on Azure
with managed services only. There is no cluster to operate and no server to
patch, and it pulls the published images straight from ghcr.io.

This is a community recipe, maintained on a best-effort basis like the Helm
chart. Docker Compose is still the primary documented install path.
[`clouds/azure.md`](../../clouds/azure.md) is the manual counterpart.

For an existing installation, [check the upgrade path](#upgrading-geolens)
before applying. Keep 1.37 pinned. This recipe cannot safely install the
unreleased 1.38 over a running 1.37 stack.

## What it deploys

```
                        internet
                           |
          Container Apps ingress  https://<name>-app.<env>.azurecontainerapps.io
                           |
   +-----------------------+-------- Container Apps environment ----------+
   |  app (1 replica, 1.75 vCPU / 3.5 GiB)                                 |
   |    frontend  nginx :8080   <- the ingress target                      |
   |    api       uvicorn :8000 <- reached over 127.0.0.1                  |
   |    titiler   uvicorn :8081 <- reached over 127.0.0.1                  |
   |                                                                       |
   |  worker (1 replica, 1 vCPU / 2 GiB, no ingress)                       |
   |  migrate (a job, run by Terraform before the apps roll)               |
   +-----------------------------------------------------------------------+
         |  virtual network                |  /app/staging (api, worker)
   PostgreSQL Flexible Server 17     Storage account             Azure Managed Redis
   (private access only)             blob: datasets, rasters     (optional)
                                     file share: staging
                                     (this subnet only)
```

The frontend container is the application edge. It serves the single-page app,
proxies `/api` and `/raster-tiles` to the api, blocks `/api/metrics`, and rate
limits anonymous raster traffic. It is the only container with ingress.

Uploads reach the worker through a shared directory, not through Blob Storage:
only `STORAGE_PROVIDER=s3` hands an upload over through the bucket. The api and
the worker therefore both mount an Azure Files share at `/app/staging`, the
counterpart of the Helm chart's staging claim.

The migrate job creates the extensions, schemas and reader role, then runs
`alembic upgrade heads`. To transfer ownership of tenant functions, the
Flexible Server administrator temporarily grants the provisioner `CREATE` in
`catalog` and borrows membership in that role. The job revokes both grants
even if Alembic fails. Terraform starts the job through the Azure CLI and
waits for it before the apps roll.

To verify the hand-back, check `pg_auth_members` for the temporary
membership and confirm the provisioner no longer has `CREATE` in
`catalog`. The [Flexible Server administrator](https://learn.microsoft.com/en-us/azure/postgresql/security/security-access-control#improved-control-for-azure_pg_admin)
can still manage roles through `azure_pg_admin`. On PostgreSQL 17,
`pg_has_role` can therefore return true for the administrator even after
the job revokes its grant.

Container Apps terminates TLS on its own hostname and redirects plain HTTP, so
the deployment is HTTPS from the first apply. The database has no public
endpoint, and the storage account refuses anything but the Container Apps
subnet, even a request signed with its own key.

## Prerequisites

- Terraform 1.9 or newer
- The Azure CLI, logged in (`az login`) to the subscription you deploy into.
  The migrate step shells out to it, and the admin password output reads a
  secret through it.
- Contributor on the subscription, which covers creating the resources and
  registering their resource providers.
- A region where your subscription may create a Flexible Server. Many
  subscriptions are barred from the busiest regions, eastus, eastus2 and
  westus2 among them, and the create fails only after the network is up.
  Check first:

  ```sh
  az postgres flexible-server list-skus --location westus3 \
    --query "[0].{restricted:restricted, reason:reason}"
  ```

  An empty `reason` means the region is open to you.

  Container Apps has its own capacity limits. A region under pressure fails
  the environment with `ManagedEnvironmentCapacityHeavyUsageError` a few
  minutes in, and leaves a `Failed` environment behind that Terraform does not
  track. Delete it (`az containerapp env delete --name <name>-env
  --resource-group <name>-rg --yes`, which takes about ten minutes) before you
  retry or destroy, then try another region.
- A remote state backend before storing real data. The module declares none;
  its state holds the database passwords, JWT secret, stored-secret encryption
  key, storage account key and admin password.

## Quick start

```sh
cp terraform.tfvars.example terraform.tfvars   # set subscription_id
terraform init
terraform apply
```

The first apply takes about ten minutes, most of it waiting for the database
(and for the cache, when it is on).

Then read the generated admin password and open the app:

```sh
eval "$(terraform output -raw admin_password_command)"
terraform output app_url
```

Log in as the user in `admin_username`, default `admin`.

## Separate database logins

For a new single-tenant stack, set `separate_runtime_role = true` in
`terraform.tfvars` before the first apply. Use a stable GeoLens image tag
of `1.37.0` or later without a `v` prefix or leading zeros. The default is
`false` so an upgrade cannot change table ownership while the apps are writing.
The [Azure rehearsal](#validated) covered switching an existing stack.

The migrate job keeps the Flexible Server administrator login, `geolens`.
Its init container runs the [GeoLens role reconciler](https://github.com/geolens-io/geolens/blob/v1.37.0/scripts/lib/configure-runtime-db-role.sh)
from the matching `geolens-backup` image before Alembic. The api and worker
get only the generated `geolens_app` database login. It owns relations in
`data` and can edit catalog records. The administrator retains ownership of
catalog tables, including the migration version table.

For an existing stack, schedule a maintenance window. Upgrade to a supported
release first, keeping the shared login for that apply.

1. Follow the [cutover precautions](#backups-and-restore) to restrict access,
   drain requests and jobs, then stop both apps and any other writers. While
   writes are paused, record a database restore point and take matching blob
   snapshots. Verify you can restore both before enabling separate logins.
   If any other client relies on `PUBLIC CONNECT`,
   grant its login explicit `CONNECT` on `geolens` before proceeding.
2. Leave the image versions pinned. Enable `separate_runtime_role`, review
   the plan and apply. Check that the init container and migration both
   succeeded. The reconciler refuses an unmarked `geolens_app` login. If it
   already exists, investigate its ownership before retrying.
3. Start both apps if still stopped. Check that the api and worker are
   healthy and their sessions in `pg_stat_activity` use `geolens_app`.
   Read an existing layer and ingest a new one before reopening access.

To rotate the runtime password, repeat step 1 before planning with
`-replace='random_password.runtime[0]'`. Keep both apps stopped while you
review and apply the plan. Verify that the init container reset the runtime
password and the migration succeeded before restarting the apps in step 3.

Turning the flag off cannot return ownership to the administrator. To undo
adoption, [restore the pre-adoption backup](#backups-and-restore) with the
old settings. Dropping `geolens_app` risks losing data it owns.

## Custom domain

The app already serves HTTPS on its own hostname. To put your domain in front
of it, create two DNS records, bind the domain, then tell GeoLens its new
origin:

```sh
# CNAME  geolens.example.com        -> terraform output app_hostname
# TXT    asuid.geolens.example.com  -> terraform output custom_domain_verification_id
az containerapp hostname add  --resource-group <name>-rg --name <name>-app --hostname geolens.example.com
az containerapp hostname bind --resource-group <name>-rg --name <name>-app --hostname geolens.example.com \
  --environment <name>-env --validation-method CNAME
```

`bind` issues a free managed certificate. Once the domain answers, set
`public_app_url = "https://geolens.example.com"` and apply. That value feeds
every URL the api hands out and the OAuth redirects, so set it only once the
domain resolves. Terraform does not manage the binding: a certificate that
Azure is still issuing would otherwise stall the apply.

## Updating the recipe

The worker command now uses `exec`. Applying this recipe to an existing
stack replaces the running worker even if image tags and database logins
stay the same. Drain its queue first.

On an existing stack, the first apply of the recipe with support for
separate logins reruns the migrate job once, even with
`separate_runtime_role = false` and unchanged image tags. The job template
embeds the updated `migrate.py`. With the flag off, the apps keep the shared
login and the job skips role reconciliation.

## Upgrading GeoLens

Upgrading to 1.38 (unreleased) is blocked. Do not override
`geolens_version`. `worker_replicas` must be at least one and the migrate
job runs before Container Apps replaces the worker revision. The old
revision can keep running during the switch.
Wait until the recipe can verify that every old worker has stopped and
passes the [upgrade checks](../../clouds/README.md#before-a-138-upgrade)
on a real account.

For supported releases through 1.37, read the target version's notes.
Take a 1.26 stack through 1.27.1 before any later release (see the
1.29.0 note below). Pin `geolens_version` in `terraform.tfvars` before
applying, or the next apply picks up the recipe default.

The migrate job's image changes, so the
migration runs again against the new image, and only then do the apps roll
onto a new revision. Container Apps keeps the old revision serving until the
new one is ready, but Terraform does not wait for that, so check it after an
apply:

```sh
az containerapp revision list --resource-group <name>-rg --name <name>-app \
  --query "[?properties.active].{revision:name, health:properties.healthState}" --output table
```

Upgrading to 1.22.0 from an earlier release: file replacements use a new
worker task. A replacement submitted while a worker from the previous release
is still running can fail as an unknown task. Nothing is published when that
happens, so submit the replacement again once every worker runs 1.22.0.

Upgrading to 1.23.0: importing, re-uploading or refreshing a service that
needs a token now requires a cache the api and worker share. With
`cache_enabled = false` those requests answer 503
`credential_store_unavailable`. Services without a token are unaffected.

Upgrading to 1.25 from an earlier release (1.25.1 is the first with api and
worker images): migration 0083 builds its indexes on `ingest_jobs` and
`records` with `CREATE INDEX CONCURRENTLY`, which waits for open
transactions to finish and takes longer on a large catalog. The apply
waits up to an hour for the migrate job, the job's own replica timeout, while
the previous revision keeps serving. If the job fails, apply again; 0083
drops and rebuilds the invalid index an interrupted build leaves behind. If
the apply stops for another reason, such as its deadline or a failed `az`
call, the execution may still be running: check it with
`az containerapp job execution list --resource-group <name>-rg --name <name>-migrate`
and wait until it reports Succeeded, Failed or Stopped before applying again,
so two migrations never overlap. After 10 failed password sign-ins within an hour, an account answers
429 to browsers it doesn't know. To let an admin back in, open a shell in the
api container with
`az containerapp exec --resource-group <name>-rg --name <name>-app --container api`
and run `/app/.venv/bin/python -m scripts.trust_login_device <username>`,
which prints a link that works once, within 10 minutes. The [chart's notes](../../helm/geolens/README.md#migrations-and-upgrades)
on private certificate authorities and Cloudflare Web Analytics need a mounted CA
bundle or frontend env, which this recipe does not expose.

Upgrading to 1.26.0: migrations 0084 to 0086 are additive. 0085 waits at most
5 seconds for its lock on `catalog.datasets` instead of queueing behind other
writes, so on a busy catalog the migrate job can fail with a lock timeout.
The apply then stops before the apps roll, and the previous revision keeps
serving. Apply again.

Upgrading to 1.27.1: from 1.26, upgrade straight to 1.27.1 rather than 1.27.0.
1.27.0's migration 0088 drops columns that 1.26 reads, so 1.26 replicas still
serving during the rollout fail dataset requests and jobs until they are
replaced; 1.27.1 keeps those columns. Migrations 0087 to 0094 run. 0088 and
0091 to 0094 wait at most 5 seconds for their locks instead of queueing behind
other writes, so on a busy catalog the migrate job can fail with a lock
timeout. The apply then stops before the apps roll, and the previous revision
keeps serving. Apply again. 0088 moves each dataset's kept previous version
onto its version row, so rolling back below 1.27 refuses while any dataset
keeps more than one previous version. From 1.27.0, no migration runs.

Upgrading to 1.28.0: migrations 0095 and 0096 only add tables and a nullable
column, so 1.27 replicas keep serving during the rollout. Both wait at most 5
seconds for their locks on the users and maps tables instead of queueing
behind other writes, so on a busy catalog the migrate job can fail with a
lock timeout. The apply then stops before the apps roll, and the previous
revision keeps serving. Apply again.

Upgrading to 1.29.0: migrations 0097, 0099 and 0100 only add tables and
columns. 0101 drops the four `catalog.datasets.previous_version_*` columns,
which have been empty since 1.27 and which neither 1.27 nor 1.28 reads, so
1.28 replicas keep serving during the rollout. Coming from 1.26, upgrade to
1.27.1 first. Each migration waits at most 5 seconds for its locks, so on a
busy catalog the migrate job can fail with a lock timeout. The apply then stops before
the apps roll, and the previous revision keeps serving. Apply again.

Upgrading to 1.30.0: migration 0102 only widens the check constraint on
`catalog.dataset_assets.key` to allow the new `vrt_overview` asset, which 1.29
replicas never write, so they keep serving during the rollout. It drops and re-adds
the constraint in one transaction and validates it afterwards without blocking
reads or writes. The migration waits at most 5 seconds for its lock, so on a busy
catalog the migrate job can fail with a lock timeout. The apply then stops before
the apps roll, and the previous revision keeps serving. Apply again.

Upgrading to 1.31.0: migration 0103 only widens the check constraints on
`catalog.datasets.source_format` and the refresh run origin kind to allow
`database`, which 1.30.1 and 1.29.2 replicas never write, so they keep serving during
the rollout. Nothing changes beyond the usual migration step. SQL Server import
stays off until you set `DATABASE_SOURCES`; set it only after every worker runs 1.31.0,
because an older worker does not know the import task and leaves the job pending.
Use a read-only login granted only the schemas and tables users should see, since
any user who can create datasets can list and import what it can read. Leave it
empty in `multi_tenant` mode, which refuses to start with it set. The migration waits at most 5 seconds
for its lock, so on a busy catalog the migrate job can fail with a lock timeout. The apply then stops before
the apps roll, and the previous revision keeps serving. Apply again.
Once 0103 has run, a restarted replica on 1.30.1 or 1.29.2 refuses to start because the
database is ahead of its migrations (replicas already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.32.0: migrations 0104 and 0105 add two nullable columns (the API
key that created a map, and a dataset version's geometry columns) and widen the API
key scope check to allow `map_author`. 1.31.0 replicas read none of them, so they keep
serving during the rollout, though they refuse a `map_author` key. Both migrations wait at most 5 seconds for their locks, so on a busy catalog the
migrate job can fail with a lock timeout. The apply then stops before the apps roll,
and the previous revision keeps serving. Apply again.
While both releases run, a 1.31.0 replica answers 403 to a tile URL that a 1.32.0
replica signed for an embedded map, so embedded maps can miss tiles until the rollout
finishes; a reload recovers. An admin transfer of a map now revokes its embed tokens.
Anonymous OGC API, STAC and catalog search reads stop after 30 seconds of database
time and answer 503 (`DB_ANONYMOUS_READ_TIMEOUT_SECONDS`). `SESSION_SECRET_KEY` is
optional and falls back to `JWT_SECRET_KEY`; if you set it, use at least 32
characters that differ from the JWT and tile signing secrets, and the same value on
every API replica. 1.32.0 logs a warning for a `TILE_SIGNING_SECRET` shorter than 32
characters or equal to a published example, and for the database password
`geolens`; the first release on or after 2027-02-10 refuses to start with
either, so change them before then.
Once 0104 has run, a restarted replica on 1.31.0 refuses to start because the
database is ahead of its migrations (replicas already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.34.0: migration 0106 adds a nullable `bookmarks` column to maps, and
0107 adds a nullable `manifest_key` column to maps and to map layers, each with a
partial unique index. Both only add, so replicas still on 1.33.0 keep serving during
the rollout. Map requests can wait briefly while the migrations hold their locks on the maps
tables; a migration that can't take a lock within 5 seconds stops, and you run the
upgrade again. Publish manifest version 2 is a preview: finish upgrading every worker
before you send a version 2 publish, because a worker still on 1.33.0 that takes a
version 2 job leaves it to fail. Version 1 is unchanged. No new
recipe input is required. Overlays now use `EXTENSION_API_VERSION=26`.
Once 0106 has run, a restarted replica on 1.33.0 refuses to start because the
database is ahead of its migrations (replicas already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout. Stop the api and worker first, so nothing new is
written while you work, then record those changes before restoring and apply them
again afterwards.

Upgrading to 1.35.0: migration 0108 replaces the worker's job-fetch function in place.
Its signature and result are unchanged, so replicas still on 1.34.0 keep fetching jobs
during the rollout. Finish upgrading every api and worker replica before you republish a
raster through a publish manifest, version 1 or 2, or send a version 2 publish that
names `groups`. An api still on 1.34.0 refuses a publish that names `groups`. A worker
still on 1.34.0 leaves the raster job to fail and ignores `groups`: a new dataset
publishes without being shared, and a replacement that drops a group (`groups: []`)
still reaches the groups the dataset already has, so check the grants on any dataset
republished during the rollout. Upgrade the Python SDK and CLI to 1.35 before you read
the status of a version 2 job with them, because the 1.34 SDK raises on the new
`manifest_groups_left_off` and `manifest_widening_kept` warnings. Every upload here is
staged on the Azure Files share, and a finished upload that nothing has claimed yet now
waits there 24 hours before the stale sweep cancels it, or `PENDING_JOB_TIMEOUT_SECONDS`
plus an hour if that is longer, where it waited `PENDING_JOB_TIMEOUT_SECONDS`, an hour by
default. Those files count against the share's quota. A file uploaded for a manifest is
unclaimed until the manifest is applied. An upload sent through a dataset's
**Re-upload** names the dataset it replaces and keeps the shorter timeout. A replica
still on 1.34.0 cancels an unclaimed upload after the shorter timeout, so finish the
rollout before you upload a large version 2 batch.

Check saved export links and scripts before upgrading. The `where` filter
accepts a single condition in the
[1.35 filter language](https://github.com/geolens-io/geolens/blob/v1.35.0/UPGRADING.md?plain=1#L198-L207).
For example, `population > 1000` works. A function call such as
`lower(city) = 'york'` returns HTTP 400 immediately.

A table registered on 1.35.0, or refreshed on it while its `geom_4326`
column is missing, gets `geom_4326` as a stored generated column, unless the table already has a plain
`geom_4326` or its `geom` is itself generated. 1.34.0 can't add features to such a table
or change their geometry (attribute edits and deletes still work), so finish upgrading
every replica before you register or refresh tables. A load from outside GeoLens that
names `geom_4326` in a COPY fails on such a table, and `ogr2ogr -append` does that by
default: leave the column out or set `PG_USE_COPY=NO`. The bundled frontend proxy now
accepts a 16 KiB request line, so a map whose layers read many columns keeps working at
the edge. No new recipe input is required.
Overlays now use `EXTENSION_API_VERSION=28`. Once 0108 has run, a restarted replica on 1.34.0
refuses to start because the database is ahead of its migrations (replicas already
running keep serving), so roll back from the pre-upgrade backup. The restore loses every
write made after that backup, including writes the previous release accepted during the
rollout. Stop the api and worker first, so nothing new is written while you work, then
record those changes before restoring and apply them again afterwards. A manifest raster
republish replaces the raster and removes the old file once the new one serves, and the
database backup holds no raster files. A restore after such a republish points the
dataset at a file that is gone, so hold manifest raster republishes until you no longer
need the rollback, or take the raster storage backup at the same point as the database
backup and restore both together.

Upgrading to 1.36.0: migrations 0109 to 0111 only add columns and a check
constraint, so replicas still on 1.35.0 keep serving while they run. 0110 and 0111 wait at most 5 seconds for their locks, so on a busy catalog the migrate job can fail with a lock timeout. The apply then stops before the apps roll, and the previous revision keeps serving. Apply again. Migrations only move forward, so
roll back from the pre-upgrade backup, not with a downgrade. Finish the rollout before you send publish manifests that remove map layers.
Before you upgrade, check the Auth tab of the admin settings: an enabled
generic OIDC provider now needs a discovery URL or an authorization endpoint,
and one saved with neither no longer shows on the sign-in page, and a
configuration export that holds it no longer imports. Once every replica is on
1.36.0, clear the stored map thumbnails and share images once, because those
stored before 1.36 don't record their datasets and keep being served after the
datasets change: run `/app/.venv/bin/python -m app.modules.catalog.maps.clear_unstamped_images`
in the api container with `az containerapp exec`. On a single-organization deployment, also run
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
answers 429. The api replicas share that count only when `cache_enabled` is true; without it each api process counts on its own.
The first sign-in password change applies only to an admin password that
`install.sh` generated, and the recipe sets none of that. Overlay authors:
`EXTENSION_API_VERSION` is now 29.

Upgrading to 1.37.0: migration 0112 adds one small table. Migration 0113 makes user names and emails unique regardless of letter case, and it stops the upgrade, changing nothing, when two accounts differ only in case, such as `Alice` and `alice`. Replicas still on the previous release keep serving while both run, though sign-ups and account changes wait while 0113 builds its indexes. Before you upgrade, look for such accounts. Run it with `psql` against the PostgreSQL server, from a host that can reach it.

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

No rows means 0113 won't stop. For each row, decide which account keeps the name and change the others: an email on the admin Users page, a user name with SQL; GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.37.0/UPGRADING.md#accounts-whose-names-differ-only-in-case) has the statements. If 0113 stops anyway, the migrate job fails, the apply stops before the apps roll, and the previous revision keeps serving. Read the failed execution's log with `az containerapp job logs show --resource-group <name>-rg --name <name>-migrate --execution <execution> --container migrate`, using the execution name the apply output prints; it lists the accounts. Fix them as above, then apply again. Migrations only move forward, so roll back from the pre-upgrade backup, not with a downgrade.

The defaults are GeoLens 1.37.0 and TiTiler 2.5.1. Update
`geolens_version` and `titiler_version` together if your inputs pin them.
The recipe no longer sets `MALLOC_ARENA_MAX` on TiTiler. Check any custom
container definitions for a leftover cap of 2.

Pause new work and [drain requests and jobs](../../clouds/README.md#before-running-more-than-one-replica)
before replacing 1.37.0 containers. The api can miss the stop signal even
with the updated worker command. Older recipes launch the worker through
a shell that may not forward the signal. If you supply the worker command
through `sh -c`, use `exec uv run --no-dev python -m app.worker` so the
worker receives it.

`AWS_USE_INSTANCE_PROFILE` is an AWS setting and doesn't apply here.

Overlay authors: `EXTENSION_API_VERSION` is now 31.

## Configuration

The variables cover the infrastructure and the application settings a first
install usually changes. Everything else GeoLens reads from the environment
goes through two escape hatches, the same way the Helm chart's `extraEnv` and
`existingSecret` work.

`extra_env` is a map of plain settings for the api, worker and migrate
containers. An entry overrides a default of the same name. `extra_secrets` is
a map of secret settings, env name to value, stored as Container Apps secrets
and passed by reference, so the portal shows the name and not the value.

```hcl
extra_env = {
  REGISTRATION_ENABLED = "true"
  OPENAI_MODEL         = "gpt-4o"
  SMTP_HOST            = "smtp.example.com"
  SMTP_FROM_ADDRESS    = "geolens@example.com"
}

extra_secrets = {
  OPENAI_API_KEY = "sk-..."
  SMTP_PASSWORD  = "..."
}
```

The [configuration reference](https://docs.getgeolens.com/guides/quickstart/configuration/)
lists every setting. A few names are off limits in both maps, and the plan
fails on any of them (`reserved_env` in `variables.tf` has the full list):

- The secrets the recipe generates: `DATABASE_URL_OVERRIDE`, `JWT_SECRET_KEY`,
  `SECRET_ENCRYPTION_KEY`, `AZURE_STORAGE_ACCOUNT_KEY`, `REDIS_URL` and the two
  `GEOLENS_ADMIN_*` values.
- `WORKER_CONCURRENCY` comes from `worker_concurrency`. If you previously
  set it in either map, move the value to that input before upgrading.
- Its own wiring: `SECRETS_REVISION`, `GEOLENS_BOOTSTRAP_B64`,
  `GEOLENS_API_RUN_MIGRATIONS`, `UPLOAD_STAGING_DIR`, `WORKER_SHUTDOWN_TIMEOUT`
  and the api-only `PROMETHEUS_MULTIPROC_DIR`.
- What titiler is wired to: `STORAGE_PROVIDER`, `TITILER_BASE_URL`,
  `REMOTE_RASTER_RELAY_BASE_URL` (titiler reads remote rasters through the api),
  and the storage account URL and connection string.
- `DATABASE_SSL_MODE`, `GEOLENS_MIGRATION_DB_ROLE` and `GEOLENS_RUNTIME_DB_ROLE`.
  With separate logins the recipe also owns the tenancy mode, database
  credentials and URL overrides. The tile pool uses the same login as the api.
- `PUBLIC_APP_URL`, `PUBLIC_API_URL` and `UPLOAD_MAX_SIZE_MB`, which come from
  `public_app_url` and `upload_max_size_mb` because the frontend edge needs
  them too.

No name may appear in both maps either.

Container Apps keeps running replicas on the old value of a changed secret.
Each template includes a digest of its secrets. An app secret change rolls
a new revision and re-runs the migrate job. With separate logins, rotating
the administrator password alone re-runs only the job.

The recipe generates `SECRET_ENCRYPTION_KEY`, the dedicated key for the
secrets GeoLens stores such as SSO client secrets, so rotating the JWT secret
does not make them unreadable. Do not replace
`random_bytes.secret_encryption_key` to rotate it; that strands what it
encrypted.

`upload_max_size_mb` is rendered into both the api and the frontend edge, so
the two limits cannot drift apart. On Azure every upload streams through the
api: presigned uploads are an S3-only path.

## Scaling

- `cache_enabled` creates an Azure Managed Redis instance. Since GeoLens
  1.23.0 any import, re-upload or refresh of a service that needs a token
  answers 503 without it, whatever the replica count. It stays off by default
  because it bills from the moment it exists.
- `app_replicas` is the minimum number of app replicas. More than one needs
  `cache_enabled = true`; the plan refuses otherwise, since each api would
  keep its own in-memory cache.
- `app_max_replicas` turns on autoscaling. It defaults to `app_replicas`, so
  the app stays fixed. Set it higher and Container Apps adds a replica for each
  50 concurrent HTTP requests, up to that maximum. It needs
  `cache_enabled = true` too. Every replica opens its own database
  connections, so read "Database connections" first.
- `worker_replicas` runs more copies of the worker, and `worker_concurrency`
  adds parallel job slots in each. The app tolerates several workers. Raise
  `worker_cpu` with concurrency. Replicas are fixed, since CPU is a poor
  signal for the queue; see "Scaling the worker on queue depth". On B1ms both
  stay at 1.
- `api_cpu` and `worker_cpu` set vCPU, and each container gets twice that in
  GiB of memory, the ratio Consumption allows. The worker default of 2 GiB
  handles modest rasters; GDAL ingestion of large ones wants more.
- `db_high_availability` adds a zone-redundant standby with automatic
  failover. It needs a General Purpose or Memory Optimized `db_sku_name` (the
  plan refuses a Burstable one) and a region with availability zones, and
  roughly doubles the compute cost. Connections drop during a failover, so
  requests in flight fail. To add a standby to a server that is already
  Burstable, apply the new `db_sku_name` first and set `db_high_availability`
  in a second apply. Azure checks the standby against the SKU the server has
  now, so making both changes in one apply fails with
  `HANotSupportedForBurstableSku`. The SKU change restarts the server and took
  GeoLens offline for about seven minutes in testing, so schedule it.
- `db_sku_name` and `db_storage_mb` size the database. `db_storage_mb` is the
  initial size only: auto-grow is on, so the server grows its own disk before
  it fills, and Terraform ignores the size afterwards. Azure never shrinks a
  disk. To grow it yourself, use the portal or
  `az postgres flexible-server update`.
- `zone_redundancy_enabled` spreads the Container Apps environment across
  availability zones. It is off by default and Azure fixes it when the
  environment is created: turning it on for an existing stack makes Terraform
  replace the environment, and with it both apps and the migrate job, which
  means downtime and a new app hostname. Microsoft also asks for at least two
  replicas to get any spread, so pair it with `app_replicas = 2` and
  `cache_enabled = true`. The environment subnet only has to be a `/27` or
  larger, and this recipe gives it a `/24`. It costs nothing extra. The
  database is separate: use `db_high_availability`.

### Database connections

`B_Standard_B1ms`, the default, allows 50 connections and Azure reserves 15,
leaving 35. On B1ms the recipe runs one api process
(`UVICORN_WORKERS=1`) and leaves `UVICORN_MAX_REQUESTS` unset. The 1.35 and
1.37 images apply a request limit only with multiple processes. Older
images could stop the only process, so the plan still rejects that setting
on B1ms. The api gets `DB_POOL_SIZE=2`, `DB_MAX_OVERFLOW=0` and a tile
pool with `TILE_POOL_MIN_SIZE=1` and `TILE_POOL_MAX_SIZE=1`. The worker gets
`DB_POOL_SIZE=worker_concurrency` and `DB_MAX_OVERFLOW=0`. `extra_env`
overrides the pool settings. For 1.37 the pool and queue budget starts at
`DB_POOL_SIZE + DB_MAX_OVERFLOW + 3` for the job queue connector, plus one
held for readiness probes, `TILE_POOL_MAX_SIZE` in the api and one connection
that listens for jobs in the worker:

```
api     1 process   x (2 + 0 + 1 + 3 + 1)         =  7
worker  1 replica   x (1 + 0 + 3 + 1 + 1)         =  6
one revision                                      = 13
a rolling revision runs old and new together      = 26   (limit 35)
```

These 1.37 figures exclude direct clients and operations. Under the
[1.38 sizing rules](../../clouds/README.md#planning-for-138-unreleased)
(unreleased), the same B1ms settings give 11 API connections including
4 direct exports, plus 8 worker connections with one import and both
listeners. That makes 19 per revision. Two fully active 1.38 revisions
would need 38 before operations or other clients, exceeding the 35
ordinary slots. Avoid overlap or choose a larger tier before testing the
new images.

These 1.38 figures are for sizing only. The one-connection worker pool
with zero overflow is too small for workspace exports. Even with
`worker_concurrency=1`, a table export can hold at least three ORM
connections at once for the snapshot, table reader and schema checker.
Before testing exports, increase the worker pool and leave room for
overlapping jobs. Setting `DB_POOL_SIZE` or `DB_MAX_OVERFLOW` in `extra_env`
affects both apps, so recalculate the API and worker budgets together.

GeoLens 1.26.0 holds no readiness connection, so it uses one fewer in each
process. The cost is one tile render at a time in the api. B1ms has room for
one app replica with one api process and one worker with one job slot, so the
plan refuses `app_replicas`, `app_max_replicas`, `worker_replicas` or
`worker_concurrency` above 1 on it, and `UVICORN_WORKERS` above 1 or any
`UVICORN_MAX_REQUESTS` in `extra_env` or `extra_secrets`. Larger SKUs get the
app defaults, which fit their much higher limits; the
[connection budget](../../clouds/README.md#database-connections) has the
formula.

To scale out, move to a larger `db_sku_name`. This recipe connects directly
to Flexible Server. See the [pooler guidance](../../clouds/README.md#database-connections)
before considering Azure's built-in PgBouncer.

### Uploads and the ingress timeout

Container Apps ingress closes a request that takes longer than 240 seconds
(Microsoft's documented limit), and on Azure every upload streams through the
api because presigned uploads are S3-only. An upload that cannot finish in 240
seconds fails. At 10 MB/s that is about 2.4 GB, at 2 MB/s about 480 MB, and
the default `upload_max_size_mb` of 500 assumes a client faster than that.
Size it to the slowest uplink you support, times 240 seconds, with margin. For
larger files, register them by reference from a service or bucket, or upload
from a network inside Azure.

### Staging share and replica size

The staging file share is created with a 100 GiB quota and holds every
upload and conversion in flight. Concurrent large ingests count against that
quota, and a standard SMB share has its own IOPS and throughput limits, which
bound how fast several workers can write. The premium NFS share the Simplified
list mentions is the upgrade.

Everything runs on the Consumption profile, which caps a replica at 4 vCPU and
8 GiB. That limits `api_cpu` (the app's three containers share 4 vCPU) and
`worker_cpu` (4 at most). A single raster larger than the worker's memory
needs a Dedicated workload profile with larger instances. The recipe does not
create one; add a `workload_profile` to the environment and point the worker's
`workload_profile_name` at it.

### Scaling the worker on queue depth

The worker has no ingress, so only a KEDA scaler can move it, and the recipe
does not add one. [`clouds/azure.md`](../../clouds/azure.md#containers) has the
PostgreSQL scaler query to put in a custom scale rule. Keep the worker count
within the connection budget above.

## What is deliberately simplified

Every shortcut is marked with a `# ponytail:` comment naming its ceiling.

- The frontend, api and titiler run in one app. They share a network namespace
  and talk over loopback, so there is no service discovery to run, but they
  cannot scale independently.
- The apps share the migration administrator login unless you
  [enable separate database logins](#separate-database-logins).
- The database has no standby unless `db_high_availability` is set, which needs
  a General Purpose SKU and roughly doubles its compute cost.
- Blob storage is LRS: three copies in one datacenter. ZRS or GZRS guards
  against losing a zone or a region.
- titiler reads blobs with the storage account key, which can also write and
  delete. A read-only SAS is the upgrade, at the price of rotating it.
- The cache is one node on a public endpoint, protected by TLS and its access
  key. A private endpoint and high availability are the upgrade.
- Secrets live in Container Apps and in Terraform state rather than in Key
  Vault. Key Vault references are the upgrade when rotation and auditing need
  to happen outside Terraform.
- Staging is an SMB share, so the worker's raster conversions write over the
  network. A premium NFS share is the upgrade when ingest throughput matters.
- The app autoscales only on HTTP concurrency and the worker not at all; see
  "Scaling the worker on queue depth".
- Neither app scales to zero. The api takes the better part of a minute to
  start, which is a long wait for a first request.

## Cost

Roughly $100 a month at the defaults in westus3 when the app is mostly idle,
and up to about $250 under constant load, at list prices from the Azure Retail
Prices API in September 2026. Container Apps bills a replica at a lower rate
while it is idle: the app's 1.75 vCPU and 3.5 GiB come to $41 idle and $138
busy, the worker's 1 vCPU and 2 GiB to $24 and $79, less about $5 of monthly
free grant. The rest is steady: $16 for PostgreSQL B1ms with its 32 GiB, about
$22 for the load balancer and public IP the environment puts in its
infrastructure resource group, and a few dollars for logs, blobs and the
staging share. The cache, which importing a service that needs a token
requires, adds about $12 a month.

## Backups and restore

Flexible Server keeps automated backups for `backup_retention_days`
(7 by default, up to 35) and restores to a new server. This recipe
does not enable blob versioning or soft delete. Make a separate backup
or take snapshots of the blobs before a rehearsal. The database backup
contains neither the blobs nor the staging share.

Follow the [cutover and rollback checklist](../README.md#rehearsing-a-database-cutover)
and section 3 of the [GeoLens runbook](https://github.com/geolens-io/geolens/blob/v1.37.0/RUNBOOK.md)
for managed PostgreSQL. Keep the original server until you've tested the
new revisions.

Before draining the disposable stack, restrict frontend access to the
operator. A cutover apply can undo a rule set in the Azure portal.
In the private, initialized recovery copy, edit the existing `ingress`
block of `azurerm_container_app.app` in `containerapps.tf`. Keep the port,
traffic weights and other settings intact. A partial override would
replace the whole block. Use a single
[`ip_security_restriction`](https://learn.microsoft.com/en-us/azure/container-apps/ip-restrictions)
with `name = "recovery"`, `action = "Allow"` and `ip_address_range` set
to the operator's dedicated public IPv4 address as a `/32`. Don't use a
shared egress address or proxy.

Record the running image tags and settings and keep them for this first
apply. Review and apply a separate plan that changes only the ingress rule.
Confirm that `/api/health` returns 200 from the operator's address and
that ingress denies the same request from another public address.
Stop if either check fails. Every cutover and rollback plan must keep
this as the sole IP restriction.

1. Drain uploads and jobs so that the staging share holds no in-flight
   work. [Stop both Container Apps](https://learn.microsoft.com/en-us/rest/api/resource-manager/containerapps/container-apps/stop?view=rest-resource-manager-containerapps-2025-01-01)
   and wait until each reports `Stopped`. Pause tile seeders and other writers.
   Take a UTC recovery point and matching blob snapshots. For incident recovery
   use backups from before the loss and account for later writes.
2. Restore into the same resource group, delegated subnet and private
   DNS zone. Set `rg` to the group, `source` to the full server resource
   ID, `restored` to a new server name and `point` to the UTC timestamp.
   Use the subnet and zone resource IDs from the original server.

   ```bash
   az postgres flexible-server restore --resource-group "$rg" \
     --name "$restored" --source-server "$source" --restore-time "$point" \
     --subnet "$subnet" --private-dns-zone "$zone"
   server_id=$(az postgres flexible-server show -g "$rg" -n "$restored" --query id -o tsv)
   ```

3. Check the new FQDN, private DNS, disabled public access and the
   `geolens` database. Restore the blobs to their original keys from the
   matching backup and verify checksums. The storage account allows only
   the apps subnet. Run the file checks there.
4. With both apps stopped, pin `geolens_version` and `titiler_version`
   in the recovery copy before planning the cutover. For same-version
   recovery, keep the source versions and settings. For a release
   rollback, use the previous pair and settings recorded with the
   pre-upgrade backup. Match `separate_runtime_role` to that backup.
   Rebinding the server triggers the migrate job on apply. With separate
   logins, its init container reconciles the restored grants and sets the
   runtime password from Terraform state before Alembic runs. Newer image
   defaults could upgrade the restored database again.

   Leave `random_string.suffix` alone. Changing it also renames the
   storage account and any cache. In the recovery copy, put just the
   server's new name in `recovery_override.tf`. Keep this private override
   with the stack inputs for every subsequent run, even after rollback.

   ```hcl
   resource "azurerm_postgresql_flexible_server" "this" {
     name = "<restored-name>"

     lifecycle {
       prevent_destroy = true
     }
   }
   ```

   Back up the state. Verify that the dry run selects only the three
   original database resources, then rebind all three.

   ```bash
   bindings=(azurerm_postgresql_flexible_server_configuration.extensions
             azurerm_postgresql_flexible_server_database.geolens
             azurerm_postgresql_flexible_server.this)
   terraform state rm -dry-run "${bindings[@]}"
   terraform state rm "${bindings[@]}"
   terraform import azurerm_postgresql_flexible_server.this "$server_id"
   terraform import azurerm_postgresql_flexible_server_database.geolens \
     "$server_id/databases/geolens"
   terraform import azurerm_postgresql_flexible_server_configuration.extensions \
     "$server_id/configurations/azure.extensions"
   terraform plan -out=cutover.tfplan
   ```

5. Confirm all three bindings in state point to the selected server.
   Stop if the plan would create, replace or delete the server, database,
   network, storage or cache. Reject a plan that replaces or starts either
   stopped app. Check the login and any password update.
   A restore can turn off storage auto-growth and clear `azure.extensions`.
   Confirm the plan keeps or restores auto-growth and all four entries
   (`POSTGIS,VECTOR,PG_TRGM,UNACCENT`). The new endpoint changes the secret and
   `SECRETS_REVISION` on the migrate job and both apps. Review the plan
   for these changes and a new migration run. Before applying, check
   the planned image tags for the migrate job, frontend, api, worker
   and TiTiler against the selected versions. With separate logins, also
   check the backup image tag and the init container's database host.
   Apply the reviewed plan with `terraform apply cutover.tfplan`.
6. Confirm both apps still report `Stopped`. Verify that
   `terraform output -raw database_fqdn` names the restored
   server. Confirm that the migrate job ran successfully with the expected
   image tag and that the migration revision matches the selected release.
   If a newer migration touched the rollback target, isolate that server
   and restore a fresh copy from the untouched pre-upgrade backup.
   Check the host and login in the job and app secrets without printing
   the URLs. The migration job uses `geolens`. With separate logins, verify
   that the role reconciler succeeded on the selected server and both
   apps use `geolens_app`. Otherwise both use `geolens`.
   Complete the [cache checks](../../clouds/README.md#cache-checks-after-a-restore).
   Verify in Azure that only the operator's address is allowed.
   [Start](https://learn.microsoft.com/en-us/rest/api/resource-manager/containerapps/container-apps/start?view=rest-resource-manager-containerapps-2025-01-01)
   the frontend app first. Once it is healthy, repeat both access checks
   and [review restored retention rules and queued jobs](../../clouds/README.md#before-starting-workers-after-a-restore).
   Only then start the worker app and wait for a healthy revision.
   Verify the running image tags and recheck the host and login in
   `DATABASE_URL_OVERRIDE` on both apps before testing the data. A manual secret
   edit leaves Terraform and possibly running replicas on the old
   endpoint. Run the
   [cutover checks](../README.md#rehearsing-a-database-cutover)
   from the operator's address.

To switch back after an interrupted import or failed check on the
disposable stack, keep the ingress rule in place and other writers paused.
If you started the apps, drain and stop them again as in step 1. Confirm both
report `Stopped` and wait for any migration to finish. If the restored
server accepted writes, including test uploads,
preserve both databases and the files. Reconcile those writes and their
files before switching back.

1. Verify the original server's ID (`$source`) and FQDN in Azure. Restore
   the version pins and `separate_runtime_role` setting recorded for that
   server before planning the return.
   Keep the ingress restriction and `prevent_destroy` in place. Set
   `name` in `recovery_override.tf` to its original name
   (`${source##*/}` in Bash).
2. Back up the current state. Check each address in `bindings` with
   `terraform state list` and match its ID with `terraform state list -id=ID`.
   Leave original bindings alone. Stop on any unknown ID. Run
   `terraform state rm -dry-run` then `terraform state rm` only on addresses
   bound to the restored server or its children. Repeat only the missing
   imports from step 4 in order, substituting `$source`
   for `$server_id` in the server, `/databases/geolens` and
   `/configurations/azure.extensions` IDs.
3. Verify all three bindings point to the original server. Restore any
   changed blobs to match it and check their hashes and the staging share.
   Make a fresh plan and repeat steps 5 and 6 against the original FQDN.
   If the endpoint never changed, the apps and job may need no update.

Only after all checks pass on the selected server, restore the previous
ingress policy in the recovery copy. Review and apply a separate plan
that changes only ingress, then resume other writers.

Azure keeps billing for the server outside Terraform state (the original
after cutover or the restored copy after rollback). Once checks pass
and you no longer need it, verify the unused server's ID and retire it
separately before teardown. It can block subnet or resource group removal.
Deleting the resource group in Azure deletes even servers outside state.

To guard the data against a stray delete, an Owner can lock the resource
group:

```sh
az lock create --name geolens-no-delete --lock-type CanNotDelete \
  --resource-group <name>-rg
```

A Contributor can then delete nothing in it, their `terraform destroy`
included. Contributors cannot create or remove locks, which is why the recipe
does not manage this one; an Owner running `terraform destroy` has to delete
the lock first.

## Teardown

After a database cutover, use the recovery directory and follow the
[cutover checklist](../README.md#rehearsing-a-database-cutover) before
removing `prevent_destroy`. Keep the name in `recovery_override.tf`.

```sh
terraform destroy
```

This deletes the resource group and everything in it: the database with its
backups, and the storage account with every blob and the staging share. The
environment's infrastructure group, `<name>-rg-infra`, goes with the
environment, and the Log Analytics workspace is purged rather than
soft-deleted, so its name is free for the next apply. Take a restore point or
copy the data first if you need it.

AzureRM 5.8 sometimes reported `polling after Delete: ... Content-Type "" was
not implemented` after deleting a Container App, job or environment
([provider report](https://github.com/hashicorp/terraform-provider-azurerm/issues/33433)).
The November validation completed in one run. If a delete reports a polling
error, inspect the remaining resources in this stack's groups and review
`terraform plan -destroy`. Retry only after confirming what is left and
that no delete is still running.

If the region had no Network Watcher yet, creating the virtual network made
Azure add `NetworkWatcher_<region>` to `NetworkWatcherRG`. Terraform does not
manage it, so it stays after the destroy. It costs nothing and serves every
virtual network in the region.

## Validated

### Separate database login

On 2026-12-28 in centralus, a disposable Container Apps deployment used
GeoLens 1.37.0, TiTiler 2.5.1 and private Flexible Server PostgreSQL 17.12
with the cache off. Importing an AWS GeoJSON export into the empty catalog
preserved both point locations and names under a new dataset ID. The
operator's address received HTTP 200 from `/api/health` and a request
from AWS received 403, both before and after the login switch.

With both apps stopped, the trial verified a point-in-time restore and
13 blob snapshots before enabling `separate_runtime_role` in place.
The init container reconciled the role and Alembic ran as `geolens`.
Both apps needed an explicit start. The first failed health sample and
the next 200 were 18 minutes 10 seconds apart, including the restore
and five timeouts during activation. Eight database sessions from two
clients used `geolens_app`. The job returned both temporary grants.
The original features, raster tile and imported layer remained readable.
Fresh ingestion passed and a follow-up plan proposed no changes.

The next rehearsal restored 23 blobs and a second point-in-time copy
of the server. With both apps stopped, the trial rotated only the
runtime password and switched to the copy. The restore left
`azure.extensions` empty and turned off storage auto-growth. Terraform
restored both settings. After checking fresh uploads, the trial removed
those two datasets, verified all 23 blob checksums and confirmed the
staging share held no files before returning to the source.

Both switches kept the same image versions and separate logins. On
each server, nine sessions from two clients used `geolens_app`. The
access checks, old and new layers and cross-cloud export all passed.
Both follow-up plans were empty. Health interruptions lasted 32 minutes
20 seconds for the restore and rotation and 13 minutes for the return,
including the rehearsal checks. The worker logged stop requests.
Container Apps reported no exit code.

The trial retired both detached copies. A single destroy removed all
25 managed resources, including the original server. Terraform state
was empty. The sweep found neither resource group and no active or
soft-deleted Log Analytics workspace.

### Earlier shared-login runs

Applied to a real subscription on 2026-09-23 in westus3 with GeoLens 1.20.0,
first with the cache on and then with it off, and destroyed. Each time
`/api/health` reported the database, storage and cache over HTTPS, and
`.github/ci/ingest-smoke.sh` ingested a vector and a raster through the edge
and fetched a tile. A browser signed in, imported a GeoJSON through the UI and
rendered the raster. Plain HTTP redirected to HTTPS, `/api/metrics` returned
404 at the edge, a Blob request signed with the account key from outside Azure
was refused by the network rules, the database name resolved only inside the
virtual network, and the edge logged the real client address and ignored a
spoofed `X-Forwarded-For`.

Applied again on 2026-10-15 in westus3 with GeoLens 1.24.0 and the defaults,
cache off, and destroyed. The api revision ran Healthy with its readiness
probe on `/health/ready`, and the api logged that probe answering 200 every
ten seconds. `/api/health` reported the database, storage and cache over
HTTPS, `.github/ci/ingest-smoke.sh` ingested a vector and a raster through the
edge and fetched a tile, plain HTTP redirected to HTTPS, and `/api/metrics`
returned 404 at the edge.

Upgraded in place on 2026-10-16 in westus3: the previous recipe applied
GeoLens 1.24.0 with the defaults, cache off, then this one applied 1.25.1 over
it with `cache_enabled = true`, and the stack was destroyed. Before and after
the upgrade `/api/health` reported the database, storage and cache over HTTPS
and `.github/ci/ingest-smoke.sh` ingested a vector and a raster through the
edge and fetched a tile. The upgrade created the Managed Redis instance and
handed its URL to the api and worker, and the migrate job ran 0082 and 0083.
`/api/health` answered 200 throughout, from the 1.24.0 revision until the
1.25.1 one took the traffic. The datasets ingested on 1.24.0 still listed and
served vector and raster tiles. A Sentinel-2 item from Earth Search,
registered by reference through `/api/services/stac/import`, served a raster
tile through the edge, and the api logged titiler's reads on
`/internal/raster-relay/`. The destroy took four runs.

Upgraded in place on 2026-10-18 in westus3: this recipe applied GeoLens 1.25.1
with the defaults, cache off, then 1.26.0 over it, and the stack was
destroyed. Before and after the upgrade `/api/health` reported the database,
storage and cache over HTTPS and `.github/ci/ingest-smoke.sh` ingested a
vector and a raster through the edge and fetched a tile. The migrate job ran
0084 to 0086. `/api/health` answered 200 throughout, from the 1.25.1 revision
until the 1.26.0 one took the traffic. The datasets ingested on 1.25.1 still
served their collection items and raster tile. An append-only key minted for
the 1.25.1 vector dataset added a feature through the edge (201) and was
refused a read (401). The destroy again took four runs, and neither resource
group nor any soft-deleted workspace or vault remained.

On 2026-10-19 in westus3, the previous recipe applied GeoLens 1.26.0 with the
defaults, and this one then turned on `db_high_availability` over it.
Setting `db_sku_name = "GP_Standard_D2ds_v5"` and `db_high_availability = true`
in one apply failed with `HANotSupportedForBurstableSku` and left the
Burstable server unchanged and serving. In two applies, the SKU change took
seven minutes, about six and a half of them with GeoLens offline while the
server restarted, and the high availability apply took ten, with
`/api/health` answering 200 at every check, ten seconds apart. The standby
came up Healthy in zone 1 with the primary in zone 3. The datasets ingested
on the baseline still served their collection items and raster tile, and
`.github/ci/ingest-smoke.sh` passed before and after. A forced failover
(`az postgres flexible-server restart --failover Forced`) swapped the zones
with about a minute of failed health checks, and a plan afterwards proposed
no changes. The destroy took four runs, and the sweep found nothing left.

On 2026-10-20 in westus3, the previous recipe applied GeoLens 1.26.0 with the
defaults (`B_Standard_B1ms`), and this one was applied over it. Both apps and
the database server changed in place: the api and worker took the B1ms pool
settings, the app its 35-second grace period and the server auto-grow.
`/api/health` answered 200 at every check, ten seconds apart, and the next plan
proposed no changes. The baseline datasets still served their collection items
and raster tile, and `.github/ci/ingest-smoke.sh` passed again. Turning on the
cache with three api replicas and two workers, a combination the recipe now
refuses on B1ms because it can exceed the connection limit under load, created
the Managed Redis instance and an HTTP scale rule at 50 concurrent requests,
with health at 200 throughout. Moving to `GP_Standard_D2ds_v5` restarted the
server, and GeoLens was unavailable for about five minutes. Turning on
`zone_redundancy_enabled` replaced the environment, both apps, the migrate job
and the staging mount. The deletes took four runs.
The new environment reported zone redundancy, the datasets ingested before the
upgrade still served, and the smoke test passed. A plan of this recipe against
the stack afterwards proposed no changes. The destroy took four runs, and
the sweep found nothing left.

On 2026-10-22 in westus, the previous recipe applied GeoLens 1.26.0 with the
defaults (`B_Standard_B1ms`), and this one was applied over it. Only the app
changed, in place: the api went from two uvicorn processes with
`UVICORN_MAX_REQUESTS=10000` to one process with no request limit, and its log
showed a single server process. `/api/health` answered 200 at every check, ten
seconds apart, until the new revision took all traffic, and the next plan
proposed no changes. The baseline datasets still served their collection items
and raster tile, and `.github/ci/ingest-smoke.sh` passed again. The server's
`active_connections` metric, which counts Azure's own sessions too, peaked at
26 during the rollout and the smoke test. The destroy took four runs, and
the sweep found nothing left. That morning westus3
refused to create the B1ms server (`SkuNotAvailable`), although Azure lists the
SKU there.

On 2026-10-24 in westus, with the cache off, this recipe applied GeoLens 1.26.0
(9 minutes 41 seconds) and was then upgraded in place to 1.27.1 on the same
state (1 minute 49 seconds, of which the migrate job took 36 seconds). The
baseline answered `/api/health` 200 and passed `.github/ci/ingest-smoke.sh`.
The new revision served 1.27.1 about a minute after the apply, and the old one
drained within about 40 seconds. During the rollout 28 health checks, ten
seconds apart, all answered 200, and a dataset request and an OGC items
request every 5 seconds (102 requests) all answered 200. `ingest-smoke.sh`
started as the apps began rolling and passed, and a second run while the
1.26.0 revision was still active passed too. Migrations 0087 to 0094 ran, as
the Log Analytics workspace showed. The baseline vector and raster tile still
served, a further smoke passed, and a group probe returned 200 `restricted` to
a member and 404 to a non-member and to an anonymous caller. The destroy took
four runs. The first three stopped on AzureRM Content-Type delete errors.
The sweep found nothing left.

On 2026-11-07 in westus, with the cache off, this recipe applied GeoLens 1.27.1
(8 minutes 59 seconds) and was then upgraded in place to 1.30.0 on the same
state (2 minutes 2 seconds, of which the migrate job took 51 seconds). The
baseline answered `/api/health` 200 and passed `ingest-smoke.sh`. The new
revision served 1.30.0 about a minute after the apply, and the old one had left
the revision list within two minutes. Over the 25 minutes around the rollout,
127 health checks, ten seconds apart, all answered 200, and a dataset request
and an OGC items request every 5 seconds (508 requests) all answered 200. An
`ingest-smoke.sh` run on the 1.27.1 revision after the migrate job finished
passed. Migrations 0095 to 0102 ran, as the Log Analytics workspace showed. The
baseline vector and raster tile still served, a further smoke passed, a dataset
set to `restricted` answered 200 to the admin and 404 to an anonymous caller,
and a plan afterwards proposed no changes. The destroy took four runs.
The third waited about 25 minutes for the environment. The sweep found
nothing left.

westus3 refused the `B_Standard_B1ms` Flexible Server with `SkuNotAvailable`
about 5 minutes into the apply, although `az postgres flexible-server
list-skus --location westus3` showed it unrestricted just before (also seen on
2026-10-22). The run used westus.

On 2026-11-28 in centralus, with the cache off, this recipe applied GeoLens
1.30.0 (about 11 and a half minutes) and was then upgraded in place to 1.35.0
on the same state (about 2 minutes). The baseline answered `/api/health` 200
and passed `ingest-smoke.sh`. Over the four minutes from the start of the
apply, 24 health checks, ten seconds apart, all answered 200, and a dataset
request and an OGC items request every 5 seconds (88 requests) all answered
200. An `ingest-smoke.sh` run started 95 seconds into the apply, after the
migrate job had finished and as the apps moved to their new revisions, and
passed. Migrations 0103 to 0108 ran, as the migrate job's log showed. The baseline
vector and raster tile still served and a further smoke passed. On 1.35.0 a
dataset export with one comparison in `where` answered 200 and one with a
function call answered 400. The destroy completed in one run (24 resources,
about 24 minutes, most of it the Container Apps environment). The sweep
found nothing left.

westus refused the `B_Standard_B1ms` Flexible Server with `SkuNotAvailable`
twice earlier that day, although Azure listed it as available there. The run
used centralus, which accepted it on the first try.

Reusing a stack name right after destroying it hit intermittent ARM 404s on
resources that existed (the virtual network, its subnets, the private DNS
zone), and Terraform dropped them from state; the leftovers had to be deleted
by hand. Use a fresh stack name for each run.

On 2026-12-27 in centralus, a disposable B1ms stack without Redis
upgraded from GeoLens 1.35.0 to 1.37.0 and TiTiler 2.2.1 to 2.5.1 using
AzureRM 5.16.0. The 0113 preflight found no conflicts. Migrations 0109
through 0113 and the three 1.36 maintenance commands completed. The apply
took 108 seconds. All 24 health checks during and after the upgrade returned
200. The first 1.37.0 response came 160 seconds after the apply began.
Both original features and the raster tile still served. Fresh ingestion
passed, and the plan using the new defaults showed no changes.

With both apps stopped, Flexible Server restored to 20:02:09 UTC on a
new private endpoint in 7 minutes 14 seconds. All 12 blobs restored from
snapshots matched their checksums. Importing the server, database and
extension configuration kept the storage account in place. The cutover
apply took 211 seconds. The apps stayed stopped until explicitly started.
Health requests timed out during initial activation and again on restart.
After activation, both pairs of datasets served, the exported point names
and coordinates matched, and a new upload passed. The follow-up plan
showed no changes. After retiring the source, one destroy removed all
24 managed resources in 23 minutes 53 seconds. The sweep found nothing left.
The trial covered same-version recovery on GeoLens 1.37.0 and TiTiler
2.5.1. It did not test a release rollback, the operator-only ingress
rule or reverting the bindings after a partial import.
