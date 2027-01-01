# Azure

PostgreSQL Flexible Server, Blob Storage, and optionally Azure Managed Redis,
with the containers on Container Apps.

[`terraform/azure-container-apps`](../terraform/azure-container-apps/)
automates this deployment. The [Container Apps rehearsal](../terraform/azure-container-apps/README.md#validated)
covered the default shared login and an in-place switch to separate logins.

A 1.38 upgrade requires [stopping all 1.37 workers](README.md#before-a-138-upgrade)
before migration. Check every Container Apps worker revision for running
replicas, including revisions without ingress. Routing traffic away from
an old revision does not stop background jobs. The
[Terraform recipe](../terraform/azure-container-apps/README.md#upgrading-geolens)
cannot stop all workers before the migration job. Keep 1.37 pinned until
the procedure has been validated.

Many subscriptions cannot create a Flexible Server in the busiest regions
(eastus, eastus2 and westus2 among them), and Container Apps turns new
environments away in regions short of capacity. Check with
`az postgres flexible-server list-skus --location <region>` before you
provision anything.

## Database: PostgreSQL Flexible Server

A point-in-time restore creates a new endpoint and can leave
`azure.extensions` empty. For Terraform, follow the
[Flexible Server cutover procedure](../terraform/azure-container-apps/README.md#backups-and-restore).
For a manual restore, stop both apps, tile seeders and other writers.
Recover the matching blobs and restore any missing entries for the four
extensions below. Use the GeoLens and TiTiler images and login settings
recorded with the backup. Point the migration job, api and worker at the
new server. With [separate logins](#separate-database-logins), update the
init container's host too and reconcile roles before migration. Run the
migration job, then [check caches, retention and queued jobs](README.md#before-starting-workers-after-a-restore)
before resuming service.

Use PostgreSQL 17 for the separate-login procedure below, as the Terraform
recipe does. On an existing PostgreSQL 15 server, plan an upgrade before
switching logins. The scripts use [role membership options](https://www.postgresql.org/docs/16/sql-grant.html)
introduced in PostgreSQL 16.

Create the `geolens` database with the server or run
`az postgres flexible-server db create` afterwards. The default `postgres`
database is separate from the database in the GeoLens DSN.

```bash
az postgres flexible-server create \
  --resource-group <resource-group> --name <server> \
  --version 17 --database-name geolens \
  --admin-user geolens --admin-password "$DB_PASSWORD"
```

For a standby, add `--high-availability ZoneRedundant` on a General Purpose or
Memory Optimized tier, such as `--tier GeneralPurpose --sku-name
Standard_D2ds_v5`. Burstable servers can't run one, and it roughly doubles the
compute cost. The recipe sets it with `db_high_availability = true`.

**Allow-list the extensions before anything else.** Flexible Server refuses
`CREATE EXTENSION` for any extension missing from the `azure.extensions`
server parameter, and no amount of privilege on the connecting role changes
that. This is the one prerequisite that has no equivalent on the other three
clouds, and skipping it makes the bootstrap SQL fail in a way that reads like
a permissions problem.

```bash
az postgres flexible-server parameter set \
  --resource-group <resource-group> \
  --server-name <server> \
  --name azure.extensions \
  --value "POSTGIS,VECTOR,PG_TRGM,UNACCENT"
```

The portal offers the same list under Settings, Parameters. Setting the
parameter starts a deployment; wait for it to finish before connecting.

For a fresh database with the default shared login, connect with `psql`
and run the SQL in [`BOOTSTRAP`](../terraform/azure-container-apps/migrate.py).
It creates the extensions, the `catalog` and `data` schemas, and the
`geolens_reader` role.

With either login setup, the Flexible Server administrator runs Alembic as
a non-superuser. GeoLens migrations hand
the tenant boundary functions to the `geolens_tenant_provisioner` role, which
PostgreSQL allows only when that role may `CREATE` in `catalog` and the caller
may `SET ROLE` to it. Lend both before `alembic upgrade heads` and take them
back even if the migration fails. On a fresh
database the role does not exist yet, so create it first with the attributes
migration 0019 checks for (`NOLOGIN NOSUPERUSER NOCREATEDB CREATEROLE NOINHERIT
NOREPLICATION NOBYPASSRLS`). The recipe's [migrate.py](../terraform/azure-container-apps/migrate.py)
uses PostgreSQL 16 or later for the membership options.

Check that the job returned both grants in the
[database catalog](../terraform/azure-container-apps/README.md).
The server administrator retains Azure's built-in role management rights.

Flexible Server enforces TLS, so set `DATABASE_SSL_MODE=require`. Networking
is chosen at creation and cannot be changed afterwards: either public access
with a firewall rule covering the Container Apps environment's outbound
addresses, or private access on the same virtual network.

### Separate database logins

For a single-tenant deployment on PostgreSQL 17 with GeoLens 1.37.0 or
later, the [Terraform recipe](../terraform/azure-container-apps/README.md#separate-database-logins)
supports `separate_runtime_role = true`. Use a stable image tag such as
`1.37.0`, without a `v` prefix or leading zeros. The first apply of this
recipe update reruns the migrate job even if you keep the shared login.

On an existing stack, restrict access, drain requests and jobs, then stop
both apps and any other writers. While writes are paused, record a database
restore point and take matching blob snapshots. Verify you can restore both
before switching logins. Reconciliation changes
ownership of existing tables in `data` and revokes `PUBLIC CONNECT`. Grant
any additional login explicit database access first.

For a manual install, run the recipe's [runtime-role.sh](../terraform/azure-container-apps/runtime-role.sh)
with Bash in the migration job's init container. Use the `geolens-backup`
image matching the api release and override its backup entrypoint. Set
`POSTGRES_HOST` to the server FQDN, `POSTGRES_PORT=5432`, `PGSSLMODE=require`
and `POSTGRES_DB=geolens`. Set `POSTGRES_USER` and `GEOLENS_MIGRATION_DB_ROLE`
to `geolens`, and `GEOLENS_RUNTIME_DB_ROLE` to `geolens_app`. Supply the
administrator password as `PGPASSWORD` and a distinct, randomly generated
password of at least 32 URL-safe characters as `GEOLENS_RUNTIME_DB_PASSWORD`.
Use secret references for both. The script prepares the four extensions
and schemas, then runs the image's role reconciler. On existing databases
it temporarily borrows provisioner membership to repair function grants.

Run Alembic as `geolens` with the temporary grants above. Keep the
administrator password and URL in the job. In the api and worker set
`GEOLENS_API_RUN_MIGRATIONS=false`, `POSTGRES_USER=geolens_app` and
`GEOLENS_RUNTIME_DB_ROLE=geolens_app`. Give each the runtime password as
`POSTGRES_PASSWORD` and use the same credential in `DATABASE_URL_OVERRIDE`.
For a [restore](#database-postgresql-flexible-server), verify the init
container's host and both login URLs before running the job.
Verify both apps connect as `geolens_app` before resuming writes.

## Storage: Blob Storage

The backend talks to Blob Storage through the Azure SDK, not through an
S3 shim, so none of the `S3_*` variables apply. Create a storage account and
a container, then set `STORAGE_PROVIDER=azure`.

`AZURE_STORAGE_CONTAINER` is required. For credentials, pick one of two
shapes and the application refuses to boot without either:

- `AZURE_STORAGE_CONNECTION_STRING`, the full connection string. It wins when
  both are set.
- `AZURE_STORAGE_ACCOUNT_URL` (`https://<account>.blob.core.windows.net`) plus
  `AZURE_STORAGE_ACCOUNT_KEY`, the account access key.

**Managed identity does not work yet.** `azure-identity` is deliberately not a
dependency, so an account URL with no key authenticates as nobody and every
object read fails at runtime rather than at boot. Use a key or a connection
string, and keep it in Key Vault.

Titiler reads rasters through GDAL's `/vsiaz/` driver, which reads its own
environment variables rather than the application's. Give the Titiler
container `AZURE_STORAGE_CONNECTION_STRING`, or the pair
`AZURE_STORAGE_ACCOUNT` (the account name alone, not the URL) and
`AZURE_STORAGE_ACCESS_KEY`. That last name is GDAL's, and it holds the same
value as the application's `AZURE_STORAGE_ACCOUNT_KEY`. The bundled Compose
file translates it at the container boundary; on Container Apps you do it in
the app definition.

No CORS policy is needed. Presigned uploads are an S3-only path, so with
`STORAGE_PROVIDER=azure` the browser posts files to the api. Large uploads
therefore traverse the api, and any body size limit on the ingress applies to
them.

**The api and the worker need a shared `/app/staging`.** Only
`STORAGE_PROVIDER=s3` hands an upload to the worker through the bucket. With
`azure` the api writes it to `/app/staging` and queues the local path, and a
worker that cannot see that path fails the ingest at "validating" with a
`BlobNotFound`. On Container Apps, create an Azure Files share, register it
with the environment, and mount it at `/app/staging` in both apps with the
mount options `uid=1001,gid=1001`. Without them the share presents every file
as owned by root, and raster conversion fails with `Operation not permitted`
when it copies file times.

Since no browser ever talks to Blob Storage directly, the storage account can
refuse everything but the Container Apps subnet: add a `Microsoft.Storage`
service endpoint to that subnet and a network rule that allows it and denies
the rest. Set the trusted-services exception to `None` as well
(`az storage account update --bypass None`). It defaults to `AzureServices`,
which lets Microsoft's trusted services past the rule, and nothing here needs
it.

## Cache

From GeoLens 1.23.0 the cache is required to import, re-upload or refresh a
service that needs a token, even on a single instance: with `REDIS_URL` unset,
those requests answer 503 `credential_store_unavailable`. It is also required
for more than one API instance. Otherwise the application caches in process
memory, which is correct for a single instance.

Azure Managed Redis is the service to create for a new deployment. Azure Cache
for Redis is on a retirement path, and its Basic, Standard and Premium tiers
are already unavailable to subscriptions that have never used it, so check what
your subscription can actually create before planning around either.

Whichever you land on, expect TLS and key authentication rather than an open
port: the URL is `rediss://` with the access key as the password, on 6380 for a
legacy Cache for Redis instance and on the port the portal shows for a Managed
Redis one. A plain `redis://` on 6379 will not connect. Take the hostname and
port from the resource rather than assembling them.

Percent-encode the access key before putting it in the URL. These keys are
base64 and can contain `/`, which a URL parser reads as the start of a path
rather than as part of the password, so an otherwise valid cache fails to
connect. `/` becomes `%2F`, and `+` becomes `%2B`.

## Containers

Container Apps supports several containers in one app sharing a network
namespace, so the loopback layout from the AWS recipe carries over: the
frontend, the api and titiler in one app, the worker as a second app with no
ingress.

Give the worker app a minimum of one replica. Container Apps scales to zero by
default, and an app with no ingress has no HTTP trigger to scale it back up, so
a worker left on the default sits at zero replicas and queued imports are never
picked up. Either pin `--min-replicas 1` or attach a KEDA PostgreSQL scaler
on the job queue, for example with the query
`SELECT count(*) FROM catalog.procrastinate_jobs WHERE status = 'todo'`, a
`targetQueryValue` of about 5 and the database password as a secret. The app
tolerates several workers; keep them within the connection budget below.

**Scaling the app.** Add an HTTP scale rule (`concurrentRequests` about 50)
and a maximum above the minimum, with the shared cache; the recipe's
[Scaling](../terraform/azure-container-apps/README.md#scaling) section covers
the grace period, replica size limits and zone redundancy.

**Request timeout.** Container Apps ingress ends a request after 240 seconds,
so an upload through the api that takes longer fails; see
[Uploads and the ingress timeout](../terraform/azure-container-apps/README.md#uploads-and-the-ingress-timeout).

**Database connections.** B1ms has 35 usable slots. With the
[1.38 image defaults](README.md#connections-on-138),
one API process and one ingest worker running one import can use
`25 + 20 = 45` slots before operations. For comparison, the
[recipe's B1ms settings](../terraform/azure-container-apps/README.md#database-connections)
for 1.37 use one replica of each app.

- The API uses `UVICORN_WORKERS=1`, `DB_POOL_SIZE=2`, `DB_MAX_OVERFLOW=0`,
  `TILE_POOL_MIN_SIZE=1` and `TILE_POOL_MAX_SIZE=1`.
- The worker uses `WORKER_CONCURRENCY=1`, `DB_POOL_SIZE=1` and `DB_MAX_OVERFLOW=0`.

For sizing only, those settings give 11 API slots and 8 worker slots for 1.38.
Reserve two more for operations and count other clients and surge replicas.
Two fully active revisions of both apps need `2 × 19 + 2 = 40` slots
before other clients. Avoid that overlap on B1ms.

The one-connection worker pool with no overflow is too small for 1.38
workspace exports. Even at `WORKER_CONCURRENCY=1`, a table export can hold
at least three ORM connections at once for the snapshot, table reader
and schema checker. Before testing exports, increase the worker pool,
leave room for overlapping jobs and recalculate the connection budget.
Setting `DB_POOL_SIZE` or `DB_MAX_OVERFLOW` in the recipe's `extra_env`
changes both the API and worker pools. Choose a larger tier if needed.

Leave `UVICORN_MAX_REQUESTS` unset on B1ms.
GeoLens 1.35 and 1.37 ignore it with a single process. Older images could
stop that process. Choose a larger database tier before increasing
concurrency. Azure's built-in PgBouncer needs separate validation. See
[external poolers](README.md#database-connections).

Titiler defaults to port 8000, which the api already holds. Override its
command to move it, as
[`terraform/aws-ecs-fargate`](../terraform/aws-ecs-fargate/) does, then point
`TITILER_BASE_URL` at the new port. Set `API_UPSTREAM` on the frontend to
`http://127.0.0.1:8000`. Both variables default to Compose service names that
resolve to nothing on Container Apps, and leaving them alone gives you an
nginx upstream error on `/api` and no raster tiles.

Titiler also reads remote (STAC) rasters through an internal route on the api.
Set `REMOTE_RASTER_RELAY_BASE_URL` on the api and worker to
`http://127.0.0.1:8000`, and keep ingress on the frontend edge, which refuses
`/api/internal/`.

Put external ingress on the frontend only, on port 8080. It is the application
edge: it proxies `/api`, maps `/raster-tiles`, blocks unauthenticated
`/api/metrics`, and rate-limits anonymous raster traffic.

Probe the api container on port 8000. Use `/health/live` for startup and
liveness, and `/health/ready` for readiness on GeoLens 1.21.0 and later: it
answers 503 while the api cannot query the database, so a revision with a wrong
connection string never takes over from the one serving. Older images answer
404 on `/health/ready`, so keep `/health/live` for readiness there. Don't use
`/health` for any of them, since an object store or cache blip would fail every
replica at once.

Set `TRUSTED_PROXY_CIDRS` on the frontend to the ranges a workload profiles
environment reserves for itself,
`100.100.0.0/17,100.100.128.0/19,100.100.160.0/19,100.100.192.0/19`. The
ingress proxies connect from there, not from your virtual network, and without
it every visitor shares one rate-limit bucket and logs as one address.

Upgrading to 1.22.0 from an earlier release: file replacements use a new
worker task. A replacement submitted while a worker from the previous release
is still running can fail as an unknown task. Nothing is published when that
happens, so submit the replacement again once every worker runs 1.22.0.

Upgrading to 1.23.0: importing, re-uploading or refreshing a service that
needs a token now requires a cache the api and worker share. With `REDIS_URL` unset
those requests answer 503 `credential_store_unavailable`. Services without a
token are unaffected.

Upgrading to 1.25 from an earlier release (1.25.1 is the first with api and
worker images): migration 0083 builds its indexes on `ingest_jobs` and
`records` with `CREATE INDEX CONCURRENTLY`, which waits for open
transactions to finish and takes longer on a large catalog. Give the
migration time, and leave the apps on the previous release until it
succeeds. If it stops partway, run it again; 0083 drops and rebuilds the
invalid index an interrupted build leaves behind. Outbound TLS from the AI
providers and the OAuth client now checks the operating system trust store
instead of certifi: behind a private certificate authority, mount a bundle
holding the system CAs plus yours on the api and worker and point
`SSL_CERT_FILE` at it. The frontend's default CSP no longer allows
Cloudflare's Web Analytics beacon; on a Cloudflare-proxied install with Web
Analytics on, set `CSP_SCRIPT_SRC_EXTRA=https://static.cloudflareinsights.com`
on the frontend, the host rather than the `beacon.min.js` path. After 10
failed password sign-ins within an hour, an account answers 429 to browsers
it doesn't know. To let an admin back in, run
`/app/.venv/bin/python -m scripts.trust_login_device <username>` in the api
container through `az containerapp exec --container api`; it prints a link
that works once, within 10 minutes.

Upgrading to 1.26.0: migrations 0084 to 0086 are additive. 0085 waits at most
5 seconds for its lock on `catalog.datasets` instead of queueing behind other
writes, so on a busy catalog the migration can fail with a lock timeout.
Leave the apps on the previous release and run the migrate job again before
rolling them onto 1.26.0.

Upgrading to 1.27.1: from 1.26, upgrade straight to 1.27.1 rather than 1.27.0.
1.27.0's migration 0088 drops columns that 1.26 reads, so 1.26 replicas still
serving during the rollout fail dataset requests and jobs until they are
replaced; 1.27.1 keeps those columns. Migrations 0087 to 0094 run. 0088 and
0091 to 0094 wait at most 5 seconds for their locks instead of queueing behind
other writes, so on a busy catalog the migration can fail with a lock timeout.
Leave the apps on the previous release and run the migrate job again before
rolling them onto 1.27.1. 0088 moves each dataset's kept previous version onto
its version row, so rolling back below 1.27 refuses while any dataset keeps
more than one previous version. From 1.27.0, no migration runs.

Upgrading to 1.28.0: migrations 0095 and 0096 only add tables and a nullable
column, so 1.27 replicas keep serving during the rollout. Both wait at most 5
seconds for their locks on the users and maps tables instead of queueing
behind other writes, so on a busy catalog the migration can fail with a lock
timeout. Leave the apps on the previous release and run the migrate job again
before rolling them onto 1.28.0.

Upgrading to 1.29.0: migrations 0097, 0099 and 0100 only add tables and
columns. 0101 drops the four `catalog.datasets.previous_version_*` columns,
which have been empty since 1.27 and which neither 1.27 nor 1.28 reads, so
1.28 replicas keep serving during the rollout. Coming from 1.26, upgrade to
1.27.1 first. Each migration waits at most 5 seconds for its locks, so on a
busy catalog the migration can fail with a lock timeout. Leave the apps on the previous
release and run the migrate job again before rolling them onto 1.29.0.

Upgrading to 1.30.0: migration 0102 only widens the check constraint on
`catalog.dataset_assets.key` to allow the new `vrt_overview` asset, which 1.29
replicas never write, so they keep serving during the rollout. It drops and re-adds
the constraint in one transaction and validates it afterwards without blocking
reads or writes. The migration waits at most 5 seconds for its lock, so on a busy
catalog the migration can fail with a lock timeout. Leave the apps on the previous
release and run the migrate job again before rolling them onto 1.30.0.

Upgrading to 1.31.0: migration 0103 only widens the check constraints on
`catalog.datasets.source_format` and the refresh run origin kind to allow
`database`, which 1.30.1 and 1.29.2 replicas never write, so they keep serving during
the rollout. Nothing changes beyond the usual migration step. SQL Server import
stays off until you set `DATABASE_SOURCES`; set it only after every worker runs 1.31.0,
because an older worker does not know the import task and leaves the job pending.
Use a read-only login granted only the schemas and tables users should see, since
any user who can create datasets can list and import what it can read. Leave it
empty in `multi_tenant` mode, which refuses to start with it set. The migration waits at most 5 seconds
for its lock, so on a busy catalog the migration can fail with a lock timeout. Leave the apps on the previous
release and run the migrate job again before rolling them onto 1.31.0.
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
migrate job can fail with a lock timeout. Leave the apps on the previous release and
run the migrate job again before rolling them onto 1.32.0.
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
environment setting is required. Overlays now use `EXTENSION_API_VERSION=26`.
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
the edge. No new environment setting is required.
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
constraint, so replicas still on 1.35.0 keep serving while they run. 0110 and 0111 wait at most 5 seconds for their locks, so on a busy catalog the migration can fail with a lock timeout. Leave the apps on the previous release and run the migrate job again before rolling them onto 1.36.0. Migrations only move forward, so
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
so set it on both the api and the worker if you change it, and raise it too if you raise `UPLOAD_MAX_SIZE_MB` well past its default.
An account can run at most two file or service previews at once, and a third
answers 429. The api replicas share that count only when `REDIS_URL` is set; without it each api process counts on its own.
The first sign-in password change applies only to an admin password that
`install.sh` generated, and this setup sets none of that. Overlay authors:
`EXTENSION_API_VERSION` is now 29.

Upgrading to 1.37.0: migration 0112 adds one small table. Migration 0113 makes user names and emails unique regardless of letter case, and it stops the upgrade, changing nothing, when two accounts differ only in case, such as `Alice` and `alice`. Replicas still on the previous release keep serving while both run, though sign-ups and account changes wait while 0113 builds its indexes. Before you upgrade, look for such accounts. Run it with `psql` as the administrator, the way you ran the bootstrap SQL, from a host that can reach the server.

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

No rows means 0113 won't stop. For each row, decide which account keeps the name and change the others: an email on the admin Users page, a user name with SQL; GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.37.0/UPGRADING.md#accounts-whose-names-differ-only-in-case) has the statements. If 0113 stops anyway, the migrate job fails, and the apps stay on the revision they run now, so the replicas on the previous release keep serving. The job execution's log lists the accounts: `az containerapp job logs show --resource-group <name>-rg --name <name>-migrate --execution <execution> --container migrate`, with the execution from `az containerapp job execution list`. Fix them as above, then run the migrate job again before rolling the apps onto 1.37.0. Migrations only move forward, so roll back from the pre-upgrade backup, not with a downgrade.

The recipe pairs GeoLens 1.37.0 with TiTiler 2.5.1. When updating a
manual deployment, remove the old `MALLOC_ARENA_MAX=2` setting from
TiTiler and check that an upload still produces a tile.

Pause new work and [drain requests and jobs](README.md#before-running-more-than-one-replica)
before replacing 1.37.0 containers. The api can miss the stop signal even
with the updated worker command. Older recipes launch the worker through
a shell that may not forward the signal. If you supply the worker command
through `sh -c`, use `exec uv run --no-dev python -m app.worker` so the
worker receives it.

`AWS_USE_INSTANCE_PROFILE` is an AWS setting and doesn't apply here.

Overlay authors: `EXTENSION_API_VERSION` is now 31.

Upgrading to 1.38.0: migrations 0114 to 0121 run in the migrate job. Stop every worker on 1.37 or older first, [as described above](#azure), and keep them stopped even if a migration fails. Migrations 0114 and 0119 stop before changing rows if row-level security applies to the migration role, on `catalog.datasets` and `catalog.records` respectively. Leave the row security policies in place and migrate as a superuser, a role with `BYPASSRLS`, or the table owner if the table doesn't force row security. The role must also be able to alter both tables: 0114 adds columns to `catalog.datasets`, and 0119 pauses a trigger on `catalog.records`. Running 1.37 API replicas can keep serving while the migrations run, but don't restart one. Work through the [1.38 checklist](README.md#before-a-138-upgrade) before and after. It covers paused retention rules, the frontend URL settings, JIT on a managed database and scheduled publishes. Replace every API replica before the frontend serves the new web app. Recheck the [connection budget](README.md#connections-on-138) before rolling the services. Changes for API clients, the CLI and imports are in GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.38.0/UPGRADING.md#upgrading-to-138).

The Terraform recipe stays on 1.37.0 for now. TiTiler stays at 2.5.1 and `EXTENSION_API_VERSION` at 31.

## HTTPS

Container Apps terminates TLS on its own `*.azurecontainerapps.io` hostname
and provisions a managed certificate for a custom domain you bind to the app.
Afterwards, `PUBLIC_APP_URL` is the public hostname and
`PUBLIC_API_URL` is that hostname plus `/api`. Both feed OGC self-links, OAuth
redirects and generated distribution URLs, so dropping the suffix points
API links at the frontend root.

## Environment delta

Everything else stays as the
[cloud deployment guide](https://docs.getgeolens.com/guides/quickstart/cloud-deployment/)
has it.

```bash
# With separate logins this URL belongs only to the migration job.
DATABASE_URL_OVERRIDE=postgresql://geolens:<password>@<server>.postgres.database.azure.com:5432/geolens
DATABASE_SSL_MODE=require

STORAGE_PROVIDER=azure
AZURE_STORAGE_CONTAINER=geolens-uploads
# Either the connection string on its own:
AZURE_STORAGE_CONNECTION_STRING=<connection-string>
# or the account URL plus its key:
# AZURE_STORAGE_ACCOUNT_URL=https://<account>.blob.core.windows.net
# AZURE_STORAGE_ACCOUNT_KEY=<account-key>

# Host and port come from the cache resource; 6380 is the legacy default.
REDIS_URL=rediss://:<percent-encoded-access-key>@<cache-hostname>:6380/0
```

On the Titiler container instead:

```bash
AZURE_STORAGE_ACCOUNT=<account>
AZURE_STORAGE_ACCESS_KEY=<account-key>
```

On the frontend:

```bash
API_UPSTREAM=http://127.0.0.1:8000
TRUSTED_PROXY_CIDRS=100.100.0.0/17,100.100.128.0/19,100.100.160.0/19,100.100.192.0/19
```

## When it goes wrong

**`psql` reports that the `geolens` database does not exist.** The server was
created without `--database-name`. Add it with
`az postgres flexible-server db create`.

**`CREATE EXTENSION` is refused and the message mentions an allow list.** The
extension is not in `azure.extensions`. Add it, wait for the parameter
deployment, then rerun the bootstrap SQL. Granting the connecting role more
privilege does nothing.

**The api boots but every file operation fails.** An account URL was set with
no account key, so the SDK is authenticating anonymously. Configuration
validation only checks that one of the two credential shapes is present, so
this surfaces at first use rather than at startup.

**Raster tiles fail while vector data works.** Titiler is missing its own
`AZURE_STORAGE_*` variables. It does not inherit the api's.

**Imports stay queued and nothing processes them.** The worker app scaled to
zero and has nothing to wake it.

**Every import fails at "validating" with `BlobNotFound`.** The worker cannot
see the api's `/app/staging`. Mount one share there in both apps.

**Vector imports work but rasters fail at "cog_convert" with `Operation not
permitted`.** The staging share is mounted without `uid=1001,gid=1001`.

**The first migration fails with `permission denied for schema catalog`.** The
administrator is not a superuser; lend the provisioner role its two privileges
first, as described under the database.

**Every request logs the same `100.100.x.x` client.** `TRUSTED_PROXY_CIDRS` is
missing or names the virtual network instead of the environment's reserved
ranges.
