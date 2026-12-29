variable "name" {
  description = "Name prefix for every resource this module creates."
  type        = string
  default     = "geolens"
}

variable "production_profile" {
  description = "Require the safeguards used by the single-organization production profile. Each organization still needs a separate module state and stack."
  type        = bool
  default     = false

  validation {
    condition = !var.production_profile || (
      can(regex("^geolens-[a-z0-9]([a-z0-9-]*[a-z0-9])?$", var.name)) &&
      var.deletion_protection &&
      !var.skip_final_snapshot &&
      var.backup_retention_days >= 7 &&
      var.s3_versioning_enabled &&
      var.s3_noncurrent_version_expiration_days >= 30 &&
      !var.s3_force_destroy &&
      var.app_desired_count == 1 &&
      var.app_autoscaling == null &&
      var.worker_desired_count == 1 &&
      var.worker_concurrency == 1
    )
    error_message = "production_profile requires a geolens-<org-slug> name, deletion protection, a final snapshot, at least 7 backup days, versioned S3 with at least 30-day noncurrent retention, and one app task, one worker task and one job slot."
  }
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "geolens_version" {
  description = "GeoLens release tag for the api, worker, frontend and optional backup image."
  type        = string
  default     = "1.37.0"
}

variable "separate_runtime_role" {
  description = "Run the single-tenant API and worker as geolens_app. The first switch on an existing database requires a maintenance window."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition = !var.separate_runtime_role || (
      can(regex("^[1-9][0-9]*[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$", var.geolens_version)) &&
      (!startswith(var.geolens_version, "1.") || try(tonumber(split(".", var.geolens_version)[1]), 0) >= 37)
    )
    error_message = "separate_runtime_role requires a stable GeoLens release of 1.37.0 or later."
  }
}

variable "titiler_version" {
  description = "Tag for ghcr.io/developmentseed/titiler."
  type        = string
  default     = "2.5.1"
}

variable "cpu_architecture" {
  description = "Fargate CPU architecture for every task. ARM64 (Graviton) costs about 20% less per vCPU-hour, and every image the recipe runs is published for both. Use X86_64 in a region without Graviton Fargate."
  type        = string
  default     = "ARM64"

  validation {
    condition     = contains(["ARM64", "X86_64"], var.cpu_architecture)
    error_message = "cpu_architecture must be ARM64 or X86_64."
  }
}

variable "vpc_cidr" {
  description = "CIDR for the VPC this module creates."
  type        = string
  default     = "10.20.0.0/16"
}

variable "app_desired_count" {
  description = "Number of app tasks (frontend + api + titiler) while app_autoscaling is null; with it set, only the starting count. More than one needs cache_enabled."
  type        = number
  default     = 1

  validation {
    condition     = var.app_desired_count >= 1 && floor(var.app_desired_count) == var.app_desired_count
    error_message = "app_desired_count must be a positive whole number."
  }

  validation {
    condition     = var.app_desired_count == 1 || var.cache_enabled
    error_message = "app_desired_count above 1 needs cache_enabled = true; without a shared cache every api task keeps its own."
  }
}

variable "app_autoscaling" {
  description = "Scale the app service on average CPU between min and max tasks, aiming for cpu_target percent; null keeps app_desired_count fixed. Size db_instance_class for max, not min. A max above 1 needs cache_enabled."
  type        = object({ min = number, max = number, cpu_target = optional(number, 60) })
  default     = null

  validation {
    condition = var.app_autoscaling == null ? true : (
      var.app_autoscaling.min >= 1 &&
      var.app_autoscaling.max >= var.app_autoscaling.min &&
      var.app_autoscaling.cpu_target >= 10 &&
      var.app_autoscaling.cpu_target <= 90 &&
      floor(var.app_autoscaling.min) == var.app_autoscaling.min &&
      floor(var.app_autoscaling.max) == var.app_autoscaling.max
    )
    error_message = "app_autoscaling needs whole numbers with 1 <= min <= max and a cpu_target from 10 through 90."
  }

  validation {
    condition     = var.app_autoscaling == null ? true : (var.app_autoscaling.max == 1 || var.cache_enabled)
    error_message = "app_autoscaling with max above 1 needs cache_enabled = true; without a shared cache every api task keeps its own."
  }
}

variable "cache_enabled" {
  description = "Create an ElastiCache Valkey node and point the app at it."
  type        = bool
  default     = true
}

variable "public_app_url" {
  description = "Public URL of the deployment. Empty means http://<alb dns name>. Set this when you put a domain or CDN in front of the load balancer; with a certificate it must be the https:// origin, since it drives the S3 CORS rule and every URL the api hands out. The production profile requires a hostname without a path."
  type        = string
  default     = ""

  validation {
    condition = (var.acm_certificate_arn == "" || startswith(var.public_app_url, "https://")) && (
      !var.production_profile || (
        var.acm_certificate_arn != "" &&
        startswith(var.public_app_url, "https://") &&
        can(regex("^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", trimsuffix(var.public_app_url, "/"))) &&
        length(trimprefix(trimsuffix(var.public_app_url, "/"), "https://")) <= 253
      )
    )
    error_message = "With acm_certificate_arn set, public_app_url must be HTTPS; production_profile also requires a public hostname without a path and a certificate ARN."
  }
}

variable "acm_certificate_arn" {
  description = "ACM certificate for HTTPS. When set, the load balancer serves 443 and redirects 80 to it."
  type        = string
  default     = ""

  validation {
    condition     = !var.production_profile || can(regex("^arn:[a-z0-9-]+:acm:${var.region}:[0-9]{12}:certificate/[A-Za-z0-9-]+$", var.acm_certificate_arn))
    error_message = "production_profile requires an ACM certificate ARN in the configured AWS region. Confirm in ACM that it is ISSUED and covers public_app_url."
  }
}

variable "admin_username" {
  description = "Username of the bootstrap admin account."
  type        = string
  default     = "admin"

  # GeoLens refuses to boot on a blank one, after everything is provisioned.
  validation {
    condition     = trimspace(var.admin_username) != ""
    error_message = "admin_username must not be blank; GeoLens refuses to boot without one."
  }
}

variable "admin_password" {
  description = "Password for the bootstrap admin. Empty means generate one. A supplied one must meet the policy GeoLens holds every other password to: at least 12 characters, at most 72 bytes, and three of lowercase, uppercase, digit and symbol."
  type        = string
  default     = ""
  sensitive   = true

  # GeoLens seeds the admin without this check and fails to boot only on a
  # blank value, one over 72 bytes (bcrypt) or a known-public literal, all of
  # which the policy also rules out.
  validation {
    condition = var.admin_password == "" || (
      length(var.admin_password) >= 12 &&
      length(base64encode(var.admin_password)) <= 96 &&
      length([for re in ["\\p{Ll}", "\\p{Lu}", "\\p{Nd}", "[^\\p{L}\\p{Nd}]"] : re if can(regex(re, var.admin_password))]) >= 3
    )
    error_message = "admin_password must be empty, to generate one, or at least 12 characters and at most 72 bytes, with three of lowercase, uppercase, digit and symbol."
  }
}

variable "skip_final_snapshot" {
  description = "Skip the RDS final snapshot on destroy."
  type        = bool
  default     = false
}

variable "deletion_protection" {
  description = "Block terraform destroy from deleting the database. Required by production_profile."
  type        = bool
  default     = false
}

variable "s3_force_destroy" {
  description = "Let terraform destroy delete the bucket while it still holds objects. Keep false for production data."
  type        = bool
  default     = false
}

variable "backup_retention_days" {
  description = "RDS automated backup retention in days (0 disables automated backups; production_profile requires at least 7)."
  type        = number
  default     = 7

  validation {
    condition     = var.backup_retention_days >= 0 && var.backup_retention_days <= 35 && floor(var.backup_retention_days) == var.backup_retention_days
    error_message = "backup_retention_days must be a whole number from 0 through 35."
  }
}

# ponytail: off by default, so an overwrite or delete in the bucket is final.
# production_profile turns it on with noncurrent-version expiry.
variable "s3_versioning_enabled" {
  description = "Enable S3 object versioning and the configured noncurrent-version lifecycle. Required by production_profile."
  type        = bool
  default     = false
}

variable "s3_noncurrent_version_expiration_days" {
  description = "Days an S3 object version must be noncurrent before lifecycle expiration is requested. Used only when s3_versioning_enabled is true."
  type        = number
  default     = 30

  validation {
    condition     = var.s3_noncurrent_version_expiration_days >= 1 && floor(var.s3_noncurrent_version_expiration_days) == var.s3_noncurrent_version_expiration_days
    error_message = "s3_noncurrent_version_expiration_days must be a positive whole number."
  }
}

variable "upload_max_size_mb" {
  description = "Largest upload the api and the frontend edge accept, in MB. Rendered into both so they cannot drift apart."
  type        = number
  default     = 500

  validation {
    condition     = var.upload_max_size_mb >= 1 && floor(var.upload_max_size_mb) == var.upload_max_size_mb
    error_message = "upload_max_size_mb must be a positive whole number."
  }
}

variable "db_high_availability" {
  description = "Run the RDS instance Multi-AZ, with a synchronous standby in a second zone and automatic failover. Roughly doubles the instance cost. Connections drop during a failover, so requests in flight fail."
  type        = bool
  default     = false
}

variable "db_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_allocated_storage_gb" {
  description = "Initial encrypted RDS gp3 storage in GiB. RDS grows it toward db_max_allocated_storage_gb."
  type        = number
  default     = 20

  validation {
    condition     = var.db_allocated_storage_gb >= 20 && floor(var.db_allocated_storage_gb) == var.db_allocated_storage_gb
    error_message = "db_allocated_storage_gb must be a whole number of at least 20 GiB."
  }
}

variable "db_max_allocated_storage_gb" {
  description = "Ceiling in GiB for RDS storage autoscaling, which never shrinks the volume again. 0 disables it."
  type        = number
  default     = 100

  # RDS rejects a ceiling less than 10% above the allocated size; whole-number
  # arithmetic keeps 50 and 55 from failing on float rounding.
  validation {
    condition = var.db_max_allocated_storage_gb == 0 || (
      var.db_max_allocated_storage_gb * 10 >= var.db_allocated_storage_gb * 11 &&
      floor(var.db_max_allocated_storage_gb) == var.db_max_allocated_storage_gb
    )
    error_message = "db_max_allocated_storage_gb must be 0 to disable autoscaling, or a whole number at least 10% above db_allocated_storage_gb."
  }
}

locals {
  # ECS rejects a mismatched pair only when registering the task definition.
  # https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-cpu-memory-error.html
  fargate_memory_mib = {
    256   = [512, 1024, 2048]
    512   = range(1024, 4097, 1024)
    1024  = range(2048, 8193, 1024)
    2048  = range(4096, 16385, 1024)
    4096  = range(8192, 30721, 1024)
    8192  = range(16384, 61441, 4096)
    16384 = range(32768, 122881, 8192)
    32768 = [61440, 122880, 249856]
  }
}

variable "app_task" {
  description = "Fargate CPU units and memory (MiB) for the app task: frontend, api and titiler together."
  type        = object({ cpu = number, memory = number })
  default     = { cpu = 1024, memory = 3072 }

  validation {
    condition     = try(contains(local.fargate_memory_mib[var.app_task.cpu], var.app_task.memory), false)
    error_message = "app_task must use a supported Fargate CPU and memory pair (CPU units and MiB)."
  }
}

variable "worker_task" {
  description = "Fargate CPU units and memory (MiB) for the worker task. GDAL ingestion is memory hungry."
  type        = object({ cpu = number, memory = number })
  default     = { cpu = 1024, memory = 4096 }

  validation {
    condition     = try(contains(local.fargate_memory_mib[var.worker_task.cpu], var.worker_task.memory), false)
    error_message = "worker_task must use a supported Fargate CPU and memory pair (CPU units and MiB)."
  }
}

variable "worker_ephemeral_storage_gb" {
  description = "Ephemeral disk for the worker task, 20 to 200 GiB. 20 is the Fargate default and is not sent explicitly; anything above it is. The worker pulls a raster down to /app/staging to convert it, so a large GeoTIFF plus its COG must fit here."
  type        = number
  default     = 20

  validation {
    condition     = var.worker_ephemeral_storage_gb >= 20 && var.worker_ephemeral_storage_gb <= 200
    error_message = "worker_ephemeral_storage_gb must be between 20 and 200."
  }
}

variable "worker_desired_count" {
  description = "Number of worker tasks, each running worker_concurrency jobs and holding its own database connections."
  type        = number
  default     = 1

  validation {
    condition     = var.worker_desired_count >= 1 && floor(var.worker_desired_count) == var.worker_desired_count
    error_message = "worker_desired_count must be a positive whole number."
  }
}

variable "worker_concurrency" {
  description = "Parallel job slots in the worker. Keep 1 per vCPU."
  type        = number
  default     = 1

  validation {
    condition     = var.worker_concurrency >= 1 && floor(var.worker_concurrency) == var.worker_concurrency
    error_message = "worker_concurrency must be a positive whole number."
  }
}

# The two escape hatches that make every other GeoLens option reachable, the
# same way the Helm chart's extraEnv and existingSecret do. The configuration
# reference is https://docs.getgeolens.com/guides/quickstart/configuration/.
locals {
  # Neither may set these: the generated secrets, the recipe's own wiring, the
  # api-only metrics directory (the worker and migrate task crash on it), the
  # shutdown window the worker's stopTimeout is sized for, values the frontend
  # edge shares, which come from their variables, the bucket, region and
  # credentials the app and GDAL are wired to (GDAL keeps an operator's
  # AWS_DEFAULT_REGION over S3_REGION, and a static key would win over the task
  # role), and the database TLS mode and role settings.
  reserved_env = concat([
    "DATABASE_URL_OVERRIDE", "GEOLENS_ADMIN_PASSWORD", "GEOLENS_ADMIN_USERNAME", "JWT_SECRET_KEY", "SECRET_ENCRYPTION_KEY",
    "EXTRA_SECRETS_REVISION", "GEOLENS_API_RUN_MIGRATIONS", "GEOLENS_BOOTSTRAP_B64",
    "PROMETHEUS_MULTIPROC_DIR", "PUBLIC_API_URL", "PUBLIC_APP_URL", "UPLOAD_MAX_SIZE_MB", "WORKER_CONCURRENCY", "WORKER_SHUTDOWN_TIMEOUT",
    "AWS_ACCESS_KEY_ID", "AWS_DEFAULT_REGION", "AWS_SECRET_ACCESS_KEY", "S3_ACCESS_KEY_ID", "S3_BUCKET", "S3_ENDPOINT", "S3_REGION", "S3_SECRET_ACCESS_KEY", "STORAGE_PROVIDER", "TITILER_BASE_URL", "REMOTE_RASTER_RELAY_BASE_URL",
    "DATABASE_SSL_MODE", "GEOLENS_MIGRATION_DB_ROLE", "GEOLENS_RUNTIME_DB_ROLE",
    ], var.separate_runtime_role ? [
    "POSTGRES_USER", "POSTGRES_PASSWORD", "PGPASSWORD", "GEOLENS_RUNTIME_DB_PASSWORD",
    "GEOLENS_RUNTIME_DB_ROLE_ADOPT_EXISTING", "MIGRATION_DATABASE_URL_OVERRIDE", "TILE_DATABASE_URL_OVERRIDE",
  ] : [])
}

variable "extra_env" {
  description = "Extra plain environment for the api, worker and migrate containers, for example REGISTRATION_ENABLED, OPENAI_MODEL, SMTP_HOST or CORS_ALLOWED_ORIGINS. An entry here overrides a default of the same name."
  type        = map(string)
  default     = {}

  validation {
    condition = !var.separate_runtime_role || alltrue([
      for name, value in var.extra_env : upper(name) != "GEOLENS_TENANCY_MODE" || value == "single_tenant"
    ])
    error_message = "separate_runtime_role requires single_tenant mode."
  }

  validation {
    condition     = length(setintersection(toset([for name in keys(var.extra_env) : upper(name)]), toset(local.reserved_env))) == 0
    error_message = "extra_env cannot set any of ${join(", ", local.reserved_env)}. Use public_app_url, upload_max_size_mb, worker_concurrency or the admin variables for those settings."
  }
}

variable "extra_secrets" {
  description = "Extra secrets for the api, worker and migrate containers: env name to an ECS valueFrom, that is a Secrets Manager ARN with an optional :json-key:: suffix. Use it for OPENAI_API_KEY, ANTHROPIC_API_KEY, SMTP_PASSWORD, OAuth client secrets and TILE_SIGNING_SECRET. The execution role is granted read on each secret. An entry here replaces a plain default of the same name."
  type        = map(string)
  default     = {}

  validation {
    condition     = !var.separate_runtime_role || !contains([for name in keys(var.extra_secrets) : upper(name)], "GEOLENS_TENANCY_MODE")
    error_message = "separate_runtime_role requires single_tenant mode. Set GEOLENS_TENANCY_MODE in extra_env or leave it unset."
  }

  validation {
    condition = !var.separate_runtime_role || alltrue([
      for arn in values(var.extra_secrets) : !can(regex("^[0-9a-f]{26}(-[[:alnum:]]{6})?(:|$)", split(":secret:${var.name}/app-", arn)[1]))
    ])
    error_message = "extra_secrets cannot reference the migration secret under <name>/app- when separate_runtime_role is enabled."
  }

  validation {
    condition     = length(setintersection(toset([for name in keys(var.extra_secrets) : upper(name)]), toset(local.reserved_env))) == 0
    error_message = "extra_secrets cannot redefine any of ${join(", ", local.reserved_env)}. Use public_app_url, upload_max_size_mb, worker_concurrency or the admin variables for those settings."
  }

  validation {
    condition     = length(setintersection(toset(keys(var.extra_secrets)), toset(keys(var.extra_env)))) == 0
    error_message = "A name cannot be in both extra_env and extra_secrets."
  }

  validation {
    condition = !var.production_profile || alltrue([
      for value in values(var.extra_secrets) : can(regex("^arn:[^:]+:secretsmanager:${var.region}:[0-9]{12}:secret:${var.name}/", value))
    ])
    error_message = "In production_profile, each extra secret must be an ARN in this region under the stack-specific Secrets Manager path <name>/."
  }
}

variable "extra_secrets_revision" {
  description = "Bump after rotating a secret named in extra_secrets. ECS reads secrets only at task start, and Terraform does not track their versions (the one data source that could would copy the values into state), so this value is rendered into the task definitions and changing it rolls the api, worker and migrate task onto the new values."
  type        = string
  default     = "1"
}
