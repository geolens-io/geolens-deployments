#!/usr/bin/env bash
# Lists what an aws-ecs-fargate stack left behind after `terraform destroy`.
# Read-only.
#
#   AWS_PROFILE=<profile> sweep-aws.sh <name> [region] [inventory.tsv]
#
# LEFT requires an exact match in the pre-destroy inventory (terraform/README.md).
# Without it every candidate is a NOTE. Confirm ownership and retention before
# removing anything, since names can be reused after a destroy.
# Exits 1 on any LEFT; NOTE lines alone exit 0.
#
# The Resource Groups Tagging API keeps listing deleted ECS tasks and services
# for a while, so every check asks the owning service instead.
set -euo pipefail

name=${1:?usage: sweep-aws.sh <name> [region] [inventory.tsv]}
inventory=${3:-}
region=${2:-$(aws configure get region || true)}
[ -n "$region" ] || { echo "no region given and none configured" >&2; exit 2; }
[[ $name =~ ^[A-Za-z0-9-]+$ ]] || { echo "unexpected stack name: $name" >&2; exit 2; }
export AWS_REGION=$region AWS_PAGER=""

left=0
note() { echo "NOTE  $1: $2"; }
owned() { [ -n "$inventory" ] && grep -Fqx -- "$1"$'\t'"$2" "$inventory"; }
candidate() {
  if owned "$1" "$2"; then
    echo "LEFT  $3: $4"
    left=1
  else
    note "$3" "$4"
  fi
}
# Every query is captured before it is read, so a failed call stops the sweep
# instead of reading as nothing left. Rows keep their tab-separated columns;
# a list query gets one item per line.
rows() { aws "$@" --output text | sed '/^None$/d; /^$/d'; }
list() { rows "$@" | tr '\t' '\n'; }
# name_prefix adds a timestamp and hex counter. A matching suffix only
# identifies candidates, including unrelated names such as <name>-db.
generated() { grep -E "^${name}-${1:-}[0-9a-f]+$" || true; }

cluster=""
if [ -n "$inventory" ]; then
  [ -f "$inventory" ] && [ -s "$inventory" ] && [ -r "$inventory" ] || {
    echo "expected a readable, nonempty AWS inventory" >&2; exit 2
  }
  account=$(rows sts get-caller-identity --query Account)
  cluster=$(awk -F '\t' '$1 == "aws_ecs_cluster" {print $2}' "$inventory")
  if [[ ! $account =~ ^[0-9]{12}$ || ! $cluster =~ ^arn:[a-z0-9-]+:ecs: ]] ||
     [ "${cluster#*:ecs:}" != "$region:$account:cluster/$name" ]; then
    echo "inventory does not match this account, region and stack" >&2
    exit 2
  fi
fi

echo "Sweeping stack $name in $region"

status=$(rows ecs describe-clusters --clusters "$name" --query 'clusters[0].status')
if [ "$status" = ACTIVE ] || [ "$status" = PROVISIONING ]; then
  candidate aws_ecs_cluster "$cluster" "ECS cluster" "$name ($status)"
  out=$(rows ecs describe-services --cluster "$name" --services "$name-app" "$name-worker" \
    --query "services[?status!='INACTIVE'].[serviceName,status]")
  while read -r svc st; do [ -z "$svc" ] || candidate aws_ecs_service "$svc" "ECS service" "$svc ($st)"; done <<<"$out"
  out=$(list ecs list-tasks --cluster "$name" --query 'taskArns')
  for task in $out; do note "ECS task" "${task##*/}"; done
fi

for family in app worker migrate; do
  out=$(list ecs list-task-definitions --family-prefix "$name-$family" --status ACTIVE \
    --query 'taskDefinitionArns')
  for td in $out; do
    revision=${td##*/}
    [ "${revision%:*}" != "$name-$family" ] || candidate aws_ecs_task_definition "$td" "ECS task definition (ACTIVE)" "$revision"
  done
done

out=$(rows rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,DbiResourceId]')
while read -r db id; do
  # An imported restore can have a different name but keeps its resource ID.
  if [[ $db =~ ^${name}-[0-9a-f]+$ ]] || owned aws_db_instance "$id"; then
    candidate aws_db_instance "$id" "RDS instance" "$db"
  fi
done <<<"$out"
# Neither a manual snapshot nor a retained backup is a managed stack resource.
out=$(rows rds describe-db-snapshots \
  --query 'DBSnapshots[].[DBSnapshotIdentifier,DBInstanceIdentifier,SnapshotType,DbiResourceId]')
while read -r snap db type id; do
  if [[ $snap =~ ^${name}-final-[0-9]{14}$ || $db =~ ^${name}-[0-9a-f]+$ ]] || owned aws_db_instance "$id"; then
    note "RDS snapshot ($type)" "$snap"
  fi
done <<<"$out"
out=$(rows rds describe-db-instance-automated-backups \
  --query 'DBInstanceAutomatedBackups[].[DBInstanceIdentifier,Status,DbiResourceId]')
while read -r db st id; do
  if [[ $db =~ ^${name}-[0-9a-f]+$ ]] || owned aws_db_instance "$id"; then
    note "RDS automated backup" "$db ($st)"
  fi
done <<<"$out"
out=$(list rds describe-db-subnet-groups --query 'DBSubnetGroups[].DBSubnetGroupName' | generated)
for group in $out; do candidate aws_db_subnet_group "$group" "RDS subnet group" "$group"; done

out=$(list elasticache describe-replication-groups \
  --query "ReplicationGroups[?ReplicationGroupId=='$name-cache'].ReplicationGroupId")
for rg in $out; do candidate aws_elasticache_replication_group "$rg" "ElastiCache replication group" "$rg"; done
out=$(list elasticache describe-cache-clusters \
  --query "CacheClusters[?ReplicationGroupId=='$name-cache'].CacheClusterId")
for cc in $out; do note "ElastiCache cluster" "$cc"; done
out=$(list elasticache describe-serverless-caches \
  --query "ServerlessCaches[?ServerlessCacheName=='$name-cache'].ServerlessCacheName")
for sc in $out; do note "ElastiCache serverless cache" "$sc"; done
out=$(list elasticache describe-cache-subnet-groups \
  --query "CacheSubnetGroups[?CacheSubnetGroupName=='$name-cache'].CacheSubnetGroupName")
for group in $out; do candidate aws_elasticache_subnet_group "$group" "ElastiCache subnet group" "$group"; done

out=$(list s3api list-buckets --query "Buckets[?starts_with(Name, '$name-')].Name" | generated)
# list-buckets is global. Check the region as well as the saved name.
for bucket in $out; do
  where=$(rows s3api get-bucket-location --bucket "$bucket" --query LocationConstraint)
  case ${where:-us-east-1} in EU) where=eu-west-1 ;; esac
  [ "${where:-us-east-1}" != "$region" ] || candidate aws_s3_bucket "$bucket" "S3 bucket" "$bucket"
done

vpcs=$(list ec2 describe-vpcs --filters "Name=tag:Name,Values=$name" --query 'Vpcs[].VpcId')
for vpc in $vpcs; do candidate aws_vpc "$vpc" "VPC" "$vpc"; done
out=$(list ec2 describe-internet-gateways --filters "Name=tag:Name,Values=$name" \
  --query 'InternetGateways[].InternetGatewayId')
for igw in $out; do candidate aws_internet_gateway "$igw" "internet gateway" "$igw"; done
out=$(rows ec2 describe-security-groups \
  --filters "Name=group-name,Values=$name-alb-*,$name-app-*,$name-data-*" \
  --query 'SecurityGroups[].[GroupName,GroupId]')
while read -r sg id; do
  [[ ! $sg =~ ^${name}-(alb|app|data)-[0-9a-f]+$ ]] || candidate aws_security_group "$id" "security group" "$sg ($id)"
done <<<"$out"
out=$(list ec2 describe-addresses --filters "Name=tag:Name,Values=$name" --query 'Addresses[].PublicIp')
for eip in $out; do note "Elastic IP" "$eip"; done
if [ -n "$vpcs" ]; then
  vpc_list=$(paste -sd, - <<<"$vpcs")
  out=$(list ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$vpc_list" \
    --query 'NetworkInterfaces[].NetworkInterfaceId')
  for eni in $out; do note "network interface" "$eni"; done
  out=$(list ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc_list" \
    --query "NatGateways[?State!='deleted'].NatGatewayId")
  for nat in $out; do note "NAT gateway" "$nat"; done
fi

# The load balancer and target group take name_prefix = the first six
# characters of the stack name. Require both the VPC ID and the resource
# name in the inventory, since a VPC Name tag need not be unique.
prefix=${name:0:6}
elb() {
  local kind=$1 want=$2 rows_=$3 resource=$4 item vpc type exists
  while read -r item vpc type; do
    [[ $item =~ ^${prefix}[0-9a-f]+$ && $type == "$want" ]] || continue
    if owned aws_vpc "$vpc"; then
      candidate "$resource" "$item" "$kind" "$item (VPC $vpc)"
      continue
    fi
    if grep -Fxq -- "$vpc" <<<"$vpcs"; then
      note "$kind" "$item (unconfirmed VPC $vpc)"
      continue
    fi
    exists=$(list ec2 describe-vpcs --filters "Name=vpc-id,Values=$vpc" --query 'Vpcs[].VpcId')
    [ -n "$exists" ] || note "$kind" "$item shares the name prefix and its VPC $vpc is gone"
  done <<<"$rows_"
}
out=$(rows elbv2 describe-load-balancers \
  --query "LoadBalancers[?starts_with(LoadBalancerName, '$prefix')].[LoadBalancerName,VpcId,Type]")
elb "load balancer" application "$out" aws_lb
out=$(rows elbv2 describe-target-groups \
  --query "TargetGroups[?starts_with(TargetGroupName, '$prefix')].[TargetGroupName,VpcId,TargetType]")
elb "target group" ip "$out" aws_lb_target_group

out=$(list logs describe-log-groups --log-group-name-prefix "/ecs/$name-" --query 'logGroups[].logGroupName')
for group in $out; do
  case $group in "/ecs/$name-app" | "/ecs/$name-worker" | "/ecs/$name-migrate") candidate aws_cloudwatch_log_group "$group" "log group" "$group" ;; esac
done

out=$(aws secretsmanager list-secrets --include-planned-deletion --filters "Key=name,Values=$name/" \
  --query 'SecretList[].[Name,DeletedDate]' --output text)
while read -r secret deleted; do
  [[ $secret =~ ^${name}/(app|runtime)-[0-9a-f]+$ ]] || continue
  if [ "$deleted" = None ]; then
    candidate aws_secretsmanager_secret "$secret" "secret" "$secret"
  else
    note "secret" "$secret is pending deletion since $deleted"
  fi
done <<<"$out"

# IAM is global: a stack with the same name in another region creates roles
# of the same form.
out=$(rows iam list-roles \
  --query "Roles[?starts_with(RoleName, '$name-exec-') || starts_with(RoleName, '$name-task-')].[RoleName,CreateDate]")
while read -r role created; do
  [[ $role =~ ^${name}-(exec|task)-[0-9a-f]+$ ]] || continue
  note "IAM role" "$role, created $created; IAM is global, so confirm it was this stack's"
done <<<"$out"

[ "$left" = 1 ] || echo "No confirmed leftovers for $name in $region. Review any notes above."
exit "$left"
