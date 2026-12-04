# Account-wide, shared by every environment (state <project>-tfstate-<account>-global, key <project>/global.tfstate):
# one ECR repository per project in services.json. An image is built once and the same tag can be
# promoted from dev to prod. Environment stacks never create or delete repositories.

locals {
  catalog = jsondecode(file("${path.module}/../../../services.json"))
}

resource "aws_ecr_repository" "svc" {
  for_each             = local.catalog
  name                 = "${var.project}/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = false
  }
}

resource "aws_ecr_lifecycle_policy" "svc" {
  for_each   = aws_ecr_repository.svc
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "keep the last 15 images (shared by all environments)"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 15 }
      action       = { type = "expire" }
    }]
  })
}

output "ecr_repositories" {
  value = { for s, r in aws_ecr_repository.svc : s => r.repository_url }
}
