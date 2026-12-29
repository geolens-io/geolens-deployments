# Terraform recipes

Each directory is a self-contained root module that runs the published
[GeoLens](https://github.com/geolens-io/geolens) images on one cloud's managed
services. No registry modules, no shared wrapper: copy the directory, set the
variables, apply.

| Recipe | Status | Manual path |
| --- | --- | --- |
| [`aws-ecs-fargate`](aws-ecs-fargate/) | [Trial upgrade from 1.35.0 to 1.37.0 and restore](aws-ecs-fargate/README.md#validated) on 2026-12-27. ECS Fargate, RDS PostgreSQL 17, S3, ElastiCache Valkey, ALB. | [`clouds/aws.md`](../clouds/aws.md) |
| [`azure-container-apps`](azure-container-apps/) | [Trial upgrade from 1.35.0 to 1.37.0 and restore](azure-container-apps/README.md#validated) on 2026-12-27. Container Apps, PostgreSQL Flexible Server 17, Blob Storage with an Azure Files staging share, optional Azure Managed Redis. | [`clouds/azure.md`](../clouds/azure.md) |
| Google Cloud | Planned, not started: [#42](https://github.com/geolens-io/geolens-deployments/issues/42). | [`clouds/google-cloud.md`](../clouds/google-cloud.md) |
| DigitalOcean | Planned, not started: [#43](https://github.com/geolens-io/geolens-deployments/issues/43). | [`clouds/digitalocean.md`](../clouds/digitalocean.md) |

## What a recipe has to provide

The application is the same everywhere. Each recipe maps five pieces onto a
cloud:

1. A PostgreSQL 15+ instance with PostGIS, pgvector 0.5+, pg_trgm and
   unaccent, plus a one-shot job that creates the `catalog` and `data` schemas
   and the `geolens_reader` role before the first `alembic upgrade heads`.
2. Object storage. The backend speaks S3 natively and Azure Blob through
   `STORAGE_PROVIDER=azure`. S3-compatible stores work by setting
   `S3_ENDPOINT`. Only `s3` hands an upload to the worker through the bucket;
   with any other provider the api stages it at `/app/staging` and the worker
   reads it from there, so the two need a shared directory.
3. A Redis-compatible cache reachable as `REDIS_URL`. From GeoLens 1.23.0,
   importing or refreshing a service that needs a token fails without one,
   and more than one api instance needs it too; everything else runs on an
   in-process cache.
4. Four containers: the frontend edge, the api, the worker, and titiler. The
   frontend must be the only public target, and when the api and titiler share
   a network namespace titiler has to move off port 8000.
5. Somewhere to keep the JWT secret, admin password and database DSN out of
   the task definition.

## Notes for the planned recipes

[`clouds/`](../clouds/) covers the managed services themselves, one page per
cloud, with the environment variables each one needs. What is left here is the
container topology each runtime forces, which is a recipe decision rather than
a provisioning one.

Google Cloud: Cloud Run multi-container services cover the frontend, api and
titiler. The worker is a long-running process, so it belongs in its own
service with CPU always allocated and minimum instances 1, or on a small GCE
VM. Reaching a private Cloud Run service needs a Google-signed ID token that
neither the nginx proxy hop nor the api's titiler client mints.

DigitalOcean: App Platform has no sidecar concept, so the api and titiler
become separate components with internal routing and `TITILER_BASE_URL`
pointed at the titiler component.

A recipe landing is the moment to correct the cloud page beside it, since the
recipe is what proves the prose.

## Validating a recipe change

The procedure below covers upgrades through 1.37. Neither recipe can
[upgrade to 1.38](../clouds/README.md#before-a-138-upgrade) (unreleased)
yet. Before testing a new pin, the recipe must be able to stop every old
worker and verify that none can restart before or during migration.

A change to what an apply creates, or to the settings a container ends up
with, is tried on a real account before it merges. The run upgrades a stack in
place, since that is what an operator does, and leaves nothing behind.

Use a dedicated, disposable stack with synthetic data. The procedure assumes
a Bash shell, local state in the default workspace, a separate `.terraform`
directory in each copy (`TF_DATA_DIR` unset) and no concurrent applies.
Run the commands in the same shell. Stop on any failed command.

1. Pick a recipe. Review both commits before giving the shell access to
   a cloud account. Check the Terraform code, provider lockfiles and
   `.github/ci` scripts. The candidate smoke test runs against the baseline
   with its admin password before the first upgrade plan. Stop unless both
   revisions are trusted. Archive the reviewed commits in a private
   directory. The smoke test and inventory use `jq`.

   ```bash
   set -eo pipefail
   umask 077
   checkout=$(git rev-parse --show-toplevel)
   recipe=aws-ecs-fargate  # or azure-container-apps
   baseline=$(git rev-parse --verify 'origin/main^{commit}')
   revision=$(git rev-parse --verify 'HEAD^{commit}')
   scratch=$(mktemp -d)
   git -C "$checkout" archive "$baseline" "terraform/$recipe" | tar -x -C "$scratch"
   git -C "$checkout" archive "$revision" .github/ci | tar -x -C "$scratch"
   ci="$scratch/.github/ci"
   cd "$scratch/terraform/$recipe"
   ```

2. Write `terraform.tfvars` with a short unused `name` and the previous
   `geolens_version`. For an AWS trial, `skip_final_snapshot = true` and
   `s3_force_destroy = true` allow teardown with the test objects still in
   the bucket. Keep these settings away from any stack holding real data.
3. Review the plan, apply and save the IDs of the original vector and raster.

   ```bash
   terraform init -lockfile=readonly
   terraform apply
   url=$(terraform output -raw app_url)
   user=$(terraform output -raw admin_username)
   password=$(eval "$(terraform output -raw admin_password_command)")
   curl -fsS "$url/api/health"
   "$ci/ingest-smoke.sh" "$url" "$user" - <<<"$password" | tee "$scratch/before.log"
   ```

4. From the baseline directory, prepare the revision under test. The
   [helper](../.github/ci/prepare-upgrade.sh) extracts it alongside the
   baseline, copies the inputs, state and any `recovery_override.tf`, then
   initializes with the candidate's provider lockfile and compares the
   copies with the originals. It leaves the baseline and backups in place.
   If preparation fails, stop here. Once the first apply starts in the
   candidate directory, its state is authoritative even if the apply
   fails partway. Never apply or destroy from the old copy again.

   ```bash
   next=$("$ci/prepare-upgrade.sh" "$checkout" "$revision")
   cd "$next"
   ci=$(cd ../../.github/ci && pwd)
   ```

   Update the pinned inputs in the new `terraform.tfvars`. Follow the
   version-specific preflight in the recipe README. Review the plan for
   unintended replacements. During the apply, poll `/api/health` every
   10 seconds and record every response. Expect HTTP 200.
5. Check the migration revisions in the logs and the running images on
   both services. Run the command for your cloud. On Azure, get the
   execution name from `az containerapp job execution list`.

   ```sh
   aws logs tail /ecs/<name>-migrate --since 1h
   az containerapp job logs show --resource-group <name>-rg \
     --name <name>-migrate --execution <execution> --container migrate
   ```
6. Read both original features and the original raster tile, then repeat
   ingestion. A follow-up plan must propose no changes.

   ```bash
   "$ci/ingest-smoke.sh" "$url" "$user" - "$scratch/before.log" <<<"$password"
   "$ci/ingest-smoke.sh" "$url" "$user" - <<<"$password"
   terraform plan -detailed-exitcode
   ```

7. Save the inventory before teardown. If you also rehearse an RDS
   cutover, save a separate inventory as `aws-source.tsv` with the same
   filter **before** changing the database binding. Record the source
   instance ID, who will retire it and when. Once Terraform tracks the
   restored database, a destroy leaves the source running.

   Keep all files private. Only pipe
   the JSON state into the filter, since unfiltered output contains secrets.

   ```bash
   terraform state list > "$scratch/owned.txt"
   terraform show -no-color > "$scratch/owned-detail.txt"
   if [ "$recipe" = aws-ecs-fargate ]; then
     terraform show -json | jq -er -f "$ci/aws-inventory.jq" > "$scratch/aws.tsv"
     grep -q '^aws_ecs_cluster[[:space:]]' "$scratch/aws.tsv"
   fi
   ```

   After an RDS cutover, verify the restored data and services first.
   Confirm the source by its saved resource ID and wait for its owner to
   finish retiring it **before** destroying the stack. The source still
   uses the stack's DB subnet group and security group. If you need to
   keep it for rollback, keep the stack and its state until the owner
   confirms the source is gone.

   Confirm the account and compare the destroy plan to that inventory.
   Run `terraform destroy` from the candidate. If it fails, check live
   state and the remaining plan before retrying. The Azure recipe's
   [teardown notes](azure-container-apps/README.md#teardown) cover polling errors.
8. Run the sweep for the correct cloud with the same account and region.

   ```sh
   "$ci/sweep-aws.sh" <name> <region> "$scratch/aws.tsv"
   "$ci/sweep-azure.sh" <name> <subscription-id>
   ```

   After an RDS cutover, repeat the AWS sweep with
   `"$scratch/aws-source.tsv"` in place of `"$scratch/aws.tsv"`.
   Check both inventories for retained backups and snapshots.

   A `LEFT` line makes the sweep exit 1. AWS requires a matching saved
   identifier in the same account, region and stack. Without an inventory
   it reports candidates as `NOTE` only. Azure scopes the search to the two
   stack groups. Review both kinds against `owned-detail.txt` and current
   ownership before acting. Names can be reused. Leave uncertain matches,
   retained backups, final snapshots and secrets in recovery alone.
9. Keep state until the teardown and ownership checks are complete. Retain
   only the evidence you need under your state retention policy.
10. Record the date, region, versions, health results, data checks and
    teardown in the recipe README's “Validated” section and in the PR.

## Rehearsing a database cutover

Use a disposable stack with synthetic data. Save a successful
[`ingest-smoke.sh`](../.github/ci/ingest-smoke.sh) log and an export before
you start. Record the running image tags and settings before changing
the stack. Close ingress to writers, drain jobs, pause scheduled work
and stop the apps. Record the UTC recovery point and matching object
versions or snapshots. Database backups do not contain the files.

Keep the GeoLens and TiTiler versions, migration revision and Terraform
inputs for each backup in a private record. For same-version recovery,
use a backup from the running release. For a release rollback, pair the
pre-upgrade database and files with the previous versions and settings.

Freeze other Terraform runs. Check the cloud identity, backend, workspace,
stack and database against the live resources. Keep the original database,
keys, state and configuration until the restored stack passes its checks.
Save a private state backup outside the checkout, for example in Bash with
`umask 077` and `terraform state pull > "$scratch/before-cutover.tfstate"`.
Protect plan files the same way.

For a local rehearsal, work on a separate copy of the initialized recipe,
inputs and state. Verify the copies with `cmp` before changing bindings.
As soon as you change a binding, use only the recovery copy for all
further operations, including rollback, inventory and teardown. Otherwise
you could destroy from stale state that still points at the source.

For a shared backend, use its normal locking and state backups. Copying the
directory alone still targets the same remote state.

Follow the [AWS](aws-ecs-fargate/README.md#backups-and-restore) or
[Azure](azure-container-apps/README.md#backups-and-restore) steps.
Once the apps stop, set `geolens_version`, `titiler_version` and
`separate_runtime_role` in the recovery copy to match the backup. Use
`false` for a backup taken with the shared login. Check the planned images,
including the migration image, against the selected backup. Rebinding
triggers migrations on the next apply, so newer recipe defaults could
upgrade the restored database again. If a newer migration touched
the rollback target, isolate it and restore a fresh copy from the
untouched pre-upgrade backup.

`terraform state rm` leaves the original database running. After removing
the old bindings, run only the imports and plans in the recipe's procedure.
If an import fails, keep writers paused. Complete the imports or restore the
original bindings and configuration before proceeding.

Keep the private [override file](https://developer.hashicorp.com/terraform/language/files/override)
with the stack inputs on every subsequent run. An apply without it could
revert the database name or plan a replacement. Keep `prevent_destroy`
until you deliberately retire that database.

Before starting either service, even when switching back to the source,
verify that migration, runtime and tile connections reach the selected
database. Check each pooler's actual backend without printing credentials.
If `extra_env` or `extra_secrets` sets `TILE_DATABASE_URL_OVERRIDE`, it
takes precedence for tiles. Point it at the selected database and verify
the tile login's grants. Preserve any dedicated tile login. Multi-tenant
mode requires one distinct from the runtime login.

With `separate_runtime_role = true`, the recipes support only single-tenant
mode. Leave the tile override unset and confirm that the role reconciler
succeeded on the selected database. Follow the [cache and startup checks](../clouds/README.md#before-starting-workers-after-a-restore).

Before reopening writes, verify the running image tags and database
migration revision against the selected release. Check the new endpoint,
sign-in and `/api/health`. Test both original datasets using the saved log as
the fourth argument to the smoke test. Compare the export, ingest a fresh pair, then
require `terraform plan -detailed-exitcode` to exit 0. If verification fails
before new writes, pause the apps again and reverse the imports and endpoint
change. After new writes, reconcile them and their files before switching back.
In either case, use the pins and settings that match the original database.
An older state file alone cannot undo live changes.

To tear down the rehearsal stack, first confirm that the unused database
has been retired and that the active database is safe to remove.
Remove only the `prevent_destroy` setting from the override, keeping
the database identifier in place. Review
`terraform plan -destroy` against the final inventory before proceeding.
