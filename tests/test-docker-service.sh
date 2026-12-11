#!/usr/bin/env bash
set -Eeuo pipefail
project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/snap/bin"
install -m 0555 "$project/tests/fixtures/docker-systemctl" "$scratch/bin/systemctl"
export PATH="$scratch/bin:$PATH" DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT
source "$project/lib/host-dependencies.sh"
cat > "$scratch/bin/docker" <<'EOF'
#!/bin/sh
if [ "$1" = --host ]; then shift 2; fi
case "$1" in
  context) echo "${TEST_ENDPOINT:?}" ;;
  info) exit "${TEST_DOCKER_RC:-1}" ;;
  *) exit 94 ;;
esac
EOF
printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/snap"
chmod +x "$scratch/bin/docker" "$scratch/bin/snap"
reject() {
  local message="$1"; shift
  if "$@" >"$scratch/out" 2>"$scratch/error"; then echo "unexpected success: $*" >&2; exit 1; fi
  grep -Fq "$message" "$scratch/error" || { cat "$scratch/error" >&2; exit 1; }
}
[[ "$(hp_docker_service_probe --system)" == active ]]
[[ "$(TEST_DOCKER_ACTIVE=no hp_docker_service_probe --system)" == inactive ]]
[[ "$(TEST_DOCKER_UNIT=not-found hp_docker_service_probe --system)" == missing ]]
TEST_DOCKER_UNIT=masked reject 'LoadState=masked' hp_docker_service_probe --system
TEST_DOCKER_UNIT='' TEST_SYSTEMCTL_RC=1 reject 'cannot query systemd' hp_docker_service_probe --system
TEST_DOCKER_UNIT=not-found TEST_SNAP_UNIT=loaded reject 'Snap Docker' hp_docker_service_probe --system
TEST_SNAP_UNIT=loaded TEST_SNAP_ACTIVE=yes reject 'Snap Docker' hp_docker_service_probe --system
TEST_DOCKER_UNIT=not-found TEST_DOCKER_RC=0 reject 'not starting a competing daemon' hp_host_dependencies_ensure "$project" true "$project/benchmark.sh"
ln -s "$scratch/bin/snap" "$scratch/snap/bin/docker"
PATH="$scratch/snap/bin:$PATH" reject 'Snap Docker' hp_docker_service_scope
[[ "$(DOCKER_CONTEXT=rootless TEST_ENDPOINT="unix://${XDG_RUNTIME_DIR:-/run/user/$EUID}/docker.sock" hp_docker_service_scope)" == --user ]]
DOCKER_HOST=tcp://localhost:1234 reject 'local system or rootless' hp_docker_service_scope
if (( EUID != 0 )); then
  (
    # Simulate one missing host tool on a rootless installation. The installer
    # and cache helper share one sudo invocation; never start a system daemon.
    export DOCKER_HOST="unix://${XDG_RUNTIME_DIR:-/run/user/$EUID}/docker.sock"
    source "$project/lib/cold-cache.sh"
    cat > "$scratch/bin/sudo" <<'EOF'
#!/bin/sh
[ "$1" = -- ] && [ "$3" = --tools-and-cache-session ] || exit 96
touch "$FAKE_INSTALLED"
echo ready
while read -r request; do [ "$request" = evict ] && echo done; done
EOF
    chmod +x "$scratch/bin/sudo"
    export FAKE_INSTALLED="$scratch/installed"
    git() { [[ "$*" == 'lfs version' && -e "$FAKE_INSTALLED" ]]; }
    hp_host_dependencies_ensure "$project" true "$project/benchmark.sh"
    hp_cold_cache_authorize "$project"
    hp_cold_cache_evict "$project" "$FAKE_INSTALLED" | grep -q '^eviction_completed_utc='
  )
fi
# Real entry points must stop before downloading, creating a run or requesting
# sudo when the Snap daemon exists, even with a non-Snap CLI on PATH.
TEST_SNAP_UNIT=loaded TEST_DOCKER_UNIT=not-found reject 'Snap Docker' "$project/benchmark.sh" --results "$scratch/results"
[[ ! -e "$scratch/results" ]]
echo 'Docker systemd service preflight tests passed'
