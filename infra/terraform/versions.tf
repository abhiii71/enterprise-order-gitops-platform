terraform {
  required_version = ">= 1.7.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # Uncomment when deploying to AWS after creating your S3 state bucket:
  # backend "s3" {
  #   bucket       = "enterprise-order-gitops-tfstate-<account-id>"
  #   key          = "platform/terraform.tfstate"
  #   region       = "ap-south-1"
  #   encrypt      = true
  #   use_lockfile = true # Native S3 locking (Terraform >= 1.10); or set dynamodb_table = "tfstate-locks"
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = local.mandatory_tags
  }
}
