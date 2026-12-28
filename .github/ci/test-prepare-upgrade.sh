#!/usr/bin/env bash
# No state from an actual account enters this test.
set -euo pipefail
unset TF_DATA_DIR TF_WORKSPACE INIT_EXIT

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
checkout=$(git -C "$here" rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/aws-ecs-fargate"
cd "$work/aws-ecs-fargate"
printf 'original state\n' > terraform.tfstate
printf 'original inputs\n' > terraform.tfvars
printf 'recovered database\n' > recovery_override.tf
touch old-only.tf
cat > "$work/bin/terraform" <<'EOF'
#!/usr/bin/env bash
case "$2" in
  init) exit "${INIT_EXIT:-0}" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$work/bin/terraform"
export PATH="$work/bin:$PATH"

prepare() { bash "$here/prepare-upgrade.sh" "$checkout" "$1"; }
fails() {
  local output
  if output=$(prepare "$1" 2>"$work/expected-error") || [ -n "$output" ]; then
    echo "a failed preparation offered a directory to apply from" >&2
    exit 1
  fi
  grep -qx 'original state' terraform.tfstate
  grep -qx 'original inputs' terraform.tfvars
  grep -qx 'recovered database' recovery_override.tf
}

fails does-not-exist
INIT_EXIT=1 fails HEAD
TF_WORKSPACE=production fails HEAD
TF_DATA_DIR="$work/shared" fails HEAD
for pending in .terraform.tfstate.lock.info recovery_import.tf worker_hold_override.tf; do
  touch "$pending"
  fails HEAD
  rm "$pending"
done
cat > "$work/bin/tar" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
exit 1
EOF
chmod +x "$work/bin/tar"
fails HEAD
rm "$work/bin/tar"
cat > "$work/bin/cp" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$work/bin/cp"
fails HEAD
rm "$work/bin/cp"

candidate=$(prepare HEAD)
test -f "$candidate/../../.github/ci/ingest-smoke.sh"
test -f "$candidate/.terraform.lock.hcl"
test ! -e "$candidate/old-only.tf"
cmp terraform.tfstate "$candidate/terraform.tfstate"
cmp terraform.tfvars "$candidate/terraform.tfvars"
cmp recovery_override.tf "$candidate/recovery_override.tf"
printf 'updated state\n' > "$candidate/terraform.tfstate"
grep -qx 'original state' terraform.tfstate
rm recovery_override.tf
fresh=$(prepare HEAD)
test ! -e "$fresh/recovery_override.tf"
echo 'PASS: only a fully initialized copy is returned and the baseline survives every failure'
