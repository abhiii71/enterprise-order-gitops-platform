# FinOps & Cost Governance

- **Mandatory Tags (Terraform):** Applied globally via AWS provider `default_tags` and verified by `infra/terraform/policies/terraform_guardrails.rego` (`project`, `environment`, `cost_center`, `managed_by`).
- **Mandatory Labels (Kubernetes):** Applied via Kustomize `labels:` (`includeSelectors: false`, `includeTemplates: true`) and enforced by both OPA/Conftest and Kyverno (`app.kubernetes.io/part-of`, `finops.platform.io/project`, `finops.platform.io/cost-center`, `finops.platform.io/managed-by`, `finops.platform.io/environment`).
- **Environment Rightsizing:**
  - `dev` / `staging`: single NAT Gateway, EKS `SPOT` worker nodes, single-AZ RDS & ElastiCache, 14-day log retention.
  - `prod`: dual-AZ NAT Gateways, `ON_DEMAND` EKS nodes, Multi-AZ RDS PostgreSQL, 2-node ElastiCache Redis with automatic failover, 30-day log retention.
- **ECR Lifecycle Policies:** Automatically expire untagged images after 7 days and retain the last 20 tagged images.
- **Budget Alerts:** `aws_budgets_budget` alerts via email at 80% of monthly actual spend (`monthly_budget_usd` per `.tfvars`).
