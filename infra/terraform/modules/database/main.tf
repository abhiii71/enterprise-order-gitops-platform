variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "vpc_id" { type = string }
variable "private_db_subnet_ids" { type = list(string) }
variable "eks_node_security_grp_id" { type = string }
variable "db_instance_class" { type = string }
variable "redis_node_type" { type = string }
variable "mandatory_tags" { type = map(string) }

resource "random_password" "redis_auth" {
  length  = 32
  special = false
}

resource "aws_db_subnet_group" "postgres" {
  name       = "${var.name_prefix}-pg-subnets"
  subnet_ids = var.private_db_subnet_ids
  tags       = var.mandatory_tags
}

resource "aws_security_group" "postgres" {
  name        = "${var.name_prefix}-pg-sg"
  description = "Allow PostgreSQL from EKS nodes only"
  vpc_id      = var.vpc_id
  tags        = merge(var.mandatory_tags, { Name = "${var.name_prefix}-pg-sg" })
}

resource "aws_vpc_security_group_ingress_rule" "postgres_from_eks" {
  security_group_id            = aws_security_group.postgres.id
  referenced_security_group_id = var.eks_node_security_grp_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_db_instance" "postgres" {
  identifier                  = "${var.name_prefix}-pg"
  engine                      = "postgres"
  engine_version              = "16.6"
  instance_class              = var.db_instance_class
  allocated_storage           = 20
  max_allocated_storage       = 100
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "orders_db"
  username                    = "orders_app"
  manage_master_user_password = true
  multi_az                    = var.environment == "prod"
  publicly_accessible         = false
  db_subnet_group_name        = aws_db_subnet_group.postgres.name
  vpc_security_group_ids      = [aws_security_group.postgres.id]
  backup_retention_period     = var.environment == "prod" ? 7 : 1
  deletion_protection         = var.environment == "prod"
  skip_final_snapshot         = var.environment != "prod"
  final_snapshot_identifier   = var.environment == "prod" ? "${var.name_prefix}-pg-final" : null
  tags                        = var.mandatory_tags
}

resource "aws_elasticache_subnet_group" "redis" {
  name       = "${var.name_prefix}-redis-subnets"
  subnet_ids = var.private_db_subnet_ids
  tags       = var.mandatory_tags
}

resource "aws_security_group" "redis" {
  name        = "${var.name_prefix}-redis-sg"
  description = "Allow Redis from EKS nodes only"
  vpc_id      = var.vpc_id
  tags        = merge(var.mandatory_tags, { Name = "${var.name_prefix}-redis-sg" })
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_eks" {
  security_group_id            = aws_security_group.redis.id
  referenced_security_group_id = var.eks_node_security_grp_id
  from_port                    = 6379
  to_port                      = 6379
  ip_protocol                  = "tcp"
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id       = "order-plat-${var.environment}-redis"
  description                = "Order platform Redis cache (${var.environment})"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = var.redis_node_type
  num_cache_clusters         = var.environment == "prod" ? 2 : 1
  automatic_failover_enabled = var.environment == "prod"
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  auth_token                 = random_password.redis_auth.result
  subnet_group_name          = aws_elasticache_subnet_group.redis.name
  security_group_ids         = [aws_security_group.redis.id]
  tags                       = var.mandatory_tags
}

data "aws_secretsmanager_secret_version" "rds_master" {
  secret_id = aws_db_instance.postgres.master_user_secret[0].secret_arn
}

resource "aws_secretsmanager_secret" "runtime" {
  name                    = "${var.name_prefix}/runtime"
  description             = "Runtime DATABASE_URL and REDIS_URL synced into EKS via External Secrets Operator"
  recovery_window_in_days = var.environment == "prod" ? 7 : 0
  tags                    = var.mandatory_tags
}

resource "aws_secretsmanager_secret_version" "runtime" {
  secret_id = aws_secretsmanager_secret.runtime.id
  secret_string = jsonencode({
    DATABASE_URL = "postgresql://${jsondecode(data.aws_secretsmanager_secret_version.rds_master.secret_string)["username"]}:${urlencode(jsondecode(data.aws_secretsmanager_secret_version.rds_master.secret_string)["password"])}@${aws_db_instance.postgres.address}:${aws_db_instance.postgres.port}/${aws_db_instance.postgres.db_name}?sslmode=require"
    REDIS_URL    = "rediss://:${random_password.redis_auth.result}@${aws_elasticache_replication_group.redis.primary_endpoint_address}:6379/0"
  })
}

output "rds_endpoint" { value = aws_db_instance.postgres.endpoint }
output "redis_primary_endpoint" { value = aws_elasticache_replication_group.redis.primary_endpoint_address }
output "runtime_secret_arn" { value = aws_secretsmanager_secret.runtime.arn }
