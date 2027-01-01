# GeoLens Helm chart

Kubernetes packaging for [GeoLens](https://github.com/geolens-io/geolens). See
the [repository README](../../README.md) for how this chart is published,
versioned, and supported.

The chart deploys the API, worker, frontend (the app's edge nginx), Titiler
(raster tiles), and an Alembic migration hook Job against an externally managed
PostgreSQL and an optional Redis-compatible cache (the compose stack ships
Valkey). It does **not** install PostgreSQL, object storage, or the cache —
those remain operator-owned services.

Every value is documented inline in [`values.yaml`](values.yaml), usually with
the reasoning behind its default. This file covers the parts that need more than
a comment.

The commands below install from a checkout, so they name the chart by its path,
`helm/geolens`, and assume you are at the repository root. To install from the
hosted repository instead, substitute `geolens/geolens`, or the OCI reference
`oci://ghcr.io/geolens-io/charts/geolens`.

Don't run a plain `helm upgrade` over a 1.37 release. The pre-upgrade hook
migrates the database before the old workers stop, so
[stop them first](#from-137-to-138).

## Traffic topology

The ingress (or your own edge) sends **all** traffic to the frontend Service.
The frontend image's nginx proxies `/api` and raster-tile paths to the API
Service — stripping the `/api` prefix the backend does not serve — while
blocking the unauthenticated `/api/metrics` endpoint, rate-limiting anonymous
raster traffic, and redacting credentialed paths from its access log. Don't
route around it.

Probes: the api's startup and liveness probes use the process-only
`/health/live` (app images 1.18.0 and later). Readiness uses `/health/ready`
when `api.image.tag` is a release tag of 1.21.0 or later, so a pod that cannot
reach the database stays out of the Service and a rollout with a bad DSN or a
blocking NetworkPolicy stalls while the old pods keep serving. Older and
non-release tags keep `/health/live`, which older images still answer.
`/health/ready` leaves out the cache and the object store on purpose. The deep
`/health` check fails whenever the optional cache is unreachable, even though
the api keeps serving from its in-memory fallback, so as a readiness probe it
would pull every api pod out of the Service during a Valkey outage and every
`/api` request would return 502. Liveness stays process-only because restarting
pods during a database outage only churns them. Point monitoring at
`/api/health` for dependency status.

Client addresses: the chart sets `FORWARDED_ALLOW_IPS="*"` on the api, so
uvicorn takes the client address from the `X-Forwarded-For` header the frontend
edge overwrites. Without it, every request looks like it comes from the
frontend pod, all users share one set of rate-limit buckets, and five failed
logins from anyone lock everyone out for a minute. Any pod that can reach the
api Service directly can set that header too. If untrusted workloads share the
cluster, narrow the value to your pod CIDR through `api.extraEnv`.

Known limitation behind an ingress controller: the frontend nginx overwrites
forwarded headers (deliberate anti-spoofing when it is the true edge), so the
controller's IP becomes "the client" — the anonymous raster rate limit shares
one bucket across all users and backend logs/rate limits lose the real client
IP. Set `frontend.trustedProxyCidrs` to the CIDRs of every proxy in front of the
chart (frontend images >= 1.4.10); nginx walks `X-Forwarded-For` right to left
skipping trusted entries, so a missing hop stops resolution early. Older
frontend images have no trusted-proxy support at all; the change landed as
[geolens#581](https://github.com/geolens-io/geolens/issues/581).

> [!NOTE]
> Proxying through the frontend requires frontend image **1.4.9 or newer** —
> older images hardwire a Docker-compose-only upstream and ignore the chart's
> `API_UPSTREAM` env, and no alternative topology works with them. The
> chart's default tags satisfy this; if you pin an older tag, `helm install`
> prints a warning and API traffic will not work.

Ingress body size and timeouts: uploads go through the ingress, and controller
defaults are small. ingress-nginx caps the body at 1m and times out at 60s, so
set `nginx.ingress.kubernetes.io/proxy-body-size` to at least
`api.uploadMaxSizeMb`, raise `proxy-read-timeout` and `proxy-send-timeout`, and
set `proxy-request-buffering: "off"` so a large upload streams through.
[`examples/values-aws.yaml`](../../examples/values-aws.yaml) shows the set. The
AWS Load Balancer Controller takes the idle timeout from
`alb.ingress.kubernetes.io/load-balancer-attributes:
idle_timeout.timeout_seconds=600`, and GKE reads `timeoutSec` from a
BackendConfig attached to the frontend Service.

Request line length: the bundled frontend proxy accepts a request line up to
16 KiB (`large_client_header_buffers 4 16k`), because a map whose layers read
many columns puts them all in the vector tile URL's `cols=` parameter. A
controller in front of it applies its own limit first. If maps style layers on
many columns, allow a 16 KiB request line there too. ingress-nginx reads it
from the controller ConfigMap key `large-client-header-buffers`, which defaults
to `4 8k`, so set it to `4 16k`.

## Required values

This example is for a **new installation**. It assumes an existing
`ReadWriteMany` claim called `shared-staging` in the release namespace,
writable by the api, worker and TiTiler. Without it the worker cannot read
a local upload from another pod. If you use S3, configure the bucket and
credentials [instead of the claim](#storage-and-the-shared-staging-volume).
The two api replicas and the worker also need the same Redis or Valkey URL
for shared caches and token-protected imports.

For a new release, choose a name that starts with a letter and contains
only lowercase letters, digits and hyphens. The base name must leave
room for the `-frontend` Service suffix. If it exceeds 54 characters,
set `fullnameOverride` to a short DNS label before installing.

On upgrade, keep the release name, name overrides and claim ownership
unchanged. Helm upgrades preserve digit-prefixed Service names on clusters
that already accept them. To preview such a release, use
`helm template --is-upgrade`. A tool that always renders in install mode
will reject the name. Check its upgrade options before changing versions.

If the chart created your claim, keep
`staging.persistence.existingClaim` empty. Setting it to the generated
claim name removes the claim from the manifest and Helm can delete it.
Back up the data before changing storage.

The backend refuses to boot without admin credentials, a JWT secret, and a
database URL. Keep them off the Helm command line. Arguments show up in shell
history, process listings and CI logs. Write them to a file only you can read,
create a Secret from it and point the chart at that Secret. Use a new file
and a private directory. Substitute your database URL and shared cache URL,
including any authentication and TLS settings. URL-encode special characters
in passwords. Save the generated admin password in your password manager.

```bash
umask 077
cat > /secure/path/geolens.env <<EOF
DATABASE_URL_OVERRIDE=postgresql+asyncpg://geolens:<database-password>@postgres.internal:5432/geolens
JWT_SECRET_KEY=$(openssl rand -hex 32)
GEOLENS_ADMIN_USERNAME=admin
GEOLENS_ADMIN_PASSWORD=$(openssl rand -hex 24)Aa1!
POSTGRES_PASSWORD=unused
REDIS_URL=redis://<shared-cache-host>:6379/0
EOF
kubectl create secret generic geolens-secrets --from-env-file=/secure/path/geolens.env

helm install geolens helm/geolens \
  --set secrets.existingSecret=geolens-secrets \
  --set staging.persistence.enabled=true \
  --set staging.persistence.existingClaim=shared-staging \
  --set api.publicAppUrl=https://maps.example.com \
  --set api.publicApiUrl=https://maps.example.com/api \
  --set ingress.enabled=true --set ingress.host=maps.example.com
```

An External Secrets, SOPS or sealed-secrets controller that produces the same
Secret works the same way. The chart also accepts the credentials directly as
`secrets.databaseUrlOverride`, `secrets.jwtSecretKey`, `secrets.adminUsername`
and `secrets.adminPassword`, which it writes into a chart-managed Secret. That
is for a values file you never commit, or a throwaway cluster; do not pass
them as `--set` arguments.

Keys the chart reads from an `existingSecret`:

| Key | Required | Purpose |
| --- | --- | --- |
| `DATABASE_URL_OVERRIDE` | yes | async SQLAlchemy DSN of your PostgreSQL |
| `JWT_SECRET_KEY` | yes | JWT signing secret, ≥ 32 chars |
| `GEOLENS_ADMIN_USERNAME` | yes | initial admin login |
| `GEOLENS_ADMIN_PASSWORD` | yes | initial admin password (known-public example values are rejected at boot) |
| `POSTGRES_PASSWORD` | yes | required by backend settings even when `DATABASE_URL_OVERRIDE` carries the real credentials — any placeholder (e.g. `unused`) satisfies it; the chart-managed Secret sets one automatically |
| `TILE_SIGNING_SECRET` | no | signed tile URLs |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY` | no | AI features |
| `REDIS_URL` | no | the cache the api and worker share, which token-protected service imports need since 1.23.0. A URL with a password belongs here: with an `existingSecret`, `redis.url` renders into the ConfigMap, and this key wins over it |
| `SECRET_ENCRYPTION_KEY` | no | dedicated key for the secrets GeoLens stores; empty derives it from `JWT_SECRET_KEY` (app images ≥ 1.18.2) |
| `SECRET_ENCRYPTION_KEY_PREVIOUS` | no | the previous key during a rotation; never set it without `SECRET_ENCRYPTION_KEY`, the backend refuses to boot |
| `S3_ACCESS_KEY_ID` / `S3_SECRET_ACCESS_KEY` | when `storage.backend=s3` and `storage.s3AmbientCredentials` is false | shared object-storage credentials; Titiler uses these only as the compatibility fallback described below. With `storage.s3AmbientCredentials=true` (app images ≥ 1.14.2) both are omitted and the SDKs resolve a role instead — see [Keyless object storage](#keyless-object-storage-irsa--pod-identity) |

The chart sets `ENVIRONMENT=production` by default (API docs hidden, Secure
session cookie). Override with `--set environment=development` only on
throwaway clusters.

Serve the ingress over HTTPS. Browsers drop the Secure session cookies on a
plain-HTTP origin, so a sign-in lasts only until the access token expires, and
the import form needs a secure context (it calls `crypto.randomUUID`, which
browsers withhold from plain HTTP). The `kubectl port-forward` in the install
notes is fine, because browsers treat `localhost` as secure.

Upload sizes: `api.uploadMaxSizeMb` is rendered onto the frontend edge as
`CLIENT_MAX_BODY_SIZE` too, so raising it no longer needs a second change
([geolens#580](https://github.com/geolens-io/geolens/issues/580), shipped in
frontend 1.4.10). Frontend images older than 1.4.10 ignore that variable and
stay at the baked 500m, rejecting larger uploads at the edge with 413.

### Rotating the stored-secret encryption key

Both backend images must be 1.18.2 or newer before you start. The chart
checks that only for the `secrets.*` values; a key placed in your own Secret
is invisible to it, and an older image ignores the key silently, so the
rotation below would not happen. Pods also read the Secret only when they
start, and with `secrets.existingSecret` nothing restarts them for you: the
`checksum/secret` annotation that rolls the api and worker exists only for
the chart-managed Secret. So each step below ends with a restart.

1. Add the new key as `SECRET_ENCRYPTION_KEY` and move the old one to
   `SECRET_ENCRYPTION_KEY_PREVIOUS` in your Secret (or set the matching
   `secrets.*` values and `helm upgrade`).
2. Restart both consumers so every pod holds both keys:
   `kubectl rollout restart deploy/<release>-api deploy/<release>-worker`,
   and wait for the rollout to finish.
3. Run `backend/scripts/rotate_secrets.py` inside one api pod with
   `kubectl exec`.
4. Remove `SECRET_ENCRYPTION_KEY_PREVIOUS` and restart both again. A pod that
   starts after this step with the old configuration cannot decrypt anything
   the script re-encrypted, which is why step 2 must have completed first.

The full procedure is section 11 of the GeoLens
[RUNBOOK](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md).

## Storage and the shared staging volume

`/app/staging` is scratch space: the api writes uploads there, the worker
reads them to ingest, and Titiler reads rasters under it. By default each pod
gets its own `emptyDir`. Whether that matters depends entirely on the storage
backend:

- **Local storage requires a shared claim.** The claim holds the only copy
  of stored rasters and exports. Back it up with the database. An `emptyDir`
  is private to each pod and disappears when Kubernetes removes the pod.
- **S3 makes `staging.persistence` optional.** With s3, an upload is written to
  the bucket under a relative key and the worker fetches it from there, so the
  api/worker handoff never crosses a filesystem — measured by ingesting vector
  and raster data across pods with no shared volume at all. Enable it (a
  `ReadWriteMany` PVC, or `staging.persistence.existingClaim`) only if you want
  a shared scratch filesystem for its own sake.
- **With `storage.backend=azure`, enable it.** Only s3 hands an upload to
  the worker through the bucket. With azure the api stages the upload at
  `/app/staging` and the worker reads that path, so without a shared claim
  every import fails at "validating" with `BlobNotFound`. On AKS, RWX means
  Azure Files. Its SMB mounts present every file as owned by the mount, so
  give the StorageClass the `uid=1001` and `gid=1001` mount options (the
  backend images' user), or raster conversion fails with
  `Operation not permitted`.
- **On EKS, do not enable it with the defaults.** `ReadWriteMany` is rejected
  outright by the EBS CSI driver (`Volume capabilities not supported`), and an
  empty `staging.persistence.storageClass` renders no `storageClassName`, which
  needs a cluster *default* StorageClass that an eksctl-built cluster does not
  mark — the claim then sits `Pending` forever. RWX on AWS means EFS.

ReadWriteMany by cloud, for the cases above that need a shared claim:

| Cluster | ReadWriteMany backing | Notes |
| --- | --- | --- |
| EKS | EFS (`efs.csi.aws.com`) | Needs the EFS CSI driver and an access point or StorageClass with `uid` and `gid` 1001. |
| AKS | Azure Files (`file.csi.azure.com`) | Set `uid=1001` and `gid=1001` mount options, as above. |
| GKE | Filestore (`filestore.csi.storage.gke.io`) | The default tier has a 1 TiB minimum; check the tier before sizing. |
| DOKS | None native | Block storage is ReadWriteOnce only. Use `storage.backend=s3` with DigitalOcean Spaces and no staging claim. |

A claim that stays ReadWriteOnce works only while every pod that mounts it lands
on one node. With more than one api or worker replica, NOTES prints a warning.

S3-compatible endpoints (MinIO, R2): raster serving resolves assets as
`/vsis3/` paths. The chart derives GDAL's `AWS_S3_ENDPOINT`, `AWS_HTTPS`, and
`AWS_VIRTUAL_HOSTING` settings from `storage.s3Endpoint`, `s3AllowHttp`, and
`s3AddressingStyle`; an explicit `titiler.extraEnv` entry still overrides a
derived value.

### Azure Blob Storage

With `storage.backend=azure` the api and worker need `AZURE_STORAGE_CONTAINER`
and either `AZURE_STORAGE_CONNECTION_STRING` or `AZURE_STORAGE_ACCOUNT_URL`
plus `AZURE_STORAGE_ACCOUNT_KEY`. The chart Secret has no Azure keys, so keep
the key or connection string in your `secrets.existingSecret` (the api and
worker load every key in it); the container and account URL can go there or
in `api.extraEnv` and `worker.extraEnv`.

Titiler needs credentials of its own, and the chart renders none for azure.
It opens Azure rasters as `/vsiaz/` paths, so GDAL reads its own variables
and ignores the application's. Without them every raster tile fails. GDAL
names the key `AZURE_STORAGE_ACCESS_KEY`, so map the same Secret key onto
that name:

```yaml
titiler:
  extraEnv:
    - name: AZURE_STORAGE_ACCOUNT
      value: <storage-account-name>
    - name: AZURE_STORAGE_ACCESS_KEY
      valueFrom:
        secretKeyRef:
          name: geolens-secrets
          key: AZURE_STORAGE_ACCOUNT_KEY
```

An account key can also write and delete. For a read-only Titiler, store a
read-only SAS token and pass it as `AZURE_STORAGE_SAS_TOKEN` instead of the
key, at the cost of rotating it before it expires. GDAL wants the token
URL-encoded and without a leading `?` or `&`.

### Keyless object storage (IRSA / Pod Identity)

On EKS you do not need to keep IAM user keys in a Secret at all. Annotate the
chart's ServiceAccount with the role and turn off static keys:

```bash
helm upgrade --install geolens helm/geolens \
  --set storage.backend=s3 \
  --set storage.s3Bucket=geolens \
  --set storage.s3Region=us-east-1 \
  --set storage.s3AmbientCredentials=true \
  --set serviceAccount.create=true \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=arn:aws:iam::<account>:role/geolens-s3
```

`serviceAccount.create=true` is required here: it defaults to false so that an
upgrade never moves existing workloads off the `default` account, and without
it the annotation is rendered nowhere while this same command removes the
static keys — leaving the pods with no credentials at all.

The api, worker and TiTiler pods then resolve the role themselves — boto3 for
the application, GDAL for TiTiler's `/vsis3/` reads. EKS **Pod Identity** needs
no annotation; associate the role with this ServiceAccount name instead. To
attach a ServiceAccount you manage (eksctl, Terraform), keep
`serviceAccount.create=false` and set `serviceAccount.name`.

Requires app images **≥ 1.14.2** (the chart default from 0.4.26): earlier
backends refuse to boot with `STORAGE_PROVIDER=s3` and no `S3_ACCESS_KEY_ID`,
whatever the runtime offers.

> **Migrating an existing install off static keys:** a key already stored in
> the Secret is **not** removed by upgrading to a keyless configuration if that
> Secret was first written by a chart older than 0.4.25 — those releases wrote
> credentials through `stringData`, which the API server folds into `data`, so
> Helm's deletion diff finds nothing to remove. Both boto3 and GDAL prefer a
> static key over an attached role, so the install keeps using the old
> credential while the rendered manifest looks clean. Remove it once, by hand:
>
> ```bash
> kubectl patch secret <release>-secrets --type=json \
>   -p '[{"op":"remove","path":"/data/S3_ACCESS_KEY_ID"},
>        {"op":"remove","path":"/data/S3_SECRET_ACCESS_KEY"}]'
> kubectl rollout restart deploy/<release>-api deploy/<release>-worker deploy/<release>-titiler
> ```
>
> Restarting TiTiler matters: env vars are read at pod start, so a running
> pod keeps the old key until it is replaced.

### TiTiler read-only S3 credentials

TiTiler never writes objects. Give it a separate principal that can read only
the managed raster prefixes (`rasters/*` and `tenants/*/rasters/*`), store that
principal in an operator-managed Kubernetes Secret, and select it with
`titiler.s3Credentials`. For example, create `geolens-titiler-s3` through your
External Secrets controller or from an operator-protected env file (this keeps
the secret off the Helm command line):

```bash
kubectl create secret generic geolens-titiler-s3 \
  --from-env-file=/secure/path/titiler-s3.env

helm upgrade --install geolens helm/geolens \
  --set secrets.existingSecret=geolens-secrets \
  --set storage.backend=s3 \
  --set storage.s3Bucket=geolens \
  --set titiler.s3Credentials.existingSecret=geolens-titiler-s3 \
  --set titiler.s3Credentials.accessKeyIdKey=AWS_ACCESS_KEY_ID \
  --set titiler.s3Credentials.secretAccessKeyKey=AWS_SECRET_ACCESS_KEY
```

The protected env file contains those two named keys. The chart renders only
the selected Secret references into the TiTiler sidecar; it does not also pass
the shared writer credential. When `titiler.s3Credentials.existingSecret` is
empty, the chart falls back to the main GeoLens Secret and the
`S3_ACCESS_KEY_ID` / `S3_SECRET_ACCESS_KEY` keys, preserving existing installs
while operators migrate.

For MinIO, save this policy as `geolens-titiler-readonly.json`, replacing
`<bucket-name>` with the configured bucket. It grants only `GetObject` under
the single-tenant and tenant-scoped managed-raster layouts:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject"],
      "Resource": [
        "arn:aws:s3:::<bucket-name>/rasters/*",
        "arn:aws:s3:::<bucket-name>/tenants/*/rasters/*"
      ]
    }
  ]
}
```

Create and attach it to a distinct MinIO user, then store that user's generated
credential in the Kubernetes Secret above. Do not put the credential in the
policy file, source control, command arguments, or command output.

```bash
mc admin policy create <alias> geolens-titiler-readonly geolens-titiler-readonly.json
mc admin policy attach <alias> geolens-titiler-readonly --user <titiler-user>
mc admin policy entities <alias> --policy geolens-titiler-readonly
```

## Pod security

Every container meets the Kubernetes Pod Security `restricted` standard: no
privilege escalation, all capabilities dropped, the `RuntimeDefault` seccomp
profile, and a non-root user. The backend pods run as uid 1001 through
`podSecurityContext`, the frontend as nginx's uid 101 through
`frontend.podSecurityContext`, and TiTiler, whose upstream image would
otherwise run as root, as uid 1001 through `titiler.podSecurityContext`. CI
installs the chart into a namespace that enforces `restricted`.

Root filesystems are read-only, as compose runs these images. Each pod gets
emptyDirs for what it writes outside `/app/staging`: `/tmp` and
`/home/appuser` for the api, worker and migrate hook, `/tmp` and
`/var/cache/nginx` (the raster tile cache) for the frontend, and `/tmp` for
TiTiler. A backend component whose `extraVolumeMounts` already mounts `/tmp` or
`/home/appuser` keeps that mount, and the chart skips its own emptyDir there.
CI ingests a vector and a raster dataset under these settings. If
something you add writes elsewhere, `readOnlyRootFilesystem: false` turns it
off for everything but TiTiler.

## Running more than one replica

`api.replicas`, `frontend.replicas` and `titiler.replicas` default to 2.
Beyond one api replica:

- **Storage must be shared.** Use `storage.backend=s3`, or `local`/`azure` with
  a ReadWriteMany `staging.persistence` claim (see the Storage section).
  Otherwise each pod keeps its own private copy.
- **Share one cache.** Set `redis.url` (or a `REDIS_URL` key in
  `secrets.existingSecret`). Without it, rate limits count per replica,
  caches are per process, and importing a token-protected service answers 503.
- **Budget database connections.** Every api and worker replica holds a
  connection pool. Work out the total against your database's
  `max_connections` before adding replicas or enabling an HPA; the formula is
  in [Database connections](../../clouds/README.md#database-connections).
  With the 1.38 defaults, two API pods at one process each
  plus one ingest worker need 72 ordinary slots including operations.
  One extra API pod during a rollout brings that to 97 before other
  clients. Check the actual surge and autoscaler limits.
- **Set `frontend.trustedProxyCidrs`.** With several frontend pods behind an
  ingress, nginx still needs the proxy hops listed as `TRUSTED_PROXY_CIDRS` to
  see the real client, or the anonymous raster rate limit lands in one bucket.
- **Drain work before a rollout.** The api and frontend spend the first
  10 seconds of the 60-second grace period in `preStop` so that traffic
  can move to other pods. The worker gets 35 seconds. In a kind upgrade
  with GeoLens 1.37.0, the runtime forced the api and worker to stop when
  their deadlines expired. Those images start the process through a shell
  that can keep the stop signal from reaching it. Pause new uploads and
  wait for requests and jobs to finish before replacing pods. The
  [image fix](https://github.com/geolens-io/geolens/commit/8ff777bfdba86f9bf331ea42fa664710a0c48f2d)
  is in 1.38.0. Verify shutdown with the images you deploy.
- **Spread and roll safely.** Components with no `topologySpreadConstraints`
  get a soft node and zone spread, a value you set replaces it, and the api,
  frontend and TiTiler roll with `maxUnavailable: 0`. The reasons are in
  `values.yaml`.

The chart prints a warning in NOTES whenever `redis.url` is empty, and with
`secrets.existingSecret` it reminds you that the Secret must hold `REDIS_URL`.

### Autoscaling

`api.autoscaling`, `frontend.autoscaling` and `titiler.autoscaling` each render
an `autoscaling/v2` HorizontalPodAutoscaler (`v2beta2` before Kubernetes 1.23)
on CPU when `enabled` is true (`minReplicas`, `maxReplicas`,
`targetCPUUtilizationPercentage`). The cluster needs a metrics server, and the
component needs a CPU request, which the default `resources` provide. While an
HPA is enabled the chart writes back the Deployment's live replica count
instead of `replicas`, so neither `helm upgrade` nor turning the HPA on resets
the count; `minReplicas` takes over as the floor. Turn it off again and
`replicas` returns. `helm template`, which has no cluster to ask, leaves the
field out, so GitOps tools should ignore `spec.replicas` on these Deployments.

### The worker

The worker stays at one replica by default. It takes jobs from a PostgreSQL
queue, so more replicas share the work, subject to the storage rule above.
Each one also adds database connections. A HorizontalPodAutoscaler on CPU fits
it poorly, because queued work is not CPU. A KEDA `ScaledObject` can follow the
queue depth instead. The chart ships no KEDA template; this is a starting point
that assumes a KEDA install and a `ScaledObject` targeting the worker Deployment
with this trigger:

```yaml
triggers:
  - type: postgresql
    metadata:
      query: "SELECT count(*) FROM catalog.procrastinate_jobs WHERE status = 'todo'"
      targetQueryValue: "5"
    authenticationRef:
      name: geolens-keda-postgres   # a TriggerAuthentication holding the connection string
```

Set `worker.autoscaling.enabled=true` while KEDA owns the count. The chart
renders no HPA for the worker. During `helm upgrade` it writes back the
Deployment's live replica count, even zero. Offline `helm template` omits
`spec.replicas`.
The worker has no PodDisruptionBudget: at one replica `maxUnavailable: 1`
permits the eviction anyway, and a worker finishes or releases its jobs inside
`worker.terminationGracePeriodSeconds`.

### Metrics

`serviceMonitor.enabled=true` renders a Prometheus Operator ServiceMonitor for
the api and a PodMonitor for the worker, whose health port also serves
`/metrics`. They are off by default because both kinds are CRDs; a cluster
without the Operator rejects them. Put the label your Prometheus selects on in
`serviceMonitor.labels`, and with `networkPolicy.enabled` list the Prometheus
pods in `networkPolicy.metricsFrom`.

### Default resources

Chart 0.5.0 sets resource requests and memory limits (values in `values.yaml`),
and TiTiler defaults to two replicas. `helm upgrade --reuse-values` keeps the
empty values of an earlier release; pass `--reset-then-reuse-values` to pick up
the new defaults.

## Placement and disruption

Each of `api`, `worker`, `frontend` and `titiler` takes `nodeSelector`,
`tolerations`, `affinity` and `topologySpreadConstraints`. The migrate hook Job
takes the api's `nodeSelector`, `tolerations` and `affinity.nodeAffinity`, so a
toleration for a dedicated node pool reaches the hook as well; without it the
hook stays `Pending` and the install times out. It does not take the api's pod
affinity or spread constraints, since those select api pods and a pre-install
hook runs before any exist.

PodDisruptionBudgets cover the api, frontend and TiTiler with
`maxUnavailable: 1`, so a node drain evicts one pod of each at a time and never
blocks outright, even at one replica. Turn them off with
`podDisruptionBudget.enabled=false`.

## Network policies

`networkPolicy.enabled=true` adds NetworkPolicies that hold the "everything
through the edge" rule below the ingress too:

- only this release's frontend and TiTiler reach the api, so no other pod can
  route around the edge or hand the api a forged `X-Forwarded-For`. TiTiler
  reads remote (STAC) rasters through the api's internal relay route, at
  `REMOTE_RASTER_RELAY_BASE_URL`, which the chart sets to the api Service;
- only the api reaches TiTiler;
- nothing reaches the worker.

`networkPolicy.metricsFrom` lists the peers allowed to scrape `/metrics` on
the api and worker, for example your monitoring namespace. The api serves
`/metrics` on its only port and a NetworkPolicy cannot filter paths, so those
peers can call every api route directly, skipping the edge, and set their own
`X-Forwarded-For`. Treat them as trusted API clients.
`networkPolicy.frontendFrom` restricts the frontend to the peers you list,
typically the ingress controller's namespace; left empty, the frontend stays
open to the cluster. Egress is not restricted, and kubelet probes are never
blocked.

The policies are off by default because they need a CNI that enforces them.
They were verified on Calico. kind's default kindnet drops the replies to a
policy-selected pod's own DNS lookups
([kube-network-policies#379](https://github.com/kubernetes-sigs/kube-network-policies/issues/379)),
so on kindnet the api and worker cannot reach the database; CI runs on Calico
for that reason.

## Database requirements

The externally managed PostgreSQL instance must satisfy:

- **PostgreSQL 15+** — the schema uses `NULLS NOT DISTINCT` unique indexes. The
  baseline migration aborts below 15 with `GeoLens requires PostgreSQL 15+
  (NULLS NOT DISTINCT unique indexes)`.
- **pgvector 0.5+** — semantic search uses an HNSW index (baseline migration); older
  pgvector fails with `access method "hnsw" does not exist`.
- **Extensions present**: `postgis`, `pg_trgm`, `vector` (pgvector), `unaccent`.
  On managed services (RDS, Cloud SQL) create them once with a privileged role,
  e.g. `CREATE EXTENSION IF NOT EXISTS vector;`.
- **Schemas and reader role pre-created** — the migrations expect them (the
  hook otherwise fails with `schema "data" does not exist`). Run once with a
  privileged role, where `app_user` is the role from your
  `DATABASE_URL_OVERRIDE` DSN — the `AUTHORIZATION` clause matters on managed
  services (RDS, Cloud SQL): schemas owned by the admin role would leave the
  app user without `USAGE`/`CREATE` and the migration job fails on permission
  errors:

  ```sql
  CREATE SCHEMA IF NOT EXISTS catalog AUTHORIZATION app_user;
  CREATE SCHEMA IF NOT EXISTS data AUTHORIZATION app_user;
  CREATE ROLE geolens_reader NOLOGIN;
  GRANT USAGE ON SCHEMA data TO geolens_reader;
  GRANT SELECT ON ALL TABLES IN SCHEMA data TO geolens_reader;
  ALTER DEFAULT PRIVILEGES FOR ROLE app_user IN SCHEMA data
    GRANT SELECT ON TABLES TO geolens_reader;
  ```

### Database TLS

Set `database.sslMode` (`disable` | `prefer` | `require` | `verify-full`).
Leaving it empty keeps the application default, `prefer`, which uses encryption
when the server offers it and **silently continues without it when it does
not**.

> Writing `?sslmode=require` into `secrets.databaseUrlOverride` does **not**
> configure TLS. The backend strips that parameter before handing the DSN to
> asyncpg, which has no such option, and derives TLS from `database.sslMode`
> alone. Verified against RDS: with `sslmode=require` in the DSN and the mode
> set to `disable`, the client offered no encryption and only the server's own
> `rds.force_ssl` refused the connection.

`verify-full` additionally needs the provider's CA bundle as a file. Create a
ConfigMap for it and mount it into all three workloads that talk to the
database — the migrate hook included, or the upgrade fails there before any pod
rolls:

```bash
curl -o rds-ca.pem https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem
kubectl create configmap rds-ca --from-file=rds-ca.pem
```

```yaml
database:
  sslMode: verify-full
extraVolumes:
  - name: rds-ca
    configMap:
      name: rds-ca
api:
  extraEnv: [{name: DATABASE_SSL_CA_CERT, value: /etc/ssl/db/rds-ca.pem}]
  extraVolumeMounts: [{name: rds-ca, mountPath: /etc/ssl/db, readOnly: true}]
worker:
  extraEnv: [{name: DATABASE_SSL_CA_CERT, value: /etc/ssl/db/rds-ca.pem}]
  extraVolumeMounts: [{name: rds-ca, mountPath: /etc/ssl/db, readOnly: true}]
migrate:
  # extraEnv is not repeated here: the migrate Job already renders
  # api.extraEnv. Setting the same name in both is safe (the migrate value
  # wins, and the chart drops the duplicate), but there is nothing to gain.
  # The MOUNT is not shared, so that one does have to be repeated.
  extraVolumeMounts: [{name: rds-ca, mountPath: /etc/ssl/db, readOnly: true}]
```

`verify-full` needs app images **≥ 1.14.2** on any deployment that ingests
vector data: earlier builds passed the TLS mode to `ogr2ogr` without the CA
path, so every vector ingest failed inside libpq with `root certificate file
... does not exist` while the API itself stayed healthy.

## Backups

The chart ships no backup workload. The Docker Compose stack's `backup`
service (scheduled `pg_dump`, local retention, optional offsite S3 upload)
is Compose-only: it dumps the bundled `db` container, and this chart does
not install PostgreSQL. On Kubernetes, database recovery belongs to your
externally managed PostgreSQL — use its native backup/PITR. If you enable
`staging.persistence`, cover that PVC with your volume-snapshot tooling;
uploaded source files live there. Restore procedures are in the main repo's
[RUNBOOK.md](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md)
(section 3, managed / external Postgres mode).

## Migrations and upgrades

### From 1.37 to 1.38

A plain `helm upgrade` runs the migration hook while the 1.37 workers can
still write. Stop them first, as below. The chart also rolls the API and
frontend independently, and the new web app needs the new API. Plan a
maintenance window and keep users off until every API pod runs 1.38.0.
Rehearse on staging first and work through the
[1.38 checklist](../../clouds/README.md#before-a-138-upgrade).

Verify the cluster context and set `namespace` and
`release` to the installed release's namespace and name. Find its worker
by label, since `fullnameOverride` and the chart name affect resource names.

```bash
selector="app.kubernetes.io/instance=${release:?},app.kubernetes.io/component=worker"
kubectl -n "${namespace:?}" get deployments -l "$selector"
kubectl -n "${namespace:?}" get pods -l "$selector" -o wide
```

Stop if either query fails or the expected Deployment is missing. Pause
GitOps and worker autoscaling (including KEDA) and disable automatic rollback.
Once jobs drain, scale the matched Deployment to zero. Repeat both queries
and require zero replicas and no pods, including terminating pods. Check
for workers outside this release using the same database. Repeat the checks
after any interruption and keep old workers stopped. A failed hook can
leave migrations applied. For a rollback, restore the pre-upgrade database
and files with the matching images. Keep the worker Deployment at zero
until you [review restored retention rules and queued jobs](../../clouds/README.md#before-starting-workers-after-a-restore).

With the workers stopped, read the [1.38.0 note](#upgrades), then run
`helm upgrade` with `--reset-then-reuse-values`. A plain `--reuse-values`
keeps the 1.37.0 image tags. If your values pin the three
`ghcr.io/geolens-io/*` tags, set them all to 1.38.0.

Helm 4 installs new releases with server-side apply. If
`helm get metadata "$release" -n "$namespace"` shows
`APPLY_METHOD: server-side apply`, add `--force-conflicts` to that upgrade.
`kubectl scale` took over the worker's replica count, and without the flag
the upgrade can stop with a field conflict after the migrations have run.
The flag overwrites every conflicting field, so first check for other manual
changes you need to keep. Leave it out with Helm 3, which rejects the
unknown flag, and on a client-side release. Helm 4 refuses it there only
after the migrations have run, so run the upgrade again without it. If an
upgrade already stopped on that conflict, keep the workers at zero and run
it again with the flag. The migration hook runs again, and Alembic skips the
migrations already applied.

After the migration and rollout, verify that the worker
Deployment's pod template points to the 1.38.0 image. With
`worker.autoscaling.enabled=true`, Helm preserves the zero count while
KEDA is paused. Scale the verified Deployment to one replica if still at
zero. Wait for the pod to become Ready and check its running image and
startup logs. Confirm it consumes `ingest` before resuming autoscaling
and imports. Resume GitOps only once its configuration matches the new
release.

### Upgrades

Migrations run in a `pre-install,pre-upgrade` hook Job, so new pods only start
against a migrated schema and repeated `helm upgrade`s never trip Kubernetes'
immutable-Job rule. The api pods skip their own boot-time migration while the
hook is enabled (`migrate.enabled=true`, the default). Extra env for the hook
(e.g. `DATABASE_SSL_MODE`) follows `api.extraEnv` and `migrate.extraEnv`.

Without `secrets.existingSecret`, the Job reads its credentials from a hook
Secret, `<release>-migrate-secrets`, created just before it. Helm deletes
both once every pre-install or pre-upgrade hook has succeeded, and Argo CD
once the whole sync has. After a failed hook, Helm 3.19 or later and Helm 4
delete the Secret and keep the Job for its logs; older Helm 3 and Argo CD
keep both until the next upgrade or sync replaces them. `helm uninstall`
never removes hook resources, so delete a leftover
`<release>-migrate-secrets` or `<release>-migrate` by hand.

Read the target version's notes below, then
update the three `ghcr.io/geolens-io/*` image tags together and run
`helm upgrade`.

Upgrading to 1.22.0 from an earlier release: file replacements use a new
worker task. A replacement submitted while a worker from the previous release
is still running can fail as an unknown task. Nothing is published when that
happens, so submit the replacement again once every worker runs 1.22.0.

Upgrading to 1.23.0: importing, re-uploading or refreshing a service that
needs a token now requires `redis.url` to point at a Valkey or Redis instance
that the api and worker share. Without one those requests answer 503
`credential_store_unavailable`. Services without a token are unaffected.

Upgrading to 1.25 (1.25.1 is the first release with api and worker images):

- **Give the migration hook more time.** Migration 0083 builds its indexes
  on `ingest_jobs` and `records` with `CREATE INDEX CONCURRENTLY`, which
  waits for open transactions to finish before and during the build, and
  the build itself takes longer on a large catalog. Helm gives each hook the
  `--timeout` of the upgrade, 5 minutes by default, so run this upgrade with
  something like `helm upgrade --timeout 30m`. On a timeout Helm marks the
  upgrade failed and leaves the previous pods serving, while the Job keeps
  running in the cluster. Upgrade again: `before-hook-creation` replaces the
  old Job, and 0083 drops and rebuilds the invalid index an interrupted build
  leaves behind.
- **Cloudflare Web Analytics.** The frontend's default CSP no longer allows
  Cloudflare's beacon script. On a Cloudflare-proxied install with Web
  Analytics on, add it back through `frontend.extraEnv`:

  ```yaml
  frontend:
    extraEnv:
      - name: CSP_SCRIPT_SRC_EXTRA
        value: https://static.cloudflareinsights.com
  ```

  Use the host, not the `beacon.min.js` path. Cloudflare loads
  `beacon.min.js/v<hash>`, and a CSP source naming a file matches only that
  exact path, so the browser would still block the script.
- **Private certificate authorities.** Outbound TLS from the AI providers and
  the OAuth client now checks the operating system trust store instead of
  certifi. With the read-only root filesystem you cannot add a CA to the
  image's store, so mount a bundle that holds the system CAs plus yours (a
  ConfigMap in `extraVolumes`, mounted through `api.extraVolumeMounts` and
  `worker.extraVolumeMounts`) and point `SSL_CERT_FILE` at it in
  `api.extraEnv` and `worker.extraEnv`.
- **Sign-in lockout.** After 10 failed password sign-ins within an hour, an
  account answers 429 to browsers it doesn't know, even with the right
  password. To let an admin back in from a new browser, run
  `kubectl exec deploy/<release>-api -- /app/.venv/bin/python -m scripts.trust_login_device <username>`
  (add `--tenant <tenant id>` on a multi-tenant install). It prints a link
  that works once, within 10 minutes. Section 12 of the GeoLens
  [RUNBOOK](https://github.com/geolens-io/geolens/blob/main/RUNBOOK.md) lists
  the other ways back in.

Upgrading to 1.26.0: migrations 0084 to 0086 are additive. 0085 waits at most
5 seconds for its lock on `catalog.datasets` instead of queueing behind other
writes, so on a busy catalog the migrate hook can fail with a lock timeout.
Helm then marks the upgrade failed and keeps the previous pods serving. Run
the upgrade again.

Upgrading to 1.27.1: from 1.26, upgrade straight to 1.27.1 rather than 1.27.0.
1.27.0's migration 0088 drops columns that 1.26 reads, so 1.26 pods still
serving during the rollout fail dataset requests and jobs until they are
replaced; 1.27.1 keeps those columns. Migrations 0087 to 0094 run. 0088 and
0091 to 0094 wait at most 5 seconds for their locks instead of queueing behind
other writes, so on a busy catalog the migrate hook can fail with a lock
timeout. Helm then marks the upgrade failed and keeps the previous pods
serving. Run the upgrade again. 0088 moves each dataset's kept previous
version onto its version row, so rolling back below 1.27 refuses while any
dataset keeps more than one previous version. From 1.27.0, no migration runs.

Upgrading to 1.28.0: migrations 0095 and 0096 only add tables and a nullable
column, so 1.27 pods keep serving during the rollout. Both wait at most 5
seconds for their locks on the users and maps tables instead of queueing
behind other writes, so on a busy catalog the migrate hook can fail with a
lock timeout. Helm then marks the upgrade failed and keeps the previous pods
serving. Run the upgrade again.

Upgrading to 1.29.0: migrations 0097, 0099 and 0100 only add tables and
columns. 0101 drops the four `catalog.datasets.previous_version_*` columns,
which have been empty since 1.27 and which neither 1.27 nor 1.28 reads, so
1.28 pods keep serving during the rollout. Coming from 1.26, upgrade to
1.27.1 first. Each migration waits at most 5 seconds for its locks, so on a
busy catalog the migrate hook can fail with a lock timeout. Helm then marks the upgrade
failed and keeps the previous pods serving. Run the upgrade again.

Upgrading to 1.30.0: migration 0102 only widens the check constraint on
`catalog.dataset_assets.key` to allow the new `vrt_overview` asset, which 1.29
pods never write, so they keep serving during the rollout. It drops and re-adds
the constraint in one transaction and validates it afterwards without blocking
reads or writes. The migration waits at most 5 seconds for its lock, so on a busy
catalog the migrate hook can fail with a lock timeout. Helm then marks the upgrade
failed and keeps the previous pods serving. Run the upgrade again.

Upgrading to 1.31.0: migration 0103 only widens the check constraints on
`catalog.datasets.source_format` and the refresh run origin kind to allow
`database`, which 1.30.1 and 1.29.2 pods never write, so they keep serving during
the rollout. Nothing changes beyond the usual migration step. SQL Server import
stays off until you set `DATABASE_SOURCES`; set it only after every worker runs 1.31.0,
because an older worker does not know the import task and leaves the job pending.
Use a read-only login granted only the schemas and tables users should see, since
any user who can create datasets can list and import what it can read. Leave it
empty in `multi_tenant` mode, which refuses to start with it set. The migration waits at most 5 seconds
for its lock, so on a busy catalog the migrate hook can fail with a lock timeout. Helm then marks the upgrade
failed and keeps the previous pods serving. Run the upgrade again.
Once 0103 has run, a restarted pod on 1.30.1 or 1.29.2 refuses to start because the
database is ahead of its migrations (pods already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.32.0: migrations 0104 and 0105 add two nullable columns (the API
key that created a map, and a dataset version's geometry columns) and widen the API
key scope check to allow `map_author`. 1.31.0 pods read none of them, so they keep
serving during the rollout, though they refuse a `map_author` key. Both migrations wait at most 5 seconds for their locks, so on a busy catalog the
migrate hook can fail with a lock timeout. Helm then marks the upgrade failed and
keeps the previous pods serving. Run the upgrade again.
While both releases run, a 1.31.0 pod answers 403 to a tile URL that a 1.32.0
pod signed for an embedded map, so embedded maps can miss tiles until the rollout
finishes; a reload recovers. An admin transfer of a map now revokes its embed tokens.
Anonymous OGC API, STAC and catalog search reads stop after 30 seconds of database
time and answer 503 (`DB_ANONYMOUS_READ_TIMEOUT_SECONDS`). `SESSION_SECRET_KEY` is
optional and falls back to `JWT_SECRET_KEY`; if you set it, use at least 32
characters that differ from the JWT and tile signing secrets, and the same value on
every API pod. 1.32.0 logs a warning for a `TILE_SIGNING_SECRET` shorter than 32
characters or equal to a published example, and for the database password
`geolens`; the first release on or after 2027-02-10 refuses to start with
either, so change them before then.
Once 0104 has run, a restarted pod on 1.31.0 refuses to start because the
database is ahead of its migrations (pods already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout, so record those changes before restoring and
apply them again afterwards.

Upgrading to 1.34.0: migration 0106 adds a nullable `bookmarks` column to maps, and
0107 adds a nullable `manifest_key` column to maps and to map layers, each with a
partial unique index. Both only add, so pods still on 1.33.0 keep serving during
the rollout. Map requests can wait briefly while the migrations hold their locks on the maps
tables; a migration that can't take a lock within 5 seconds stops, and you run the
upgrade again. Publish manifest version 2 is a preview: finish upgrading every worker
before you send a version 2 publish, because a worker still on 1.33.0 that takes a
version 2 job leaves it to fail. Version 1 is unchanged. There are no new settings
and no chart value changes. Overlay authors: `EXTENSION_API_VERSION` is now 26.
Once 0106 has run, a restarted pod on 1.33.0 refuses to start because the
database is ahead of its migrations (pods already running keep serving), so roll back
from the pre-upgrade backup.
The restore loses every write made after that backup, including writes the previous
release accepted during the rollout. Stop the api and worker first, so nothing new is
written while you work, then record those changes before restoring and apply them
again afterwards.

Upgrading to 1.35.0: migration 0108 replaces the worker's job-fetch function in place.
Its signature and result are unchanged, so pods still on 1.34.0 keep fetching jobs
during the rollout. Finish upgrading every api and worker pod before you republish a
raster through a publish manifest, version 1 or 2, or send a version 2 publish that
names `groups`. An api still on 1.34.0 refuses a publish that names `groups`. A worker
still on 1.34.0 leaves the raster job to fail and ignores `groups`: a new dataset
publishes without being shared, and a replacement that drops a group (`groups: []`)
still reaches the groups the dataset already has, so check the grants on any dataset
republished during the rollout. Upgrade the Python SDK and CLI to 1.35 before you read
the status of a version 2 job with them, because the 1.34 SDK raises on the new
`manifest_groups_left_off` and `manifest_widening_kept` warnings. Unless storage is S3,
uploads are staged on the staging volume, and a finished upload that nothing has
claimed yet now waits there 24 hours before the stale sweep cancels it, or
`PENDING_JOB_TIMEOUT_SECONDS` plus an hour if that is longer, where it waited
`PENDING_JOB_TIMEOUT_SECONDS`, an hour by default. Size the volume for it. A file
uploaded for a manifest is unclaimed until the manifest is applied. An upload sent
through a dataset's **Re-upload** names the dataset it replaces and, staged on the
volume, keeps the shorter timeout. A pod still on 1.34.0 cancels an unclaimed upload on
the volume after the shorter timeout, so finish the rollout before you upload a large
version 2 batch.

Check saved export links and scripts before upgrading. The `where` filter
accepts a single condition in the
[1.35 filter language](https://github.com/geolens-io/geolens/blob/v1.35.0/UPGRADING.md?plain=1#L198-L207).
For example, `population > 1000` works. A function call such as
`lower(city) = 'york'` returns HTTP 400 immediately.

A table registered on 1.35.0, or refreshed on it while its `geom_4326`
column is missing, gets `geom_4326` as a stored generated column, unless the table already has a plain
`geom_4326` or its `geom` is itself generated. 1.34.0 can't add features to such a table
or change their geometry (attribute edits and deletes still work), so finish upgrading
every pod before you register or refresh tables. A load from outside GeoLens that names
`geom_4326` in a COPY fails on such a table, and `ogr2ogr -append` does that by default:
leave the column out or set `PG_USE_COPY=NO`. The bundled frontend proxy now accepts a
16 KiB request line, and an ingress in front of it needs the same if maps style layers
on many columns (see the request line note beside the ingress values). There are no new
settings and no chart value changes. Overlay authors: `EXTENSION_API_VERSION` is now 28.
Once 0108 has run, a restarted pod on 1.34.0 refuses to start because the database is
ahead of its migrations (pods already running keep serving), so roll back from the
pre-upgrade backup. The restore loses every write made after that backup, including
writes the previous release accepted during the rollout. Stop the api and worker first,
so nothing new is written while you work, then record those changes before restoring and
apply them again afterwards. A manifest raster republish replaces the raster and removes
the old file once the new one serves, and the database backup holds no raster files. A
restore after such a republish points the dataset at a file that is gone, so hold
manifest raster republishes until you no longer need the rollback, or take the raster
storage backup at the same point as the database backup and restore both together.

Upgrading to 1.36.0: migrations 0109 to 0111 only add columns and a check
constraint, so pods still on 1.35.0 keep serving while they run. 0110 and 0111 wait at most 5 seconds for their locks, so on a busy catalog the migrate hook can fail with a lock timeout. Helm then marks the upgrade failed and keeps the previous pods serving. Run the upgrade again. Migrations only move forward, so
roll back from the pre-upgrade backup, not with a downgrade. Finish the rollout before you send publish manifests that remove map layers.
Before you upgrade, check the Auth tab of the admin settings: an enabled
generic OIDC provider now needs a discovery URL or an authorization endpoint,
and one saved with neither no longer shows on the sign-in page, and a
configuration export that holds it no longer imports. Once every pod is on
1.36.0, clear the stored map thumbnails and share images once, because those
stored before 1.36 don't record their datasets and keep being served after the
datasets change: run `/app/.venv/bin/python -m app.modules.catalog.maps.clear_unstamped_images`
in an api pod with `kubectl exec`. On a single-organization deployment, also run
`/app/.venv/bin/python -m scripts.repair_restored_bindings` and
`/app/.venv/bin/python -m app.processing.ingest.gid_uniqueness` once the same way. The first
binds a table you registered, replaced from a file and restored to its registered
version on 1.35 or earlier, as registered again. The second flags registered
views whose `gid` repeats or is missing, which a refresh now flags too. Each
exits 1 when something was locked or failed, so run it again; for a failed repair check the logged exception first, and see GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.36.0/UPGRADING.md#upgrade) for the skips that need your decision. `MAX_RASTER_UNCOMPRESSED_MB`
is new, default 20480: a raster that comes to more than that many megabytes
uncompressed is refused with `raster_too_large`. The api and the worker both read it,
so set it in both `api.extraEnv` and `worker.extraEnv` if you change it, and raise it too if you raise `UPLOAD_MAX_SIZE_MB` well past its default.
An account can run at most two file or service previews at once, and a third
answers 429. The api replicas share that count only when they get a `REDIS_URL`, from `redis.url`, a `REDIS_URL` key in the Secret or `api.extraEnv`; without it each api process counts on its own.
The first sign-in password change applies only to an admin password that
`install.sh` generated, and the chart sets none of that. Overlay authors:
`EXTENSION_API_VERSION` is now 29.

Upgrading to 1.37.0: migration 0112 adds one small table. Migration 0113 makes user names and emails unique regardless of letter case, and it stops the upgrade, changing nothing, when two accounts differ only in case, such as `Alice` and `alice`. Pods still on the previous release keep serving while both run, though sign-ups and account changes wait while 0113 builds its indexes. Before you upgrade, look for such accounts. Run it with `psql` against the same database the chart uses, from a host or pod that can reach it.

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

No rows means 0113 won't stop. For each row, decide which account keeps the name and change the others: an email on the admin Users page, a user name with SQL; GeoLens's [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.37.0/UPGRADING.md#accounts-whose-names-differ-only-in-case) has the statements. If 0113 stops anyway, the migrate hook Job fails, so Helm marks the upgrade failed, and the previous pods keep serving. The Job's log lists the accounts. Fix them as above, then run the upgrade again. Migrations only move forward, so roll back from the pre-upgrade backup, not with a downgrade.

The chart's TiTiler image moves from 2.2.1 to 2.5.1. `titiler.mallocArenaMax` no longer defaults to 2, so TiTiler runs with no malloc arena cap, as in GeoLens's Compose file, where the cap made memory grow faster on TiTiler 2.4.1. To keep the cap, set `titiler.mallocArenaMax: 2`. An upgrade with `--reuse-values` keeps the earlier release's values, including the old image tags and the old cap; use `--reset-then-reuse-values` to pick up the new defaults. `AWS_USE_INSTANCE_PROFILE` is for a single EC2 host; on a cluster use `storage.s3AmbientCredentials` with a pod role as before.

Overlay authors: `EXTENSION_API_VERSION` is now 31.

Upgrading to 1.38.0: migrations 0114 to 0121 run in the hook Job. First [stop every worker on 1.37 or older](#from-137-to-138) and keep them stopped. Running 1.37 API pods can keep serving while the migrations run, but don't restart one. If a migration fails, earlier ones may already be applied: keep the workers at zero, fix the cause and run the upgrade to 1.38.0 again. Migrations 0114 and 0119 stop before changing rows if row-level security applies to the migration role, on `catalog.datasets` and `catalog.records` respectively. Leave the row security policies in place and migrate as a superuser, a role with `BYPASSRLS`, or the table owner if the table doesn't force row security. The role must also be able to alter both tables: 0114 adds columns to `catalog.datasets`, and 0119 pauses a trigger on `catalog.records`.

Run the upgrade with a longer hook timeout, such as `--timeout 30m`. Migrations 0115 and 0118 build indexes with `CREATE INDEX CONCURRENTLY`, which waits for open transactions, and Helm waits 5 minutes by default. If the upgrade times out, run it again with a longer timeout. Both migrations rebuild an index that an interrupted build left invalid.

Before you upgrade:

- Let imports and analyses finish. Pause new imports, replacements, refreshes and scheduled publishes of version 2 manifests, and ask editors to save their drafts. The [1.38 checklist](../../clouds/README.md#before-a-138-upgrade) has the full order.
- The old worker deletes expired rows until it stops. If a retention rule is about to delete rows you need, turn it off first.
- The frontend now refuses to start on a malformed `api.publicAppUrl`, `frontend.apiBaseUrl` or `frontend.tileBaseUrl`. UPGRADING.md lists [what each accepts](https://github.com/geolens-io/geolens/blob/v1.38.0/UPGRADING.md#check-the-frontend-url-settings).
- The chart always sets `PUBLIC_API_URL` from `api.publicApiUrl`, so the new fallback to the app address plus `/api` applies only if you emptied that value. In that case check your OAuth callbacks.
- On your own PostgreSQL, turn JIT off for the GeoLens database, because compiling a large catalog search can take seconds: `ALTER DATABASE geolens SET jit = off;`, with your database's name. It applies to new connections.

Once every API pod runs 1.38.0:

- [Review each paused retention rule](https://github.com/geolens-io/geolens/blob/v1.38.0/UPGRADING.md#review-paused-row-retention). Migration 0114 pauses all of them. Check the date column and the expired row count, and resume only the rules whose deletions you intend.
- Preview each version 2 manifest with `geolens apply --dry-run` before you resume its schedule. The first publish can undo sharing changes made in GeoLens.
- Recheck the [connection budget](../../clouds/README.md#connections-on-138). Each API process now renders four vector and four raster tiles at once instead of ten, unless you set `TILE_POOL_MAX_SIZE`. Workers that consume `ingest` hold one more listener for workspace exports. Don't add `workspace` to `WORKER_QUEUES`.
- Before the first workspace export, check that the worker can create hard links and run `fsync` on the staging volume, above all on a network share.

The 1.38 images pass the stop signal to the API and worker, so later rollouts can drain them within the grace period. The PostgreSQL 18.7 image and the backup container's change to uid 1001 apply to Compose installs. This chart runs neither. The TiTiler image stays at 2.5.1 and `EXTENSION_API_VERSION` at 31. Read the rest of [UPGRADING.md](https://github.com/geolens-io/geolens/blob/v1.38.0/UPGRADING.md#upgrading-to-138) for changes to API clients, the CLI, multi-layer imports and maps.

## Render locally

The values below are placeholders for a template render, not credentials.

```bash
helm template geolens helm/geolens \
  --set secrets.databaseUrlOverride='postgresql+asyncpg://geolens:change-me@postgres/geolens' \
  --set secrets.jwtSecretKey="$(openssl rand -hex 32)" \
  --set secrets.adminUsername=admin \
  --set secrets.adminPassword='a-strong-unique-password'
```

## License

Apache-2.0, the same license as GeoLens. See [LICENSE](../../LICENSE).
