#!/usr/bin/env bash
# Runs sweep-aws.sh and sweep-azure.sh against stub aws and az commands, so
# CI checks how they classify and fail without a cloud account. Each stub
# prints a canned reply for "<service> <operation>", already shaped as the
# script's --query would leave it; this tests the scripts' own logic, not the
# JMESPath.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A reply file is <service>__<operation>, or <service>__<operation>__<token>
# when it applies only to calls whose arguments contain <token>. Encode /
# as %2F in filenames. A .fail suffix makes the call fail the way the CLI does.
mkdir "$work/bin"
cat > "$work/bin/stub" <<'EOF'
#!/usr/bin/env bash
key="$1__$2"
args=" $* "
for file in "$REPLIES/$key"__*; do
  [ -e "$file" ] || continue
  token=${file##*__}
  token=${token%.fail}
  token=${token//%2F//}
  [[ $args == *"$token"* ]] || continue
  [[ $file != *.fail ]] || { echo "stub: $key failed" >&2; exit 255; }
  cat "$file"
  exit 0
done
[ ! -e "$REPLIES/$key.fail" ] || { echo "stub: $key failed" >&2; exit 255; }
[ ! -e "$REPLIES/$key" ] || cat "$REPLIES/$key"
EOF
chmod +x "$work/bin/stub"
ln -s stub "$work/bin/aws"
ln -s stub "$work/bin/az"

failures=0
# run <case> <want-exit> <script> <args...>; replies come from $work/<case>.
run() {
  local case=$1 want=$2 script=$3 code=0
  shift 3
  REPLIES="$work/$case" PATH="$work/bin:$PATH" bash "$here/$script" "$@" > "$work/$case.out" 2>&1 || code=$?
  if [ "$code" != "$want" ]; then
    printf 'FAIL: %s exited %s, want %s:\n' "$case" "$code" "$want"
    cat "$work/$case.out"
    failures=1
    return 1
  fi
}
has() {
  grep -qF -- "$2" "$work/$1.out" || { printf 'FAIL: %s lacks "%s":\n' "$1" "$2"; cat "$work/$1.out"; failures=1; return 1; }
}
lacks() {
  ! grep -qF -- "$2" "$work/$1.out" || { printf 'FAIL: %s has "%s":\n' "$1" "$2"; cat "$work/$1.out"; failures=1; return 1; }
}
pass() { printf 'PASS: %s\n' "$1"; }
reply() { mkdir -p "$work/$1"; printf '%b' "$3" > "$work/$1/$2"; }

reply aws-notes iam__list-roles 'glv1-exec-2026101809000012340000000a\t2026-10-18T09:00:00Z\nglv1-exec-extra\t2026-01-01T00:00:00Z\n'
reply aws-notes elbv2__describe-target-groups 'glv120261018090000123400000001\tvpc-0gone\tip\nglv120261018090000123400000002\tNone\tlambda\n'
run aws-notes 0 sweep-aws.sh glv1 us-east-1 &&
  has aws-notes 'NOTE  IAM role: glv1-exec-2026101809000012340000000a, created 2026-10-18T09:00:00Z' &&
  has aws-notes 'NOTE  target group: glv120261018090000123400000001 shares the name prefix and its VPC vpc-0gone is gone' &&
  lacks aws-notes 'glv1-exec-extra' && lacks aws-notes 'lambda' && lacks aws-notes 'LEFT' &&
  pass "AWS: a global IAM role and a target group without its VPC are notes, not leftovers"

jq -er -f "$here/aws-inventory.jq" > "$work/inventory" <<'EOF'
{"values":{"root_module":{"resources":[
  {"mode":"managed","type":"aws_ecs_cluster","values":{"arn":"arn:aws:ecs:us-east-1:111111111111:cluster/glv1"}},
  {"mode":"managed","type":"aws_vpc","values":{"id":"vpc-0stack"}},
  {"mode":"managed","type":"aws_lb_target_group","values":{"name":"glv120261018090000123400000001"}},
  {"mode":"managed","type":"aws_db_instance","values":{"resource_id":"db-REAL","password":"must-not-be-exported"}},
  {"mode":"managed","type":"aws_s3_bucket","values":{"bucket":"glv1-2026101809000012340000000a"}},
  {"mode":"managed","type":"aws_secretsmanager_secret","values":{"name":"glv1/app-00aa"}},
  {"mode":"managed","type":"aws_secretsmanager_secret","values":{"name":"glv1/runtime-00bb"}},
  {"mode":"managed","type":"aws_secretsmanager_secret","values":{"name":"glv1/runtime-00cc"}},
  {"mode":"data","type":"aws_vpc","values":{"id":"vpc-other"}},
  {"mode":"managed","type":"random_password","values":{"result":"must-not-be-exported"}}
]}}}
EOF
if grep -q 'must-not-be-exported' "$work/inventory"; then exit 1; fi
reply aws-left sts__get-caller-identity '111111111111\n'
reply aws-left ecs__describe-clusters 'ACTIVE\n'
reply aws-left ec2__describe-vpcs__Name=tag:Name 'vpc-0stack\n'
reply aws-left elbv2__describe-target-groups 'glv120261018090000123400000001\tvpc-0stack\tip\n'
reply aws-left rds__describe-db-instances 'glv1-2026101809000012340000000a\tdb-REAL\n'
reply aws-left s3api__list-buckets 'glv1-2026101809000012340000000a\n'
run aws-left 1 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  has aws-left 'LEFT  ECS cluster: glv1 (ACTIVE)' &&
  has aws-left 'LEFT  VPC: vpc-0stack' &&
  has aws-left 'LEFT  target group: glv120261018090000123400000001' &&
  has aws-left 'LEFT  RDS instance: glv1-2026101809000012340000000a' &&
  has aws-left 'LEFT  S3 bucket: glv1-2026101809000012340000000a' &&
  lacks aws-left 'No confirmed leftovers' &&
  pass "AWS: exact leftovers are LEFT and exit 1"

reply aws-secrets sts__get-caller-identity '111111111111\n'
# The trailing space keeps the narrower glv1/app- filter from matching.
reply aws-secrets 'secretsmanager__list-secrets__Key=name,Values=glv1%2F ' 'glv1/app-00aa\tNone\nglv1/runtime-00bb\tNone\nglv1/runtime-00cc\t2026-10-18\nglv1/runtime-00dd\tNone\nglv1/runtime-copy\tNone\nglv10/runtime-00ff\tNone\n'
run aws-secrets 1 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  has aws-secrets 'LEFT  secret: glv1/app-00aa' &&
  has aws-secrets 'LEFT  secret: glv1/runtime-00bb' &&
  has aws-secrets 'NOTE  secret: glv1/runtime-00cc is pending deletion' &&
  has aws-secrets 'NOTE  secret: glv1/runtime-00dd' &&
  lacks aws-secrets 'LEFT  secret: glv1/runtime-00cc' &&
  lacks aws-secrets 'LEFT  secret: glv1/runtime-00dd' &&
  lacks aws-secrets 'runtime-copy' && lacks aws-secrets 'glv10/' &&
  pass "AWS: only active, inventoried app and runtime secrets count as leftovers"

reply aws-recovered sts__get-caller-identity '111111111111\n'
reply aws-recovered rds__describe-db-instances 'restored-postgres\tdb-REAL\nother-postgres\tdb-OTHER\n'
run aws-recovered 1 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  has aws-recovered 'LEFT  RDS instance: restored-postgres' &&
  lacks aws-recovered 'other-postgres' &&
  pass "AWS: the imported database is tracked by resource ID after a restore"

reply aws-backups sts__get-caller-identity '111111111111\n'
reply aws-backups rds__describe-db-snapshots__DbiResourceId 'restore-copy\trestored-postgres\tmanual\tdb-REAL\nother-copy\tother-postgres\tmanual\tdb-OTHER\n'
reply aws-backups rds__describe-db-instance-automated-backups__DbiResourceId 'restored-postgres\tretained\tdb-REAL\nother-postgres\tretained\tdb-OTHER\n'
run aws-backups 0 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  has aws-backups 'NOTE  RDS snapshot (manual): restore-copy' &&
  has aws-backups 'NOTE  RDS automated backup: restored-postgres (retained)' &&
  lacks aws-backups 'other-copy' && lacks aws-backups 'other-postgres' && lacks aws-backups 'LEFT' &&
  pass "AWS: backups of a deleted restored instance are notes by resource ID"

reply aws-lookalikes sts__get-caller-identity '111111111111\n'
reply aws-lookalikes rds__describe-db-instances 'glv1-db\tdb-OTHER\nglv1-2026\tdb-ANOTHER\nglv1-2026101809000012340000000a\tdb-REPLACEMENT\n'
reply aws-lookalikes rds__describe-db-snapshots 'keep-backup\tglv1-db\tmanual\tdb-OTHER\nglv1-final-20261018090000\tglv1-2026101809000012340000000a\tmanual\tdb-REPLACEMENT\n'
reply aws-lookalikes rds__describe-db-instance-automated-backups 'glv1-abc\tretained\tdb-OTHER\n'
reply aws-lookalikes s3api__list-buckets 'glv1-deadbeef\n'
reply aws-lookalikes ec2__describe-vpcs__Name=tag:Name 'vpc-other\tvpc-another\n'
reply aws-lookalikes ec2__describe-network-interfaces 'eni-other\teni-another\n'
reply aws-lookalikes elbv2__describe-target-groups 'glv120261018090000123400000001\tvpc-other\tip\n'
run aws-lookalikes 0 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  has aws-lookalikes 'NOTE  RDS instance: glv1-db' &&
  has aws-lookalikes 'NOTE  RDS instance: glv1-2026101809000012340000000a' &&
  has aws-lookalikes 'NOTE  RDS snapshot (manual): keep-backup' &&
  has aws-lookalikes 'NOTE  RDS snapshot (manual): glv1-final' &&
  has aws-lookalikes 'NOTE  RDS automated backup: glv1-abc' &&
  has aws-lookalikes 'NOTE  S3 bucket: glv1-deadbeef' &&
  has aws-lookalikes 'NOTE  VPC: vpc-other' &&
  has aws-lookalikes 'NOTE  VPC: vpc-another' &&
  has aws-lookalikes 'NOTE  target group: glv120261018090000123400000001' &&
  lacks aws-lookalikes 'LEFT' &&
  pass "AWS: lookalikes, reused names and retained backups are never confirmed by a prefix or VPC tag"

reply aws-unverified ecs__describe-clusters 'ACTIVE\n'
run aws-unverified 0 sweep-aws.sh glv1 us-east-1 &&
  has aws-unverified 'NOTE  ECS cluster: glv1' && lacks aws-unverified 'LEFT' &&
  pass "AWS: a sweep without inventory reports candidates only"
reply aws-wrong-account sts__get-caller-identity '222222222222\n'
run aws-wrong-account 2 sweep-aws.sh glv1 us-east-1 "$work/inventory" &&
  lacks aws-wrong-account 'LEFT' && lacks aws-wrong-account 'No confirmed leftovers' &&
  pass "AWS: inventory from a different account stops the sweep"
reply aws-wrong-region sts__get-caller-identity '111111111111\n'
run aws-wrong-region 2 sweep-aws.sh glv1 us-west-2 "$work/inventory" &&
  has aws-wrong-region 'inventory does not match' && lacks aws-wrong-region 'Sweeping stack' &&
  pass "AWS: a different region stops the sweep before listing resources"
reply aws-wrong-name sts__get-caller-identity '111111111111\n'
run aws-wrong-name 2 sweep-aws.sh glv2 us-east-1 "$work/inventory" &&
  has aws-wrong-name 'inventory does not match' && lacks aws-wrong-name 'Sweeping stack' &&
  pass "AWS: inventory for another stack stops the sweep before listing resources"

reply aws-fail iam__list-roles.fail ''
run aws-fail 255 sweep-aws.sh glv1 us-east-1 &&
  lacks aws-fail 'No confirmed leftovers' &&
  pass "AWS: a failed call stops the sweep"

reply az-other group__exists 'false\n'
reply az-other monitor__log-analytics '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/other-rg/providers/Microsoft.OperationalInsights/workspaces/glv1-logs\n'
run az-other 0 sweep-azure.sh glv1 00000000-0000-0000-0000-000000000000 &&
  has az-other 'Nothing left for glv1' &&
  pass "Azure: a deleted workspace of the same name in another group is ignored"

reply az-left group__exists__glv1-rg-infra 'false\n'
reply az-left group__exists 'true\n'
reply az-left resource__list 'Microsoft.App/containerApps\tglv1-app\n'
reply az-left monitor__log-analytics '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/GLV1-RG/providers/Microsoft.OperationalInsights/workspaces/glv1-logs\n'
run az-left 1 sweep-azure.sh glv1 00000000-0000-0000-0000-000000000000 &&
  has az-left 'LEFT  resource group: glv1-rg' &&
  has az-left 'LEFT  Microsoft.App/containerApps: glv1-app (resource group glv1-rg)' &&
  has az-left 'LEFT  soft-deleted Log Analytics workspace: /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/GLV1-RG/' &&
  lacks az-left 'glv1-rg-infra' &&
  pass "Azure: the stack's groups, their resources and its deleted workspace are LEFT"

reply az-fail group__exists 'false\n'
reply az-fail monitor__log-analytics.fail ''
run az-fail 255 sweep-azure.sh glv1 00000000-0000-0000-0000-000000000000 &&
  lacks az-fail 'Nothing left' &&
  pass "Azure: a failed call stops the sweep"

exit "$failures"
