# Runbook 03: Policy, Workload Identity (IRSA/OIDC) & Auth Failures

## Symptoms
- GitHub Actions fails in `security-and-policy-gates` (Conftest/OPA violation, Gitleaks finding, or Semgrep error).
- Kubernetes admission rejects a Pod/Deployment (`Kyverno enforce-platform-guardrails`).
- External Secrets Operator reports `SecretSyncedError` or CI fails `aws-actions/configure-aws-credentials`.

## Impact
- Blocked deployments, missing runtime secrets, or inability to push images to ECR.

## Diagnosis
1. **OPA / Conftest failure:** reproduce locally:
   ```bash
   kubectl kustomize deploy/kustomize/overlays/<env> > /tmp/rendered.yaml
   conftest test /tmp/rendered.yaml --policy deploy/policies/k8s_guardrails.rego --all-namespaces
   ```
   Check for: `:latest` or missing image tags, missing CPU/memory limits, `privileged: true`, `allowPrivilegeEscalation: true`, missing `runAsNonRoot: true`, or missing FinOps labels.
2. **Kyverno admission failure:**
   ```bash
   kubectl get events -n platform-<env> --field-selector reason=FailedCreate
   kubectl get clusterpolicy enforce-platform-guardrails -o yaml
   ```
3. **External Secrets / IRSA failure (AWS EKS):**
   ```bash
   kubectl describe externalsecret platform-runtime-secrets -n platform-<env>
   kubectl describe secretstore aws-secretsmanager -n platform-<env>
   kubectl get sa external-secrets-sa -n platform-<env> -o yaml
   ```
4. **GitHub Actions OIDC failure:** verify `AWS_DEPLOY_ROLE_ARN` matches Terraform output `github_actions_role_arn` and the IAM trust policy `sub` matches `repo:<owner>/<repo>:*`.

## Resolution
- Fix policy violations directly in manifests (never disable `--all-namespaces` or set Kyverno to ignore errors globally).
- Ensure `external-secrets-sa` is annotated with `eks.amazonaws.com/role-arn: <external_secrets_role_arn>` from Terraform outputs.
- Ensure `aws_iam_openid_connect_provider` exists for both EKS IRSA and GitHub Actions (`token.actions.githubusercontent.com`).

## Verification & Prevention
- Re-run `./scripts/validate-all.sh` and confirm `ExternalSecret` shows `STATUS: SecretSynced`.
- Never commit static AWS keys (`gitleaks` will block them).
