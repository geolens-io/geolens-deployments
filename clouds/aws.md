# AWS

RDS for PostgreSQL, S3, and optionally ElastiCache, with the containers on
ECS Fargate or on EC2 running Compose.

[`terraform/aws-ecs-fargate`](../terraform/aws-ecs-fargate/) provisions all of
this and was applied against a real account. Use it unless you need the
console path, and read this page for what it is doing.
[`examples/values-aws.yaml`](../examples/values-aws.yaml) is the EKS
equivalent for the Helm chart.

A 1.38 upgrade requires [stopping all 1.37 workers](README.md#before-a-138-upgrade)
before migration 0114. On ECS, running and pending counts can both
reach zero while a worker is still `STOPPING`. Block restarts and service
rollback. Before scaling down, record every worker task ARN, including
standalone tasks and tasks already stopping. Check both `RUNNING` and
`STOPPED` desired statuses when listing tasks.

Scale worker services to zero and stop standalone workers. Wait for
`DescribeTasks` to return `lastStatus` of `STOPPED` for every ARN. If a
lookup fails or a task is missing, hold the migration. List tasks again
and repeat the stop and verification steps for any replacements. The
[Terraform recipe](../terraform/aws-ecs-fargate/README.md#upgrading-geolens)
cannot enforce that order. Keep 1.37 pinned until the procedure
has been validated.

The recipe's [Scaling section](../terraform/aws-ecs-fargate/README.md#scaling)
lists its knobs and the alarms worth setting. By hand, the equivalents are an
Application Auto Scaling target and target-tracking policy on the ECS service,
a worker service with its own desired count and a maximum storage threshold on
the instance. Every app task and worker task holds database connections, and a
rolling deploy runs old and new tasks together at the default 200% maximum, so
check the [rollout budget](../terraform/aws-ecs-fargate/README.md#connections-during-a-deploy)
before raising either count. The 1.37 pools, queue and probes alone can
use 72 connections with two API processes and one worker. Overlapping
both services doubles that to 144. The recipe also works out the 1.38
budget with direct clients included.

For a production deployment, use the recipe's
[single-organization production profile](../terraform/aws-ecs-fargate/README.md#production-profile).
Each organization gets a separate stack and RDS instance. Shared RDS is not a
supported configuration for this recipe.

## Database: RDS for PostgreSQL

A point-in-time restore creates a new endpoint. For Terraform, follow
the [RDS cutover procedure](../terraform/aws-ecs-fargate/README.md#backups-and-restore).
For a manual restore, stop the app, workers, tile seeders and other
writers. Recover the matching S3 objects. Use the GeoLens and TiTiler
images and login settings recorded with the backup. Point the migration
task, api and worker at the new endpoint. With [separate logins](#ecs-database-boundary),
update the bootstrap host too and reconcile roles before migration.
Run the migration task, then [check caches, retention and queued jobs](README.md#before-starting-workers-after-a-restore)
before resuming service.

Create an instance on PostgreSQL 15 or newer. 15 is the application floor: the
baseline migration aborts below it with `GeoLens requires PostgreSQL 15+ (NULLS
NOT DISTINCT unique indexes)`. Semantic search also needs pgvector 0.5+, which
RDS ships from 15.4-R2, so upgrade an older 15 minor before installing.

Set the initial database name and the master username when you create the
instance, because RDS creates no database at all unless you ask for one and the
master username defaults to `postgres`. The recipe uses `geolens` for both, and
so does every DSN on this page.

```bash
aws rds create-db-instance \
  --db-instance-identifier geolens-db \
  --engine postgres --engine-version 15 \
  --db-instance-class db.t4g.medium --allocated-storage 20 \
  --storage-type gp3 --storage-encrypted \
  --db-name geolens --master-username geolens \
  --master-user-password "$DB_PASSWORD"
```

Keep `--storage-encrypted`. Encryption cannot be turned on in place afterwards;
undoing the omission means a snapshot copy and a restore.

For a standby, add `--multi-az`: RDS keeps a synchronous copy in a second zone
and fails over to it automatically, for about twice the instance cost.
Connections drop during a failover, so requests in flight fail. The recipe sets
it with `db_high_availability = true`.

PostGIS is in the default RDS parameter group, and `pg_trgm`, `unaccent` and
`vector` are available on those engine versions. None of them are created for
you. For [separate database logins](#ecs-database-boundary), use the backup
image below. For a fresh database with the default shared login, connect
with `psql` as the master user and run the SQL in
[`STATEMENTS`](../terraform/aws-ecs-fargate/migrate.py).
It creates the four extensions, the `catalog` and `data` schemas, and the
`geolens_reader` role.

```bash
psql -h geolens-db.abc123.us-east-1.rds.amazonaws.com -U geolens -d geolens
```

Confirm afterwards:

```sql
SELECT extname, extversion FROM pg_extension
 WHERE extname IN ('postgis', 'pg_trgm', 'vector', 'unaccent');
```

RDS requires TLS, so set `DATABASE_SSL_MODE=require`.

### ECS database boundary

Keep one private RDS instance per organization. By default, ECS uses the
master login `geolens` for migrations and for the API and worker. The GeoLens
1.35 and 1.36 backup images include the role helper. The
[recipe](../terraform/aws-ecs-fargate/README.md#database-logins) requires
a single-tenant stack on a stable GeoLens release of 1.37.0 or later for
`separate_runtime_role = true`. The flag defaults to false even in the
production profile. The [ECS rehearsal](../terraform/aws-ecs-fargate/README.md#validated)
switched an existing stack to separate logins with all writers stopped.

Before switching an existing stack or rotating the runtime password, pause
new work, drain requests and jobs, then stop all writers. Record the UTC
recovery point. Record matching S3 object versions or copy the objects if
versioning is off. Wait for RDS `LatestRestorableTime` to reach that point
and verify you can restore both the database and the objects before enabling
the flag or running bootstrap. Reconciliation transfers ownership in `data`
and revokes `PUBLIC CONNECT`. Give other required logins explicit access first.

For a manual deployment, run `/scripts/init-db.sh` from the matching
`ghcr.io/geolens-io/geolens-backup` image inside the VPC. Override its
backup entrypoint. Set `POSTGRES_HOST` to the RDS endpoint, `POSTGRES_PORT=5432`,
`POSTGRES_DB=geolens`, `POSTGRES_USER=geolens`, `PGSSLMODE=require`,
`GEOLENS_MIGRATION_DB_ROLE=geolens` and `GEOLENS_RUNTIME_DB_ROLE=geolens_app`.
Inject `PGPASSWORD` from the master secret and `GEOLENS_RUNTIME_DB_PASSWORD`
from a separate secret with at least 32 random alphanumeric characters.
The script creates the schemas and reconciles grants. It refuses to adopt
an unmarked runtime login. Wait for success before running Alembic with
the master DSN and `GEOLENS_MIGRATION_DB_ROLE=geolens`.

Give API and worker tasks a separate execution role that can read only
runtime and approved application secrets. Set `POSTGRES_USER` and
`GEOLENS_RUNTIME_DB_ROLE` to `geolens_app`, inject its password as
`POSTGRES_PASSWORD` and use that same login and password in
`DATABASE_URL_OVERRIDE`. Leave `TILE_DATABASE_URL_OVERRIDE` unset so the tile
pool uses that runtime DSN. Keep `PGPASSWORD` and
`GEOLENS_RUNTIME_DB_PASSWORD` on the bootstrap container only, leave
`GEOLENS_RUNTIME_DB_ROLE_ADOPT_EXISTING` unset and set
`GEOLENS_API_RUN_MIGRATIONS=false` on the API and worker.

For a [restore](#database-rds-for-postgresql), verify both DSNs and the
bootstrap host before running the task.
Keep the master password, AWS credentials and Terraform state with operators.

## Storage: S3

```bash
aws s3 mb 's3://<bucket-name>' --region us-east-1
```

Browsers upload straight to the bucket with presigned URLs, so the bucket
needs a CORS policy naming your application origin:

```bash
aws s3api put-bucket-cors --bucket '<bucket-name>' --cors-configuration '{
  "CORSRules": [
    {
      "AllowedOrigins": ["https://geolens.example.com"],
      "AllowedMethods": ["GET", "PUT", "POST", "DELETE"],
      "AllowedHeaders": ["*"],
      "ExposeHeaders": ["ETag"],
      "MaxAgeSeconds": 3600
    }
  ]
}'
```

The application principal needs object read, write and delete, plus the
multipart actions. Uploads above `PRESIGNED_MULTIPART_THRESHOLD_MB`, which
defaults to 100 MB, are multipart, and without `AbortMultipartUpload` a
cancelled upload leaves parts in the bucket that nothing can clean up. This is
the same split the Terraform recipe applies:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:ListBucket",
        "s3:GetBucketLocation",
        "s3:ListBucketMultipartUploads"
      ],
      "Resource": ["arn:aws:s3:::<bucket-name>"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": ["arn:aws:s3:::<bucket-name>/*"]
    }
  ]
}
```

Add a lifecycle rule with `AbortIncompleteMultipartUpload` as a backstop, since
an upload that is neither completed nor aborted leaves parts no application
sweep can see. Add a bucket policy that denies any request where
`aws:SecureTransport` is false, as the recipe does; the application, Titiler
and the presigned URLs all use HTTPS already.

The recipe aborts incomplete multipart uploads after seven days on every
bucket. The production profile also enables bucket versioning and expires
noncurrent versions after 30 days by default. In a versioned bucket, an
application delete hides an object by adding a delete marker; prior versions
remain until lifecycle removes them. Current objects do not expire
automatically, and lifecycle expiration is asynchronous.

Give Titiler a second, read-only principal scoped to `rasters/*` and
`tenants/*/rasters/*`, and set `TITILER_S3_ACCESS_KEY_ID` and
`TITILER_S3_SECRET_ACCESS_KEY` to it. Left unset, Titiler falls back to the
application's read-write credential. The
[chart README](../helm/geolens/README.md#titiler-read-only-s3-credentials)
has the prefixes and an example policy.

On ECS and EKS you can skip static keys entirely: attach the task role or the
IRSA-annotated ServiceAccount and leave `S3_ACCESS_KEY_ID` and
`S3_SECRET_ACCESS_KEY` unset. The backend detects the ambient credential and
lets boot proceed.

The ECS production profile creates a different bucket and task policy per
organization. Its `Deployment` tag supports per-stack cost reporting after
the tag is activated in AWS Billing. S3 has no hard bucket-size quota in this
recipe; agree a storage limit and configure a cost alert for each organization.

TiTiler runs no GeoLens code, so it never sees the `S3_*` names. It reads
through GDAL's `/vsis3/` driver, which wants `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY` and `AWS_DEFAULT_REGION`, or the task role. Native S3
needs no `AWS_S3_ENDPOINT`, which is the one thing that makes AWS simpler than
the S3-compatible stores. The bundled Compose entrypoint and the chart set
these for you; assembling containers by hand means setting them yourself.

Leave `S3_ENDPOINT` unset. The SDK picks the right regional endpoint on its
own, and setting it is how people accidentally pin the wrong region.

## Cache: ElastiCache

Provision one unless no service you import needs a token. From 1.23.0 the api
hands a service token to the worker through the cache, so importing,
re-uploading or refreshing such a service answers 503 without `REDIS_URL`,
even on a single instance. A single-node `cache.t4g.micro` Redis or Valkey
cluster in the application's VPC is enough. Open TCP 6379 from the application
security group. Everything else works with `REDIS_URL` unset: the application
then caches in process memory, which is correct for a single instance and
wrong for several.

## Containers

The four containers are the frontend edge, the api, the worker and titiler.
Only the frontend takes public traffic.

Both inter-container hops default to Compose service names that do not resolve
on ECS. Set `API_UPSTREAM` on the frontend and `TITILER_BASE_URL` on the api
to whatever your topology makes reachable: `http://127.0.0.1:8000` and
`http://127.0.0.1:8081` when the containers share one `awsvpc` task, or the
Service Connect or Cloud Map names when they are separate services. Left at
their defaults, `/api` returns an nginx upstream error and raster tiles never
render.

Titiler reads remote (STAC) rasters through an internal route on the api, so
set `REMOTE_RASTER_RELAY_BASE_URL` on the api and worker to an origin titiler
can reach: `http://127.0.0.1:8000` in a shared task. Route `/api` to the
frontend edge, which refuses `/api/internal/`, never straight to the api.

Titiler defaults to port 8000, which the api already holds. The recipe moves
it to 8081 by overriding the container command; do the same wherever the two
share a network namespace.

Run every container with `readonlyRootFilesystem` and
`linuxParameters.capabilities.drop = ["ALL"]`, and titiler as `1001:1001`,
since its image declares no user. Each then needs task volumes at the paths it
writes: `/tmp` and `/var/cache/nginx` on the frontend, `/tmp` on titiler, and
`/tmp`, `/home/appuser` and `/app/staging` on the api, the worker and the
migrate task, whose entrypoint refuses to start without a writable staging
directory. Fargate creates task volumes owned by root with mode 0755, so a
non-root container cannot write them; the recipe runs a non-essential root
container that `chmod 1777`s them first, and the others depend on its
success.

For one-off commands such as `scripts.trust_login_device`, run the migrate
task definition with `aws ecs run-task --overrides` and a replaced command, as
the recipe README shows, or turn on ECS Exec.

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
migration time, and leave the services on the previous release until it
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
it doesn't know; `scripts.trust_login_device <username>`, run as
above, prints a link that lets an admin back in once, within 10 minutes.

Upgrading to 1.26.0: migrations 0084 to 0086 are additive. 0085 waits at most
5 seconds for its lock on `catalog.datasets` instead of queueing behind other
writes, so on a busy catalog the migration can fail with a lock timeout.
Leave the services on the previous release and run the migrate task again
before rolling them onto 1.26.0.

Upgrading to 1.27.1: from 1.26, upgrade straight to 1.27.1 rather than 1.27.0.
1.27.0's migration 0088 drops columns that 1.26 reads, so 1.26 tasks still
serving during the rollout fail dataset requests and jobs until they are
replaced; 1.27.1 keeps those columns. Migrations 0087 to 0094 run. 0088 and
0091 to 0094 wait at most 5 seconds for their locks instead of queueing behind
other writes, so on a busy catalog the migration can fail with a lock timeout.
Leave the services on the previous release and run the migrate task again
before rolling them onto 1.27.1. 0088 moves each dataset's kept previous
version onto its version row, so rolling back below 1.27 refuses while any
dataset keeps more than one previous version. From 1.27.0, no migration runs.

Upgrading to 1.28.0: migrations 0095 and 0096 only add tables and a nullable
column, so 1.27 tasks keep serving during the rollout. Both wait at most 5
seconds for their locks on the users and maps tables instead of queueing
behind other writes, so on a busy catalog the migration can fail with a lock
timeout. Leave the services on the previous release and run the migrate task
again before rolling them onto 1.28.0.

Upgrading to 1.29.0: migrations 0097, 0099 and 0100 only add tables and
columns. 0101 drops the four `catalog.datasets.previous_version_*` columns,
which have been empty since 1.27 and which neither 1.27 nor 1.28 reads, so
1.28 tasks keep serving during the rollout. Coming from 1.26, upgrade to
1.27.1 first. Each migration waits at most 5 seconds for its locks, so on a
busy catalog the migration can fail with a lock timeout. Leave the services on the
previous release and run the migrate task again before rolling them onto
1.29.0.

Upgrading to 1.30.0: migration 0102 only widens the check constraint on
`catalog.dataset_assets.key` to allow the new `vrt_overview` asset, which 1.29
tasks never write, so they keep serving during the rollout. It drops and re-adds
the constraint in one transaction and validates it afterwards without blocking
reads or writes. The migration waits at most 5 seconds for its lock, so on a busy
catalog the migration can fail with a lock timeout. Leave the services on the
previous release and run the migrate task again before rolling them onto 1.30.0.

Upgrading to 1.31.0: migration 0103 only widens the check constraints on
`catalog.datasets.source_format` and the refresh run origin kind to allow
`database`, which 1.30.1 and 1.29.2 tasks never write, so they keep serving during
the rollout. Nothing changes beyond the usual migration step. SQL Server import
stays off until you set `DATABASE_SOURCES`; set it only after every worker runs 1.31.0,
because an older worker does not know the import task and leaves the job pending.
Use a read-only login granted only the schemas and tables users should see, since
any user who can create datasets can list and import what it can read. Leave it
empty in `multi_tenant` mode, which refuses to start with it set. The migration waits at most 5 seconds
for its lock, so on a busy catalog the migration can fail with a lock timeout. Leave the services on the
previous release and run the migrate task again before rolling them onto 1.31.0.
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
environment setting is required. Overlays now use `EXTENSION_API_VERSION=26`.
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
environment setting is required. Overlays now use `EXTENSION_API_VERSION=28`.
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
as a one-off task, as in the recipe README. On a single-organization deployment, also run
`/app/.venv/bin/python -m scripts.repair_restored_bindings` and
`/app/.venv/bin/python -m app.processing.ingest.gid_uniqueness` once the same way. The first
binds a table you registered, replaced from a file and restored to its registered
version on 1.35 or earlier, as registered again. The second flags registered
views whose `gid` repeats or is missing, which a refresh now flags too. Each
exits 1 when something was locked or failed, so run it again; for a failed repair check the logged exception first, and see GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.36.0/UPGRADING.md#upgrade) for the skips that need your decision. `MAX_RASTER_UNCOMPRESSED_MB`
is new, default 20480: a raster that comes to more than that many megabytes
uncompressed is refused with `raster_too_large`. The api and the worker both read it,
so set it on both task definitions if you change it, and raise it too if you raise `UPLOAD_MAX_SIZE_MB` well past its default.
An account can run at most two file or service previews at once, and a third
answers 429. The api tasks share that count only when `REDIS_URL` is set; without it each api process counts on its own.
The first sign-in password change applies only to an admin password that
`install.sh` generated, and this setup sets none of that. Overlay authors:
`EXTENSION_API_VERSION` is now 29.

Upgrading to 1.37.0: migration 0112 adds one small table. Migration 0113 makes user names and emails unique regardless of letter case, and it stops the upgrade, changing nothing, when two accounts differ only in case, such as `Alice` and `alice`. Tasks still on the previous release keep serving while both run, though sign-ups and account changes wait while 0113 builds its indexes. Before you upgrade, look for such accounts. Run it with `psql` as the master user, the way you ran the bootstrap SQL, from a host that can reach the instance.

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

No rows means 0113 won't stop. For each row, decide which account keeps the name and change the others: an email on the admin Users page, a user name with SQL; GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.37.0/UPGRADING.md#accounts-whose-names-differ-only-in-case) has the statements. If 0113 stops anyway, the migrate task exits nonzero, and the services stay on the task definition they run now, so the tasks on the previous release keep serving. The task's log lists the accounts. Fix them as above, then run the migrate task again before rolling the services onto 1.37.0. Migrations only move forward, so roll back from the pre-upgrade backup, not with a downgrade.

The recipe pairs GeoLens 1.37.0 with TiTiler 2.5.1. When updating a
manual deployment, remove the old `MALLOC_ARENA_MAX=2` setting from
TiTiler and check that an upload still produces a tile.

Pause new work and [drain requests and jobs](README.md#before-running-more-than-one-replica)
before replacing 1.37.0 containers. The API can still miss the stop signal
even though the recipe uses `exec` for the worker. Workers launched by older
recipes can miss it too. If you supply the worker command through `sh -c`,
use `exec uv run --no-dev python -m app.worker` so the shell hands the
signal to the worker.

`AWS_USE_INSTANCE_PROFILE` is for a single EC2 host; the task role already supplies S3 credentials, so leave it unset.

Overlay authors: `EXTENSION_API_VERSION` is now 31.

Upgrading to 1.38.0: migrations 0114 to 0121 run in the migrate task. Stop every worker on 1.37 or older first, [as described above](#aws), and keep them stopped even if a migration fails. Migrations 0114 and 0119 stop before changing rows if row-level security applies to the migration role, on `catalog.datasets` and `catalog.records` respectively. Leave the row security policies in place and migrate as a superuser, a role with `BYPASSRLS`, or the table owner if the table doesn't force row security. The role must also be able to alter both tables: 0114 adds columns to `catalog.datasets`, and 0119 pauses a trigger on `catalog.records`. Running 1.37 API tasks can keep serving while the migrations run, but don't restart one. Work through the [1.38 checklist](README.md#before-a-138-upgrade) before and after. It covers paused retention rules, the frontend URL settings, JIT on a managed database and scheduled publishes. Replace every API task before the frontend serves the new web app. Recheck the [connection budget](README.md#connections-on-138) before rolling the services. Changes for API clients, the CLI and imports are in GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.38.0/UPGRADING.md#upgrading-to-138).

The Terraform recipe stays on 1.37.0 for now. TiTiler stays at 2.5.1 and `EXTENSION_API_VERSION` at 31.

## HTTPS

Issue an ACM certificate, put an ALB in front with an HTTPS listener, and
target the frontend container on port 8080. The frontend proxies `/api` and
`/raster-tiles` itself, so it is the only target the ALB needs. Restrict the
task security group to accept 8080 from the ALB security group alone.

Serving the built bundle from S3 and CloudFront instead skips the frontend
edge, which is what blocks unauthenticated `/api/metrics` and rate-limits
anonymous raster traffic. Do not do it.

## Environment delta

The DSN below uses the default shared login. For separate logins, use
the [runtime settings](#ecs-database-boundary) on the API and worker.
Everything else stays as the
[cloud deployment guide](https://docs.getgeolens.com/guides/quickstart/cloud-deployment/)
has it.

```bash
DATABASE_URL_OVERRIDE=postgresql://geolens:<password>@geolens-db.abc123.us-east-1.rds.amazonaws.com:5432/geolens
DATABASE_SSL_MODE=require

STORAGE_PROVIDER=s3
S3_BUCKET=<bucket-name>
S3_REGION=us-east-1
# Omit both keys when the task role or IRSA supplies credentials.
S3_ACCESS_KEY_ID=<access-key-id>
S3_SECRET_ACCESS_KEY=<secret-access-key>
TITILER_S3_ACCESS_KEY_ID=<read-only-key-id>
TITILER_S3_SECRET_ACCESS_KEY=<read-only-secret>
# S3_ENDPOINT stays unset on native S3.

REDIS_URL=redis://geolens-cache.abc123.0001.use1.cache.amazonaws.com:6379/0
```

## When it goes wrong

**`psql` reports that the database does not exist.** The instance was created
without `--db-name`, so RDS made none. Create one with `CREATE DATABASE geolens`
as the master user before running the bootstrap.

**The migration aborts on a missing extension.** The bootstrap SQL did not
run, or it ran against a different database on the same instance. PostGIS
being present in the parameter group is not the same as the extension
existing in your database.

**The migration fails with `access method "hnsw" does not exist`.** pgvector
is missing or older than 0.5. Check with `SELECT extversion FROM pg_extension
WHERE extname = 'vector'`. No row means the bootstrap SQL didn't run. An older
version needs `ALTER EXTENSION vector UPDATE`, and if it stays below 0.5 the
engine predates 15.4-R2: upgrade the instance's minor version first, since no
parameter adds a newer pgvector.

**Uploads fail with a missing `Access-Control-Allow-Origin` header.** The
bucket CORS policy does not list the origin the browser is on. It has to be
the public application origin, scheme included, not the bucket's own hostname.
