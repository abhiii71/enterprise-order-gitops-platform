package k8s.guardrails

import rego.v1

required_finops_labels := {
  "app.kubernetes.io/part-of",
  "finops.platform.io/project",
  "finops.platform.io/cost-center",
  "finops.platform.io/managed-by",
  "finops.platform.io/environment",
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  endswith(container.image, ":latest")
  msg := sprintf("Policy violation: %s '%s' container '%s' uses mutable ':latest' tag", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  not contains(container.image, ":")
  msg := sprintf("Policy violation: %s '%s' container '%s' is missing an explicit image tag", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  not container.resources.limits.memory
  msg := sprintf("FinOps violation: %s '%s' container '%s' missing memory limit", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  not container.resources.limits.cpu
  msg := sprintf("FinOps violation: %s '%s' container '%s' missing CPU limit", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  container.securityContext.privileged == true
  msg := sprintf("Security violation: %s '%s' container '%s' must not run privileged", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  container := input.spec.template.spec.containers[_]
  container.securityContext.allowPrivilegeEscalation == true
  msg := sprintf("Security violation: %s '%s' container '%s' must set allowPrivilegeEscalation: false", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet", "Job"}
  pod_sc := object.get(input.spec.template.spec, "securityContext", {})
  object.get(pod_sc, "runAsNonRoot", false) != true
  container := input.spec.template.spec.containers[_]
  c_sc := object.get(container, "securityContext", {})
  object.get(c_sc, "runAsNonRoot", false) != true
  msg := sprintf("Security violation: %s '%s' container '%s' must run as non-root (runAsNonRoot: true)", [input.kind, input.metadata.name, container.name])
}

deny contains msg if {
  input.kind in {"Deployment", "StatefulSet"}
  labels := object.get(input.metadata, "labels", {})
  provided := {k | labels[k]}
  missing := required_finops_labels - provided
  count(missing) > 0
  msg := sprintf("FinOps violation: %s '%s' missing required labels %v", [input.kind, input.metadata.name, missing])
}
