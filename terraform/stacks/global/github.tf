# GitHub Actions deploys (account-wide): each service repo's `deploy` workflow assumes
# factory-github-deploy through OIDC (no access keys) and runs `./infra.sh ci-deploy <svc>`.
# Trusted: the GitHub environments dev, prod, ... (one per envs/<env>/) of every project in services.json.
# Repo = services.json "repo", default <github_owner>/<svc>. In each repo, environment "prod" needs a
# required reviewer and every environment should allow only the main branch.
#
# The role applies terraform/stacks/service, which creates the task role and its inline policies,
# so it can write IAM roles named <project>-* - only the trusted refs above can reach it.

variable "github_owner" {
  type    = string
  default = "indirkaric"
}

variable "github_owner_id" {
  description = "Numeric id of the owner (gh api users/<owner> -q .id), part of GitHub's immutable OIDC subject"
  type        = string
  default     = "63605171"
}

locals {
  github_repos = sort([for s, c in local.catalog : try(c.repo, "${var.github_owner}/${s}")])
  # the deploy job always runs in a GitHub environment named like the AWS env (envs/<env>/). The token's
  # subject is either repo:<owner>/<repo>:environment:<env> or, for repos with GitHub's immutable
  # subject (the default for new repos), repo:<owner>@<owner id>/<repo>@<repo id>:environment:<env>;
  # the owner id is pinned, the repo id matched by * (StringLike)
  github_envs = sort(distinct([for f in fileset("${path.module}/../../../envs", "*/env.json") : dirname(f)]))
  github_subjects = flatten([for r in local.github_repos : [
    for e in local.github_envs : [
      "repo:${r}:environment:${e}",
      "repo:${split("/", r)[0]}@${var.github_owner_id}/${split("/", r)[1]}@*:environment:${e}",
    ]
  ]])
  account_id = data.aws_caller_identity.current.account_id
  arn_prefix = "arn:aws"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "github_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.github_subjects
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name                 = "${var.project}-github-deploy"
  assume_role_policy   = data.aws_iam_policy_document.github_assume.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "github_deploy" {
  # terraform state (every environment) + scheduler/infra.zip is not touched by ci-deploy
  statement {
    sid       = "StateBuckets"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketVersioning"]
    resources = ["${local.arn_prefix}:s3:::${var.project}-tfstate-${local.account_id}-*"]
  }
  statement {
    sid       = "StateObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.arn_prefix}:s3:::${var.project}-tfstate-${local.account_id}-*/*"]
  }

  # images
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPush"
    actions = [
      "ecr:DescribeRepositories", "ecr:ListTagsForResource", "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages",
      "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage",
    ]
    resources = ["${local.arn_prefix}:ecr:${var.region}:${local.account_id}:repository/${var.project}/*"]
  }

  # stacks/service: ECS service + task definitions, run db-init, wait for stable
  statement {
    sid = "Ecs"
    actions = [
      "ecs:Describe*", "ecs:List*", "ecs:RegisterTaskDefinition", "ecs:DeregisterTaskDefinition",
      "ecs:CreateService", "ecs:UpdateService", "ecs:DeleteService", "ecs:RunTask",
      "ecs:TagResource", "ecs:UntagResource",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "PassFactoryRoles"
    actions   = ["iam:PassRole"]
    resources = ["${local.arn_prefix}:iam::${local.account_id}:role/${var.project}-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }
  statement {
    sid = "TaskRoles"
    actions = [
      "iam:GetRole", "iam:CreateRole", "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
      "iam:GetRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:ListInstanceProfilesForRole",
    ]
    resources = ["${local.arn_prefix}:iam::${local.account_id}:role/${var.project}-*"]
  }

  # Cloud Map, API Gateway routes, logs, SSM secrets + image tags, service S3 bucket
  statement {
    sid       = "CloudMap"
    actions   = ["servicediscovery:*", "route53:GetHostedZone", "route53:ListHostedZonesByName", "route53:ChangeResourceRecordSets", "route53:GetChange", "route53:ListResourceRecordSets"]
    resources = ["*"]
  }
  statement {
    sid       = "ApiGateway"
    actions   = ["apigateway:GET", "apigateway:POST", "apigateway:PATCH", "apigateway:PUT", "apigateway:DELETE"]
    resources = ["${local.arn_prefix}:apigateway:${var.region}::/apis/*"]
  }
  statement {
    sid       = "Logs"
    actions   = ["logs:*"]
    resources = ["${local.arn_prefix}:logs:${var.region}:${local.account_id}:log-group:/${var.project}/*"]
  }
  statement {
    sid       = "LogsDescribe"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
  }
  statement {
    sid       = "Ssm"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:PutParameter", "ssm:DeleteParameter", "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource"]
    resources = ["${local.arn_prefix}:ssm:${var.region}:${local.account_id}:parameter/${var.project}/*"]
  }
  statement {
    sid       = "SsmDescribe"
    actions   = ["ssm:DescribeParameters"]
    resources = ["*"]
  }
  statement {
    sid       = "ServiceBuckets"
    actions   = ["s3:*"]
    resources = ["${local.arn_prefix}:s3:::${var.project}-*-*-${local.account_id}", "${local.arn_prefix}:s3:::${var.project}-*-*-${local.account_id}/*"]
  }
  statement {
    sid       = "Read"
    actions   = ["sts:GetCallerIdentity", "ec2:Describe*", "kms:Decrypt"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "deploy"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy.json
}

output "github_deploy_role_arn" {
  value = aws_iam_role.github_deploy.arn
}
