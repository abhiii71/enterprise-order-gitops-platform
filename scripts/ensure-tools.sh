#!/usr/bin/env bash
set -euo pipefail

need_cmd() { command -v "$1" >/dev/null 2>&1; }

install_terraform() {
  local os arch ver zip_url tmp
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) echo "[tools] Unsupported arch: $arch" >&2; exit 1 ;;
  esac
  ver="${TERRAFORM_VERSION:-1.10.5}"
  zip_url="https://releases.hashicorp.com/terraform/${ver}/terraform_${ver}_${os}_${arch}.zip"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  echo "[tools] Installing terraform ${ver} (${os}/${arch})..."
  curl -fsSL "$zip_url" -o "$tmp/tf.zip"
  unzip -q "$tmp/tf.zip" -d "$tmp"
  if need_cmd sudo; then
    sudo install -m 0755 "$tmp/terraform" /usr/local/bin/terraform
  else
    mkdir -p "$HOME/.local/bin"
    install -m 0755 "$tmp/terraform" "$HOME/.local/bin/terraform"
    export PATH="$HOME/.local/bin:$PATH"
  fi
}

if ! need_cmd terraform; then
  if need_cmd curl && need_cmd unzip; then
    install_terraform
  else
    echo "[tools] curl and unzip are required to auto-install terraform." >&2
    exit 1
  fi
fi

terraform version
