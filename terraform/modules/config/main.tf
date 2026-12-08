# Reads what an environment is made of, so every stack sees the same values:
#   infra/services.json                  catalog of projects (port, public, default sizing, env)
#   infra/envs/<env>/env.json            environment-wide settings (network, RDS, auth, running, ...)
#   infra/envs/<env>/services/<svc>.json project in this environment (image_tag + overrides)
#   infra/generated/<svc>.json           env/secrets/dbs from application.yaml (scripts/gen_env.py)
# A project runs in an environment exactly when envs/<env>/services/<svc>.json exists.

variable "env" {
  type = string
}

locals {
  infra_dir = abspath("${path.module}/../../..")
  env_dir   = "${local.infra_dir}/envs/${var.env}"

  defaults = {
    running              = true
    enable_custom_domain = false
    domain_name          = "indirkaric.site"
    vpc_cidr             = "10.20.0.0/16"
    az_suffixes          = ["a", "b"] # RDS needs subnets in two AZs
    rds_instance_class   = "db.t4g.micro"
    rds_storage_gb       = 20
    mongo_image          = "mongo:8.0"
    log_retention_days   = 7
    public_docs          = true # Swagger + actuator through API Gateway without a token
    api_throttle_rate    = 50   # API Gateway steady-state requests/second (cost guard)
    api_throttle_burst   = 100
    # service-communication-id the pre-token Lambda sends to identity; must hold READ-USER there
    identity_caller_id = "Profile.Identity"
    # true: login fails when the user is not in identity; false: token without permissions
    require_identity_user = false
    cognito_callback_urls = ["http://localhost:4200/callback"]
    cognito_logout_urls   = ["http://localhost:4200"]
    cors_allow_origins    = ["http://localhost:4200"]
  }

  settings = merge(local.defaults, jsondecode(file("${local.env_dir}/env.json")))

  catalog = jsondecode(file("${local.infra_dir}/services.json"))

  service_files = { for f in fileset("${local.env_dir}/services", "*.json") : trimsuffix(f, ".json") => jsondecode(file("${local.env_dir}/services/${f}")) }

  # catalog defaults, overridden per environment; env vars are merged, not replaced
  services = {
    for s, o in local.service_files : s => merge(
      { cpu = 512, memory = 1024, spot = true, count = 1, public = true, image_tag = "" },
      local.catalog[s],
      o,
      { env = merge(try(local.catalog[s].env, {}), try(o.env, {})) }
    )
  }

  # null when generated/<svc>.json is missing (CI generates only the project it deploys); the platform
  # stack reads every project's file, so it fails on null instead of dropping RDS or Mongo
  generated = { for s, _ in local.services : s => try(jsondecode(file("${local.infra_dir}/generated/${s}.json")), null) }
}

output "infra_dir" {
  value = local.infra_dir
}

output "settings" {
  value = local.settings
}

output "catalog" {
  value = local.catalog
}

output "services" {
  value = local.services
}

output "generated" {
  value = local.generated
}
