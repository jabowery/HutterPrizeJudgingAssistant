#!/usr/bin/env bash
set -Eeuo pipefail

readonly script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly -a original_argv=("$@")
source "$script_dir/lib/entry-env.sh"
source "$script_dir/lib/entry-location.sh"
source "$script_dir/lib/dependency-image.sh"
source "$script_dir/lib/prize-limits.sh"
source "$script_dir/lib/resource-units.sh"
source "$script_dir/lib/cold-cache.sh"
source "$script_dir/lib/host-dependencies.sh"
source "$script_dir/lib/judging-state.sh"
source "$script_dir/lib/parallel-workers.sh"
image=""
entry_dir=""
reference_path="$script_dir/enwik9"
results_path="$script_dir/Results"
work_root=""
geekbench_score=""
memory_limit_bytes="$HP_PEAK_RSS_LIMIT_BYTES"
disk_limit_bytes=100000000000
disk_poll_seconds=10
cpu_limit=1
runtime_exec_policy=process-tree
job_slots=2
job_slots_explicit=false
record_size=110793128
expected_size=1000000000
cold_cache=false
source_only=false
compression_first=false
compression_only=false
supplied_compressor=false
loose_runtime=false
expected_archive_digest=""
cold_cache_helper=""
active_stage_root=""
qualification_pid=""
qualification_container_file=""
compression_pid=""
compression_container_file=""
results_path_created=false
run_results=""
work_capacity_error=""
stop_requested=false
waiting_for_start_gate=false

usage() {
  cat <<'EOF'
Usage: ./judging_assistance.sh [OPTIONS] ENTRY_DIR [ENWIK9]

Complete standardized technical judging:
  1. verify the Docker Linux security boundary before entrant code can run,
  2. calibrate this Docker environment with Geekbench 5,
  3. parse entry.env and unpack its declared source package offline,
  4. run the declared submitted decompressor artifact in its own container,
  5. install dependencies in the sole entry root/network phase,
  6. run build.sh offline to produce declared executable artifact(s),
  7. invoke the rebuilt compressor in a new container with its declared names
     offline under the formal resource limits,
  8. return and evaluate the generated archive in the host judging environment,
     and
  9. invoke the appropriate declared decompressor in another new container
     when the evaluated artifacts are not byte-identical to those qualified.

ENTRY_DIR must be outside this repository. The sole exception is the public
examples/well-formed-entry procedural fixture.

Options:
  --work-root DIR            Override automatic ./Work storage selection
  --geekbench-score N        Reuse a score instead of calibrating
  --results DIR              Default: ./Results
  --image NAME               Override the catalog-derived local image tag
  --memory-limit-bytes N     Formal peak-RSS limit (default: 10 GiB)
  --disk-limit-bytes N       Default: 100 GB
  --disk-poll-seconds N      Default: 10
  --cpus N                   Default: 1
  --runtime-exec-policy P    process-tree (default) or strict diagnostic mode
  --jobs N                   Parallel worker slots when RAM permits (1 or 2; default: 2)
  --serial                   Run one worker at a time
  --compression-first        Rebuild and compress, report submitted vs generated SHA-256,
                             then qualify the generated archive even on a mismatch
  --cold-cache               Enable cache control for a diagnostic run
  --source-only              Build, compress, and qualify only the generated archive
  --compression-only         Build and compress only; no decompression or qualification
  --supplied-compressor      Compress only with the submitted binary; do not rebuild it
  --record-size N            Default: 110793128
  --expected-size N          Expected corpus bytes (default: 1000000000)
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
require_docker_daemon() {
  local diagnostic
  command -v docker >/dev/null \
    || die "Docker is not installed or is not in PATH"
  if diagnostic="$(docker info --format '{{.ServerVersion}}' 2>&1)"; then
    return
  fi

  if [[ "$diagnostic" == *"permission denied"* \
      || "$diagnostic" == *"Permission denied"* ]]; then
    if (( EUID != 0 )); then
      [[ "${HP_DOCKER_SERVICE_SCOPE:---system}" == --system ]] || die "cannot access selected rootless Docker daemon"
      command -v sudo >/dev/null \
        || die "Docker access requires root, but sudo is not installed or is not in PATH"
      echo "Docker daemon access requires elevation; invoking sudo..." >&2
      exec sudo -- "$script_dir/judging_assistance.sh" "${original_argv[@]}"
      die "sudo could not re-execute judging_assistance.sh"
    fi
    printf 'error: root cannot access the Docker daemon:\n%s\n' "$diagnostic" >&2
  else
    printf 'error: Docker daemon is unavailable:\n%s\n' "$diagnostic" >&2
  fi
  exit 2
}
check_work_capacity() {
  local available_bytes
  available_bytes="$(
    df --block-size=1 --output=avail "$work_root" | awk 'NR == 2 { print $1 }'
  )"
  if [[ ! "$available_bytes" =~ ^[0-9]+$ ]]; then
    work_capacity_error="could not determine free space for work filesystem $work_root"
    return 1
  fi
  if (( available_bytes < disk_limit_bytes )); then
    work_capacity_error="work filesystem $work_root has $(hp_format_gb "$available_bytes") free; the $(hp_format_gb "$disk_limit_bytes") disk allowance requires at least that much available space (use --work-root on a larger filesystem)"
    return 1
  fi
  work_capacity_error=""
}
require_materialized_assets() {
  local asset first_line
  hp_example_assets_ensure "$script_dir" "$submission_entry_dir" "$source_only" || return
  local -a assets=()
  if [[ "$loose_runtime" != true ]]; then assets+=("$submission_entry_dir/$HP_SOURCE_PACKAGE"); fi
  if [[ "$supplied_compressor" == true ]]; then assets+=("$submission_entry_dir/$HP_COMPRESSOR"); fi
  if [[ "$source_only" != true ]]; then
    assets+=("$submission_entry_dir/$HP_ARCHIVE")
    if [[ "$qualify_submitted" == true && "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
      assets+=("$submission_entry_dir/$HP_DECOMPRESSOR")
    fi
  fi

  for asset in "${assets[@]}"; do
    [[ -f "$asset" && ! -L "$asset" ]] \
      || die "required artifact is missing or is not a regular file: $asset"
    first_line=
    if (( $(stat --format='%s' "$asset") <= 1024 )); then
      IFS= read -r first_line < "$asset" || true
    fi
    if [[ "$first_line" == 'version https://git-lfs.github.com/spec/v1' ]]; then
      echo "error: required Git LFS pointers outside the judging repository cannot be fetched automatically:" >&2
      printf '  %s\n' "$asset" >&2
      return 2
    fi
  done
  hp_tool_assets_ensure "$script_dir"
}
cleanup_staged_entry() {
  if [[ -n "$active_stage_root" && -d "$active_stage_root" ]]; then
    docker run --rm --network none \
      --mount "type=bind,source=$active_stage_root,target=/work" \
      "$image" /usr/local/bin/clean-work >/dev/null 2>&1 || true
    rmdir -- "$active_stage_root" >/dev/null 2>&1 || true
    active_stage_root=""
  fi
}
cancel_worker() {
  local pid="$1" handoff="$2" attempt container_id
  # Give the worker the first opportunity to stop the computation, inspect
  # Docker's exit state and publish the reports. The fallback is for a dead
  # or unresponsive worker; it cannot remove the host evidence mount.
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || :
    for ((attempt = 0; attempt < 100; attempt++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if (( attempt == 100 )); then kill -KILL "$pid" 2>/dev/null || :; fi
    wait "$pid" 2>/dev/null || :
  fi
  if [[ -n "$handoff" && -r "$handoff" ]]; then
    IFS= read -r container_id < "$handoff" || :
    if [[ "$container_id" =~ ^[0-9a-f]{12,64}$ ]]; then
      docker rm --force "$container_id" >/dev/null || return 1
    fi
    rm -f -- "$handoff"
  fi
}
cleanup_qualification() {
  cancel_worker "$qualification_pid" "$qualification_container_file"
  qualification_pid=""
}
cleanup_compression() {
  cancel_worker "$compression_pid" "$compression_container_file"
  compression_pid=""
}

run_serial_worker() {
  local -n worker_pid=$1
  shift
  local rc=0
  "$@" &
  worker_pid=$!
  wait "$worker_pid" || rc=$?
  worker_pid=""
  return "$rc"
}
cleanup_all() {
  local hp_js_result=$?
  trap '' HUP INT TERM
  if [[ "$stop_requested" == true ]]; then
    cleanup_compression || :
    cleanup_qualification || :
  elif [[ -n "$qualification_pid" || -n "$compression_pid" ]]; then
    if [[ "$waiting_for_start_gate" == true ]]; then
      # Neither timed invocation can have started.
      cleanup_compression || :
      cleanup_qualification || :
    else
      echo 'OPERATOR_ATTENTION: phase=workflow reason=orchestrator_exit; waiting for existing workers; Ctrl-C to stop.' >&2
      trap 'cleanup_compression || :; cleanup_qualification || :' INT TERM
      if [[ -n "$compression_pid" ]]; then wait "$compression_pid" || :; fi
      if [[ -n "$qualification_pid" ]]; then wait "$qualification_pid" || :; fi
    fi
  fi
  cleanup_staged_entry
  hp_judging_state_write "${hp_judging_current_stage:-setup}" exited "$hp_js_result"
  restore_invoking_user_ownership
}
restore_invoking_user_ownership() {
  local owner
  (( EUID == 0 )) || return 0
  [[ "${SUDO_UID:-}" =~ ^[0-9]+$ && "${SUDO_GID:-}" =~ ^[0-9]+$ ]] \
    || return 0
  owner="$SUDO_UID:$SUDO_GID"

  if [[ -n "$run_results" && -d "$run_results" && ! -L "$run_results" ]]; then
    chown -R -- "$owner" "$run_results" >/dev/null 2>&1 || true
  fi
  if [[ "$results_path_created" == true \
      && -d "$results_path" && ! -L "$results_path" ]]; then
    chown -- "$owner" "$results_path" >/dev/null 2>&1 || true
  fi
}
trap cleanup_all EXIT
trap 'stop_requested=true; exit 130' INT TERM
trap '' HUP

stage_fail() {
  local stage="$1"
  local reason="$2"
  hp_judging_state_write "$stage"
  {
    echo "technical_verdict=FAIL"
    echo "evaluation_scope=$evaluation_scope"
    echo "failed_stage=$stage"
    echo "reason=$reason"
  } > "$run_results/final.env"
  {
    printf 'FAIL at %s: %s\nResults: %s\n' "$stage" "$reason" "$run_results"
    "$script_dir/judging-status.sh" --report-only "$run_results"
  } | tee "$run_results/final-report.txt" >&2
  exit 1
}


emit_operator_attention() {
  local phase="$1" reason="$2" temporary
  temporary="$run_results/.operator-attention.env.$$"
  {
    echo "attention_required=yes"
    echo "event=runtime_operator_attention"
    echo "phase=$phase"
    echo "reason=$reason"
    echo "emitted_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "operator_action=inspect_and_choose_continue_or_terminate"
  } > "$temporary"
  chmod 0444 -- "$temporary"
  mv -f -- "$temporary" "$run_results/operator-attention.env"
  printf 'OPERATOR_ATTENTION: phase=%s reason=%s; the other parallel worker failed; this worker continues unless you stop it.\n' \
    "$phase" "$reason" \
    | tee -a "$run_results/operator-attention.log" >&2
}

wait_for_coordinated_readiness() {
  local first_pid="$1" second_pid="$2" first_ready="$3" second_ready="$4"
  while [[ ! -f "$first_ready" || ! -f "$second_ready" ]]; do
    kill -0 "$first_pid" 2>/dev/null \
      || return 1
    kill -0 "$second_pid" 2>/dev/null \
      || return 1
    sleep 1
  done
}

declare -a positional=()
while (( $# > 0 )); do
  case "$1" in
    --work-root) (( $# >= 2 )) || usage_error "$1 requires a value"; work_root="$2"; shift 2 ;;
    --geekbench-score) (( $# >= 2 )) || usage_error "$1 requires a value"; geekbench_score="$2"; shift 2 ;;
    --results) (( $# >= 2 )) || usage_error "$1 requires a value"; results_path="$2"; shift 2 ;;
    --image) (( $# >= 2 )) || usage_error "$1 requires a value"; image="$2"; shift 2 ;;
    --memory-limit-bytes) (( $# >= 2 )) || usage_error "$1 requires a value"; memory_limit_bytes="$2"; shift 2 ;;
    --disk-limit-bytes) (( $# >= 2 )) || usage_error "$1 requires a value"; disk_limit_bytes="$2"; shift 2 ;;
    --disk-poll-seconds) (( $# >= 2 )) || usage_error "$1 requires a value"; disk_poll_seconds="$2"; shift 2 ;;
    --cpus) (( $# >= 2 )) || usage_error "$1 requires a value"; cpu_limit="$2"; shift 2 ;;
    --runtime-exec-policy) (( $# >= 2 )) || usage_error "$1 requires a value"; runtime_exec_policy="$2"; shift 2 ;;
    --jobs) (( $# >= 2 )) || usage_error "$1 requires a value"; job_slots="$2"; job_slots_explicit=true; shift 2 ;;
    --serial) job_slots=1; job_slots_explicit=true; shift ;;
    --compression-first) compression_first=true; shift ;;
    --cold-cache) cold_cache=true; shift ;;
    --source-only) source_only=true; shift ;;
    --compression-only) compression_only=true; shift ;;
    --supplied-compressor) supplied_compressor=true; compression_only=true; shift ;;
    --record-size) (( $# >= 2 )) || usage_error "$1 requires a value"; record_size="$2"; shift 2 ;;
    --expected-size) (( $# >= 2 )) || usage_error "$1 requires a value"; expected_size="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage_error "unknown option: $1" ;;
    *) positional+=("$1"); shift ;;
  esac
done
(( ${#positional[@]} == 1 || ${#positional[@]} == 2 )) \
  || usage_error "ENTRY_DIR and optional ENWIK9 are required"
entry_dir="${positional[0]}"
(( ${#positional[@]} == 1 )) || reference_path="${positional[1]}"

for numeric_name in memory_limit_bytes disk_limit_bytes disk_poll_seconds record_size expected_size; do
  value="${!numeric_name}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || usage_error "$numeric_name must be a positive integer"
done
[[ "$cpu_limit" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  && awk -v n="$cpu_limit" 'BEGIN { exit !(n > 0) }' \
  || usage_error "cpus must be positive"
[[ "$job_slots" == 1 || "$job_slots" == 2 ]] \
  || usage_error "jobs must be 1 or 2"
if [[ "$expected_size" == 1000000000 ]]; then
  cold_cache=true
fi
evaluation_scope=full_submission
if [[ "$compression_first" == true ]]; then
  [[ "$source_only" != true && "$compression_only" != true ]] \
    || usage_error "--compression-first cannot be combined with --source-only, --compression-only or --supplied-compressor"
  evaluation_scope=compression_first
elif [[ "$compression_only" == true ]]; then
  source_only=true
  evaluation_scope=compression_only
  if [[ "$supplied_compressor" == true ]]; then evaluation_scope=supplied_compressor; fi
elif [[ "$source_only" == true ]]; then
  evaluation_scope=source_only
fi
qualify_submitted=true
if [[ "$source_only" == true || "$compression_first" == true ]]; then
  qualify_submitted=false
  if [[ "$job_slots_explicit" == true && "$job_slots" != 1 ]]; then
    usage_error "this mode has no submitted qualification to run in parallel; omit --jobs 2"
  fi
  job_slots=1
fi
host_memory_bytes="$(awk '/^MemTotal:/ {print $2 * 1024}' /proc/meminfo \
  | awk '{printf "%.0f\n", $1}')"
if [[ "$source_only" != true && "$job_slots" == 2 ]]; then
  adaptive_memory_required="$((2 * HP_EXECUTION_RAM_BYTES))"
  adaptive_memory_tolerance=1073741824
  if [[ ! "$host_memory_bytes" =~ ^[1-9][0-9]*$ \
      || "$((host_memory_bytes + adaptive_memory_tolerance))" \
        -lt "$adaptive_memory_required" ]]; then
    printf 'WARNING: adaptive parallel screening requires at least %s host RAM for two %s execution environments; using serial mode on this host.\n' \
      "$(hp_format_gib "$adaptive_memory_required")" \
      "$(hp_format_gib "$HP_EXECUTION_RAM_BYTES")" >&2
    job_slots=1
  fi
fi
case "$runtime_exec_policy" in
  strict|process-tree) ;;
  *) usage_error "runtime-exec-policy must be strict or process-tree" ;;
esac
[[ -z "$geekbench_score" || "$geekbench_score" =~ ^[1-9][0-9]*$ ]] \
  || usage_error "invalid Geekbench score"
[[ -d "$entry_dir" && ! -L "$entry_dir" ]] || die "invalid entry directory: $entry_dir"
[[ -f "$reference_path" && ! -L "$reference_path" ]] || die "invalid enwik9"
entry_dir="$(realpath -- "$entry_dir")"
readonly submission_entry_dir="$entry_dir"
hp_entry_location_require_external_or_fixture "$script_dir" "$entry_dir" \
  || exit 2
hp_host_dependencies_ensure "$script_dir" true "$script_dir/judging_assistance.sh" "${original_argv[@]}" || exit 2
require_docker_daemon
work_root="${work_root:-$script_dir/Work}"
mkdir -p -- "$work_root" || die "could not create work root: $work_root"
[[ -d "$work_root" && ! -L "$work_root" && -w "$work_root" ]] \
  || die "invalid or unwritable work root: $work_root"
reference_path="$(realpath -- "$reference_path")"
work_root="$(realpath -- "$work_root")"
check_work_capacity || die "$work_capacity_error"
if [[ "$cold_cache" == true ]]; then
  hp_cold_cache_validate_work_root "$work_root" "$reference_path" || exit 2
  hp_cold_cache_acquire_lock "$script_dir" || exit 2
fi
[[ "$(stat --format='%s' "$reference_path")" == "$expected_size" ]] \
  || die "enwik9 must be exactly $expected_size bytes"

hp_manifest_load "$submission_entry_dir/entry.env" || exit 2
hp_manifest_require_linux || exit 2
if [[ "$supplied_compressor" == true ]]; then
  if [[ ! -e "$entry_dir/$HP_SOURCE_PACKAGE" && ! -L "$entry_dir/$HP_SOURCE_PACKAGE" ]]; then
    hp_arguments_validate "$entry_dir/$HP_COMPRESSOR_ARGUMENTS" COMPRESSOR_ARGUMENTS || exit 2
    loose_runtime=true
  fi
  sums="$entry_dir/SHA256SUMS"
  if [[ -e "$sums" || -L "$sums" ]]; then
    [[ -f "$sums" && ! -L "$sums" ]] || die "SHA256SUMS must be a regular file"
    # Read just the declared basename as data. Never let the manifest select
    # host paths for sha256sum --check. Reject missing/duplicate records.
    expected_archive_digest="$(LC_ALL=C awk -v name="$HP_ARCHIVE" '
      {sub(/\r$/, ""); file=$2; sub(/^\*/, "", file); sub(/^\.\//, "", file)}
      file==name {n++; if (NF!=2 || length($1)!=64 || $1 !~ /^[[:xdigit:]]+$/) exit 1; print tolower($1)}
      END {if (n!=1) exit 1}' "$sums")" || die "SHA256SUMS needs one SHA-256 record for $HP_ARCHIVE"
  fi
fi
if [[ "$source_only" != true ]]; then
  [[ -f "$submission_entry_dir/$HP_ARCHIVE" \
      && ! -L "$submission_entry_dir/$HP_ARCHIVE" ]] \
    || die "entry is missing declared ARCHIVE $HP_ARCHIVE"
fi
if [[ "$qualify_submitted" == true \
    && "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
  [[ -f "$submission_entry_dir/$HP_DECOMPRESSOR" \
      && ! -L "$submission_entry_dir/$HP_DECOMPRESSOR" ]] \
    || die "entry is missing declared submitted DECOMPRESSOR $HP_DECOMPRESSOR"
fi

if [[ "$cold_cache" != true ]]; then
  hp_cold_cache_authorize "$script_dir" || exit 2  # storage preflight still evicts
fi
require_materialized_assets || exit 2

[[ -e "$results_path" ]] || results_path_created=true
mkdir -p -- "$results_path"
results_path="$(realpath -- "$results_path")"
readonly stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$"
readonly entry_name="$(basename -- "$entry_dir")"
run_results="$results_path/full-$stamp-$entry_name"
readonly run_results
mkdir -p -- "$run_results/generated"
mkdir -p -- "$run_results/live-status"
hp_judging_state_write common_image
qualification_container_file="$run_results/qualification-container-id"

echo "Building the common judging image..." >&2
qualification_os="$HP_QUALIFICATION_OS"
qualification_os_image="$(hp_qualification_os_image "$qualification_os")" \
  || stage_fail common_image "unsupported qualification OS"
image="${image:-$(hp_qualification_os_image_tag "$qualification_os")}" \
  || stage_fail common_image "could not derive qualification image tag"
hp_qualification_os_build "$qualification_os" "$image" "$script_dir" >&2 \
  || stage_fail common_image "Docker image build failed"

echo "Measuring trusted storage preflight..." >&2
hp_judging_state_write storage_preflight
if ! "$script_dir/storage-preflight.sh" \
    --image "$image" --work-root "$work_root" \
    --results "$run_results"; then
  stage_fail storage_preflight "trusted host/container storage comparison failed"
fi

if [[ "$cold_cache" == true ]]; then
  cold_cache_helper="$run_results/trusted-tools/mincore-residency"
  if ! hp_cold_cache_extract_mincore_helper "$image" "$cold_cache_helper"; then
    stage_fail cold_cache_setup "could not extract the trusted residency verifier"
  fi
  host_kernel="$(uname -r)"
  {
    echo "cold_cache=enabled"
    if (( job_slots == 2 )); then
      echo "execution_mode=coordinated-adaptive-parallel"
    else
      echo "execution_mode=serial"
    fi
    echo "host_kernel=$host_kernel"
    if [[ "${host_kernel,,}" == *microsoft* ]]; then
      echo "wsl=yes"
      echo "lower_storage_cache=requires_external_verification"
    else
      echo "wsl=no"
      echo "lower_storage_cache=not_applicable"
    fi
    echo "work_root=$work_root"
    echo "mincore_helper_sha256=$(sha256sum "$cold_cache_helper" | awk '{print $1}')"
  } > "$run_results/cold-cache-host.env"
fi

echo "Checking the Docker Linux security boundary..." >&2
hp_judging_state_write host_security
if ! "$script_dir/host-security-preflight.sh" \
    --image "$image" --report "$run_results/host-security.env" \
    2> >(tee "$run_results/host-security.log" >&2); then
  stage_fail host_security "required Docker confinement is not active"
fi

if [[ "$loose_runtime" != true ]]; then
  active_stage_root="$(mktemp -d -- "$work_root/hutter-package-$stamp.XXXXXX")"
  prepared_entry="$active_stage_root/$entry_name"
  prepare_options=()
  hp_judging_state_write submission_package
  if [[ "$qualify_submitted" != true ]]; then
    prepare_options+=(--source-only)
  fi
  if ! "$script_dir/prepare-entry.sh" \
      --skip-build --image "$image" \
      "${prepare_options[@]}" \
      --results "$run_results/submission-package" \
      --output "$prepared_entry" "$submission_entry_dir" >/dev/null; then
    stage_fail submission_package "source package preparation failed"
  fi
  entry_dir="$prepared_entry"

  for required in install.sh build.sh "$HP_COMPRESSOR_ARGUMENTS" entry.env; do
    [[ -f "$entry_dir/$required" && ! -L "$entry_dir/$required" ]] \
      || stage_fail submission_package "prepared package is missing regular $required"
  done

  hp_manifest_load "$entry_dir/entry.env" || exit 2
fi
decompressed_output="$HP_DECOMPRESSED_OUTPUT"
command_line_bytes="$(stat --format='%s' "$entry_dir/$HP_COMPRESSOR_ARGUMENTS")"
command_line_sha256="$(sha256sum "$entry_dir/$HP_COMPRESSOR_ARGUMENTS" | awk '{print $1}')"

if [[ -z "$geekbench_score" ]]; then
  hp_judging_state_write geekbench
  geekbench_score="$("$script_dir/benchmark.sh" \
    --skip-build --image "$image" \
    --qualification-os "$qualification_os" \
    --results "$run_results/calibration" --skip-storage-preflight)" \
    || stage_fail geekbench "automatic calibration failed"
fi
time_limit_seconds="$(awk -v score="$geekbench_score" \
  'BEGIN { print int((70000 * 3600) / score) }')"

hp_judging_state_write dependencies
if [[ "$loose_runtime" == true ]]; then
  dependency_runtime_image="$image"
elif ! dependency_images="$(hp_dependency_image_build \
    "$script_dir" "$image" "$entry_dir" "$run_results/dependencies")"; then
  stage_fail dependencies "install.sh dependency image failed"
else
  IFS=$'\t' read -r dependency_build_image dependency_runtime_image <<< "$dependency_images"
fi
check_work_capacity \
  || stage_fail work_storage "after dependency-image construction: $work_capacity_error"

common_limits=(
  --geekbench-score "$geekbench_score"
  --memory-limit-bytes "$memory_limit_bytes"
  --disk-limit-bytes "$disk_limit_bytes"
  --disk-poll-seconds "$disk_poll_seconds"
  --cpus "$cpu_limit"
  --runtime-exec-policy "$runtime_exec_policy"
  --work-root "$work_root"
  --image "$dependency_runtime_image"
  --expected-size "$expected_size"
)
if [[ "$cold_cache" == true ]]; then
  common_limits+=(--cold-cache --cold-cache-helper "$cold_cache_helper")
fi

if [[ "$supplied_compressor" == true ]]; then
  source "$script_dir/lib/supplied-compression.sh"
  run_supplied_compression
  exit 0
fi

mkdir -p -- "$run_results/execution/submitted" "$run_results/execution/rebuilt"
submitted_archive="$submission_entry_dir/$HP_ARCHIVE"
submitted_qualification=skipped_source_only
if [[ "$qualify_submitted" != true ]]; then
  execution_mode=serial
  if [[ "$compression_first" == true ]]; then
    submitted_qualification=skipped_compression_first
    # Snapshot the actual submitted bytes before starting a potentially multi-day run.
    submitted_archive="$run_results/execution/submitted/$HP_ARCHIVE"
    cp -P --reflink=auto -- "$submission_entry_dir/$HP_ARCHIVE" "$submitted_archive" \
      && [[ -f "$submitted_archive" && ! -L "$submitted_archive" ]] \
      && chmod 0444 -- "$submitted_archive" || stage_fail submitted_archive "could not snapshot submitted archive"
    echo "[$entry_name] compression first: comparing against the submitted archive without executing it" >&2
  elif [[ "$compression_only" == true ]]; then
    submitted_qualification=skipped_compression_only
    echo "[$entry_name] compression-only diagnostic: both decompression stages skipped; this is not a full qualification" >&2
  else
    echo "[$entry_name] source-only mode: submitted decompression qualification skipped" >&2
  fi
else
  hp_judging_state_write submitted_validation
  submitted_execution_dir="$run_results/execution/submitted"
  if [[ "$HP_ENTRY_FORMAT" == self-extracting ]]; then
    if ! "$script_dir/validate-executable.sh" \
        --image "$image" --format "$HP_ARCHIVE_FORMAT" \
        --results "$run_results/validation/submitted-archive" \
        --output "$submitted_execution_dir/$HP_ARCHIVE" \
        "$submission_entry_dir/$HP_ARCHIVE" >/dev/null; then
      stage_fail submitted_validation "declared ARCHIVE could not be validated"
    fi
  else
    if ! "$script_dir/validate-executable.sh" \
        --image "$image" --format "$HP_DECOMPRESSOR_FORMAT" \
        --results "$run_results/validation/submitted-decompressor" \
        --output "$submitted_execution_dir/$HP_DECOMPRESSOR" \
        "$submission_entry_dir/$HP_DECOMPRESSOR" >/dev/null; then
      stage_fail submitted_validation "declared DECOMPRESSOR could not be validated"
    fi
  fi

  qualification_command=("$script_dir/qualify-archive.sh" --skip-build --skip-storage-preflight
    --status-path-file "$run_results/live-status/submitted-decompression.path"
    --container-id-file "$qualification_container_file"
    --results "$run_results/submitted-decompression"
    --output "$decompressed_output" --qualification-os "$qualification_os" "${common_limits[@]}")
  if [[ "$HP_ENTRY_FORMAT" == self-extracting ]]; then
    qualification_command+=(--executable "$HP_ARCHIVE")
  else
    qualification_command+=(
      --executable "$HP_DECOMPRESSOR"
      --arguments-file "$entry_dir/$HP_DECOMPRESSOR_ARGUMENTS"
      --payload-file "$submission_entry_dir/$HP_ARCHIVE"
      --payload-name "$HP_ARCHIVE"
    )
  fi
  qualification_command+=("$submitted_execution_dir" "$reference_path")

  if (( job_slots == 2 )); then
    execution_mode=adaptive-parallel
  else
    execution_mode=serial
  fi
fi

compressor_path="$run_results/generated/$HP_COMPRESSOR"
decompressor_path=""
build_options=()
if [[ "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
  decompressor_path="$run_results/generated/$HP_DECOMPRESSOR"
  build_options+=(--decompressor-output "$decompressor_path")
fi
hp_judging_state_write compressor_build
if ! "$script_dir/build-compressor.sh" \
    --skip-base-build --image "$image" \
    --dependency-build-image "$dependency_build_image" \
    --work-root "$work_root" --results "$run_results/build" \
    --output "$compressor_path" "${build_options[@]}" "$entry_dir"; then
  stage_fail compressor_build "standard offline build failed"
fi

compressor_exec_path="$run_results/execution/rebuilt/$HP_COMPRESSOR"
hp_judging_state_write compressor_validation
if ! "$script_dir/validate-executable.sh" \
    --image "$image" --format "$HP_COMPRESSOR_FORMAT" \
    --results "$run_results/validation/rebuilt-compressor" \
    --output "$compressor_exec_path" "$compressor_path" >/dev/null; then
  stage_fail compressor_validation "rebuilt COMPRESSOR could not be validated"
fi
decompressor_exec_path=""
if [[ "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
  decompressor_exec_path="$run_results/execution/rebuilt/$HP_DECOMPRESSOR"
  if ! "$script_dir/validate-executable.sh" \
      --image "$image" --format "$HP_DECOMPRESSOR_FORMAT" \
      --results "$run_results/validation/rebuilt-decompressor" \
      --output "$decompressor_exec_path" "$decompressor_path" >/dev/null; then
    stage_fail decompressor_validation "rebuilt DECOMPRESSOR could not be validated"
  fi
fi

generated_archive="$run_results/generated/$HP_ARCHIVE"
compression_projection_options=()
if [[ "$source_only" != true ]]; then
  compression_projection_options=(
    --expected-output-size "$(stat --format='%s' "$submitted_archive")"
  )
fi
compression_command=("$script_dir/compress-entry.sh" \
    --status-path-file "$run_results/live-status/compression.path" \
    "${common_limits[@]}" \
    --results "$run_results/compression" \
    --output "$generated_archive" \
    "${compression_projection_options[@]}" \
    "$entry_dir" "$compressor_exec_path" "$reference_path")

compression_complete=false
adaptive_restart_serial=false
qualification_projection=not_observed
compression_projection=not_observed
compression_resource_failure=false

if [[ "$source_only" == true || "$job_slots" == 1 ]]; then
  if [[ "$qualify_submitted" == true ]]; then
    hp_judging_state_write submitted_decompression
    echo "[$entry_name] validating submitted decompression in serial mode" >&2
    if ! run_serial_worker qualification_pid "${qualification_command[@]}"; then
      stage_fail submitted_decompression "submitted decompression did not qualify"
    fi
    submitted_qualification=pass
  fi
  echo "[$entry_name] starting rebuilt-compressor compression (serial mode)" >&2
  hp_judging_state_write compression
  compression_container_file="$run_results/compression-container-id"
  if ! run_serial_worker compression_pid "${compression_command[@]}" \
      --container-id-file "$compression_container_file"; then
    # Only continue with a completed archive explicitly retained by the worker,
    # never with a partial output from an interrupted or failed execution.
    reports=("$run_results"/compression/*/compression-*/compression.env)
    if [[ "$compression_first" == true && ${#reports[@]} == 1 && -f "${reports[0]}" \
        && -f "$generated_archive" && ! -L "$generated_archive" ]] \
        && grep -qx 'archive_retained=yes' "${reports[0]}" \
        && grep -Eqx 'status=FAIL_(TIME|DISK|MEMORY)' "${reports[0]}"; then
      compression_resource_failure=true
      echo "[$entry_name] compression exceeded a limit; comparing and decompressing its completed archive. The run still fails qualification." >&2
    else
      stage_fail compression "rebuilt compressor failed"
    fi
  fi
  compression_complete=true
else
  hp_judging_state_write adaptive_runtime
  adaptive_dir="$run_results/adaptive-control"
  mkdir -p -- "$adaptive_dir"
  chmod 0700 -- "$adaptive_dir"
  adaptive_gate="$adaptive_dir/start.gate"
  qualification_ready="$adaptive_dir/decompressor.ready"
  compression_ready="$adaptive_dir/compressor.ready"
  qualification_status_pointer="$adaptive_dir/decompressor-status.path"
  compression_status_pointer="$adaptive_dir/compressor-status.path"
  compression_container_file="$adaptive_dir/compressor-container-id"

  qualification_adaptive_command=("${qualification_command[@]}"
    --status-path-file "$qualification_status_pointer"
    --start-gate "$adaptive_gate" --ready-file "$qualification_ready")
  compression_adaptive_command=("${compression_command[@]}"
    --container-id-file "$compression_container_file"
    --status-path-file "$compression_status_pointer"
    --start-gate "$adaptive_gate" --ready-file "$compression_ready")

  echo "[$entry_name] staging submitted decompression and rebuilt compression for a coordinated start" >&2
  waiting_for_start_gate=true
  "${qualification_adaptive_command[@]}" &
  qualification_pid=$!
  "${compression_adaptive_command[@]}" &
  compression_pid=$!
  if ! wait_for_coordinated_readiness \
      "$qualification_pid" "$compression_pid" \
      "$qualification_ready" "$compression_ready"; then
    cleanup_compression
    cleanup_qualification
    stage_fail adaptive_start "a worker failed before the coordinated start"
  fi
  printf 'start\n' > "$adaptive_gate"
  waiting_for_start_gate=false
  chmod 0400 -- "$adaptive_gate"
  echo "[$entry_name] submitted decompression and rebuilt compression started together" >&2

  hp_wait_parallel_workers
  rm -f -- "$adaptive_gate" "$qualification_ready" "$compression_ready" \
    "$qualification_status_pointer" "$compression_status_pointer"
  if (( qualification_exit != 0 )); then
    stage_fail submitted_decompression "submitted decompression did not qualify (exit $qualification_exit); compression exit $compression_exit"
  fi
  (( compression_exit == 0 )) || stage_fail compression "rebuilt compressor failed (exit $compression_exit)"
  submitted_qualification=pass
  compression_complete=true
  qualification_projection=completed
  compression_projection=completed
fi

generated_sha256="$(sha256sum "$generated_archive" | awk '{print $1}')"
hp_judging_state_write generated_validation
submitted_archive_bytes=not_provided
submitted_sha256=not_provided
submitted_md5=not_provided
archives_identical=not_evaluated
rebuilt_decompressor_identical=not_evaluated
if [[ "$source_only" != true ]]; then
  submitted_archive_bytes="$(stat --format='%s' "$submitted_archive")"
  submitted_sha256="$(sha256sum "$submitted_archive" | awk '{print $1}')"
  submitted_md5="$(md5sum -- "$submitted_archive" | awk '{print $1}')"
  if [[ "$HP_ENTRY_FORMAT" != separate-decompressor ]]; then rebuilt_decompressor_identical=not_applicable; fi
fi
if [[ "$qualify_submitted" == true \
    && "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
  if cmp --silent -- "$submission_entry_dir/$HP_DECOMPRESSOR" "$decompressor_path"; then
    rebuilt_decompressor_identical=yes
  else
    rebuilt_decompressor_identical=no
  fi
fi
if [[ "$source_only" != true ]]; then
  if cmp --silent -- "$submitted_archive" "$generated_archive"; then
    archives_identical=yes
  else
    archives_identical=no
  fi
fi
if [[ "$compression_first" == true ]]; then
  comparison=MISMATCH
  if [[ "$submitted_sha256" == "$generated_sha256" ]]; then comparison=MATCH; fi
  printf 'submitted_archive_sha256=%s\ngenerated_archive_sha256=%s\narchive_sha256_comparison=%s\n' \
    "$submitted_sha256" "$generated_sha256" "$comparison" > "$run_results/checksum.env"
  printf '[%s] Archive SHA-256: %s\n  submitted: %s\n  generated: %s\n' \
    "$entry_name" "$comparison" "$submitted_sha256" "$generated_sha256" >&2
fi
if [[ "$compression_only" == true ]]; then
  second_decompression=skipped_compression_only
  echo "[$entry_name] compression complete; generated-archive decompression skipped by --compression-only" >&2
elif [[ "$qualify_submitted" == true && "$archives_identical" == yes \
    && "$rebuilt_decompressor_identical" != no ]]; then
  second_decompression=skipped_identical
  echo "[$entry_name] generated archive is byte-identical; second decompression skipped" >&2
else
  second_decompression=required
  if [[ "$source_only" == true ]]; then
    echo "[$entry_name] qualifying the source-built generated archive" >&2
  else
    echo "[$entry_name] generated artifacts require a fresh decompression" >&2
  fi
  generated_qualification=("$script_dir/qualify-archive.sh" --skip-build --skip-storage-preflight
    --container-id-file "$qualification_container_file"
    --status-path-file "$run_results/live-status/generated-decompression.path"
    --results "$run_results/generated-decompression"
    --output "$decompressed_output" --qualification-os "$qualification_os" "${common_limits[@]}")
  if [[ "$HP_ENTRY_FORMAT" == self-extracting ]]; then
    generated_execution_dir="$run_results/execution/generated-archive"
    mkdir -p -- "$generated_execution_dir"
    if ! "$script_dir/validate-executable.sh" \
        --image "$image" --format "$HP_ARCHIVE_FORMAT" \
        --results "$run_results/validation/generated-archive" \
        --output "$generated_execution_dir/$HP_ARCHIVE" \
        "$generated_archive" >/dev/null; then
      stage_fail generated_validation "generated ARCHIVE could not be validated"
    fi
    generated_qualification+=(--executable "$HP_ARCHIVE")
    generated_qualification_dir="$generated_execution_dir"
  else
    generated_qualification+=(
      --executable "$HP_DECOMPRESSOR"
      --arguments-file "$entry_dir/$HP_DECOMPRESSOR_ARGUMENTS"
      --payload-file "$generated_archive"
      --payload-name "$HP_ARCHIVE"
    )
    generated_qualification_dir="$run_results/execution/rebuilt"
  fi
  generated_qualification+=("$generated_qualification_dir" "$reference_path")
  hp_judging_state_write generated_decompression
  if ! run_serial_worker qualification_pid "${generated_qualification[@]}"; then
    stage_fail generated_decompression "generated archive decompression did not qualify"
  fi
  second_decompression=pass
fi
if [[ "$compression_resource_failure" == true ]]; then
  stage_fail compression "generated archive decompressed successfully, but compression exceeded a resource limit"
fi

hp_judging_state_write scoring
compressor_bytes="$(stat --format='%s' "$compressor_path")"
generated_archive_bytes="$(stat --format='%s' "$generated_archive")"
decompressor_bytes=0
decompressor_multiplier=0
decompressor_command_line_bytes=0
if [[ "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
  decompressor_bytes="$(stat --format='%s' "$decompressor_path")"
  decompressor_command_line_bytes="$(stat --format='%s' "$entry_dir/$HP_DECOMPRESSOR_ARGUMENTS")"
  if cmp --silent -- "$compressor_path" "$decompressor_path"; then
    decompressor_multiplier=1
  else
    decompressor_multiplier=2
  fi
fi
formal_total_bytes="$((compressor_bytes + generated_archive_bytes + command_line_bytes \
  + decompressor_multiplier * decompressor_bytes + decompressor_command_line_bytes))"
threshold_bytes="$(awk -v record="$record_size" 'BEGIN { print int(record * 0.99) }')"
improvement_percent="$(awk -v total="$formal_total_bytes" -v record="$record_size" \
  'BEGIN { printf "%.6f", 100 * (record - total) / record }')"
if (( formal_total_bytes <= threshold_bytes )); then
  record_status=MEETS_ONE_PERCENT
else
  record_status=DOES_NOT_MEET_ONE_PERCENT
fi
if [[ "$compression_only" == true ]]; then
  technical_verdict=COMPRESSION_ONLY_PASS
elif [[ "$compression_first" == true ]]; then
  technical_verdict=COMPRESSION_FIRST_PASS
elif [[ "$source_only" == true ]]; then
  technical_verdict=SOURCE_ONLY_PASS
  evaluation_scope=source_only
else
  technical_verdict=PASS
  evaluation_scope=full_submission
fi

{
  echo "technical_verdict=$technical_verdict"
  echo "evaluation_scope=$evaluation_scope"
  echo "compression_only=$compression_only"
  echo "submitted_qualification=$submitted_qualification"
  echo "record_status=$record_status"
  echo "entry=$entry_name"
  echo "geekbench5_score=$geekbench_score"
  echo "time_limit_seconds=$time_limit_seconds"
  echo "memory_limit_bytes=$memory_limit_bytes"
  echo "execution_environment_memory_bytes=$HP_EXECUTION_RAM_BYTES"
  echo "disk_limit_bytes=$disk_limit_bytes"
  echo "job_slots=$job_slots"
  echo "execution_mode=$execution_mode"
  echo "adaptive_restart_serial=$adaptive_restart_serial"
  echo "qualification_projection=$qualification_projection"
  echo "compression_projection=$compression_projection"
  operator_attention=no
  for notice in "$run_results/operator-attention.env" \
      "$run_results"/{submitted-decompression,compression,generated-decompression}/*/*/operator-attention.env; do
    if [[ -f "$notice" ]]; then operator_attention=yes; break; fi
  done
  echo "operator_attention=$operator_attention"
  echo "common_image=$image"
  echo "common_image_id=$(docker image inspect "$image" --format '{{.Id}}')"
  echo "dependency_build_image=$dependency_build_image"
  echo "dependency_build_image_id=$(docker image inspect "$dependency_build_image" --format '{{.Id}}')"
  echo "dependency_runtime_image=$dependency_runtime_image"
  echo "dependency_runtime_image_id=$(docker image inspect "$dependency_runtime_image" --format '{{.Id}}')"
  echo "runtime_exec_policy=$runtime_exec_policy"
  echo "cold_cache=$cold_cache"
  echo "entry_format=$HP_ENTRY_FORMAT"
  echo "execution_platform=$HP_EXECUTION_PLATFORM"
  echo "qualification_os=$qualification_os"
  echo "qualification_os_image=$qualification_os_image"
  echo "archives_identical=$archives_identical"
  echo "second_decompression=$second_decompression"
  echo "rebuilt_decompressor_identical=$rebuilt_decompressor_identical"
  echo "submitted_archive_bytes=$submitted_archive_bytes"
  echo "submitted_archive_sha256=$submitted_sha256"
  echo "submitted_archive_md5=$submitted_md5"
  echo "generated_archive_bytes=$generated_archive_bytes"
  echo "generated_archive_sha256=$generated_sha256"
  echo "generated_archive_md5=$(md5sum -- "$generated_archive" | awk '{print $1}')"
  echo "compressor_bytes=$compressor_bytes"
  echo "decompressor_bytes=$decompressor_bytes"
  echo "decompressor_multiplier=$decompressor_multiplier"
  echo "command_line_bytes=$command_line_bytes"
  echo "command_line_sha256=$command_line_sha256"
  echo "decompressor_command_line_bytes=$decompressor_command_line_bytes"
  echo "formal_total_bytes=$formal_total_bytes"
  echo "previous_record_bytes=$record_size"
  echo "one_percent_threshold_bytes=$threshold_bytes"
  echo "improvement_percent=$improvement_percent"
  echo "judging_image_id=$(docker image inspect "$image" --format '{{.Id}}')"
} > "$run_results/final.env"

{
  if [[ "$compression_only" == true ]]; then
    echo "Compression-only diagnostic: PASS (not a full qualification)"
    echo "Submitted and generated-archive decompression: skipped by request"
  elif [[ "$compression_first" == true ]]; then
    echo "Compression and generated-archive qualification: PASS (submitted archive not executed)"
  elif [[ "$source_only" == true ]]; then
    echo "Source-only diagnostic: PASS"
    echo "Submitted decompression qualification: skipped"
  else
    echo "Technical verdict: PASS"
  fi
  echo "Record threshold: $record_status"
  echo "Generated/submitted archives identical: $archives_identical"
  echo "Second generated-archive decompression: $second_decompression"
  echo "Formal size S: $formal_total_bytes bytes"
  echo "  rebuilt compressor: $compressor_bytes"
  if [[ "$HP_ENTRY_FORMAT" == separate-decompressor ]]; then
    echo "  rebuilt decompressor: $decompressor_multiplier x $decompressor_bytes"
    echo "  decompressor command-line options: $decompressor_command_line_bytes"
  fi
  echo "  generated archive: $generated_archive_bytes"
  echo "  command-line options: $command_line_bytes"
  echo "Improvement over $record_size: $improvement_percent%"
  echo "Geekbench 5 T: $geekbench_score; limit per executable: $(hp_format_hms "$time_limit_seconds")"
  echo "RAM peak-RSS limit: $(hp_format_gib "$memory_limit_bytes")"
  echo "Execution-environment RAM: $(hp_format_gib "$HP_EXECUTION_RAM_BYTES")"
  echo "Qualification OS: $qualification_os"
  echo "Qualification image: $qualification_os_image"
  echo "Disk: $(hp_format_gb "$disk_limit_bytes")"
  echo "Execution mode: $execution_mode ($job_slots long-running job slots)"
  if [[ "$operator_attention" == yes ]]; then
    echo "Operator attention issued: yes (see operator-attention.env in the run or worker results)"
  fi
  echo "Runtime executable policy: $runtime_exec_policy"
  echo "Cold cache: $cold_cache"
  echo "Results: $run_results"
  echo
  "$script_dir/judging-status.sh" --report-only "$run_results"
} | tee "$run_results/final-report.txt"
