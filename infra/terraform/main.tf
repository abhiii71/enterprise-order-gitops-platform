locals {
  name_prefix = "${var.project_name}-${var.environment}"
  mandatory_tags = {
    project     = var.project_name
    environment = var.environment
    cost_center = var.cost_center
    managed_by  = "terraform"
  }
}

module "network" {
  source         = "./modules/network"
  name_prefix    = local.name_prefix
  cluster_name   = "${local.name_prefix}-eks"
  network_cidr   = var.network_cidr
  environment    = var.environment
  mandatory_tags = local.mandatory_tags
}

module "cluster" {
  source              = "./modules/cluster"
  name_prefix         = local.name_prefix
  cluster_name        = "${local.name_prefix}-eks"
  environment         = var.environment
  kubernetes_version  = var.kubernetes_version
  vpc_id              = module.network.vpc_id
  private_subnet_ids  = module.network.private_app_subnet_ids
  node_instance_types = var.node_instance_types
  desired_size        = var.compute_desired_replicas
  log_retention_days  = var.log_retention_days
  mandatory_tags      = local.mandatory_tags
}

module "registry_storage" {
  source         = "./modules/registry_storage"
  project_name   = var.project_name
  name_prefix    = local.name_prefix
  mandatory_tags = local.mandatory_tags
}

module "database" {
  source                   = "./modules/database"
  name_prefix              = local.name_prefix
  environment              = var.environment
  vpc_id                   = module.network.vpc_id
  private_db_subnet_ids    = module.network.private_db_subnet_ids
  eks_node_security_grp_id = module.cluster.node_security_group_id
  db_instance_class        = var.db_instance_class
  redis_node_type          = var.redis_node_type
  mandatory_tags           = local.mandatory_tags
}

module "security_identity" {
  source                      = "./modules/security_identity"
  name_prefix                 = local.name_prefix
  environment                 = var.environment
  eks_oidc_provider_arn       = module.cluster.oidc_provider_arn
  eks_oidc_provider_url       = module.cluster.oidc_provider_url
  runtime_secret_arn          = module.database.runtime_secret_arn
  ecr_repository_arns         = values(module.registry_storage.repository_arns)
  github_repo                 = var.github_repo
  enable_github_oidc_provider = var.enable_github_oidc_provider
  mandatory_tags              = local.mandatory_tags
}

module "observability" {
  source             = "./modules/observability"
  name_prefix        = local.name_prefix
  log_retention_days = var.log_retention_days
  monthly_budget_usd = var.monthly_budget_usd
  budget_alert_email = var.budget_alert_email
  mandatory_tags     = local.mandatory_tags
}
