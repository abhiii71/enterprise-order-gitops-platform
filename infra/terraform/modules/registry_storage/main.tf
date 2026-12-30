variable "project_name" { type = string }
variable "name_prefix" { type = string }
variable "mandatory_tags" { type = map(string) }

locals {
  services = toset(["orders-api", "inventory-worker", "orders-web"])
}

# Shared ECR repositories across dev/staging/prod so every environment promotes the exact same immutable digest.
resource "aws_ecr_repository" "services" {
  for_each             = local.services
  name                 = "${var.project_name}/${each.key}"
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = var.mandatory_tags
}

resource "aws_ecr_lifecycle_policy" "services" {
  for_each   = aws_ecr_repository.services
  repository = each.value.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep last 20 tagged images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 20
        }
        action = { type = "expire" }
      }
    ]
  })
}

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "sbom_artifacts" {
  bucket = "${var.name_prefix}-sbom-${data.aws_caller_identity.current.account_id}"
  tags   = var.mandatory_tags
}

resource "aws_s3_bucket_versioning" "sbom_artifacts" {
  bucket = aws_s3_bucket.sbom_artifacts.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "sbom_artifacts" {
  bucket = aws_s3_bucket.sbom_artifacts.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "sbom_artifacts" {
  bucket                  = aws_s3_bucket.sbom_artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

output "repository_urls" {
  value = { for k, v in aws_ecr_repository.services : k => v.repository_url }
}

output "repository_arns" {
  value = { for k, v in aws_ecr_repository.services : k => v.arn }
}

output "sbom_bucket_name" {
  value = aws_s3_bucket.sbom_artifacts.id
}
