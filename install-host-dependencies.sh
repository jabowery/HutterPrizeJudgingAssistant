#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/docker-service.sh"

usage() {
  cat <<'EOF'
Usage: sudo ./install-host-dependencies.sh [--tools-only]

Install trusted host-side dependencies used by the judging system, including
Docker Engine when its system service is absent. --tools-only installs the
ordinary tools without changing Docker (for rootless hosts). Requires root.
EOF
}

if (( $# == 1 )) && [[ "$1" == -h || "$1" == --help ]]; then
  usage
  exit 0
fi
if (( $# == 1 )) && [[ "$1" == --tools-and-cache-session ]]; then
  # Internal rootless-run handoff. Keep package-manager output and stdin
  # separate from the cache request/reply protocol.
  "${BASH_SOURCE[0]}" --tools-only </dev/null >&2
  exec "$(dirname -- "${BASH_SOURCE[0]}")/cold-cache-host-helper.sh" --session
fi
tools_only=false
if [[ "$#" == 1 && "$1" == --tools-only ]]; then
  tools_only=true
elif (( $# != 0 )); then
  echo "error: unknown installer arguments" >&2
  echo >&2
  usage >&2
  exit 2
fi
if (( EUID != 0 )); then
  echo "error: install-host-dependencies.sh must be run as root" >&2
  echo >&2
  usage >&2
  exit 2
fi
command -v apt-get >/dev/null \
  || { echo "error: automatic host dependency installation requires apt-get" >&2; exit 2; }

export DEBIAN_FRONTEND=noninteractive

packages=(
  bash ca-certificates coreutils curl findutils fio git git-lfs grep jq mawk sed util-linux
)
if [[ "$tools_only" == false ]]; then
  state="$(hp_docker_system_setup_state)" || exit 2
  if [[ "$state" == missing ]] || ! command -v docker >/dev/null; then
    packages+=(apparmor docker.io)
  fi
fi

apt-get update
apt-get install --yes --no-remove --no-install-recommends "${packages[@]}"

if [[ "$tools_only" == false ]]; then
  systemctl enable --now docker.service
  systemctl is-active --quiet docker.service || {
    echo 'error: Docker Engine did not start; inspect systemctl status docker.service' >&2; exit 2
  }
fi
