# Only these identifiers leave terraform show. Other resource values include
# database credentials, task definitions and generated passwords.
.values.root_module.resources[]
| select(.mode == "managed")
| .type as $type
| .values
| if $type == "aws_ecs_cluster" or $type == "aws_ecs_task_definition" then .arn
  elif $type == "aws_db_instance" then .resource_id
  elif $type == "aws_s3_bucket" then .bucket
  elif $type == "aws_elasticache_replication_group" then .replication_group_id
  elif $type == "aws_vpc" or $type == "aws_internet_gateway" or $type == "aws_security_group" then .id
  elif $type == "aws_ecs_service" or $type == "aws_db_subnet_group" or
       $type == "aws_elasticache_subnet_group" or $type == "aws_lb" or
       $type == "aws_lb_target_group" or $type == "aws_cloudwatch_log_group" or
       $type == "aws_secretsmanager_secret" then .name
  else empty end
| if type != "string" or length == 0 then error("missing identifier for " + $type) else . end
| [$type, .] | @tsv
