#!/usr/bin/env bash

# Probe before package changes or image downloads. A client on PATH is not
# evidence that the daemon is installed. Never replace a Snap or unmask a unit.
hp_docker_service_probe() {
  local scope="$1" snap_unit unit
  hp_docker_check_client || return
  if ! command -v systemctl >/dev/null; then
    echo 'error: HPJA requires systemd and Docker Engine (docker.service); systemctl not found.' >&2
    return 2
  fi
  unit="$(systemctl "$scope" show --property=LoadState --value docker.service)" || {
    [[ "$unit" == not-found ]] || {
      echo "error: cannot query systemd ($scope); start systemd on the Linux host before running HPJA." >&2
      return 2
    }
  }
  if [[ "$scope" == --system ]]; then
    snap_unit="$(systemctl --system show --property=LoadState --value snap.docker.dockerd.service 2>/dev/null)" || :
    if [[ "$unit" != loaded && "$snap_unit" == loaded ]] ||
        { [[ "$snap_unit" == loaded ]] && systemctl --system is-active --quiet snap.docker.dockerd.service; } ||
        { [[ "$unit" == not-found ]] && command -v snap >/dev/null && snap list docker >/dev/null 2>&1; }; then
      hp_docker_snap_error; return 2
    fi
  fi
  case "$unit" in
    loaded) if systemctl "$scope" is-active --quiet docker.service; then echo active; else echo inactive; fi ;;
    not-found) echo missing ;;
    *) echo "error: docker.service LoadState=${unit:-unknown} ($scope); repair the unit before running HPJA." >&2; return 2 ;;
  esac
}

hp_docker_snap_error() {
  echo 'error: Snap Docker detected. HPJA needs Docker Engine managed by docker.service, not snap.docker.dockerd.service. Use a native Engine host, or back up and migrate your Snap images, containers and volumes before switching. HPJA will not remove Snap or install a competing daemon.' >&2
}

hp_docker_check_client() {
  local cli resolved
  cli="$(command -v docker)" || return 0
  resolved="$(readlink -f -- "$cli")" || resolved=''
  if [[ "$cli" == */snap/bin/docker || "$resolved" == */bin/snap || "$resolved" == */snap/docker/* ]]; then
    hp_docker_snap_error; return 2
  fi
}

hp_docker_system_setup_state() {
  local state
  state="$(hp_docker_service_probe --system)" || return
  if [[ "$state" != active ]] && command -v docker >/dev/null &&
      timeout 10 docker --host unix:///var/run/docker.sock info >/dev/null 2>&1; then
    # A socket-activated engine may have just started. Never start/install
    # another engine alongside a live daemon not managed by docker.service.
    state="$(hp_docker_service_probe --system)" || return
    if [[ "$state" != active ]]; then
      echo 'error: a Docker daemon is reachable but docker.service is not active; not starting a competing daemon.' >&2
      return 2
    fi
  fi
  printf '%s\n' "$state"
}

hp_docker_service_endpoint() {
  local endpoint="${DOCKER_HOST:-unix:///var/run/docker.sock}"
  hp_docker_check_client || return
  if [[ -n "${DOCKER_CONTEXT:-}" ]] || { command -v docker >/dev/null && [[ -z "${DOCKER_HOST:-}" ]]; }; then
    endpoint="$(docker context inspect --format '{{.Endpoints.docker.Host}}')" || {
      echo 'error: cannot identify the selected Docker endpoint; not changing host services.' >&2
      return 2
    }
  fi
  printf '%s\n' "$endpoint"
}

hp_docker_service_scope() {
  local endpoint="${1:-}"
  if [[ -z "$endpoint" ]]; then endpoint="$(hp_docker_service_endpoint)" || return; fi
  case "$endpoint" in
    unix:///var/run/docker.sock|unix:///run/docker.sock) echo --system ;;
    "unix://${XDG_RUNTIME_DIR:-/run/user/$EUID}/docker.sock") echo --user ;;
    *) echo 'error: select the local system or rootless docker.service socket before running HPJA.' >&2; return 2 ;;
  esac
}
