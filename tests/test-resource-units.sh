#!/usr/bin/env bash
set -Eeuo pipefail

readonly project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$project_dir/lib/prize-limits.sh"
source "$project_dir/lib/resource-units.sh"

[[ "$HP_PEAK_RSS_LIMIT_BYTES" == 10737418240 ]]
[[ "$HP_EXECUTION_RAM_BYTES" == 17179869184 ]]
[[ "$(hp_format_gib "$HP_PEAK_RSS_LIMIT_BYTES")" == "10 GiB" ]]
[[ "$(hp_format_gib "$HP_EXECUTION_RAM_BYTES")" == "16 GiB" ]]
[[ "$(hp_format_gib 1207959552)" == "1.125 GiB" ]]
[[ "$(hp_format_gib 142606336)" == "0.1328125 GiB" ]]
[[ "$(hp_format_gib 1)" == "0.0000000009 GiB" ]]
[[ "$(hp_format_gb 100000000000)" == "100 GB" ]]
[[ "$(hp_format_gb 104857600)" == "0.1048576 GB" ]]
[[ "$(hp_format_gb 1)" == "0.000000001 GB" ]]
[[ "$(hp_format_hms 1)" == "00:00:01" ]]
[[ "$(hp_format_hms 30)" == "00:00:30" ]]
[[ "$(hp_format_hms 159191)" == "44:13:11" ]]
[[ "$(hp_format_hms 360000)" == "100:00:00" ]]

source "$project_dir/docker/runtime-report"
source "$project_dir/lib/entrant-progress.sh"
source "$project_dir/lib/runtime-handoff.sh"
[[ "$(hp_format_gib_runtime 10737418240)" == "10 GiB" ]]
[[ "$(hp_format_gb_runtime 100000000000)" == "100 GB" ]]
[[ "$(hp_format_hms_runtime 360000)" == "100:00:00" ]]
runtime_status_start="$(date +%s)"
runtime_status_line="$(hp_emit_runtime_status \
  "$runtime_status_start" "$((runtime_status_start + 60))" \
  14000000000 100000000000 17179869184 /tmp/hutter-output-does-not-exist unavailable \
  2>&1)"
[[ "$runtime_status_line" == STATUS:*wall-elapsed=*wall-remaining=*cpu-used=unavailable* ]] \
  || { echo "runtime status did not distinguish wall and CPU time" >&2; exit 1; }
[[ "$runtime_status_line" == *disk=14\ GB/100\ GB* ]] \
  || { echo "runtime status did not report disk allocation" >&2; exit 1; }
[[ "$runtime_status_line" == *'output=hutter-output-does-not-exist=not-created'* ]] \
  || { echo "runtime status did not report output state" >&2; exit 1; }
[[ "$runtime_status_line" == *'expected-output-bytes=unavailable linear-progress=unavailable linear-projected-total=unavailable linear-projected-margin=unavailable'* ]] \
  || { echo "runtime status did not explicitly report unavailable projection" >&2; exit 1; }
[[ "$runtime_status_line" == *'read-cursor=unavailable read-linear-progress=unavailable read-linear-projected-total=unavailable read-linear-projected-margin=unavailable' ]] \
  || { echo "runtime status did not explicitly report unavailable read projection" >&2; exit 1; }

projection_output="$(mktemp)"
truncate --size=50 "$projection_output"
projection_start="$(( $(date +%s) - 10 ))"
projection_status_line="$(hp_emit_runtime_status \
  "$projection_start" "$((projection_start + 1000))" \
  14000000000 100000000000 17179869184 "$projection_output" unavailable 100 \
  2>&1)"
rm -f -- "$projection_output"
[[ "$projection_status_line" == *'expected-output-bytes=100 linear-progress=50.00%'* ]] \
  || { echo "runtime status did not calculate linear output progress" >&2; exit 1; }
[[ "$projection_status_line" =~ linear-projected-total=[0-9]+:[0-9]{2}:[0-9]{2} \
    && "$projection_status_line" =~ linear-projected-margin=[+-][0-9]+:[0-9]{2}:[0-9]{2} ]] \
  || { echo "runtime status did not calculate linear wall-time projection" >&2; exit 1; }

# Sample the entrant independently of byte growth and the supervisor clock.
(
  report_dir=$(mktemp -d)
  trap 'rm -rf -- "$report_dir"' EXIT
  runtime_phase=compression
  sample_now=1700000500
  date() { if [[ "$*" == +%s ]]; then echo "$sample_now"; else command date "$@"; fi; }
  hp_find_runtime_read_cursor() { return 1; }
  log="$report_dir/stderr.log"
  # 21.60% at 216 seconds => 1000 seconds total, even at a later poll.
  printf 'progress 21.50 %%\r\nprogress 21.60 %%\r\n' > "$log"
  touch -d @1700000216 "$log"
  emit() { hp_emit_runtime_status 1700000000 1700001100 0 1000 1000 "$report_dir/output" unavailable 100 "$report_dir" "$report_dir/status"; }
  truncate -s 10 "$report_dir/output"
  emit 2>"$report_dir/display"
  grep -Fq 'phase=compression entrant-progress=21.60% entrant-observed-utc=2023-11-14T22:16:56Z entrant-sample-age=00:04:44 entrant-estimated-finish-utc=2023-11-14T22:30:00Z entrant-projected-margin=+00:01:40' "$report_dir/display"
  grep -q 'linear-progress=10.00%' "$report_dir/display"
  grep -qx 'projection_overflow=yes' "$report_dir/status" # independent of entrant's optimistic estimate
  printf '%s\n' 'diagnostic message' 'progress 101 %' 'progress 3e1 %' >> "$log"
  printf 'progress 99.99 %%' >> "$log"  # incomplete
  [[ "$(hp_entrant_sample "$log")" == '2160 unknown' ]]
  sample_now=1700000600
  emit 2>"$report_dir/display"
  grep -q 'entrant-sample-age=00:06:24' "$report_dir/display"
  grep -qx 'entrant_finish_epoch=1700001000' "$report_dir/status"
  printf '\nprogress 0 %%\n' >> "$log"
  emit 2>"$report_dir/display"
  grep -q 'entrant-progress=0.00%' "$report_dir/display"
  grep -qx 'entrant_finish_epoch=unavailable' "$report_dir/status"
  # Truncating the tail must not turn a malformed long record into a valid one.
  printf 'xprogress 88.00 %%\n' > "$log"
  truncate -s 65537 "$log"
  if hp_entrant_sample "$log"; then exit 1; fi
  printf 'progress 100 %%\r' > "$log"
  [[ "$(hp_entrant_sample "$log")" == '10000 '* ]]
  ln -s "$log" "$report_dir/link"
  if hp_entrant_sample "$report_dir/link"; then exit 1; fi
)

cursor_dir="$(mktemp -d)"
cursor_input="$cursor_dir/staged-input"
truncate --size=100 "$cursor_input"
bash -c 'exec 3<"$1"; dd bs=1 count=25 <&3 >/dev/null 2>&1; sleep 30' \
  sh "$cursor_input" &
cursor_pid=$!
sleep 1
cursor_result="$(hp_find_runtime_read_cursor "$cursor_dir")"
kill "$cursor_pid" 2>/dev/null || true
wait "$cursor_pid" 2>/dev/null || true
rm -rf -- "$cursor_dir"
[[ "$cursor_result" == $'staged-input\t25\t100' ]] \
  || { echo "runtime status did not find the kernel read cursor: $cursor_result" >&2; exit 1; }

cursor_dir="$(mktemp -d)"
cursor_input="$cursor_dir/staged-input"
truncate --size=100 "$cursor_input"
bash -c 'exec 3<"$1"; dd bs=1 count=25 <&3 >/dev/null 2>&1; sleep 30' \
  sh "$cursor_input" &
cursor_pid=$!
sleep 1
cursor_start="$(( $(date +%s) - 10 ))"
cursor_machine_status="$cursor_dir/runtime-status.env"
cursor_status_line="$(hp_emit_runtime_status \
  "$cursor_start" "$((cursor_start + 1000))" \
  14000000000 100000000000 17179869184 /tmp/hutter-output-does-not-exist \
  unavailable unavailable "$cursor_dir" "$cursor_machine_status" 2>&1)"
cursor_machine_status_content="$(< "$cursor_machine_status")"
kill "$cursor_pid" 2>/dev/null || true
wait "$cursor_pid" 2>/dev/null || true
rm -rf -- "$cursor_dir"
[[ "$cursor_status_line" == *'read-cursor=staged-input=25/100 read-linear-progress=25.00%'* ]] \
  || { echo "runtime status did not calculate read-cursor progress" >&2; exit 1; }
[[ "$cursor_status_line" =~ read-linear-projected-total=[0-9]+:[0-9]{2}:[0-9]{2} \
    && "$cursor_status_line" =~ read-linear-projected-margin=[+-][0-9]+:[0-9]{2}:[0-9]{2} ]] \
  || { echo "runtime status did not calculate read-cursor wall-time projection" >&2; exit 1; }
[[ "$cursor_machine_status_content" == *$'projection_available=yes\nprojection_basis=read-cursor\nprojection_overflow=no'* ]] \
  || { echo "runtime status did not write trusted machine-readable projection" >&2; exit 1; }
readonly_collision_status="$(
  readonly start_epoch="$runtime_status_start"
  readonly deadline_epoch="$((runtime_status_start + 60))"
  readonly disk_bytes=14000000000
  readonly disk_limit_bytes=100000000000
  readonly cgroup_limit_bytes=17179869184
  readonly output_path=/tmp/hutter-output-does-not-exist
  readonly cgroup_cpu_start_usec=unavailable
  hp_emit_runtime_status \
    "$start_epoch" "$deadline_epoch" "$disk_bytes" "$disk_limit_bytes" \
    "$cgroup_limit_bytes" "$output_path" "$cgroup_cpu_start_usec" 2>&1
)"
[[ "$readonly_collision_status" == STATUS:* ]] \
  || { echo "runtime status collided with readonly caller variables" >&2; exit 1; }
grep -q '^readonly status_interval_seconds=60$' \
  "$project_dir/docker/run-compressor"
grep -q '^readonly status_interval_seconds=60$' \
  "$project_dir/docker/run-archive"
grep -q '^readonly cgroup_limit_bytes="${CGROUP_LIMIT_BYTES:-17179869184}"$' \
  "$project_dir/docker/run-compressor"
grep -q '^readonly cgroup_limit_bytes="${CGROUP_LIMIT_BYTES:-17179869184}"$' \
  "$project_dir/docker/run-archive"
grep -q -- '--env "CGROUP_LIMIT_BYTES=$HP_EXECUTION_RAM_BYTES"' \
  "$project_dir/compress-entry.sh"
grep -q -- '--env "CGROUP_LIMIT_BYTES=$HP_EXECUTION_RAM_BYTES"' \
  "$project_dir/qualify-archive.sh"

# The storage comparison must also work when container UID 0 is remapped. Its
# evidence is returned over trusted Docker stdout rather than written from the
# container into a host-root-owned bind directory.
grep -q 'chmod 0666 -- "\$target"' "$project_dir/storage-preflight.sh"
! grep -q -- '--output=/work/' "$project_dir/storage-preflight.sh"

handoff_dir="$(mktemp -d)"
handoff_gate="$handoff_dir/start.gate"
handoff_ready="$handoff_dir/worker.ready"
(
  hp_runtime_handoff_wait_for_gate "$handoff_gate" "$handoff_ready"
) &
handoff_pid=$!
for _ in {1..50}; do
  [[ -f "$handoff_ready" ]] && break
  sleep 0.02
done
[[ -f "$handoff_ready" ]] \
  || { echo "runtime handoff did not report readiness" >&2; exit 1; }
kill -0 "$handoff_pid" 2>/dev/null \
  || { echo "runtime handoff did not wait at the start gate" >&2; exit 1; }
printf 'start\n' > "$handoff_gate"
wait "$handoff_pid"
rm -rf -- "$handoff_dir"

qualify_help="$($project_dir/qualify-archive.sh --help)"
[[ "$qualify_help" == *"default: 10 GiB"* ]]
[[ "$qualify_help" == *"default: 100 GB"* ]]
[[ "$qualify_help" == *"process-tree (default)"* ]]
[[ "$qualify_help" == *"automatic ./Work"* ]]
[[ "$qualify_help" != *"10737418240 = 10 GiB"* ]]

assistance_help="$($project_dir/judging_assistance.sh --help)"
[[ "$assistance_help" == *"default: 10 GiB"* ]]
[[ "$assistance_help" == *"Default: 100 GB"* ]]
[[ "$assistance_help" == *"process-tree (default)"* ]]
[[ "$assistance_help" == *"automatic ./Work"* ]]

initial_capacity_line="$(grep -n '^check_work_capacity || die ' \
  "$project_dir/judging_assistance.sh" | cut -d: -f1)"
common_image_line="$(grep -n '^echo "Building the common judging image' \
  "$project_dir/judging_assistance.sh" | cut -d: -f1)"
post_dependency_capacity_line="$(grep -n '^check_work_capacity \\' \
  "$project_dir/judging_assistance.sh" | cut -d: -f1)"
compressor_build_line="$(grep -n 'if ! "$script_dir/build-compressor.sh"' \
  "$project_dir/judging_assistance.sh" | cut -d: -f1)"
(( initial_capacity_line < common_image_line ))
(( post_dependency_capacity_line < compressor_build_line ))

echo "resource unit format tests passed"
