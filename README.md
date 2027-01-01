# GeoLens Deployments

Kubernetes and cloud deployment packaging for
[GeoLens](https://github.com/geolens-io/geolens).

[![chart-ci](https://github.com/geolens-io/geolens-deployments/actions/workflows/ci.yml/badge.svg)](https://github.com/geolens-io/geolens-deployments/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

GeoLens installs on a single host with Docker Compose, and that is the path the
[quickstart](https://docs.getgeolens.com/guides/quickstart/install/) documents.
This repo covers everything past that: a Helm chart for Kubernetes, Terraform
recipes, and the per-cloud guidance for provisioning the managed database,
bucket and cache those deployments sit on. All of it runs the same Apache-2.0
GeoLens images the compose stack runs.

Everything here is community maintained and support is best effort. CI installs
every change into a throwaway [kind](https://kind.sigs.k8s.io/) cluster under
the restricted Pod Security standard and the chart's NetworkPolicies, ingests a
vector and a raster dataset through the frontend edge, then upgrades the
release. Each
Terraform recipe was applied to a real account and torn down again. Nobody
keeps a long-lived production cluster running from this repo, so that CI run is
what backs the chart. Issues and pull requests are welcome.

## What's here

| Path | What it is |
| --- | --- |
| [`helm/geolens`](helm/geolens/) | Helm chart for Kubernetes: API, worker, frontend edge, Titiler, and an Alembic migration hook Job. Values, required secrets, storage, database, and upgrade notes are in the [chart README](helm/geolens/README.md). |
| [`examples/`](examples/) | Values files to adapt. [`values-aws.yaml`](examples/values-aws.yaml) is an EKS install with S3 and RDS PostgreSQL, validated on a real cluster. |
| [`terraform/aws-ecs-fargate`](terraform/aws-ecs-fargate/) | Terraform recipe: ECS Fargate, RDS PostgreSQL, S3, ElastiCache Valkey, and an ALB. Validated against a real AWS account, then torn down. See its own README. |
| [`terraform/azure-container-apps`](terraform/azure-container-apps/) | Terraform recipe: Container Apps, PostgreSQL Flexible Server, Blob Storage with an Azure Files staging share, and optional Azure Managed Redis. Validated against a real Azure subscription, then torn down. Google Cloud and DigitalOcean recipes are planned; [`terraform/README.md`](terraform/README.md) has the notes. |
| [`clouds/`](clouds/) | Provisioning the managed database, bucket and cache on [AWS](clouds/aws.md), [Azure](clouds/azure.md), [Google Cloud](clouds/google-cloud.md) and [DigitalOcean](clouds/digitalocean.md), with the environment variables each one needs. Each page sits beside the recipe for the same cloud. |

The docs site's
[cloud deployment guide](https://docs.getgeolens.com/guides/quickstart/cloud-deployment/)
is the companion piece and holds what is true on every cloud: the environment
contract, the database bootstrap, when migrations run, and the health and
metrics endpoints. Read it first, then pick a cloud in [`clouds/`](clouds/).

## Install

To move an existing 1.37 chart release to 1.38,
[stop its workers first](helm/geolens/README.md#from-137-to-138). The
migration hook runs before Helm replaces them. Keep the Terraform recipes
pinned to 1.37. They cannot yet
[upgrade to 1.38](clouds/README.md#before-a-138-upgrade) safely.

The chart is published to a hosted Helm repository:

```bash
helm repo add geolens https://geolens-io.github.io/geolens-deployments
helm upgrade --install geolens geolens/geolens [--set ...]
```

The same package is also published as OCI:

```bash
helm upgrade --install geolens oci://ghcr.io/geolens-io/charts/geolens [--set ...]
```

OCI releases from 0.4.38 on are signed with a keyless cosign signature tied to
this repository's release workflow. Check one before installing:

```bash
cosign verify ghcr.io/geolens-io/charts/geolens:<version> \
  --certificate-identity https://github.com/geolens-io/geolens-deployments/.github/workflows/release-charts.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Or install from a checkout of this repo by replacing `geolens/geolens` with the
path `helm/geolens`.

The backend refuses to boot without admin credentials, a JWT secret, and a
database URL, so none of those commands work bare. The
[chart README](helm/geolens/README.md) has the required values, the
`existingSecret` key table, and the rest of the reference.

## Versioning and releases

`appVersion` and the three `ghcr.io/geolens-io/*` image tags in `values.yaml`
move to each GeoLens release with a chart version bump. Each Terraform recipe's
`geolens_version` default moves later, in its own pull request, after that
recipe has been upgraded to the release on a real account. The `version-drift`
workflow runs weekly and fails while any of them differs from the latest GeoLens
release.

Chart releases are cut by landing a `Chart.yaml` `version` bump on `main`. Once
`chart-ci` passes on a push to `main`, `release-charts` packages the commit CI
tested, attaches it to a GitHub Release, updates the `gh-pages` index, and
pushes the same package to GHCR, where it signs it with cosign. A red `main`
publishes nothing. Both legs skip a version that is already published, so a
rerun or a merge without a version bump publishes nothing either. Every run
does check that the current version in GHCR is signed, and signs it if an
earlier run stopped short, as long as its files match the commit.

Workflow actions are pinned to commit SHAs, and Dependabot proposes updates
after a week's cooldown.

## Support

| Need | Where |
| --- | --- |
| Chart or Terraform bugs and questions | [Issues in this repo](https://github.com/geolens-io/geolens-deployments/issues) |
| GeoLens itself: usage, setup, ideas | [GitHub Discussions](https://github.com/geolens-io/geolens/discussions), and [SUPPORT.md](https://github.com/geolens-io/geolens/blob/main/SUPPORT.md) for how requests are routed |
| Security vulnerabilities | Email security@getgeolens.com rather than opening a public issue. The core [security policy](https://github.com/geolens-io/geolens/blob/main/.github/SECURITY.md) describes the process and scopes deployment packaging to this repo |

Product documentation lives at [docs.getgeolens.com](https://docs.getgeolens.com).

## Scope

These artifacts deploy the Apache-2.0 GeoLens that
[`geolens-io/geolens`](https://github.com/geolens-io/geolens) ships, and nothing
else. Enterprise add-ons are separate work: they ship in a separately licensed
image, and their deployment artifacts are maintained privately, so they are out
of scope here. The open-core boundary is documented in
[EDITIONS.md](https://github.com/geolens-io/geolens/blob/main/EDITIONS.md).

The chart also does not install PostgreSQL, object storage, or the cache. Those
stay operator-owned services.

## License

Apache-2.0, the same license as GeoLens. See [LICENSE](LICENSE).

The GeoLens name, logo, and brand assets are not covered by that license. See
[TRADEMARKS.md](https://github.com/geolens-io/geolens/blob/main/TRADEMARKS.md).
