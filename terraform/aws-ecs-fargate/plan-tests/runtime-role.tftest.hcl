mock_provider "aws" {
  override_during = plan
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_lb" {
    defaults = { dns_name = "maps.example.org", arn = "arn:aws:elasticloadbalancing:us-east-1:111111111111:loadbalancer/app/geolens/abcdef0123456789" }
  }
  mock_resource "aws_db_instance" {
    defaults = { address = "postgres.example.org" }
  }
  mock_resource "aws_elasticache_replication_group" {
    defaults = { primary_endpoint_address = "cache.example.org" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { id = "storage.example.org" }
  }
  mock_resource "aws_secretsmanager_secret_version" {
    defaults = { version_id = "00000000-0000-0000-0000-000000000000" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
}
mock_provider "random" {
  override_during = plan
  mock_resource "random_password" {}
  mock_resource "random_bytes" {}
}

override_resource {
  target          = random_password.db
  override_during = plan
  values          = { result = "synthetic-migration-password-for-tests" }
}

override_resource {
  target          = random_password.runtime
  override_during = plan
  values          = { result = "synthetic-runtime-password-for-tests" }
}

override_resource {
  target          = aws_secretsmanager_secret.app
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens/app-00aa-AbCdEf" }
}
override_resource {
  target          = aws_secretsmanager_secret.runtime
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-1:111111111111:secret:geolens/runtime-00bb-AbCdEf" }
}

override_resource {
  target          = aws_iam_role.execution
  override_during = plan
  values          = { arn = "arn:aws:iam::111111111111:role/migration" }
}
override_resource {
  target          = aws_iam_role.runtime_execution
  override_during = plan
  values          = { arn = "arn:aws:iam::111111111111:role/runtime" }
}

override_resource {
  target          = aws_secretsmanager_secret_version.runtime
  override_during = plan
  values          = { version_id = "11111111-1111-1111-1111-111111111111" }
}

run "shared_login" {
  command = plan
  assert {
    condition     = one([for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : startswith(c.command[2], "exec ") if c.name == "worker"])
    error_message = "The worker shell must hand stop signals to the running process."
  }

  assert {
    condition = (
      length(aws_secretsmanager_secret.runtime) == 0 &&
      length(aws_iam_role.runtime_execution) == 0 &&
      !contains([for c in jsondecode(aws_ecs_task_definition.migrate.container_definitions) : c.name], "bootstrap") &&
      startswith(jsondecode(aws_secretsmanager_secret_version.app.secret_string).DATABASE_URL_OVERRIDE, "postgresql+asyncpg://geolens:")
    )
    error_message = "The default must preserve the shared login without a second secret, execution role or bootstrap container."
  }
}

run "separate_logins" {
  command = plan
  variables {
    separate_runtime_role = true
  }

  assert {
    condition = (
      jsondecode(aws_secretsmanager_secret_version.app.secret_string).DATABASE_URL_OVERRIDE == "postgresql+asyncpg://geolens:${random_password.db.result}@${aws_db_instance.this.address}:5432/geolens" &&
      jsondecode(aws_secretsmanager_secret_version.app.secret_string).PGPASSWORD == random_password.db.result &&
      jsondecode(aws_secretsmanager_secret_version.runtime[0].secret_string).DATABASE_URL_OVERRIDE == "postgresql+asyncpg://geolens_app:${random_password.runtime[0].result}@${aws_db_instance.this.address}:5432/geolens" &&
      jsondecode(aws_secretsmanager_secret_version.runtime[0].secret_string).POSTGRES_PASSWORD == random_password.runtime[0].result &&
      !contains(keys(jsondecode(aws_secretsmanager_secret_version.runtime[0].secret_string)), "PGPASSWORD")
    )
    error_message = "The runtime secret must contain only its own database login and matching password."
  }

  assert {
    condition = alltrue([for task in [aws_ecs_task_definition.app, aws_ecs_task_definition.worker] : (
      task.execution_role_arn == aws_iam_role.runtime_execution[0].arn &&
      one([for c in jsondecode(task.container_definitions) : (
        { for e in c.environment : e.name => e.value }.GEOLENS_RUNTIME_DB_ROLE == "geolens_app" &&
        { for e in c.environment : e.name => e.value }.POSTGRES_USER == "geolens_app" &&
        { for e in c.environment : e.name => e.value }.GEOLENS_API_RUN_MIGRATIONS == "false" &&
        !contains([for e in c.environment : e.name], "POSTGRES_PASSWORD") &&
        alltrue([for k in ["POSTGRES_PASSWORD", "DATABASE_URL_OVERRIDE"] :
          { for s in c.secrets : s.name => s.valueFrom }[k] == "${aws_secretsmanager_secret.runtime[0].arn}:${k}::${aws_secretsmanager_secret_version.runtime[0].version_id}"
        ])
      ) if contains(["api", "worker"], c.name)]) &&
      alltrue(flatten([for c in jsondecode(task.container_definitions) : [for s in try(c.secrets, []) : !startswith(s.valueFrom, aws_secretsmanager_secret.app.arn)]]))
    )])
    error_message = "Both runtime tasks must use the restricted login and pinned secret with startup migrations disabled."
  }

  assert {
    condition = (
      aws_ecs_task_definition.migrate.execution_role_arn == aws_iam_role.execution.arn &&
      aws_iam_role.execution.arn != aws_iam_role.runtime_execution[0].arn &&
      toset(jsondecode(aws_iam_role_policy.execution_secrets.policy).Statement[0].Resource) == toset([aws_secretsmanager_secret.app.arn, aws_secretsmanager_secret.runtime[0].arn]) &&
      toset(jsondecode(aws_iam_role_policy.runtime_execution_secrets[0].policy).Statement[0].Resource) == toset([aws_secretsmanager_secret.runtime[0].arn])
    )
    error_message = "Only migration may use the execution role that can read the original secret."
  }

  assert {
    condition = (
      one([for c in jsondecode(aws_ecs_task_definition.migrate.container_definitions) : (
        !c.essential && c.image == "ghcr.io/geolens-io/geolens-backup:${var.geolens_version}" &&
        c.command[0] == "/scripts/init-db.sh" &&
        { for e in c.environment : e.name => e.value }.POSTGRES_HOST == aws_db_instance.this.address &&
        { for e in c.environment : e.name => e.value }.PGSSLMODE == "require" &&
        { for e in c.environment : e.name => e.value }.GEOLENS_RUNTIME_DB_ROLE == "geolens_app" &&
        { for s in c.secrets : s.name => s.valueFrom }.PGPASSWORD == "${aws_secretsmanager_secret.app.arn}:PGPASSWORD::${aws_secretsmanager_secret_version.app.version_id}" &&
        { for s in c.secrets : s.name => s.valueFrom }.GEOLENS_RUNTIME_DB_PASSWORD == "${aws_secretsmanager_secret.runtime[0].arn}:POSTGRES_PASSWORD::${aws_secretsmanager_secret_version.runtime[0].version_id}"
      ) if c.name == "bootstrap"]) &&
      one([for c in jsondecode(aws_ecs_task_definition.migrate.container_definitions) : (
        anytrue([for d in c.dependsOn : d.containerName == "bootstrap" && d.condition == "SUCCESS"]) &&
        { for e in c.environment : e.name => e.value }.GEOLENS_MIGRATION_DB_ROLE == "geolens" &&
        { for s in c.secrets : s.name => s.valueFrom }.DATABASE_URL_OVERRIDE == "${aws_secretsmanager_secret.app.arn}:DATABASE_URL_OVERRIDE::${aws_secretsmanager_secret_version.app.version_id}"
      ) if c.name == "migrate"])
    )
    error_message = "The version-matched bootstrap must succeed before Alembic uses the migration login."
  }
}
