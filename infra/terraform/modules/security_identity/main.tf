variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "eks_oidc_provider_arn" { type = string }
variable "eks_oidc_provider_url" { type = string }
variable "runtime_secret_arn" { type = string }
variable "ecr_repository_arns" { type = list(string) }
variable "github_repo" { type = string }
variable "enable_github_oidc_provider" { type = bool }
variable "mandatory_tags" { type = map(string) }

locals {
  oidc_host = replace(var.eks_oidc_provider_url, "https://", "")
}

# --- AWS Load Balancer Controller IRSA Role ---
resource "aws_iam_policy" "alb_controller" {
  name        = "${var.name_prefix}-alb-controller-policy"
  description = "Least-privilege IAM policy for AWS Load Balancer Controller"
  policy      = file("${path.module}/alb-controller-iam-policy.json")
  tags        = var.mandatory_tags
}

resource "aws_iam_role" "alb_controller" {
  name = "${var.name_prefix}-alb-controller-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.eks_oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_host}:aud" = "sts.amazonaws.com"
          "${local.oidc_host}:sub" = "system:serviceaccount:kube-system:aws-load-balancer-controller"
        }
      }
    }]
  })
  tags = var.mandatory_tags
}

resource "aws_iam_role_policy_attachment" "alb_controller" {
  role       = aws_iam_role.alb_controller.name
  policy_arn = aws_iam_policy.alb_controller.arn
}

# --- External Secrets Operator IRSA Role ---
resource "aws_iam_policy" "external_secrets" {
  name        = "${var.name_prefix}-eso-secrets-policy"
  description = "Scoped Secrets Manager read access for External Secrets Operator"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = [var.runtime_secret_arn]
    }]
  })
  tags = var.mandatory_tags
}

resource "aws_iam_role" "external_secrets" {
  name = "${var.name_prefix}-eso-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.eks_oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_host}:aud" = "sts.amazonaws.com"
          "${local.oidc_host}:sub" = "system:serviceaccount:platform-${var.environment}:external-secrets-sa"
        }
      }
    }]
  })
  tags = var.mandatory_tags
}

resource "aws_iam_role_policy_attachment" "external_secrets" {
  role       = aws_iam_role.external_secrets.name
  policy_arn = aws_iam_policy.external_secrets.arn
}

# --- GitHub Actions OIDC Provider & CI Deploy Role (zero static AWS keys) ---
resource "aws_iam_openid_connect_provider" "github" {
  count           = var.enable_github_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
  tags            = var.mandatory_tags
}

data "aws_iam_openid_connect_provider" "github_existing" {
  count = var.enable_github_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  github_oidc_arn = var.enable_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github_existing[0].arn
}

resource "aws_iam_role" "github_actions" {
  name = "${var.name_prefix}-gha-deploy-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.github_oidc_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = [
            "repo:${var.github_repo}:ref:refs/heads/main",
            "repo:${var.github_repo}:ref:refs/tags/v*",
          ]
        }
      }
    }]
  })
  tags = var.mandatory_tags
}

resource "aws_iam_policy" "github_actions_ecr" {
  name        = "${var.name_prefix}-gha-ecr-push"
  description = "Allow GitHub Actions to authenticate and push immutable images to platform ECR repos"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:CompleteLayerUpload",
          "ecr:InitiateLayerUpload",
          "ecr:PutImage",
          "ecr:UploadLayerPart",
          "ecr:BatchGetImage",
        ]
        Resource = var.ecr_repository_arns
      }
    ]
  })
  tags = var.mandatory_tags
}

resource "aws_iam_role_policy_attachment" "github_actions_ecr" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions_ecr.arn
}

output "alb_controller_role_arn" { value = aws_iam_role.alb_controller.arn }
output "external_secrets_role_arn" { value = aws_iam_role.external_secrets.arn }
output "github_actions_role_arn" { value = aws_iam_role.github_actions.arn }
