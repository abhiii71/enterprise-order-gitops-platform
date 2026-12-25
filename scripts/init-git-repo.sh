#!/usr/bin/env bash
set -euo pipefail

# Initializes this repository with clean feature-branch merge commits and tag v1.0.0.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

if [[ -d .git ]]; then
  echo "[git] .git directory already exists; skipping init."
  exit 0
fi

git init -b main
git config user.name "${GIT_USER_NAME:-abhiii71}"
git config user.email "${GIT_USER_EMAIL:-abhishek.work71@gmail.com}"

git add .gitignore .env.example .gitleaks.toml README.md docs/
git commit -m "chore: initialize repository structure and documentation"

git checkout -b feat/core-services-and-web-v1
git add db/ app/ docker-compose.yml
git commit -m "feat: add orders-api, inventory-worker, orders-web, migrations, and compose stack"
git checkout main
git merge --no-ff feat/core-services-and-web-v1 -m "Merge feat/core-services-and-web-v1"

git checkout -b feat/terraform-iac-policies
git add infra/
git commit -m "feat(iac): add modular AWS Terraform and OPA policy guardrails"
git checkout main
git merge --no-ff feat/terraform-iac-policies -m "Merge feat/terraform-iac-policies"

git checkout -b feat/gitops-devsecops-automation
git add deploy/ gitops/ .github/ scripts/
git commit -m "feat(gitops): add Kustomize, Argo CD, observability, CI/CD, and automation scripts"
git checkout main
git merge --no-ff feat/gitops-devsecops-automation -m "Merge feat/gitops-devsecops-automation"

git tag -a v1.0.0 -m "Release v1.0.0: unified Enterprise Order GitOps Platform"

echo "[git] Repository initialized with clean branch history and tag v1.0.0:"
git log --graph --oneline --decorate -n 15
echo ""
echo "Push to GitHub:"
echo "  git remote add origin https://github.com/abhiii71/enterprise-order-gitops-platform.git"
echo "  git push -u origin main --tags"
