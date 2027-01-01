# Cloud guidance

Provisioning notes for the managed services GeoLens runs on, one page per
cloud, kept next to the Terraform recipes that automate the same services.

| Cloud | Managed services | Recipe |
| --- | --- | --- |
| [AWS](aws.md) | RDS for PostgreSQL, S3, ElastiCache | [`terraform/aws-ecs-fargate`](../terraform/aws-ecs-fargate/) |
| [Azure](azure.md) | PostgreSQL Flexible Server, Blob Storage, Azure Managed Redis | [`terraform/azure-container-apps`](../terraform/azure-container-apps/) |
| [Google Cloud](google-cloud.md) | Cloud SQL, Cloud Storage, Memorystore | Planned: [#42](https://github.com/geolens-io/geolens-deployments/issues/42) |
| [DigitalOcean](digitalocean.md) | Managed PostgreSQL, Spaces, Managed Valkey | Planned: [#43](https://github.com/geolens-io/geolens-deployments/issues/43) |

Each page covers only what its cloud does differently. The parts that are the
same everywhere live in two other places:

- [`terraform/README.md`](../terraform/README.md) states the five pieces any
  deployment has to provide, whether a recipe or a person provisions them.
- The docs site's
  [cloud deployment guide](https://docs.getgeolens.com/guides/quickstart/cloud-deployment/)
  holds the environment contract, the database bootstrap SQL, when migrations
  run, the health and metrics endpoints, and the troubleshooting that is not
  specific to one cloud.

Read the guide first, pick a cloud, then come back here.

## Reading a page

Every page follows the same order: database, object storage, cache, then how
the containers reach each other on that cloud's runtime, then the environment
variables that differ from the neutral set. The last section is the one to
diff against the guide; everything else in `.env` stays as the guide has it.

The database password goes into a URL, so percent-encode it or generate one
without URI delimiters. A `#`, `?`, `@`, `/` or `%` in the raw password changes
where the parser thinks the host begins, and the API, worker and migration all
fail to connect. The recipes sidestep this by generating a password with no
special characters at all, which is the easier habit.

Every `DATABASE_URL_OVERRIDE` here uses the plain `postgresql://` form. The
backend rewrites it to `postgresql+asyncpg://` and strips any `sslmode`
parameter, since `DATABASE_SSL_MODE` owns that setting. An explicit
`postgresql+asyncpg://`, which is what the recipes emit, is accepted
unchanged.

## Which path

A cloud page describes provisioning by hand, through the console or the CLI.
Two other paths exist and are usually less work:

- The [Helm chart](../helm/geolens/) if you already run Kubernetes. The
  managed database, bucket and cache still have to exist, so the database and
  storage sections here still apply.
- A [Terraform recipe](../terraform/) where one exists for your cloud. The
  recipe provisions the same services the page describes, so read the page for
  what the recipe is doing and skip the console steps.

## Before a 1.38 upgrade

Keep existing installations on 1.37 until your deployment path has passed
a staging rehearsal. The Terraform recipes can't make this upgrade yet.
The Helm chart can once you [stop its workers](../helm/geolens/README.md#from-137-to-138).
A 1.37 worker can
delete rows by column name alone before migration 0114 pauses retention
or if an old API saves the rule again. It can also put account names
back into analysis lineage. **Stop every old worker before migration 0114**
and keep them stopped even if a later migration fails.

Use these checks to review a proposed upgrade against the
[upgrade guide](https://docs.getgeolens.com/guides/quickstart/upgrade/).
Plan a maintenance window if you cannot control which versions serve traffic.

1. Confirm the running images and target database. Check the frontend URL
   settings and register `<API base>/auth/oauth/<provider>/callback` with
   each provider. In 1.38 the API base comes from `PUBLIC_API_URL`, then
   legacy `PUBLIC_BASE_URL`, then `PUBLIC_APP_URL` plus `/api`. Remove stale
   aliases. The recipes set both URLs from `public_app_url`. For a separate
   API origin on a manual install, set `PUBLIC_API_URL` explicitly.
   Turn JIT off on your own PostgreSQL with `ALTER DATABASE geolens SET jit = off;`,
   using your database's name. It applies to new connections.
2. Have editors save drafts. Pause scheduled publishes, imports, refreshes,
   replacements, competing edits, group changes and story edits. Let jobs
   and cleanup finish. Disable any retention rule whose next run could
   delete needed rows. Move your files out of `workspace/exports/<uuid>/`
   and `tenants/<id>/workspace/exports/<uuid>/`.
3. Suspend reconciliation, autoscaling and automatic rollback. Stop writers,
   verify zero workers across all deployments sharing the database, then
   preserve a consistent database and storage backup with the migration
   revision, configuration and image versions outside normal rotation.
4. Test an interrupted migration too. Verify the old workers stay down.
   Check running jobs, locks, applied revisions and later writes before
   retrying or restoring. If 0119 fails, 0114 may already have paused
   retention. Keep the original backup and account for all later writes
   before any restore. Never restart old workers on a migrated database.
   After restoring the pre-upgrade backup, [review retention and queued jobs](#before-starting-workers-after-a-restore)
   before restarting any 1.37 worker.
5. After migration, replace every API instance before serving the new web
   app. Have editors reload and check access before resuming work. Verify
   worker versions before restarting imports or replacements. Wait for the
   new ingest workers and frontend proxy before exporting a workspace.
   Disable compression on the download route at other proxies. Update any
   backup service before the first local export. Review paused retention
   rules before enabling them.
6. Before resuming each scheduled publish of a version 2 manifest, set
   `manifest` to its file path and run `geolens apply --dry-run "${manifest:?}"`
   with the upgraded CLI against the upgraded server. The first publish
   can undo sharing changes made in GeoLens. Review every `update` for data
   replacement and sharing changes. Warning `A057` flags wider access.
   Changing or removing `visibility` or `groups` can reimport an unchanged
   file and overwrite edits. Save any edits you need and reconcile them
   with the source before changing the manifest. Repeat the dry run after
   any changes. Resume the schedule only if you intend every update.
7. Record each component version and post-migration writes. Test a fresh
   sign-in and open OGC, STAC and DCAT links from another network. Verify
   a new backup matches the upgraded database and storage.

## Cache checks after a restore

Keep the API, workers and tile seeders stopped. Verify the migration
succeeded on the selected database and the schema and images match the
backup. Even when switching back to the source, verify that migration,
runtime and tile connections reach the selected database. Check the actual
backend of each pooler without printing credentials.

`TILE_DATABASE_URL_OVERRIDE` takes precedence for tiles. If set, point it
at the selected database and verify the tile login's grants before startup.
Multi-tenant installations require a tile login distinct from the runtime
login. Keep any dedicated tile login on single-tenant installations too.
The recipes' single-tenant `separate_runtime_role = true` configuration
uses the runtime login for tiles and requires this override to stay unset.

For a manual logical restore on 1.38, once migration 0114
has run, the database owner must [pause row retention](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md#pause-row-retention-after-a-manual-logical-restore)
and confirm the commit before starting the API or workers. A logical
restore can reuse a table identifier for different data. Physical snapshots
and point-in-time recovery preserve those identifiers, so skip only this
retention reset.

A restored catalog can reuse a cache key for a different edit.
On 1.37, start with fresh processes. If you use Redis or Valkey, isolate
the restored app from stale entries. Never flush a shared store.
For 1.38, [rotate the cache namespace](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md#rotate-the-cache-namespace-after-a-manual-restore)
after migration and confirm the commit. Purge affected CDN URLs separately.

## Before starting workers after a restore

Complete the [cache checks](#cache-checks-after-a-restore) first.
Start only the app with access restricted to the operator. Restoring a
1.37 backup undoes the retention pause from migration 0114. A queued job
can delete expired rows as soon as a worker starts. Run both queries on
the restored database.

```sql
SELECT id, table_name, retention_column, retention_days
FROM catalog.datasets WHERE retention_column IS NOT NULL;
SELECT id, queue_name, task_name, status, scheduled_at
FROM catalog.procrastinate_jobs WHERE status IN ('todo', 'doing') ORDER BY id;
```

Releases without `retention_column` have no row retention. Otherwise,
review each rule with the dataset owner in the UI or API.
Record the column and days before disabling a rule, since disabling it
clears both. Cancel imports that should not run again under **Admin > Jobs**.
Start workers only when every remaining rule and job can run safely.
Review paused retention rules before resuming deletions.

## Database connections

GeoLens opens its own connection pools, so the number of database connections
grows with every replica and every uvicorn worker. Add them up before choosing
replica counts, because a managed database caps `max_connections` by memory
size and refuses the rest. The defaults below are from the application's
settings (`DB_POOL_SIZE`, `DB_MAX_OVERFLOW`, `TILE_POOL_MAX_SIZE`); the
[Configuration Reference](https://docs.getgeolens.com/guides/quickstart/configuration/#connection-pool-tuning)
covers each one.

For 1.37 images, which the recipes pin, budget these pools and probes per api process:

| Pool | Setting | Default |
| --- | --- | --- |
| SQLAlchemy engine | `DB_POOL_SIZE` plus `DB_MAX_OVERFLOW` | 10 + 3 = 13 |
| Tile queries (asyncpg) | `TILE_POOL_MAX_SIZE` | 10 |
| Procrastinate connector, which defers jobs | fixed | 3 |
| Readiness probes | fixed | 1 |
| Total | | 27 |

Each api replica runs `UVICORN_WORKERS` such processes (default 1), and every
one has its own pools. The background worker (the `worker` service, not a
uvicorn process) holds the engine pool (13), the connector pool (3), one
separate connection that listens for new jobs (`LISTEN`) and one for readiness
probes, 18 in all. GeoLens 1.26.0 holds no readiness connection, so it uses one
fewer in each process. The migrate job adds a few connections while it runs.

```text
connections = api_replicas x UVICORN_WORKERS x 27
            + worker_replicas x 18
            + migrate job (a few, while it runs)
```

For example, 2 api replicas with 2 uvicorn workers each plus 1 worker is
`2 x 2 x 27 + 18 = 126` connections before direct clients and operations.
Pools open connections on demand, so a burst of tile requests can use
many more slots than an idle installation. During a rolling deploy,
budget for both old and new replicas. Keep the total under about 80 percent of the database's
`max_connections`, and leave room for your own admin sessions.

To shrink the number, lower `DB_POOL_SIZE`, `DB_MAX_OVERFLOW` and
`TILE_POOL_MAX_SIZE`, or move to a database tier with more connections. The
tile pool also caps concurrent uncached tile renders per process, so cutting it
trades connections for tile throughput. The sandbox query limit follows the
engine pool: it admits `(DB_POOL_SIZE + DB_MAX_OVERFLOW) / 3` at once.

In GeoLens 1.35 and 1.37, set `DB_USE_EXTERNAL_POOLER=true` on the api
and worker when using an external transaction pooler. In that mode the
queue sets its search path inside each transaction and omits it from the
connection startup options.
The [startup fix](https://github.com/geolens-io/geolens/pull/3276) makes
that mode possible. Keep a direct connection for schema migrations and
test the specific service with queued imports and tiles. The recipes use
direct connections and have not validated a managed pooler.

### Connections on 1.38

With direct database connections, count each process that can run at the
same time, including surge replicas. These estimates use the 1.38 defaults.

- Each API process needs up to 25 slots. Allow 13 for the ORM, 4 for tiles,
  3 for the queue, 1 for readiness and 4 for direct GDAL exports. With only
  `TILE_POOL_MIN_SIZE` set above 4, use that minimum for the pool even
  though the render limit stays at 4.
- Each single-tenant worker consuming `ingest` needs up to 20 slots at one
  concurrent import. Allow 13 for the ORM, 3 for the queue, 1 for readiness,
  1 per concurrent import and 2 listeners. Keep an `ingest` worker. It
  starts a separate one-slot export consumer even at `WORKER_CONCURRENCY=1`.
  A workspace table export can hold at least three ORM connections at
  once for the snapshot, table reader and schema checker. Leave room in
  the worker pool for overlapping jobs.
  Never add `workspace` to `WORKER_QUEUES` yourself. Other workers need
  only one listener. `DB_USE_EXTERNAL_POOLER=true` disables both listeners.
  Count the pooler's server connections and clients that bypass it separately.

Reserve two more ordinary slots for operations. With one ingest worker,
the total is 47 for one API process, 72 for two and 97 for three.
Add monitoring, backups and other clients. Compare the total with ordinary
slots after provider and PostgreSQL reservations and check role and database
limits. Reduce process counts or pools, avoid overlap or increase capacity
before deploying. Unlimited overflow gives no finite ceiling.

## High availability

The application tier scales out; the database does not, so high availability
means several API and frontend replicas against a managed PostgreSQL with
automatic failover, shared object storage and one cache. Every path needs the
same four things:

- **Shared object storage.** Not pod-local disk. With the Helm chart,
  `storage.backend: local` without `staging.persistence` gives each pod its own
  copy of every file (see the comments above `storage.backend` in
  [`values.yaml`](../helm/geolens/values.yaml)). Use S3 or a compatible
  bucket, or Azure Blob with a ReadWriteMany staging claim.
- **One shared cache, with failover.** Point every api and worker at the same
  Valkey or Redis with `REDIS_URL`. Without it, rate limits count per replica,
  caches are per process, and importing, re-uploading or refreshing a service
  that needs a token answers 503 `credential_store_unavailable`. Run the cache
  with a replica and automatic failover too, or a cache outage stops those
  paths while the app and database stay up.
- **One writable database endpoint.** GeoLens connects to a single primary and
  has no read-replica support. A standby is for failover only.
- **At least one worker, ideally two.** The worker can run more than one
  replica (`worker.replicas` in Helm). Keep at least one running at all times;
  with one, a worker failure pauses imports and other background jobs until it
  is replaced.

A database failover is not seamless. Connections drop and requests in flight
fail until the standby takes over, typically within a minute or two.

| Path | App tier | Database failover |
| --- | --- | --- |
| Helm | `api.replicas` and `frontend.replicas` (both default to 2), `worker.replicas`, `titiler.replicas` (defaults to 1), plus a `topologySpreadConstraints` entry per component with `whenUnsatisfiable: DoNotSchedule`, so copies land on different nodes or zones | Your database. Use a managed service with failover and set `secrets.databaseUrlOverride` |
| AWS | `app_desired_count` in the recipe, or the ECS service's desired count | RDS Multi-AZ: `db_high_availability = true` in the recipe, or `--multi-az` when creating by hand |
| Azure | `app_replicas` in the recipe (needs `cache_enabled`), or the Container App's min and max replicas, with the worker pinned to at least 1 | Flexible Server zone-redundant high availability: `db_high_availability = true` in the recipe. It needs a General Purpose or Memory Optimized `db_sku_name`, not Burstable |
| Google Cloud | Cloud Run minimum and maximum instances | Cloud SQL high availability, `--availability-type=REGIONAL` |
| DigitalOcean | `instance_count` on the App Platform components | One or two standby nodes on a Standard Edition cluster, except on some 1 vCPU shared plans. New Standard Edition clusters can't add standby nodes from 15 October 2026 on an account that has never created a PostgreSQL or MySQL cluster, and from 30 November 2026 on every account; a cluster created before then keeps them. Advanced Edition has standby nodes but no PostGIS, so GeoLens can't run on it |

The Terraform recipes run no database standby unless you set
`db_high_availability = true`, which roughly doubles the database cost. Their
cache is one node without failover (`automatic_failover_enabled = false` on
AWS, `high_availability_enabled = false` on Azure), and each runs exactly one
worker task. Both default to one app replica, and the AWS production profile
requires exactly one app task.

### Before running more than one replica

Going from one replica to several turns on problems a single instance hides.
Beyond the shared storage and cache above:

- Add up the [database connections](#database-connections) and compare the
  total with the database's `max_connections`.
- Run migrations once, as a separate job, and set
  `GEOLENS_API_RUN_MIGRATIONS=false` on the api so replicas don't race to
  migrate at startup.
- Probe `/health/live` for liveness and `/health/ready` for readiness (images
  before GeoLens 1.21.0 have only `/health/live`, which the chart then uses for
  both), with a `failureThreshold` of 3 or more. Never probe `/health`: it also fails when the
  cache or object store is down, which would pull every replica out at once.
- Set `TRUSTED_PROXY_CIDRS` on the frontend to the load balancer's address
  range, or client IPs and rate limits all see the balancer.
- Give the platform a termination grace period longer than
  `UVICORN_TIMEOUT_GRACEFUL_SHUTDOWN` for the api and `WORKER_SHUTDOWN_TIMEOUT`
  for the worker (both default to 30 seconds). On GeoLens 1.37.0, pause new
  work and let requests and jobs finish before replacing containers. The
  image commands can prevent the stop signal from reaching either process.
  The [upstream fix](https://github.com/geolens-io/geolens/commit/8ff777bfdba86f9bf331ea42fa664710a0c48f2d)
  is in 1.38.0.
- Expect a setting changed in the admin UI to reach other replicas within
  about a minute, as their caches expire.

## Status

AWS and Azure have recipes applied against a real account, and their pages
carry what those runs found. The Google Cloud and DigitalOcean pages are written
from the application's configuration contract and each provider's own
documentation, not from a validated deployment. Corrections through issues and
pull requests are welcome.
