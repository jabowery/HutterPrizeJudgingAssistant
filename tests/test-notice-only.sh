#!/usr/bin/env bash
set -Eeuo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo/lib/parallel-workers.sh"
source "$repo/docker/runtime-report"
report_dir="$(mktemp -d)"
trap 'rm -rf -- "$report_dir"' EXIT
runtime_phase=decompression
{
  hp_projection_notice no unavailable
  hp_projection_notice no unavailable
  hp_projection_notice no unavailable
  hp_projection_notice yes yes
  hp_projection_notice yes yes
} 2>"$report_dir/notices"
[[ $(grep -c reason=projection_unavailable "$report_dir/notices") == 1 ]]
[[ $(grep -c reason=projection_exceeds_allowance "$report_dir/notices") == 1 ]]

: > "$report_dir/process_tree_memory_exceeded"
write_report_value() { printf '%s\n' "$2" > "$report_dir/$1"; }
df() { printf 'Avail\n%s\n' "$test_free"; }
current_disk_bytes=100 peak_disk_bytes=100 disk_limit_bytes=50 resource_violation=none test_free=10000
hp_check_resource_notices
[[ "$resource_violation" == disk && ! -s "$report_dir/storage-guard" ]]
test_free=10
hp_check_resource_notices
[[ "$(<"$report_dir/storage-guard")" == pause ]]

# Neither ordering of parallel failure may cancel or restart the survivor.
emit_operator_attention() { printf '%s %s\n' "$@" > "$report_dir/peer"; }
for survivor in compression submitted_decompression; do
  rm -f "$report_dir/peer"
  (exit 7) & failed_pid=$!
  (for ((i=0;i<60;i++)); do [[ ! -s "$report_dir/peer" ]] || exit 0; sleep .1; done; exit 9) & survivor_pid=$!
  if [[ $survivor == compression ]]; then
    qualification_pid=$failed_pid compression_pid=$survivor_pid
  else
    qualification_pid=$survivor_pid compression_pid=$failed_pid
  fi
  hp_wait_parallel_workers
  [[ "$(<"$report_dir/peer")" == "$survivor peer_failed" ]]
  if [[ $survivor == compression ]]; then [[ $qualification_exit:$compression_exit == 7:0 ]]
  else [[ $qualification_exit:$compression_exit == 0:7 ]]; fi
done
# A failed observation must reconnect, not force-remove the container or
# lose the opportunity to collect the real exit code.
source "$repo/lib/runtime-evidence.sh"
hp_evidence_dir=$report_dir
active_container=fixture
: > "$report_dir/container.log"
docker() {
  case $1 in
    wait) if [[ ! -e "$report_dir/retried" ]]; then touch "$report_dir/retried"; return 1; fi
          echo 17 ;;
    ps) echo "$active_container" ;;
    inspect) echo '{}' ;;
    *) echo "unexpected docker $*" >&2; return 1 ;;
  esac
}
hp_evidence_wait
grep -qx '17' "$report_dir/container-exit-code"
grep -q reason=observation_lost "$report_dir/container.log"
echo 'operator-only stop policy tests passed'
