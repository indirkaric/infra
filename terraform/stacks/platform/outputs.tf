# Read by every service stack (terraform_remote_state)

output "name" {
  value = local.name
}

output "namespace" {
  value = local.namespace
}

output "namespace_id" {
  value = aws_service_discovery_private_dns_namespace.this.id
}

output "ssm_prefix" {
  value = local.ssm_prefix
}

output "vpc_id" {
  value = aws_vpc.this.id
}

output "public_subnets" {
  value = aws_subnet.public[*].id
}

output "services_security_group" {
  value = aws_security_group.services.id
}

output "cluster" {
  value = aws_ecs_cluster.this.name
}

output "cluster_arn" {
  value = aws_ecs_cluster.this.arn
}

output "exec_role_arn" {
  value = aws_iam_role.exec.arn
}

output "ops_log_group" {
  value = aws_cloudwatch_log_group.ops.name
}

output "api_id" {
  value = aws_apigatewayv2_api.this.id
}

output "vpc_link_id" {
  value = aws_apigatewayv2_vpc_link.this.id
}

output "authorizer_id" {
  value = aws_apigatewayv2_authorizer.cognito.id
}

output "api_url" {
  value = local.cfg.enable_custom_domain ? "https://${local.api_host}" : aws_apigatewayv2_api.this.api_endpoint
}

output "cognito_issuer" {
  value = local.cognito_issuer
}

output "cognito_user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "cognito_client_id" {
  value = aws_cognito_user_pool_client.web.id
}

output "cognito_hosted_ui" {
  value = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.region}.amazoncognito.com"
}

output "rds_address" {
  value = local.use_postgres ? aws_db_instance.pg[0].address : ""
}

output "rds_identifier" {
  value = local.use_postgres ? aws_db_instance.pg[0].identifier : ""
}

output "pg_master_ssm_arn" {
  value = local.use_postgres ? aws_ssm_parameter.pg_master[0].arn : ""
}

output "mongo_root_ssm_name" {
  value = local.use_mongo ? aws_ssm_parameter.mongo_root[0].name : ""
}

output "sql_task" {
  description = "psql task with the master password; infra.sh sql runs it with a command override"
  value       = local.use_postgres ? aws_ecs_task_definition.psql[0].family : ""
}
