# Cognito replaces Keycloak. ESSENTIALS tier (free up to 10,000 MAU) is needed for the V2 trigger
# that also customizes the access token (scopesToAdd).

resource "aws_cognito_user_pool" "this" {
  name                = local.name
  user_pool_tier      = "ESSENTIALS"
  deletion_protection = "INACTIVE"

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  username_configuration {
    case_sensitive = false
  }

  password_policy {
    minimum_length                   = 10
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = false
    temporary_password_validity_days = 7
  }

  admin_create_user_config {
    allow_admin_create_user_only = true # users come from identity, no self sign-up
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  schema {
    name                = "email"
    attribute_data_type = "String"
    required            = true
    mutable             = true
    string_attribute_constraints {
      min_length = 3
      max_length = 255
    }
  }

  lambda_config {
    pre_token_generation_config {
      lambda_arn     = aws_lambda_function.pre_token.arn
      lambda_version = "V2_0"
    }
  }
}

resource "aws_cognito_user_pool_domain" "this" {
  domain       = "${var.project}-${var.env}-${local.account_id}"
  user_pool_id = aws_cognito_user_pool.this.id
}

# Public client for the web app: authorization code + PKCE; password auth only for scripts/tests.
resource "aws_cognito_user_pool_client" "web" {
  name         = "${local.name}-web"
  user_pool_id = aws_cognito_user_pool.this.id

  generate_secret                      = false
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls                        = local.cfg.cognito_callback_urls
  logout_urls                          = local.cfg.cognito_logout_urls

  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_USER_PASSWORD_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH",
  ]

  access_token_validity  = 60
  id_token_validity      = 60
  refresh_token_validity = 30
  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "days"
  }

  prevent_user_existence_errors = "ENABLED"
  enable_token_revocation       = true
}

# ---------------- pre-token Lambda (in the VPC, calls identity privately) ----------------

data "archive_file" "pre_token" {
  type        = "zip"
  source_dir  = "${module.config.infra_dir}/lambda/pre-token"
  output_path = "${path.module}/.build/pre-token.zip"
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "pre_token" {
  name               = "${local.name}-pre-token"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "pre_token_vpc" {
  role       = aws_iam_role.pre_token.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_cloudwatch_log_group" "pre_token" {
  name              = "/aws/lambda/${local.name}-pre-token"
  retention_in_days = local.cfg.log_retention_days
}

resource "aws_lambda_function" "pre_token" {
  function_name    = "${local.name}-pre-token"
  role             = aws_iam_role.pre_token.arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  filename         = data.archive_file.pre_token.output_path
  source_code_hash = data.archive_file.pre_token.output_base64sha256
  timeout          = 5
  memory_size      = 256

  vpc_config {
    subnet_ids         = aws_subnet.isolated[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  environment {
    variables = {
      IDENTITY_URL          = "http://identity.${local.namespace}:${module.config.catalog["identity"].port}/identity/"
      CALLER_ID             = local.cfg.identity_caller_id
      REQUIRE_IDENTITY_USER = tostring(local.cfg.require_identity_user)
    }
  }

  depends_on = [aws_cloudwatch_log_group.pre_token, aws_iam_role_policy_attachment.pre_token_vpc]
}

resource "aws_lambda_permission" "cognito" {
  statement_id  = "AllowCognito"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.pre_token.function_name
  principal     = "cognito-idp.amazonaws.com"
  source_arn    = aws_cognito_user_pool.this.arn
}
