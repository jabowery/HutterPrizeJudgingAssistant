#!/usr/bin/env bash

# Ensure trusted host tools exist before Docker or Git LFS is needed. Package
# installation remains isolated in install-host-dependencies.sh so this library
# never performs privileged package-manager operations itself.
source "$(dirname -- "${BASH_SOURCE[0]}")/docker-service.sh"

hp_host_dependencies_ensure() {
  local orchestrator_dir="$1" needs_cache="$2" command_name scope state
  shift 2
  local -a missing=()

  scope="$(hp_docker_service_scope)" || return
  HP_DOCKER_SERVICE_SCOPE="$scope"
  if [[ "$scope" == --system ]]; then
    state="$(hp_docker_system_setup_state)" || return
  else
    state="$(hp_docker_service_probe "$scope")" || return
  fi
  if [[ "$scope" == --user && "$state" != active ]]; then
    [[ "$state" == inactive ]] && systemctl --user start docker.service && systemctl --user is-active --quiet docker.service || {
      echo 'error: selected rootless docker.service is unavailable; check systemctl --user status docker.service. Not switching to a system daemon.' >&2
      return 2
    }
    state=active
  fi
  for command_name in \
      docker fio git jq curl flock realpath sha256sum stat df find sort awk sed timeout; do
    command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
  done
  if command -v git >/dev/null 2>&1 \
      && ! git lfs version >/dev/null 2>&1; then
    missing+=(git-lfs)
  fi
  [[ "$state" == active ]] || missing+=("docker.service ($state)")
  (( ${#missing[@]} > 0 )) || return 0

  printf 'Preparing trusted host dependencies: %s\n' \
    "${missing[*]}" >&2
  if (( EUID == 0 )); then
    if [[ "$state" == inactive && ${#missing[@]} == 1 ]]; then
      systemctl --system start docker.service || return
    else
      "$orchestrator_dir/install-host-dependencies.sh" >&2 || return
    fi
  else
    command -v sudo >/dev/null 2>&1 || {
      echo "error: installing host dependencies requires sudo" >&2
      return 2
    }
    if [[ "$scope" == --system ]]; then
      # One foreground authorization covers installation and subsequent host
      # operations even if package or image downloads outlast a sudo ticket.
      exec sudo -- "$@"
    fi
    if [[ "$needs_cache" == true ]]; then
      # Keep Docker in the user's context. One authorization installs the
      # tools, then becomes the narrow cache helper, even with slow apt pulls.
      hp_cold_cache_open_session "$orchestrator_dir/install-host-dependencies.sh" --tools-and-cache-session || return
    else
      sudo -- "$orchestrator_dir/install-host-dependencies.sh" --tools-only >&2 || return
    fi
  fi

  for command_name in \
      docker fio git jq curl flock realpath sha256sum stat df find sort awk sed timeout; do
    command -v "$command_name" >/dev/null 2>&1 || {
      printf 'error: host dependency installation did not provide %s\n' \
        "$command_name" >&2
      return 2
    }
  done
  git lfs version >/dev/null 2>&1 || {
    echo "error: host dependency installation did not provide Git LFS" >&2
    return 2
  }
  systemctl "$scope" is-active --quiet docker.service || {
    echo "error: docker.service is not active ($scope) after host setup" >&2
    return 2
  }
}
