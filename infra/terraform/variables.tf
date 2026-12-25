variable "project_name" {
  type    = string
  default = "enterprise-order-gitops-platform"
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be dev, staging, or prod."
  }
}

variable "region" {
  type        = string
  description = "AWS region. Defaults to ap-south-1 (Mumbai) for low latency in India; override in .tfvars for us-east-1 or others."
  default     = "ap-south-1"
}

variable "cost_center" {
  type    = string
  default = "cc-platform-devops"
}

variable "network_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "kubernetes_version" {
  type    = string
  default = "1.31"
}

variable "node_instance_types" {
  type    = list(string)
  default = ["t3.medium"]
}

variable "compute_desired_replicas" {
  type    = number
  default = 2
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "redis_node_type" {
  type    = string
  default = "cache.t4g.micro"
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "monthly_budget_usd" {
  type    = number
  default = 300
}

variable "budget_alert_email" {
  type        = string
  description = "Email address for AWS Budget alerts (80% actual spend threshold)."
  default     = "alerts@example.com"
}

variable "github_repo" {
  type        = string
  description = "GitHub repository in owner/repo format for OIDC trust policy."
  default     = "abhiii71/enterprise-order-gitops-platform"
}

variable "enable_github_oidc_provider" {
  type        = bool
  description = "Set true to create the GitHub Actions OIDC provider (false if your AWS account already has one)."
  default     = true
}
