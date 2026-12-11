#!/usr/bin/env bash
set -Eeuo pipefail

readonly script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# Operator shortcut. The orchestrator prepares the sandbox, then invokes the
# three-argument worker below with a validated copy of the submitted binary.
if (( $# == 1 )) && [[ "$1" != -* ]]; then
  exec "$script_dir/judging_assistance.sh" --supplied-compressor "$1"
fi
source "$script_dir/lib/entry-env.sh"
source "$script_dir/lib/prize-limits.sh"
source "$script_dir/lib/resource-units.sh"
source "$script_dir/lib/cold-cache.sh"
source "$script_dir/lib/runtime-handoff.sh"
source "$script_dir/lib/runtime-evidence.sh"
image=""
entry_dir=""
compressor_path=""
reference_path="$script_dir/enwik9"
output_path=""
results_path="$script_dir/Results"
work_root=""
geekbench_score=""
time_limit_seconds=""
memory_limit_bytes="$HP_PEAK_RSS_LIMIT_BYTES"
disk_limit_bytes=100000000000
disk_poll_seconds=10
cpu_limit=1
runtime_exec_policy=strict
expected_size=1000000000
expected_output_size=unavailable
active_container=""
active_work_dir=""
retain_work=false
export_tmp=""
cold_cache=false
cold_cache_helper=""
container_id_file=""
status_path_file=""
start_gate=""
ready_file=""

usage() {
  cat <<'EOF'
Usage: ./compress-entry.sh ENTRY_DIR
       ./compress-entry.sh [OPTIONS] ENTRY_DIR COMPRESSOR ENWIK9

With just ENTRY_DIR, run its supplied compressor on this checkout's enwik9,
without rebuilding or decompressing. Check the output against SHA256SUMS if present.

The three-argument worker runs COMPRESSOR offline and unprivileged under its declared
basename, with the literal argument vector and artifact aliases declared by
ENTRY_DIR/entry.env. No contestant launcher or orchestration compatibility alias is
used.

Options:
  --output FILE              Copy the generated declared ARCHIVE to FILE
  --results DIR              Evidence directory (default: ./Results)
  --work-root DIR            Required large temporary filesystem
  --geekbench-score N        Geekbench 5 single-core score T
  --time-limit-seconds N     Override the 70000/T-hour limit
  --memory-limit-bytes N     Formal peak-RSS limit (default: 10 GiB)
  --disk-limit-bytes N       Default: 100 GB
  --disk-poll-seconds N      Default: 10
  --cpus N                   Default: 1
  --runtime-exec-policy P    strict or process-tree (default: strict)
  --cold-cache               Evict and verify enwik9 before container start
  --expected-size N          Expected input bytes (default: 1000000000)
  --expected-output-size N   Reference size for linear progress projection
  --image NAME               Override the catalog-derived local image tag
  --container-id-file FILE   Internal active-container handoff for parent cleanup
  --status-path-file FILE    Internal live-status path handoff
  --start-gate FILE          Internal coordinated-start gate
  --ready-file FILE          Internal coordinated-start readiness handoff
  -h, --help                 Show this help
EOF
}

die() { echo "error: $*" >&2; exit 2; }
usage_error() {
  echo "error: $*" >&2
  echo >&2
  usage >&2
  exit 2
}
read_report() {
  if [[ -r "$1" ]]; then
    tr -d '\r\n' < "$1"
  fi
}
cleanup() {
  local rc=$?
  trap '' HUP INT TERM
  hp_evidence_cleanup "$rc" || :
  if [[ -n "$active_container" ]] && ! hp_evidence_remove_container; then
    echo "error: cannot confirm container removal; retaining work and reports: $result_dir" >&2
    return 1
  fi
  hp_evidence_close || return 1
  [[ -z "$container_id_file" ]] || rm -f -- "$container_id_file"
  if [[ -n "$export_tmp" ]]; then rm -f -- "$export_tmp"; fi
  if [[ "$retain_work" == true ]]; then
    echo "Archive export incomplete; work retained at $active_work_dir" >&2
    printf '%s\n' "$active_work_dir" > "$result_dir/work-directory"
  elif [[ -n "$active_work_dir" && -d "$active_work_dir" ]]; then
    docker run --rm --network none \
      --mount "type=bind,source=$active_work_dir,target=/work" \
      "$image" /usr/local/bin/clean-work >/dev/null 2>&1 || true
    rmdir -- "$active_work_dir" >/dev/null 2>&1 || true
  fi
  if (( EUID == 0 )) && [[ "${SUDO_UID:-}" =~ ^[0-9]+$ && "${SUDO_GID:-}" =~ ^[0-9]+$ \
      && -d "${result_dir:-}" ]]; then
    chown -hR -- "$SUDO_UID:$SUDO_GID" "$result_dir"
  fi
}
trap cleanup EXIT
trap 'hp_worker_signal=INT; exit 130' INT
trap 'hp_worker_signal=TERM; exit 143' TERM
trap '' HUP

declare -a positional=()
while (( $# > 0 )); do
  case "$1" in
    --output) (( $# >= 2 )) || usage_error "$1 requires a value"; output_path="$2"; shift 2 ;;
    --results) (( $# >= 2 )) || usage_error "$1 requires a value"; results_path="$2"; shift 2 ;;
    --work-root) (( $# >= 2 )) || usage_error "$1 requires a value"; work_root="$2"; shift 2 ;;
    --geekbench-score) (( $# >= 2 )) || usage_error "$1 requires a value"; geekbench_score="$2"; shift 2 ;;
    --time-limit-seconds) (( $# >= 2 )) || usage_error "$1 requires a value"; time_limit_seconds="$2"; shift 2 ;;
    --memory-limit-bytes) (( $# >= 2 )) || usage_error "$1 requires a value"; memory_limit_bytes="$2"; shift 2 ;;
    --disk-limit-bytes) (( $# >= 2 )) || usage_error "$1 requires a value"; disk_limit_bytes="$2"; shift 2 ;;
    --disk-poll-seconds) (( $# >= 2 )) || usage_error "$1 requires a value"; disk_poll_seconds="$2"; shift 2 ;;
    --cpus) (( $# >= 2 )) || usage_error "$1 requires a value"; cpu_limit="$2"; shift 2 ;;
    --runtime-exec-policy) (( $# >= 2 )) || usage_error "$1 requires a value"; runtime_exec_policy="$2"; shift 2 ;;
    --cold-cache) cold_cache=true; shift ;;
    --cold-cache-helper) (( $# >= 2 )) || usage_error "$1 requires a value"; cold_cache_helper="$2"; shift 2 ;;
    --expected-size) (( $# >= 2 )) || usage_error "$1 requires a value"; expected_size="$2"; shift 2 ;;
    --expected-output-size) (( $# >= 2 )) || usage_error "$1 requires a value"; expected_output_size="$2"; shift 2 ;;
    --image) (( $# >= 2 )) || usage_error "$1 requires a value"; image="$2"; shift 2 ;;
    --container-id-file) (( $# >= 2 )) || usage_error "$1 requires a value"; container_id_file="$2"; shift 2 ;;
    --status-path-file) (( $# >= 2 )) || usage_error "$1 requires a value"; status_path_file="$2"; shift 2 ;;
    --start-gate) (( $# >= 2 )) || usage_error "$1 requires a value"; start_gate="$2"; shift 2 ;;
    --ready-file) (( $# >= 2 )) || usage_error "$1 requires a value"; ready_file="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage_error "unknown option: $1" ;;
    *) positional+=("$1"); shift ;;
  esac
done
(( ${#positional[@]} == 3 )) || usage_error "ENTRY_DIR, COMPRESSOR, and ENWIK9 are required"
entry_dir="${positional[0]}"
compressor_path="${positional[1]}"
reference_path="${positional[2]}"

for numeric_name in memory_limit_bytes disk_limit_bytes disk_poll_seconds expected_size; do
  value="${!numeric_name}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || usage_error "$numeric_name must be a positive integer"
done
[[ "$expected_output_size" == unavailable \
    || "$expected_output_size" =~ ^[1-9][0-9]*$ ]] \
  || usage_error "expected_output_size must be a positive integer"
if [[ "$expected_size" == 1000000000 && "$cold_cache" != true ]]; then
  usage_error "formal enwik9 runs require --cold-cache"
fi
if [[ -n "$cold_cache_helper" && "$cold_cache" != true ]]; then
  usage_error "--cold-cache-helper requires --cold-cache"
fi
if [[ -n "$start_gate" || -n "$ready_file" ]]; then
  [[ -n "$start_gate" && -n "$ready_file" ]] \
    || usage_error "--start-gate and --ready-file must be used together"
fi
container_id_file="$(hp_runtime_handoff_output_path \
  "$container_id_file" "container ID file")" || exit 2
status_path_file="$(hp_runtime_handoff_output_path \
  "$status_path_file" "status path file")" || exit 2
ready_file="$(hp_runtime_handoff_output_path \
  "$ready_file" "ready file")" || exit 2
start_gate="$(hp_runtime_handoff_gate_path "$start_gate")" || exit 2
[[ "$cpu_limit" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  && awk -v n="$cpu_limit" 'BEGIN { exit !(n > 0) }' \
  || usage_error "cpus must be positive"
case "$runtime_exec_policy" in
  strict|process-tree) ;;
  *) usage_error "runtime-exec-policy must be strict or process-tree" ;;
esac
if [[ -n "$time_limit_seconds" ]]; then
  [[ "$time_limit_seconds" =~ ^[1-9][0-9]*$ ]] || usage_error "invalid time limit"
else
  [[ "$geekbench_score" =~ ^[1-9][0-9]*$ ]] \
    || usage_error "--geekbench-score is required unless time is overridden"
  time_limit_seconds="$(awk -v score="$geekbench_score" \
    'BEGIN { print int((70000 * 3600) / score) }')"
fi

[[ -d "$entry_dir" && ! -L "$entry_dir" ]] || die "invalid entry directory: $entry_dir"
hp_manifest_load "$entry_dir/entry.env" || exit 2
hp_manifest_require_linux || exit 2
image="${image:-$(hp_qualification_os_image_tag "$HP_QUALIFICATION_OS")}" \
  || die "could not derive qualification image tag"
hp_qualification_os_verify_image "$image" "$HP_QUALIFICATION_OS" \
  || die "Docker image does not match entry QUALIFICATION_OS"
hp_require_notification_runtime "$image" || exit 2
hp_arguments_validate "$entry_dir/$HP_COMPRESSOR_ARGUMENTS" \
  COMPRESSOR_ARGUMENTS || exit 2
[[ -f "$compressor_path" && ! -L "$compressor_path" ]] || die "invalid compressor"
[[ -f "$reference_path" && ! -L "$reference_path" ]] || die "invalid enwik9"
[[ -n "$work_root" ]] || usage_error "--work-root is required for compression temporary data"
[[ -d "$work_root" && ! -L "$work_root" && -w "$work_root" ]] \
  || die "invalid or unwritable work root: $work_root"
entry_dir="$(realpath -- "$entry_dir")"
compressor_path="$(realpath -- "$compressor_path")"
reference_path="$(realpath -- "$reference_path")"
work_root="$(realpath -- "$work_root")"
if [[ "$cold_cache" == true ]]; then
  hp_cold_cache_validate_work_root "$work_root" "$reference_path" || exit 2
  hp_cold_cache_acquire_lock "$script_dir" || exit 2
fi
[[ "$(stat --format='%s' "$reference_path")" == "$expected_size" ]] \
  || die "enwik9 must be exactly $expected_size bytes"
available_bytes="$(df --block-size=1 --output=avail "$work_root" | awk 'NR == 2 { print $1 }')"
(( available_bytes >= disk_limit_bytes )) \
  || die "work filesystem has $(hp_format_gb "$available_bytes") free; $(hp_format_gb "$disk_limit_bytes") required"
docker image inspect "$image" >/dev/null || die "missing image: $image"

mkdir -p -- "$results_path"
results_path="$(realpath -- "$results_path")"
readonly stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$"
readonly entry_name="$(basename -- "$entry_dir")"
readonly result_dir="$results_path/$stamp/compression-$entry_name"
mkdir -p -- "$results_path/$stamp"
mkdir -m 0700 -- "$result_dir"
if [[ "$cold_cache" == true ]]; then
  if [[ -z "$cold_cache_helper" ]]; then
    cold_cache_helper="$result_dir/trusted-tools/mincore-residency"
    hp_cold_cache_extract_mincore_helper "$image" "$cold_cache_helper" \
      || die "could not extract the trusted residency verifier"
  else
    [[ -f "$cold_cache_helper" && ! -L "$cold_cache_helper" \
        && -x "$cold_cache_helper" ]] \
      || die "invalid cold-cache helper: $cold_cache_helper"
    cold_cache_helper="$(realpath -- "$cold_cache_helper")"
  fi
fi
active_work_dir="$(mktemp -d -- "$work_root/hutter-compress-$stamp.XXXXXX")"
chmod 0755 "$active_work_dir"
hp_evidence_open "$result_dir"

docker run --rm \
  --network none --read-only \
  --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --security-opt no-new-privileges=true \
  --mount "type=bind,source=$compressor_path,target=/submission/executable,readonly" \
  --mount "type=bind,source=$entry_dir/$HP_COMPRESSOR_ARGUMENTS,target=/submission/arguments,readonly" \
  --mount "type=bind,source=$active_work_dir,target=/work" \
  --mount "$hp_report_mount" --mount "$hp_transcript_mount" \
  --env "EXECUTABLE_NAME=$HP_COMPRESSOR" \
  --env "ARGUMENTS_NAME=$HP_COMPRESSOR_ARGUMENTS" \
  --env "INPUT_NAME=enwik9" \
  --env "OUTPUT_NAME=$HP_ARCHIVE" \
  "$image" "${hp_evidence_init[@]}" /usr/local/bin/init-compression

if [[ -n "$status_path_file" ]]; then
  printf '%s\n' "$result_dir/report/runtime-status.env" \
    > "$status_path_file"
  chmod 0400 -- "$status_path_file"
fi

cold_cache_target_bytes=""
cold_cache_target_sha256=""
if [[ "$cold_cache" == true ]]; then
  cold_cache_target_bytes="$(stat --format='%s' -- "$reference_path")"
  cold_cache_target_sha256="$(sha256sum -- "$reference_path" | awk '{print $1}')"
fi

active_container="$(docker create \
  --network none --read-only \
  --cpus "$cpu_limit" \
  --memory "$HP_EXECUTION_RAM_BYTES" --memory-swap "$HP_EXECUTION_RAM_BYTES" \
  --pids-limit 4096 --ulimit nofile=65536:65536 \
  --cap-drop ALL \
  --cap-add SETUID --cap-add SETGID --cap-add KILL \
  --cap-add DAC_READ_SEARCH --cap-add SETPCAP \
  --security-opt no-new-privileges=true \
  --tmpfs /run:rw,nosuid,nodev,noexec,size=16777216 \
  --mount type=bind,source=/dev/null,target=/opt/contestant-root/dev/null \
  --mount "type=bind,source=$active_work_dir,target=/work" \
  --mount "$hp_report_mount" --mount "$hp_transcript_mount" \
  --mount "type=bind,source=$active_work_dir,target=/opt/contestant-root/work" \
  --mount "type=bind,source=$reference_path,target=/work/run/enwik9,readonly" \
  --mount "type=bind,source=$reference_path,target=/opt/contestant-root/work/run/enwik9,readonly" \
  --env "EXECUTABLE_NAME=$HP_COMPRESSOR" \
  --env "ARGUMENTS_NAME=$HP_COMPRESSOR_ARGUMENTS" \
  --env "INPUT_NAME=enwik9" \
  --env "OUTPUT_NAME=$HP_ARCHIVE" \
  --env "EXPECTED_OUTPUT_SIZE=$expected_output_size" \
  --env "TIME_LIMIT_SECONDS=$time_limit_seconds" \
  --env "MEMORY_LIMIT_BYTES=$memory_limit_bytes" \
  --env "CGROUP_LIMIT_BYTES=$HP_EXECUTION_RAM_BYTES" \
  --env "DISK_LIMIT_BYTES=$disk_limit_bytes" \
  --env "DISK_POLL_SECONDS=$disk_poll_seconds" \
  --env "RUNTIME_EXEC_POLICY=$runtime_exec_policy" \
  "$image" "${hp_evidence_run[@]}" /usr/local/bin/run-compressor)"
hp_evidence_created

if [[ -n "$container_id_file" ]]; then
  printf '%s\n' "$active_container" > "$container_id_file"
  chmod 0400 -- "$container_id_file"
fi

echo "[$entry_name] compressing offline as UID 65532 (limit: $(hp_format_hms "$time_limit_seconds"))" >&2
if [[ "$cold_cache" == true ]]; then
  echo "[$entry_name] evicting and verifying enwik9 before container start" >&2
  hp_cold_cache_run "$script_dir" "$cold_cache_helper" \
    "$reference_path" "$result_dir/cold-cache.env" \
    "$cold_cache_target_bytes" "$cold_cache_target_sha256" enwik9 \
    || die "cold-cache eviction or zero-residency verification failed"
fi
hp_runtime_handoff_wait_for_gate "$start_gate" "$ready_file"
docker start "$active_container" >/dev/null 2>> "$result_dir/container.log" \
  || die "runtime container start failed; see $result_dir/container.log"
hp_evidence_wait || die "could not collect Docker completion evidence: $result_dir"

container_exit="$(read_report "$result_dir/container-exit-code")"
oom_killed="$(docker inspect "$active_container" --format '{{.State.OOMKilled}}')"
hp_evidence_close || die "worker report handoff failed"
resource_violation="$(read_report "$result_dir/resource_violation")"
archive_status="$(read_report "$result_dir/output_status")"
if [[ "$oom_killed" == true ]]; then
  status=FAIL_MEMORY
elif [[ "$resource_violation" == disk ]]; then
  status=FAIL_DISK
elif [[ "$resource_violation" == time ]]; then
  status=FAIL_TIME
elif [[ "$resource_violation" == memory ]]; then
  status=FAIL_MEMORY
elif [[ "$container_exit" != 0 ]]; then
  status=FAIL_EXECUTION
elif [[ "$archive_status" != found ]]; then
  status=FAIL_OUTPUT
else
  status=PASS
fi

archive_retained=no
# A completed archive from a late run is not score-eligible, but retaining it
# is the reason a timed-out execution is permitted to continue.  It lets the
# operator inspect the eventual artifact without paying to repeat the run.
if [[ "$archive_status" == found && "$container_exit" == 0 \
    && ( "$status" == PASS || "$status" == FAIL_TIME || "$status" == FAIL_DISK || "$status" == FAIL_MEMORY ) ]]; then
  if [[ -z "$output_path" ]]; then
    output_path="$result_dir/$HP_ARCHIVE"
  fi
  retain_work=true
  export_dir="$(dirname -- "$output_path")"
  mkdir -p -- "$export_dir"
  export_bytes="$(read_report "$result_dir/output.bytes")"
  export_free="$(df -B1 --output=avail "$export_dir" | awk 'NR==2 {print $1}')"
  [[ "$export_bytes" =~ ^[0-9]+$ && "$export_free" =~ ^[0-9]+$ ]] && (( export_bytes < export_free )) \
    || die "not enough free space to copy the completed archive"
  export_tmp="$(mktemp -- "$export_dir/.hpja-archive.XXXXXXXX")"
  # Stopped containers need not expose their bind mounts to docker cp.
  docker run --rm --network none --read-only --cap-drop ALL --cap-add DAC_READ_SEARCH \
    --security-opt no-new-privileges=true --mount "type=bind,source=$active_work_dir,target=/work,readonly" \
    "$image" /bin/sh -ec 'test ! -L "$1" && test -f "$1" && cat -- "$1"' sh "/work/run/$HP_ARCHIVE" > "$export_tmp"
  [[ "$(sha256sum -- "$export_tmp" | awk '{print $1}')" == "$(read_report "$result_dir/output.sha256")" ]] \
    || die "exported archive checksum does not match the completed archive"
  chmod 0555 "$export_tmp"
  mv -fT -- "$export_tmp" "$output_path"
  export_tmp=""
  retain_work=false
  output_path="$(realpath -- "$output_path")"
  archive_retained=yes
fi
{
  echo "entry=$entry_name"
  echo "status=$status"
  echo "geekbench5_score=${geekbench_score:-not_used_time_override}"
  echo "time_limit_seconds=$time_limit_seconds"
  echo "time_limit_exceeded=$(read_report "$result_dir/time_limit_exceeded")"
  echo "time_limit_exceeded_epoch=$(read_report "$result_dir/time_limit_exceeded_epoch")"
  echo "elapsed_seconds=$(read_report "$result_dir/elapsed_seconds")"
  echo "cpu_limit=$cpu_limit"
  echo "runtime_exec_policy=$runtime_exec_policy"
  echo "cold_cache=$cold_cache"
  echo "memory_limit_bytes=$memory_limit_bytes"
  echo "execution_environment_memory_bytes=$HP_EXECUTION_RAM_BYTES"
  echo "peak_rss_kib=$(read_report "$result_dir/peak_rss_kib")"
  echo "peak_rss_bytes=$(read_report "$result_dir/peak_rss_bytes")"
  echo "gnu_time_peak_rss_bytes=$(read_report "$result_dir/gnu_time_peak_rss_bytes")"
  echo "process_tree_peak_rss_bytes=$(read_report "$result_dir/process_tree_peak_rss_bytes")"
  echo "cgroup_peak_memory_bytes=$(read_report "$result_dir/cgroup_peak_memory_bytes")"
  echo "cgroup_peak_memory_source=$(read_report "$result_dir/cgroup_peak_memory_source")"
  echo "disk_limit_bytes=$disk_limit_bytes"
  echo "network=none"
  echo "compressor_name=$HP_COMPRESSOR"
  echo "compressor_bytes=$(stat --format='%s' "$compressor_path")"
  echo "compressor_sha256=$(sha256sum "$compressor_path" | awk '{print $1}')"
  echo "command_line_file=$HP_COMPRESSOR_ARGUMENTS"
  echo "command_line_bytes=$(stat --format='%s' "$entry_dir/$HP_COMPRESSOR_ARGUMENTS")"
  echo "command_line_sha256=$(sha256sum "$entry_dir/$HP_COMPRESSOR_ARGUMENTS" | awk '{print $1}')"
  echo "archive_path=$output_path"
  echo "expected_output_size=$expected_output_size"
  echo "archive_retained=$archive_retained"
  if [[ "$archive_retained" == yes ]]; then
    echo "archive_bytes=$(stat --format='%s' "$output_path")"
    echo "archive_sha256=$(sha256sum "$output_path" | awk '{print $1}')"
  fi
} > "$result_dir/compression.env"

echo "[$entry_name] compression $status" >&2
if [[ "$status" == FAIL_TIME && "$archive_retained" == yes ]]; then
  echo "[$entry_name] retained late, unqualified archive: $output_path" >&2
fi
[[ "$status" == PASS ]] || exit 1
printf '%s\n' "$output_path"
