output "platform_labels" {
  value = local.mandatory_tags
}

output "vpc_id" {
  value = module.network.vpc_id
}

output "private_app_subnet_ids" {
  value = module.network.private_app_subnet_ids
}

output "eks_cluster_name" {
  value = module.cluster.cluster_name
}

output "eks_cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "eks_oidc_provider_arn" {
  value = module.cluster.oidc_provider_arn
}

output "ecr_repository_urls" {
  value = module.registry_storage.repository_urls
}

output "sbom_bucket_name" {
  value = module.registry_storage.sbom_bucket_name
}

output "rds_endpoint" {
  value = module.database.rds_endpoint
}

output "redis_primary_endpoint" {
  value = module.database.redis_primary_endpoint
}

output "runtime_secret_arn" {
  value = module.database.runtime_secret_arn
}

output "alb_controller_role_arn" {
  value = module.security_identity.alb_controller_role_arn
}

output "external_secrets_role_arn" {
  value = module.security_identity.external_secrets_role_arn
}

output "github_actions_role_arn" {
  value = module.security_identity.github_actions_role_arn
}

output "platform_log_group_name" {
  value = module.observability.log_group_name
}
