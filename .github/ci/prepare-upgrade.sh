#!/usr/bin/env bash
# Run inside the disposable baseline recipe with local state, while no other
# operation is running. Only stdout from a successful run names the new root.
set -euo pipefail
umask 077

checkout=${1:?usage: prepare-upgrade.sh <checkout> <revision>}
revision=$(git -C "$checkout" rev-parse --verify --end-of-options "${2:?missing revision}^{commit}")
recipe=${PWD##*/}
case "$recipe" in
  aws-ecs-fargate|azure-container-apps) ;;
  *) echo "run from a scratch recipe directory" >&2; exit 1 ;;
esac
if [ -n "${TF_DATA_DIR:-}" ]; then
  echo "the candidate needs its own .terraform directory, unset TF_DATA_DIR for this local rehearsal" >&2
  exit 1
fi
if [ -e recovery_import.tf ] || [ -e worker_hold_override.tf ]; then
  echo "finish the database cutover before preparing another upgrade" >&2
  exit 1
fi
if [ ! -s terraform.tfstate ] || [ ! -f terraform.tfvars ] || [ -e .terraform.tfstate.lock.info ] ||
   [ "${TF_WORKSPACE:-default}" != default ] || { [ -e .terraform/environment ] && [ "$(cat .terraform/environment)" != default ]; }; then
  echo "expected an idle default workspace with local terraform.tfstate and terraform.tfvars" >&2
  exit 1
fi

dest=$(mktemp -d "$PWD/../upgrade.XXXXXXXX")
git -C "$checkout" archive "$revision" "terraform/$recipe" .github/ci | tar -x -C "$dest"
next="$dest/terraform/$recipe"
files=(terraform.tfvars terraform.tfstate)
if [ -e recovery_override.tf ]; then files+=(recovery_override.tf); fi
cp "${files[@]}" "$next/"
terraform -chdir="$next" init -input=false -lockfile=readonly >&2
for file in "${files[@]}"; do cmp "$file" "$next/$file" >&2; done
cd "$next"
pwd -P
