locals {
  tikkit_network = yamldecode(file("${path.module}/../../ansible/vars/tikkit.yml")).tikkit_network
  tikkit_api_networks = sort(tolist(setunion(
    toset(["dokploy-network", "observability", local.tikkit_network.name]), var.tikkit.database_networks
  )))

  # Everything that differs between the environments. Both run the same
  # application definition below, on the same host and PostgreSQL instance.
  tikkit_envs = {
    production = {
      environment_id = dokploy_environment.tikkit.id
      image          = var.tikkit.api_image
      host           = var.tikkit.host
      # Where Dokploy keeps the secrets: the project's shared variables.
      secrets = "project"
      # Each environment has its own alias and its own RELEASE_COOKIE, so the
      # two never form one Erlang cluster although they share the overlay.
      cluster_alias = "tikkit-api-cluster"
      pool_size     = 10
      # Email through Resend (off while the key is unset), and deleting
      # accounts that have been inactive for 180 days.
      extra_env = [
        "RESEND_API_KEY=$${{project.RESEND_API_KEY}}",
        "EMAIL_FROM=noreply@${var.tikkit.host}",
        "INACTIVE_USER_DELETION_DAYS=180",
      ]
      # The BEAM idles around 350 MiB and sizes its schedulers to the CPU quota,
      # rounding down: a 1.5 quota ran one scheduler and capped load tests at
      # ~100 req/s, so keep this a whole number of CPUs.
      cpu_limit          = 2000000000 # 2 CPU
      memory_limit       = 1073741824 # 1 GiB
      memory_reservation = 402653184  # 384 MiB
    }
    dev = {
      environment_id = dokploy_environment.tikkit_dev.id
      image          = var.tikkit.dev_api_image
      host           = var.tikkit.dev_host
      # Dev has its own database user and secrets, in the dev environment's
      # variables in Dokploy, so nothing in dev can read production's.
      secrets       = "environment"
      cluster_alias = "tikkit-api-dev-cluster"
      pool_size     = 5
      # No email and no deleting of inactive accounts in dev.
      extra_env = []
      # Small, so that dev can't starve production on the shared host.
      cpu_limit          = 1000000000 # 1 CPU
      memory_limit       = 805306368  # 768 MiB
      memory_reservation = 268435456  # 256 MiB
    }
  }

  # Swarm settings. Provider 0.8.0 accepts the *_swarm attributes but never
  # sends them to Dokploy, so terraform_data.tikkit_swarm below pushes these
  # through application.update. The app resources repeat them so that refresh
  # compares them with what Dokploy actually stores.
  tikkit_swarm = {
    for name, env in local.tikkit_envs : name => {
      networkSwarm = [
        for network in local.tikkit_api_networks : merge(
          { Target = network },
          # This alias exists ONLY on the cluster overlay, never on other networks.
          network == local.tikkit_network.name ? { Aliases = [env.cluster_alias] } : {}
        )
      ]
      # Dokploy file mounts live on this single homelab manager.
      placementSwarm = { Constraints = ["node.role == manager"] }
      labelsSwarm = {
        "service.name"                = "tikkit-api"
        "deployment.environment.name" = name
      }
      healthCheckSwarm = {
        Test        = ["CMD", "/bin/sh", "/app/dokploy/healthcheck.sh"]
        Interval    = 10000000000
        Timeout     = 8000000000
        StartPeriod = 120000000000
        Retries     = 3
      }
      # Releases reuse a mutable tag (:latest, :dev). Pause rather than "roll back" to
      # a previous service spec that references the very same tag.
      updateConfigSwarm = {
        Parallelism     = 1
        Order           = "start-first"
        FailureAction   = "pause"
        Monitor         = 180000000000
        MaxFailureRatio = 0
      }
      rollbackConfigSwarm = {
        Parallelism     = 1
        Order           = "start-first"
        FailureAction   = "pause"
        Monitor         = 180000000000
        MaxFailureRatio = 0
      }
      restartPolicySwarm   = { Condition = "any", Delay = 5000000000 }
      stopGracePeriodSwarm = 60000000000
    }
  }
}

resource "dokploy_project" "tikkit" {
  name        = "TIKKIT"
  description = "Issue tracker: static SPA and Phoenix API"
}

resource "dokploy_environment" "tikkit" {
  name        = "production"
  description = "Production environment"
  project_id  = dokploy_project.tikkit.id

  lifecycle {
    ignore_changes = [project_id]
  }
}

# Deployed to dev.tikkit.life by running TIKKIT's CI workflow by hand on any branch. Its secrets are the dev
# environment's own variables in Dokploy; see tikkit/README.md.
resource "dokploy_environment" "tikkit_dev" {
  name        = "dev"
  description = "Development environment"
  project_id  = dokploy_project.tikkit.id

  lifecycle {
    ignore_changes = [project_id]
  }
}

resource "dokploy_application" "tikkit_api" {
  for_each = local.tikkit_envs

  name           = "api"
  environment_id = each.value.environment_id

  # Public Docker Hub image with the API and web app, built by TIKKIT's CI. Dokploy
  # pulls the tag on every Deploy, then force-updates the Swarm service.
  source_type  = "docker"
  docker_image = each.value.image
  # Dokploy 0.30 requires registry credentials even for public images, and
  # provider 0.8.0 omits empty strings. A Public-Repo-Read-only token grants
  # nothing beyond anonymous access, so its copy in committed state is harmless.
  registry_url = "docker.io"
  username     = var.tikkit.registry_username
  password     = var.tikkit_registry_token
  # Unused for image apps; Dokploy normalizes the provider's "./Dockerfile".
  dockerfile_path = "Dockerfile"

  create_env_file = false

  # Dokploy splits this field on spaces, so keep shell logic in a file mount.
  command = "/bin/sh /app/dokploy/start.sh"

  # Only references are stored in Terraform. Set real values in the TIKKIT
  # project's shared variables (production) or the dev environment's variables
  # (dev), NOT this app's environment editor.
  # The pinned provider's environment resource does not read/write either.
  # The order of the lines is what Dokploy stores; reordering shows as a change.
  env = join("\n", concat([
    "DATABASE_URL=$${{${each.value.secrets}.DATABASE_URL}}",
    "SECRET_KEY_BASE=$${{${each.value.secrets}.SECRET_KEY_BASE}}",
    "TOKEN_SIGNING_SECRET=$${{${each.value.secrets}.TOKEN_SIGNING_SECRET}}",
    # Both environments sign in through the same Google OAuth client.
    "GOOGLE_CLIENT_ID=$${{project.GOOGLE_CLIENT_ID}}",
    "GOOGLE_CLIENT_SECRET=$${{project.GOOGLE_CLIENT_SECRET}}",
    "RELEASE_COOKIE=$${{${each.value.secrets}.RELEASE_COOKIE}}",
    # Required: the API does not boot without it, and changing it makes stored
    # invite tokens unreadable.
    "ENCRYPTION_KEY=$${{${each.value.secrets}.ENCRYPTION_KEY}}",
    ], each.value.extra_env, [
    "PHX_HOST=${each.value.host}",
    "WEB_URL=https://${each.value.host}",
    "GOOGLE_REDIRECT_URI=https://${each.value.host}/api/auth/user/google/callback",
    "PORT=4000",
    "POOL_SIZE=${each.value.pool_size}",
    "RELEASE_DISTRIBUTION=name",
    # This alias exists ONLY on the cluster overlay, never on other networks.
    "DNS_CLUSTER_QUERY=tasks.${each.value.cluster_alias}",
    "TIKKIT_CLUSTER_IP_PREFIX=${trimsuffix(cidrhost(local.tikkit_network.subnet, 0), "0")}",
    "OTEL_ENABLED=true",
    "OTEL_EXPORTER_OTLP_ENDPOINT=http://alloy:4318",
    "OTEL_EXPORTER_OTLP_PROTOCOL=http_protobuf",
    "OTEL_RESOURCE_ATTRIBUTES=service.name=tikkit-api,service.namespace=tikkit,deployment.environment.name=${each.key}",
  ]))

  replicas = 1
  # Dokploy's deploy webhook, which TIKKIT's CI calls after pushing the image,
  # answers 400 while this is off.
  auto_deploy                 = true
  preview_deployments_enabled = false
  deploy_on_create            = false

  # The 4-core/8 GiB host also runs Dokploy, Postgres and monitoring. Limits are
  # per container, and start-first rollouts briefly run two API containers.
  cpu_limit          = each.value.cpu_limit
  cpu_reservation    = 250000000 # 0.25 CPU
  memory_limit       = each.value.memory_limit
  memory_reservation = each.value.memory_reservation

  network_swarm           = jsonencode(local.tikkit_swarm[each.key].networkSwarm)
  placement_swarm         = jsonencode(local.tikkit_swarm[each.key].placementSwarm)
  labels_swarm            = jsonencode(local.tikkit_swarm[each.key].labelsSwarm)
  health_check_swarm      = jsonencode(local.tikkit_swarm[each.key].healthCheckSwarm)
  update_config_swarm     = jsonencode(local.tikkit_swarm[each.key].updateConfigSwarm)
  rollback_config_swarm   = jsonencode(local.tikkit_swarm[each.key].rollbackConfigSwarm)
  restart_policy_swarm    = jsonencode(local.tikkit_swarm[each.key].restartPolicySwarm)
  stop_grace_period_swarm = local.tikkit_swarm[each.key].stopGracePeriodSwarm

  # Dokploy generates the routing file from dokploy_domain. Provider 0.8.0
  # overwrites it with "" on any update when traefik_config is unset.
  lifecycle {
    ignore_changes = [traefik_config]
    precondition {
      condition     = can(regex("^([0-9]{1,3}\\.){3}0/24$", local.tikkit_network.subnet)) && can(cidrhost(local.tikkit_network.subnet, 1))
      error_message = "Tikkit's cluster overlay must use a valid IPv4 /24 subnet."
    }
  }
}

# Push the Swarm settings the provider drops. Re-runs whenever they change; the
# new settings reach running containers on the next Deploy in Dokploy.
resource "terraform_data" "tikkit_swarm" {
  for_each = local.tikkit_swarm

  triggers_replace = jsonencode(merge({ applicationId = dokploy_application.tikkit_api[each.key].id }, each.value))

  provisioner "local-exec" {
    command = <<-EOT
      curl --fail-with-body --silent --show-error -X POST "$DOKPLOY_HOST/application.update" \
        -H "x-api-key: $DOKPLOY_API_KEY" -H "Content-Type: application/json" --data "$PAYLOAD"
    EOT
    environment = {
      DOKPLOY_HOST    = var.dokploy_host
      DOKPLOY_API_KEY = var.dokploy_api_key
      PAYLOAD         = self.triggers_replace
    }
  }
}

resource "dokploy_mount" "tikkit_api_runtime" {
  for_each = merge([
    for name in keys(local.tikkit_envs) : {
      for file in ["start.sh", "healthcheck.sh", "cluster_ready.exs"] : "${name}/${file}" => { env = name, file = file }
    }
  ]...)

  service_id   = dokploy_application.tikkit_api[each.value.env].id
  service_type = "application"
  type         = "file"
  file_path    = each.value.file
  mount_path   = "/app/dokploy/${each.value.file}"
  content      = file("${path.module}/tikkit/${each.value.file}")
}

# Cloudflare terminates TLS. Its origin must be Dokploy's Traefik on port 80,
# preserving Host. Phoenix serves the web app too, so "/" covers everything; the
# path routes predate that. Do not strip prefixes: Phoenix expects complete paths.
resource "dokploy_domain" "tikkit_api" {
  # The /.well-known ones are the OAuth documents agent apps read to sign in to MCP.
  # Keyed by environment and path, such as "production/api".
  for_each = merge([
    for name in keys(local.tikkit_envs) : {
      for path in [
        "/",
        "/api",
        "/socket",
        "/mcp",
        "/.well-known/oauth-",
        "/.well-known/openid-configuration",
      ] : "${name}${path}" => { env = name, path = path }
    }
  ]...)

  application_id     = dokploy_application.tikkit_api[each.value.env].id
  host               = local.tikkit_envs[each.value.env].host
  path               = each.value.path
  port               = 4000
  https              = false
  certificate_type   = "none"
  redeploy_on_update = false
}

output "tikkit_deployment" {
  description = "Non-secret names and URL for the manual deployment runbook"
  value = {
    for name, env in local.tikkit_envs : name => {
      url              = "https://${env.host}"
      api_service_name = dokploy_application.tikkit_api[name].app_name
      api_networks     = local.tikkit_api_networks
    }
  }
}

# Production's resources from before dev existed. These keep Terraform from
# recreating them under their new addresses.
moved {
  from = dokploy_application.tikkit_api
  to   = dokploy_application.tikkit_api["production"]
}

moved {
  from = terraform_data.tikkit_swarm["api"]
  to   = terraform_data.tikkit_swarm["production"]
}

moved {
  from = dokploy_mount.tikkit_api_runtime["start.sh"]
  to   = dokploy_mount.tikkit_api_runtime["production/start.sh"]
}

moved {
  from = dokploy_mount.tikkit_api_runtime["healthcheck.sh"]
  to   = dokploy_mount.tikkit_api_runtime["production/healthcheck.sh"]
}

moved {
  from = dokploy_mount.tikkit_api_runtime["cluster_ready.exs"]
  to   = dokploy_mount.tikkit_api_runtime["production/cluster_ready.exs"]
}

moved {
  from = dokploy_domain.tikkit_api["/"]
  to   = dokploy_domain.tikkit_api["production/"]
}

moved {
  from = dokploy_domain.tikkit_api["/api"]
  to   = dokploy_domain.tikkit_api["production/api"]
}

moved {
  from = dokploy_domain.tikkit_api["/socket"]
  to   = dokploy_domain.tikkit_api["production/socket"]
}

moved {
  from = dokploy_domain.tikkit_api["/mcp"]
  to   = dokploy_domain.tikkit_api["production/mcp"]
}

moved {
  from = dokploy_domain.tikkit_api["/.well-known/oauth-"]
  to   = dokploy_domain.tikkit_api["production/.well-known/oauth-"]
}

moved {
  from = dokploy_domain.tikkit_api["/.well-known/openid-configuration"]
  to   = dokploy_domain.tikkit_api["production/.well-known/openid-configuration"]
}
