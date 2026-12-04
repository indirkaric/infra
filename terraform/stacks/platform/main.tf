# Shared infrastructure of one environment (state key <project>/<env>/platform.tfstate):
# network, ECS cluster, Cognito + pre-token Lambda, API Gateway, RDS, MongoDB.
# Every project of the environment is its own stack (../service) on top of these outputs.

module "config" {
  source = "../../modules/config"
  env    = var.env
}

data "aws_caller_identity" "current" {}

locals {
  cfg        = module.config.settings
  name       = "${var.project}-${var.env}"
  account_id = data.aws_caller_identity.current.account_id
  azs        = [for z in local.cfg.az_suffixes : "${var.region}${z}"]

  # Private DNS with the same aliases as development: identity.factory.local,
  # database.factory.local (CNAME to RDS), mongodb.factory.local, ...
  namespace = "${var.project}.local"

  # RDS / MongoDB exist only when a project of this environment needs them
  use_postgres = anytrue([for s, g in module.config.generated : length(g.postgres) > 0])
  use_mongo    = anytrue([for s, g in module.config.generated : length(g.mongo) > 0])

  cognito_issuer = "https://cognito-idp.${var.region}.amazonaws.com/${aws_cognito_user_pool.this.id}"
  ssm_prefix     = "/${var.project}/${var.env}"
}
