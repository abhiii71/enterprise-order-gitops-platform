package terraform.guardrails

import rego.v1

required_tags := {"project", "environment", "cost_center", "managed_by"}

deny contains msg if {
  rc := input.resource_changes[_]
  rc.change.actions[_] in {"create", "update"}
  after := rc.change.after
  after != null
  tags := object.get(after, "tags_all", object.get(after, "tags", null))
  tags != null
  provided := {k | tags[k]}
  missing := required_tags - provided
  count(missing) > 0
  msg := sprintf("FinOps violation: '%s' missing mandatory tags %v", [rc.address, missing])
}

deny contains msg if {
  rc := input.resource_changes[_]
  rc.type == "aws_db_instance"
  rc.change.after.publicly_accessible == true
  msg := sprintf("Security violation: RDS instance '%s' must not be publicly accessible", [rc.address])
}

deny contains msg if {
  rc := input.resource_changes[_]
  rc.type == "aws_db_instance"
  rc.change.after.storage_encrypted == false
  msg := sprintf("Security violation: RDS instance '%s' must enable storage encryption", [rc.address])
}

deny contains msg if {
  rc := input.resource_changes[_]
  rc.type == "aws_ecr_repository"
  rc.change.after.image_tag_mutability != "IMMUTABLE"
  msg := sprintf("Supply-chain violation: ECR repo '%s' must use IMMUTABLE tags", [rc.address])
}
