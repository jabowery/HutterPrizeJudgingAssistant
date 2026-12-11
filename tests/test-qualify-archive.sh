#!/usr/bin/env bash
set -Eeuo pipefail

readonly project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT

# Small diagnostic fixtures do not need fio or host-wide cache eviction.
# Optionally use an independently tagged, already-built test image.
qualify=("$project_dir/qualify-archive.sh" --skip-storage-preflight --work-root "$test_dir/work")
if (( $# )); then qualify+=(--skip-build --image "$1"); fi

mkdir -p \
  "$test_dir/Entries/Good" \
  "$test_dir/Entries/Fork" \
  "$test_dir/Entries/Bad" \
  "$test_dir/Entries/Nested" \
  "$test_dir/Entries/ProcessTree" \
  "$test_dir/Entries/Memory" \
  "$test_dir/Entries/AggregateMemory" \
  "$test_dir/Entries/CpuLimit" \
  "$test_dir/work"
printf 'small judging fixture\n' > "$test_dir/enwik9"

cat > "$test_dir/Entries/Good/archive9" <<'EOF'
#!/bin/sh
set -eu
test -r archive9
test ! -e /reference/enwik9
if (: < /etc/passwd) 2>/dev/null; then
  echo "contestant escaped the filesystem allowlist" >&2
  exit 1
fi
test -r /proc/self/statm
test -r /proc/self/maps
read -r _resident_pages < /proc/self/statm
test -n "$_resident_pages"
: < /proc/self/maps
test -L /proc/self/exe
test -r /proc/self/exe
_uid_line=
_cap_eff=
_cap_bnd=
while IFS=: read -r _key _value; do
  case "$_key" in
    Uid) _uid_line=$_value ;;
    CapEff) _cap_eff=$_value ;;
    CapBnd) _cap_bnd=$_value ;;
  esac
done < /proc/self/status
case "$_uid_line" in *65532*) ;; *) exit 1 ;; esac
case "$_cap_eff" in *0000000000000000*) ;; *) exit 1 ;; esac
case "$_cap_bnd" in *0000000000000000*) ;; *) exit 1 ;; esac
if (printf 'forbidden\n' > /proc/self/comm) 2>/dev/null; then
  echo "contestant procfs was writable" >&2
  exit 1
fi
if (: < /proc/1/maps) 2>/dev/null; then
  echo "contestant could read the trusted supervisor maps" >&2
  exit 1
fi
if (: < /proc/1/fd/9) 2>/dev/null; then
  echo "contestant could duplicate a trusted supervisor descriptor" >&2
  exit 1
fi
test ! -e /proc/1/root
printf 'small judging fixture\n' > data9
EOF

cat > "$test_dir/Entries/Fork/archive9" <<'EOF'
#!/bin/sh
set -eu
(: < /proc/self/statm; printf 'small judging fixture\n' > data9) &
wait
EOF

cat > "$test_dir/Entries/Bad/archive9" <<'EOF'
#!/bin/sh
printf 'SMALL JUDGING FIXTURE\n' > data9
EOF

cat > "$test_dir/Entries/Nested/archive9" <<'EOF'
#!/bin/sh
if [ "${1:-}" = child ]; then
  exit 0
fi
./archive9 child
printf 'small judging fixture\n' > data9
EOF

cat > "$test_dir/Entries/ProcessTree/archive9" <<'EOF'
#!/bin/sh
if [ "${1:-}" = child ]; then
  printf 'small judging fixture\n' > data9
  exit 0
fi
exec ./archive9 child
EOF

cat > "$test_dir/Entries/CpuLimit/archive9" <<'EOF'
#!/bin/sh
set -eu
i=0
while [ "$i" -lt 3000000 ]; do
  i=$((i + 1))
done
printf 'small judging fixture\n' > data9
EOF

cat > "$test_dir/Entries/Memory/archive9" <<'EOF'
#!/bin/sh
set -eu
allocation=x
i=0
while [ "$i" -lt 24 ]; do
  allocation=$allocation$allocation
  i=$((i + 1))
done
printf 'small judging fixture\n' > data9
EOF

cat > "$test_dir/Entries/AggregateMemory/archive9" <<'EOF'
#!/bin/sh
allocate_and_finish() {
  allocation=x
  i=0
  while [ "$i" -lt 22 ]; do
    allocation=$allocation$allocation
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt 800000 ]; do i=$((i + 1)); done
}
allocate_and_finish &
allocate_and_finish &
wait
printf 'small judging fixture\n' > data9
EOF

chmod 0555 \
  "$test_dir/Entries/Good/archive9" \
  "$test_dir/Entries/Fork/archive9" \
  "$test_dir/Entries/Bad/archive9" \
  "$test_dir/Entries/Nested/archive9" \
  "$test_dir/Entries/ProcessTree/archive9" \
  "$test_dir/Entries/Memory/archive9" \
  "$test_dir/Entries/AggregateMemory/archive9" \
  "$test_dir/Entries/CpuLimit/archive9"
readonly fixture_size="$(stat --format='%s' "$test_dir/enwik9")"

set +e
"${qualify[@]}" \
  --executable archive9 \
  --output data9 \
  --entry Good \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/good-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
good_exit=$?
set -e

if (( good_exit != 0 )); then
  find "$test_dir/good-results" -type f \
    \( -name stderr.log -o -name container.log -o -name time.txt \) \
    -print -exec sed -n '1,160p' {} \;
  exit "$good_exit"
fi

good_summary="$(find "$test_dir/good-results" -name summary.tsv -type f -print -quit)"
grep -q $'^Good\tPASS\t' "$good_summary"
good_report="$(find "$test_dir/good-results" -name report.txt -type f -print -quit)"
grep -q '^Time limit: 00:00:30 (explicit override; no Geekbench score)$' "$good_report"
grep -q '^Memory peak-RSS limit: 0.125 GiB$' "$good_report"
grep -q '^Execution-environment RAM: 16 GiB$' "$good_report"
grep -q '^Disk limit: 0.1048576 GB allocated (sampled every 00:00:01)$' "$good_report"
good_procfs_evidence="$(find "$test_dir/good-results" \
  -name procfs_scope -type f -print -quit)"
good_result_dir="$(dirname -- "$good_procfs_evidence")"
grep -q '^container-pid-namespace$' "$good_result_dir/procfs_scope"
grep -q '^read-only-landlock$' "$good_result_dir/procfs_contestant_access"
grep -q '^0$' "$good_result_dir/supervisor_uid"
grep -q '^65532$' "$good_result_dir/contestant_uid"
grep -Eq '^[1-9][0-9]*$' "$good_result_dir/landlock_abi"
good_inspect="$(find "$test_dir/good-results" \
  -name container-inspect.json -type f -print -quit)"
grep -q '"Memory": 17179869184' "$good_inspect"
grep -q '"MemorySwap": 17179869184' "$good_inspect"

set +e
"${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --entry Fork \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/fork-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
fork_exit=$?
set -e
if (( fork_exit != 0 )); then
  find "$test_dir/fork-results" -type f \
    \( -name stderr.log -o -name stdout.log -o -name container.log \
       -o -name files.tsv -o -name time.txt -o -name output_status \) \
    -print -exec sed -n '1,160p' {} \;
  exit "$fork_exit"
fi
fork_summary="$(find "$test_dir/fork-results" -name summary.tsv -type f -print -quit)"
grep -q $'^Fork\tPASS\t' "$fork_summary"
grep -q $'\tidentical (data9)$' "$fork_summary"

# A typo must not lose the comparison or silently satisfy the name contract.
if "${qualify[@]}" --skip-build --executable archive9 --output wrong_name \
    --expected-size "$fixture_size" --time-limit-seconds 30 \
    --disk-limit-bytes 104857600 --disk-poll-seconds 1 --results "$test_dir/typo" \
    "$test_dir/Entries/Fork" "$test_dir/enwik9"; then exit 1; fi
grep -q $'^Fork\tFAIL_OUTPUT\t.*\tidentical (data9); expected filename wrong_name$' \
  "$test_dir"/typo/*/summary.tsv

# Even if a staged executable itself matches the reference perfectly, it is
# not an output. Exclude it both by explicit name and during fallback.
if "${qualify[@]}" --skip-build --executable archive9 --output archive9 \
    --expected-size "$(stat -c %s "$test_dir/Entries/Fork/archive9")" \
    --time-limit-seconds 30 --disk-limit-bytes 104857600 --disk-poll-seconds 1 \
    --results "$test_dir/input-only" "$test_dir/Entries/Fork" "$test_dir/Entries/Fork/archive9"; then exit 1; fi
grep -q $'^Fork\tFAIL_OUTPUT\t.*\tnot checked (no_eligible_output)$' \
  "$test_dir"/input-only/*/summary.tsv

set +e
"${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --output data9 \
  --entry Bad \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/bad-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
bad_exit=$?
set -e

(( bad_exit != 0 ))
bad_summary="$(find "$test_dir/bad-results" -name summary.tsv -type f -print -quit)"
grep -q $'^Bad\tFAIL_MISMATCH\t' "$bad_summary"
grep -q 'different (data9: content_mismatch)' "$bad_summary"

set +e
"${qualify[@]}" \
  --skip-build \
  --runtime-exec-policy strict \
  --executable archive9 \
  --output data9 \
  --entry Nested \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/nested-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
nested_exit=$?
set -e
(( nested_exit != 0 ))
nested_summary="$(find "$test_dir/nested-results" -name summary.tsv -type f -print -quit)"
grep -q $'^Nested\tFAIL_EXECUTION\t' "$nested_summary"
nested_stderr="$(find "$test_dir/nested-results" -name stderr.log -type f -print -quit)"
grep -q 'rejected an undeclared additional executable invocation' "$nested_stderr"

set +e
"${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --output data9 \
  --entry ProcessTree \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/process-tree-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
process_tree_exit=$?
set -e
if (( process_tree_exit != 0 )); then
  find "$test_dir/process-tree-results" -type f \
    \( -name stderr.log -o -name execution-events.tsv \
       -o -name time.txt -o -name runtime_exec_policy \) \
    -print -exec sed -n '1,160p' {} \;
  exit "$process_tree_exit"
fi
process_tree_summary="$(find "$test_dir/process-tree-results" \
  -name summary.tsv -type f -print -quit)"
grep -q $'^ProcessTree\tPASS\t' "$process_tree_summary"
process_tree_events="$(find "$test_dir/process-tree-results" \
  -name execution-events.tsv -type f -print -quit)"
grep -q $'\texec-permitted\t.*\t./archive9$' "$process_tree_events"
process_tree_policy="$(find "$test_dir/process-tree-results" \
  -name runtime_exec_policy -type f -print -quit)"
grep -qx process-tree "$process_tree_policy"
process_tree_inputs="$(find "$test_dir/process-tree-results" \
  -name phase-inputs.tsv -type f -print -quit)"
grep -q $'^executable\tarchive9\t[0-9][0-9]*\t[0-9a-f]\{64\}$' \
  "$process_tree_inputs"
grep -q $'^arguments\tdeclared.arguments\t0\t[0-9a-f]\{64\}$' \
  "$process_tree_inputs"
process_tree_peak="$(find "$test_dir/process-tree-results" \
  -name process_tree_peak_rss_bytes -type f -print -quit)"
grep -Eq '^[1-9][0-9]*$' "$process_tree_peak"

set +e
"${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --output data9 \
  --entry Memory \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 8388608 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/memory-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
memory_exit=$?
set -e

(( memory_exit != 0 ))
memory_summary="$(find "$test_dir/memory-results" -name summary.tsv -type f -print -quit)"
grep -q $'^Memory\tFAIL_MEMORY\t' "$memory_summary"
memory_peak="$(find "$test_dir/memory-results" -name peak_rss_bytes -type f -print -quit)"
(( $(<"$memory_peak") > 8388608 ))

set +e
"${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --output data9 \
  --entry AggregateMemory \
  --expected-size "$fixture_size" \
  --time-limit-seconds 30 \
  --memory-limit-bytes 10485760 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/aggregate-memory-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
aggregate_memory_exit=$?
set -e
(( aggregate_memory_exit != 0 ))
aggregate_memory_summary="$(find "$test_dir/aggregate-memory-results" \
  -name summary.tsv -type f -print -quit)"
grep -q $'^AggregateMemory\tFAIL_MEMORY\t' "$aggregate_memory_summary"
grep -q 'identical (data9)' "$aggregate_memory_summary"
grep -qx 0 "$test_dir"/aggregate-memory-results/*/AggregateMemory/executable_exit_code
grep -q 'reason=rss_limit_exceeded' "$test_dir"/aggregate-memory-results/*/AggregateMemory/container.log
aggregate_memory_peak="$(find "$test_dir/aggregate-memory-results" \
  -name process_tree_peak_rss_bytes -type f -print -quit)"
(( $(<"$aggregate_memory_peak") > 10485760 ))
aggregate_memory_flag="$(find "$test_dir/aggregate-memory-results" \
  -name process_tree_memory_exceeded -type f -print -quit)"
grep -qx yes "$aggregate_memory_flag"

# A disk-rule breach on a filesystem with room to finish is a verdict, not
# a stop request. Use a trivially small allowance, never fill the host.
if "${qualify[@]}" --skip-build --executable archive9 --entry CpuLimit \
    --expected-size "$fixture_size" --time-limit-seconds 30 --disk-limit-bytes 1 \
    --disk-poll-seconds 1 --results "$test_dir/disk" "$test_dir/Entries" "$test_dir/enwik9"; then exit 1; fi
grep -q $'^CpuLimit\tFAIL_DISK\t.*\tidentical (data9)$' "$test_dir"/disk/*/summary.tsv
grep -qx 0 "$test_dir"/disk/*/CpuLimit/executable_exit_code
grep -q 'reason=disk_limit_exceeded' "$test_dir"/disk/*/CpuLimit/container.log

set +e
timeout --signal=TERM --kill-after=5 30 \
  "${qualify[@]}" \
  --skip-build \
  --executable archive9 \
  --output wrong_name \
  --entry CpuLimit \
  --expected-size "$fixture_size" \
  --time-limit-seconds 1 \
  --memory-limit-bytes 134217728 \
  --disk-limit-bytes 104857600 \
  --disk-poll-seconds 1 \
  --results "$test_dir/slow-results" \
  "$test_dir/Entries" "$test_dir/enwik9"
slow_exit=$?
set -e

(( slow_exit != 0 ))
slow_summary="$(find "$test_dir/slow-results" -name summary.tsv -type f -print -quit)"
grep -q $'^CpuLimit\tFAIL_TIME\t' "$slow_summary"
grep -q $'\tidentical (data9); expected filename wrong_name$' "$slow_summary"
slow_time_flag="$(find "$test_dir/slow-results" \
  -name time_limit_exceeded -type f -print -quit)"
slow_exit_code="$(find "$test_dir/slow-results" \
  -name executable_exit_code -type f -print -quit)"
slow_output_status="$(find "$test_dir/slow-results" \
  -name output_status -type f -print -quit)"
slow_container_log="$(find "$test_dir/slow-results" \
  -name container.log -type f -print -quit)"
grep -qx yes "$slow_time_flag"
grep -qx 0 "$slow_exit_code"
grep -qx found "$slow_output_status"
grep -q 'FAIL_TIME: archive9 exceeded its 1-second allowance and remains running' \
  "$slow_container_log"

echo "archive qualification integration tests passed"
