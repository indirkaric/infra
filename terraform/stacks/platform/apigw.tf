# HTTP API (about 1 USD per million requests, VPC link free) -> Cloud Map -> ECS task. No ALB
# Routes (ANY /<service>/{proxy+}) are created by each service stack on this API.
# (~18 USD/month saved). Every route needs a Cognito JWT, and the internal trust headers are
# removed, so `service-communication-id` / `user-id` only ever come from inside the VPC.

locals {
  api_host = var.env == "prod" ? "api.${local.cfg.domain_name}" : "api-${var.env}.${local.cfg.domain_name}"
}

resource "aws_apigatewayv2_api" "this" {
  name          = local.name
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins     = local.cfg.cors_allow_origins
    allow_methods     = ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    allow_headers     = ["authorization", "content-type", "correlation-id"]
    expose_headers    = ["correlation-id", "content-disposition"]
    allow_credentials = true
    max_age           = 3600
  }
}

resource "aws_apigatewayv2_vpc_link" "this" {
  name               = local.name
  subnet_ids         = aws_subnet.public[*].id
  security_group_ids = [aws_security_group.vpc_link.id]
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.this.id
  name             = "cognito"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]

  jwt_configuration {
    issuer   = local.cognito_issuer
    audience = [aws_cognito_user_pool_client.web.id]
  }
}

resource "aws_cloudwatch_log_group" "api" {
  name              = "/${var.project}/${var.env}/api-gateway"
  retention_in_days = local.cfg.log_retention_days
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.this.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit  = local.cfg.api_throttle_rate
    throttling_burst_limit = local.cfg.api_throttle_burst
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId        = "$context.requestId", ip = "$context.identity.sourceIp", method = "$context.httpMethod",
      path             = "$context.path", status = "$context.status", latency = "$context.responseLatency",
      integrationError = "$context.integrationErrorMessage", authError = "$context.authorizer.error",
      user             = "$context.authorizer.claims.user_id"
    })
  }
}

# ---------------- custom domain api[-<env>].indirkaric.site (enable_custom_domain = true) ----------------

data "aws_route53_zone" "this" {
  count        = local.cfg.enable_custom_domain ? 1 : 0
  name         = local.cfg.domain_name
  private_zone = false
}

resource "aws_acm_certificate" "api" {
  count             = local.cfg.enable_custom_domain ? 1 : 0
  domain_name       = local.api_host
  validation_method = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "api_validation" {
  for_each = local.cfg.enable_custom_domain ? {
    for o in aws_acm_certificate.api[0].domain_validation_options : o.domain_name => o
  } : {}
  zone_id         = data.aws_route53_zone.this[0].zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 300
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "api" {
  count                   = local.cfg.enable_custom_domain ? 1 : 0
  certificate_arn         = aws_acm_certificate.api[0].arn
  validation_record_fqdns = [for r in aws_route53_record.api_validation : r.fqdn]
}

resource "aws_apigatewayv2_domain_name" "api" {
  count       = local.cfg.enable_custom_domain ? 1 : 0
  domain_name = local.api_host
  domain_name_configuration {
    certificate_arn = aws_acm_certificate_validation.api[0].certificate_arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }
}

resource "aws_apigatewayv2_api_mapping" "api" {
  count       = local.cfg.enable_custom_domain ? 1 : 0
  api_id      = aws_apigatewayv2_api.this.id
  domain_name = aws_apigatewayv2_domain_name.api[0].id
  stage       = aws_apigatewayv2_stage.default.id
}

resource "aws_route53_record" "api" {
  count   = local.cfg.enable_custom_domain ? 1 : 0
  zone_id = data.aws_route53_zone.this[0].zone_id
  name    = local.api_host
  type    = "A"
  alias {
    name                   = aws_apigatewayv2_domain_name.api[0].domain_name_configuration[0].target_domain_name
    zone_id                = aws_apigatewayv2_domain_name.api[0].domain_name_configuration[0].hosted_zone_id
    evaluate_target_health = false
  }
}
