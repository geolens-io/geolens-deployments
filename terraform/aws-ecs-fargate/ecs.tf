locals {
  api_image      = "ghcr.io/geolens-io/geolens-api:${var.geolens_version}"
  frontend_image = "ghcr.io/geolens-io/geolens-frontend:${var.geolens_version}"
  titiler_image  = "ghcr.io/developmentseed/titiler:${var.titiler_version}"

  # Shared by api, worker and the migrate task. Maps rather than lists so a
  # later merge can override a name instead of emitting it twice; ECS does not
  # define which duplicate wins. For the same reason each container drops a
  # plain entry that extra_secrets supplies as a secret.
  backend_env = merge({
    ENVIRONMENT        = "production"
    LOG_JSON           = "true"
    PUBLIC_APP_URL     = local.public_app_url
    PUBLIC_API_URL     = "${local.public_app_url}/api"
    UPLOAD_MAX_SIZE_MB = tostring(var.upload_max_size_mb)
    STORAGE_PROVIDER   = "s3"
    S3_BUCKET          = aws_s3_bucket.this.id
    S3_REGION          = var.region
    # No S3 keys: the images detect the task role through the container
    # credential endpoint. A static key would win over the role if one leaked in.
    DATABASE_SSL_MODE = "require"
    # Not read by the app. Changing it changes every task definition, which is
    # the redeploy that makes a rotated extra secret take effect.
    EXTRA_SECRETS_REVISION = var.extra_secrets_revision
    }, var.cache_enabled ? {
    REDIS_URL = "redis://${aws_elasticache_replication_group.this[0].primary_endpoint_address}:6379/0"
  } : {})

  # Settings requires a password even for a DSN override. In split mode
  # the runtime validates that its password exactly matches the DSN.
  placeholder_password = { POSTGRES_PASSWORD = "unused-database-url-override-in-use" }
  runtime_env = merge(local.backend_env, var.separate_runtime_role ? tomap({
    POSTGRES_USER           = "geolens_app"
    GEOLENS_RUNTIME_DB_ROLE = "geolens_app"
  }) : tomap(local.placeholder_password))

  migration_env = var.separate_runtime_role ? {
    GEOLENS_MIGRATION_DB_ROLE = "geolens"
    } : {
    GEOLENS_BOOTSTRAP_B64 = base64encode(file("${path.module}/migrate.py"))
  }

  # Pin versions so a credential change replaces the affected task
  # definitions and reruns bootstrap before ECS rolls the services.
  app_secret_keys = [
    "DATABASE_URL_OVERRIDE",
    "JWT_SECRET_KEY",
    "GEOLENS_ADMIN_USERNAME",
    "GEOLENS_ADMIN_PASSWORD",
    "SECRET_ENCRYPTION_KEY",
  ]
  extra_secret_refs = [for name, value_from in var.extra_secrets : { name = name, valueFrom = value_from }]
  migrate_secrets = concat([
    for key in local.app_secret_keys : {
      name      = key
      valueFrom = "${aws_secretsmanager_secret.app.arn}:${key}::${aws_secretsmanager_secret_version.app.version_id}"
    }
  ], local.extra_secret_refs)

  runtime_secret_version = var.separate_runtime_role ? aws_secretsmanager_secret_version.runtime[0].version_id : aws_secretsmanager_secret_version.app.version_id
  backend_secrets = concat([
    for key in concat(local.app_secret_keys, var.separate_runtime_role ? ["POSTGRES_PASSWORD"] : []) : {
      name      = key
      valueFrom = "${local.runtime_secret_arn}:${key}::${local.runtime_secret_version}"
    }
  ], local.extra_secret_refs)

  # One awslogs block per container, all in the same shape.
  log = { for name, group in {
    frontend = aws_cloudwatch_log_group.app.name
    api      = aws_cloudwatch_log_group.app.name
    titiler  = aws_cloudwatch_log_group.app.name
    worker   = aws_cloudwatch_log_group.worker.name
    migrate  = aws_cloudwatch_log_group.migrate.name
    } : name => {
    logDriver = "awslogs"
    options = {
      awslogs-group         = group
      awslogs-region        = var.region
      awslogs-stream-prefix = name
    }
  } }

  titiler_env = [
    { name = "GDAL_CACHEMAX", value = "200" },
    { name = "GDAL_DISABLE_READDIR_ON_OPEN", value = "EMPTY_DIR" },
    { name = "CPL_VSIL_CURL_ALLOWED_EXTENSIONS", value = ".tif,.tiff,.cog,.vrt" },
    { name = "GDAL_VRT_ENABLE_RAWRASTERBAND", value = "NO" },
    { name = "GDAL_VRT_RAWRASTERBAND_ALLOWED_SOURCE", value = "SIBLING_OR_CHILD_OF_VRT_PATH" },
    { name = "VSI_CACHE", value = "TRUE" },
    { name = "CPL_VSIL_CURL_CACHE_SIZE", value = "16777216" },
    { name = "GDAL_HTTP_MERGE_CONSECUTIVE_RANGES", value = "YES" },
    { name = "AWS_DEFAULT_REGION", value = var.region },
  ]

  # The chart's container hardening. Each container writes only to the task
  # volumes it mounts, at the paths the chart gives it emptyDirs. The empty
  # lists are what ECS reports back for omitted fields; leaving them out makes
  # every plan replace the task definitions.
  hardening = {
    readonlyRootFilesystem = true
    linuxParameters        = { capabilities = { add = [], drop = ["ALL"] } }
    portMappings           = []
    systemControls         = []
    volumesFrom            = []
  }

  task_volumes = {
    app     = ["frontend-tmp", "frontend-cache", "api-tmp", "api-home", "api-staging", "titiler-tmp"]
    worker  = ["tmp", "home", "staging"]
    migrate = ["tmp", "home", "staging"]
  }

  backend_mounts = { for prefix in ["", "api-"] : prefix => [
    { sourceVolume = "${prefix}tmp", containerPath = "/tmp" },
    { sourceVolume = "${prefix}home", containerPath = "/home/appuser" },
    # The image entrypoint, which ECS keeps, refuses to start unless it can
    # write here, even where S3 means nothing is staged.
    { sourceVolume = "${prefix}staging", containerPath = "/app/staging" },
  ] }

  # Fargate mounts a task volume root-owned with mode 0755, which the non-root
  # images cannot write. This container opens each one, as compose's
  # mode=1777 tmpfs mounts are, and exits before the others start.
  volume_init = { for task, volumes in local.task_volumes : task => merge(local.hardening, {
    name        = "volume-init"
    image       = local.api_image
    essential   = false
    user        = "0"
    entryPoint  = ["chmod", "1777"]
    command     = [for v in volumes : "/volumes/${v}"]
    mountPoints = [for v in volumes : { sourceVolume = v, containerPath = "/volumes/${v}" }]
    logConfiguration = {
      logDriver = "awslogs"
      options   = merge(local.log[task == "app" ? "api" : task].options, { awslogs-stream-prefix = "volume-init" })
    }
  }) }

  after_volume_init = [{ containerName = "volume-init", condition = "SUCCESS" }]

  # Five seconds past the 30 s drains (uvicorn's graceful shutdown, nginx, and
  # the worker's WORKER_SHUTDOWN_TIMEOUT), so SIGKILL lands after they finish.
  stop_timeout = 35

  app_scale = var.app_autoscaling == null ? { min = var.app_desired_count, max = var.app_desired_count } : var.app_autoscaling
}

resource "aws_ecs_cluster" "this" {
  name = var.name
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${var.name}-app"
  retention_in_days = 14
}

resource "aws_cloudwatch_log_group" "worker" {
  name              = "/ecs/${var.name}-worker"
  retention_in_days = 14
}

resource "aws_cloudwatch_log_group" "migrate" {
  name              = "/ecs/${var.name}-migrate"
  retention_in_days = 14
}

# ponytail: frontend + api + titiler share one task so no service discovery is
# needed; they reach each other over 127.0.0.1. Split into separate services
# with ECS Service Connect when they need to scale independently.
resource "aws_ecs_task_definition" "app" {
  family                   = "${var.name}-app"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.app_task.cpu
  memory                   = var.app_task.memory
  execution_role_arn       = local.runtime_execution_arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  dynamic "volume" {
    for_each = local.task_volumes.app
    content {
      name                = volume.value
      configure_at_launch = false
    }
  }

  container_definitions = jsonencode([
    local.volume_init.app,
    merge(local.hardening, {
      name      = "frontend"
      image     = local.frontend_image
      essential = true

      portMappings = [{ containerPort = 8080, hostPort = 8080, protocol = "tcp" }]

      environment = [
        { name = "API_UPSTREAM", value = "http://127.0.0.1:8000" },
        # As in GeoLens's production compose: a set value outranks the api's
        # CDN_BASE_URL, which then only lights the admin Tile Cache badge
        # instead of moving vector tiles off the edge.
        { name = "TILE_BASE_URL", value = "/api" },
        { name = "PUBLIC_APP_URL", value = local.public_app_url },
        # Must match the api's UPLOAD_MAX_SIZE_MB or nginx rejects the upload
        # before the api ever sees it.
        { name = "CLIENT_MAX_BODY_SIZE", value = "${var.upload_max_size_mb}m" },
        # Without this the edge treats the load balancer as the client, so
        # every request shares one rate-limit bucket and logs one IP.
        { name = "TRUSTED_PROXY_CIDRS", value = var.vpc_cidr },
      ]

      # The runtime SPA copy, config, pid and temp files, and the raster tile
      # proxy cache.
      mountPoints = [
        { sourceVolume = "frontend-tmp", containerPath = "/tmp" },
        { sourceVolume = "frontend-cache", containerPath = "/var/cache/nginx" },
      ]
      dependsOn = local.after_volume_init

      stopTimeout = local.stop_timeout

      logConfiguration = local.log.frontend
    }),
    merge(local.hardening, {
      name      = "api"
      image     = local.api_image
      essential = true

      # Migrations run once in the migrate task instead. The entrypoint has no
      # advisory lock, so several api tasks starting together would race.
      environment = [for k, v in merge(local.runtime_env, {
        GEOLENS_API_RUN_MIGRATIONS = "false"
        TITILER_BASE_URL           = "http://127.0.0.1:8081"
        # Titiler, in this task, reads remote rasters through the api's relay.
        REMOTE_RASTER_RELAY_BASE_URL = "http://127.0.0.1:8000"
        # The image's own command reads these, so the app's settings see the
        # real worker count. The frontend overwrites X-Forwarded-For
        # before proxying, so trusting it gives the api the real client.
        UVICORN_WORKERS      = "2"
        UVICORN_MAX_REQUESTS = "10000"
        FORWARDED_ALLOW_IPS  = "*"
        # Only the api runs multiple uvicorn workers, and only its entrypoint
        # creates this directory. Setting it for the worker or the migrate task
        # crashes them on the first Counter() with a missing-file error.
        PROMETHEUS_MULTIPROC_DIR = "/tmp/prometheus-multiproc"
      }, var.extra_env) : { name = k, value = v } if !contains(keys(var.extra_secrets), k)]

      secrets = local.backend_secrets

      # Process-only, like the chart's probes and the ALB check: /health also
      # probes the database, object store and cache, and restarting the api
      # for a dependency outage would hide the cause.
      healthCheck = {
        command     = ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8000/health/live')\" || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 60
      }

      mountPoints = local.backend_mounts["api-"]
      dependsOn   = local.after_volume_init

      stopTimeout = local.stop_timeout

      logConfiguration = local.log.api
    }),
    merge(local.hardening, {
      name      = "titiler"
      image     = local.titiler_image
      essential = true

      # The upstream image declares no user, so it would run as root. Same
      # UID and GID the chart runs titiler with.
      user = "1001:1001"

      # awsvpc gives the whole task one network namespace, so titiler cannot
      # keep its default 8000 next to the api.
      command = ["uvicorn", "titiler.application.main:app", "--host", "0.0.0.0", "--port", "8081", "--workers", "1"]

      environment = local.titiler_env

      # The ALB probe covers the api's dependencies, not a hung tile renderer.
      # Same /healthz the chart's liveness probe uses.
      healthCheck = {
        command     = ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8081/healthz')\" || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 30
      }

      # GDAL scratch; everything else is /vsis3/ or relay reads.
      mountPoints = [{ sourceVolume = "titiler-tmp", containerPath = "/tmp" }]
      dependsOn   = local.after_volume_init

      logConfiguration = local.log.titiler
    }),
  ])
}

resource "aws_ecs_task_definition" "worker" {
  family                   = "${var.name}-worker"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.worker_task.cpu
  memory                   = var.worker_task.memory
  execution_role_arn       = local.runtime_execution_arn
  task_role_arn            = aws_iam_role.task.arn

  # Fargate accepts an explicit size only from 21 GiB up; 20 GiB is what you
  # get by saying nothing, and saying 20 is rejected.
  dynamic "ephemeral_storage" {
    for_each = var.worker_ephemeral_storage_gb > 20 ? [1] : []
    content {
      size_in_gib = var.worker_ephemeral_storage_gb
    }
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  dynamic "volume" {
    for_each = local.task_volumes.worker
    content {
      name                = volume.value
      configure_at_launch = false
    }
  }

  container_definitions = jsonencode([
    local.volume_init.worker,
    merge(local.hardening, {
      name      = "worker"
      image     = local.api_image
      essential = true

      # The api image supplies both entrypoints. Replace the shell so
      # the worker receives the task's stop signal.
      entryPoint = ["/app/scripts/worker-entrypoint.sh"]
      command    = ["sh", "-c", "exec uv run --no-dev python -m app.worker"]

      # No TITILER_BASE_URL here: only api-side code calls titiler (the tiles
      # router and the STAC source resolver). The worker imports the
      # storage-key helpers from that module and renders quicklooks
      # in-process, as in the prod compose file, which also leaves the worker
      # without it.
      # The relay origin is the api container in the app task, where titiler
      # runs: the worker only builds the addresses.
      # No WORKER_QUEUES: the image default names every queue its release
      # enqueues to, and a pinned list would leave a queue a release adds, such
      # as 1.19.0's "download", with no consumer.
      environment = [for k, v in merge(local.runtime_env, {
        GEOLENS_API_RUN_MIGRATIONS   = "false"
        WORKER_CONCURRENCY           = tostring(var.worker_concurrency)
        WORKER_SHUTDOWN_TIMEOUT      = "30"
        REMOTE_RASTER_RELAY_BASE_URL = "http://127.0.0.1:8000"
      }, var.extra_env) : { name = k, value = v } if !contains(keys(var.extra_secrets), k)]

      stopTimeout = local.stop_timeout

      secrets = local.backend_secrets

      # Nothing else watches the worker: no load balancer target, and a hung
      # job runner keeps the process alive. Same probe the image HEALTHCHECK
      # and the chart's liveness probe use; failing it stops the task and the
      # service replaces it. The health server only
      # starts after schema sync and storage bootstrap, hence the start period.
      healthCheck = {
        command     = ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8001/health/live')\" || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 120
      }

      mountPoints = local.backend_mounts[""]
      dependsOn   = local.after_volume_init

      logConfiguration = local.log.worker
    }),
  ])
}

resource "aws_ecs_task_definition" "migrate" {
  family                   = "${var.name}-migrate"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  dynamic "volume" {
    for_each = local.task_volumes.migrate
    content {
      name                = volume.value
      configure_at_launch = false
    }
  }

  container_definitions = jsonencode(concat([local.volume_init.migrate], var.separate_runtime_role ? [
    merge(local.hardening, {
      name       = "bootstrap"
      image      = "ghcr.io/geolens-io/geolens-backup:${var.geolens_version}"
      essential  = false
      user       = "postgres"
      entryPoint = ["/bin/bash"]
      command    = ["/scripts/init-db.sh"]
      environment = [for k, v in {
        POSTGRES_HOST             = aws_db_instance.this.address
        POSTGRES_PORT             = "5432"
        POSTGRES_DB               = "geolens"
        POSTGRES_USER             = "geolens"
        PGSSLMODE                 = "require"
        GEOLENS_MIGRATION_DB_ROLE = "geolens"
        GEOLENS_RUNTIME_DB_ROLE   = "geolens_app"
      } : { name = k, value = v }]
      secrets = [
        { name = "PGPASSWORD", valueFrom = "${aws_secretsmanager_secret.app.arn}:PGPASSWORD::${aws_secretsmanager_secret_version.app.version_id}" },
        { name = "GEOLENS_RUNTIME_DB_PASSWORD", valueFrom = "${local.runtime_secret_arn}:POSTGRES_PASSWORD::${local.runtime_secret_version}" },
      ]

      mountPoints = [{ sourceVolume = "tmp", containerPath = "/tmp" }]
      dependsOn   = local.after_volume_init
      logConfiguration = {
        logDriver = "awslogs"
        options   = merge(local.log.migrate.options, { awslogs-stream-prefix = "bootstrap" })
      }
    }),
    ] : [], [
    merge(local.hardening, {
      name      = "migrate"
      image     = local.api_image
      essential = true

      # Keep the image entrypoint for HOME and the uv cache dir. The
      # default path works on releases predating the backup image helper.
      command = var.separate_runtime_role ? ["uv", "run", "--no-dev", "alembic", "upgrade", "heads"] : [
        "sh", "-c", "echo \"$GEOLENS_BOOTSTRAP_B64\" | base64 -d > /tmp/bootstrap.py && uv run --no-dev python /tmp/bootstrap.py && uv run --no-dev alembic upgrade heads"
      ]

      environment = [for k, v in merge(local.backend_env, local.placeholder_password, {
        GEOLENS_API_RUN_MIGRATIONS = "false"
      }, local.migration_env, var.extra_env) : { name = k, value = v } if !contains(keys(var.extra_secrets), k)]

      secrets = local.migrate_secrets

      mountPoints = local.backend_mounts[""]
      dependsOn   = var.separate_runtime_role ? [{ containerName = "bootstrap", condition = "SUCCESS" }] : local.after_volume_init

      logConfiguration = local.log.migrate
    }),
  ]))
}

# ECS has no "run this task and wait" resource, so the AWS CLI does it. Runs on
# the first apply and again whenever the task definition changes (every image
# bump and every secret change) or the database instance is replaced, so a
# recovered or rebuilt RDS is bootstrapped before the services reach it. Needs
# the AWS CLI and the same credentials Terraform uses.
resource "terraform_data" "migrate" {
  triggers_replace = [
    aws_ecs_task_definition.migrate.arn,
    aws_db_instance.this.resource_id,
  ]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]
    environment = {
      CLUSTER    = aws_ecs_cluster.this.name
      TASK_DEF   = aws_ecs_task_definition.migrate.arn
      REGION     = var.region
      SUBNETS    = join(",", aws_subnet.public[*].id)
      SG         = aws_security_group.app.id
      LOG_GROUP  = aws_cloudwatch_log_group.migrate.name
      CONTAINERS = var.separate_runtime_role ? "bootstrap migrate" : "migrate"
    }

    command = <<-SH
      set -e
      task=$(aws ecs run-task --region "$REGION" --cluster "$CLUSTER" \
        --task-definition "$TASK_DEF" --launch-type FARGATE --propagate-tags TASK_DEFINITION \
        --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=ENABLED}" \
        --query 'tasks[0].taskArn' --output text)
      echo "migrate task $task"
      # Not `aws ecs wait tasks-stopped`: that waiter gives up after ten
      # minutes with exit 255, and a retry would start a second migration next
      # to one still running. Poll for up to an hour.
      deadline=$(( $(date +%s) + 3600 ))
      while :; do
        status=$(aws ecs describe-tasks --region "$REGION" --cluster "$CLUSTER" --tasks "$task" \
          --query 'tasks[0].lastStatus' --output text)
        [ "$status" = "STOPPED" ] && break
        if [ "$(date +%s)" -ge "$deadline" ]; then
          echo "migration still $status after 1h; inspect it before retrying: aws ecs describe-tasks --cluster $CLUSTER --tasks $task" >&2
          exit 1
        fi
        sleep 10
      done
      for container in $CONTAINERS; do
        code=$(aws ecs describe-tasks --region "$REGION" --cluster "$CLUSTER" --tasks "$task" \
          --query "tasks[0].containers[?name=='$container'] | [0].exitCode" --output text)
        if [ "$code" != "0" ]; then
          echo "$container failed with exit code $code" >&2
          echo "logs: aws logs tail $LOG_GROUP --since 15m --format short" >&2
          exit 1
        fi
      done
    SH
  }

  depends_on = [
    aws_db_instance.this,
    aws_secretsmanager_secret_version.app,
    aws_iam_role_policy.execution_secrets,
    aws_iam_role_policy_attachment.execution,
    aws_iam_role_policy.runtime_execution_secrets,
    aws_iam_role_policy_attachment.runtime_execution,
  ]
}

resource "aws_ecs_service" "app" {
  name            = "${var.name}-app"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = var.app_desired_count
  launch_type     = "FARGATE"

  # Tasks carry the stack's tags, so Fargate, the largest line item,
  # shows up under the stack's Deployment cost-allocation tag.
  propagate_tags = "SERVICE"

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "frontend"
    container_port   = 8080
  }

  # The api waits on the database at boot and its own health check grants it
  # 60 s; without a grace period the target check can kill a cold task first.
  health_check_grace_period_seconds = 180

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # Block until the rollout is stable, so a task that never becomes healthy
  # fails the apply instead of rolling back after Terraform reported success.
  wait_for_steady_state = true

  timeouts {
    create = "20m"
    update = "20m"
  }

  # Both listeners: with a certificate only the HTTPS one attaches the target
  # group, and ECS rejects a service whose target group has no load balancer
  # yet.
  depends_on = [aws_lb_listener.http, aws_lb_listener.https, terraform_data.migrate]

  # The scalable target below owns the running count in both modes, so a later
  # apply cannot reset what Application Auto Scaling moved. desired_count above
  # only seeds a new service.
  lifecycle {
    ignore_changes = [desired_count]
  }
}

# One target whether or not autoscaling is on. Off, min = max = app_desired_count
# pins the count, so changing that variable still resizes the service through
# the target. On, the target tracks CPU between the configured bounds. Scaling
# in leaves the load balancer's deregistration delay and the stop timeouts to
# drain each task.
resource "aws_appautoscaling_target" "app" {
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.app.name}"
  min_capacity       = local.app_scale.min
  max_capacity       = local.app_scale.max
}

resource "aws_appautoscaling_policy" "app_cpu" {
  count = var.app_autoscaling == null ? 0 : 1

  name               = "${var.name}-app-cpu"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.app.service_namespace
  scalable_dimension = aws_appautoscaling_target.app.scalable_dimension
  resource_id        = aws_appautoscaling_target.app.resource_id

  target_tracking_scaling_policy_configuration {
    target_value = var.app_autoscaling.cpu_target

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }

    # Scale out quickly, scale in slowly, so a brief lull does not drop tasks
    # that a tile burst needs again a minute later.
    scale_out_cooldown = 60
    scale_in_cooldown  = 300
  }
}

# ponytail: a fixed count of worker_desired_count tasks, each running
# worker_concurrency jobs at a time. CPU is a poor signal for the job queue, so
# there is no autoscaling; scale on procrastinate_jobs depth outside the recipe.
resource "aws_ecs_service" "worker" {
  name            = "${var.name}-worker"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.worker.arn
  desired_count   = var.worker_desired_count
  launch_type     = "FARGATE"
  propagate_tags  = "SERVICE"

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = true
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # Block until the rollout is stable, so a task that never becomes healthy
  # fails the apply instead of rolling back after Terraform reported success.
  wait_for_steady_state = true

  timeouts {
    create = "20m"
    update = "20m"
  }

  depends_on = [terraform_data.migrate]
}
