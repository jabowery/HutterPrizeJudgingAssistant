#!/usr/bin/env bash
set -Eeuo pipefail
readonly project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly test_root="$(mktemp -d)"
trap 'rm -rf -- "$test_root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# Exercise the real host orchestrator and manifest/status parsers. Stub only
# external workers and host setup: no Docker, network, cache eviction, paid
# instances, or execution of entrant scripts is needed for this flow test.
repo="$test_root/repo"
mkdir -p "$repo/lib" "$test_root/bin" "$test_root/entry" "$test_root/work"
cp "$project_dir/judging_assistance.sh" "$project_dir/judging-status.sh" "$repo/"
cp "$project_dir"/lib/*.sh "$repo/lib/"
cat > "$repo/lib/assets.sh" <<'EOF'
hp_tool_assets_ensure() { :; }
hp_example_assets_ensure() { :; }
EOF
cat > "$repo/lib/host-dependencies.sh" <<'EOF'
hp_host_dependencies_ensure() { :; }
EOF
cat > "$repo/lib/cold-cache.sh" <<'EOF'
hp_cold_cache_validate_work_root() { :; }
hp_cold_cache_authorize() { :; }
hp_cold_cache_acquire_lock() { :; }
hp_cold_cache_extract_mincore_helper() { mkdir -p "$(dirname "$2")"; touch "$2"; }
EOF
cat > "$repo/lib/dependency-image.sh" <<'EOF'
hp_dependency_image_build() { printf 'test-build\ttest-runtime\n'; }
EOF
cat > "$test_root/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  info) echo 'test-daemon' ;;
  build|run) : ;;
  image) echo sha256:test-image ;;
  *) exit 99 ;;
esac
EOF
cat > "$repo/worker-stub.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
worker="$(basename "$0")"
printf '%s %s\n' "$worker" "$*" >> "$TEST_WORKER_LOG"
output="" results="" decompressor_output=""
while (( $# )); do
  case "$1" in
    --output) output="$2"; shift 2 ;;
    --decompressor-output) decompressor_output="$2"; shift 2 ;;
    --results) results="$2"; shift 2 ;;
    *) last="$1"; shift ;;
  esac
done
case "$worker" in
  storage-preflight.sh|host-security-preflight.sh) : ;;
  benchmark.sh) echo 8400000 ;;
  prepare-entry.sh)
    mkdir -p "$output"
    cp "$TEST_ENTRY/entry.env" "$output/entry.env"
    printf '#!/bin/sh\nexit 99\n' > "$output/install.sh"
    cp "$output/install.sh" "$output/build.sh"
    printf '%s\n' -e enwik9 archive9 > "$output/comp9.args"
    printf '%s\n' archive9 enwik9_uncompressed > "$output/decomp9.args"
    ;;
  build-compressor.sh)
    mkdir -p "$(dirname "$output")"
    printf '#!/bin/sh\nexit 99\n' > "$output"
    if [[ -n "$decompressor_output" ]]; then
      cp "$output" "$decompressor_output"
    fi
    ;;
  validate-executable.sh)
    mkdir -p "$(dirname "$output")"
    cp "$last" "$output"
    ;;
  compress-entry.sh)
    if [[ -n "${TEST_STOP_MARKER:-}" ]]; then
      trap 'echo stopped > "$TEST_STOP_MARKER"; exit 143' TERM
      echo ready > "$TEST_STOP_MARKER"
      for ((i=0; i<120; i++)); do sleep 0.1; done
      exit 99
    fi
    mkdir -p "$(dirname "$output")" "$results/attempt/compression-entry"
    # Intentionally not a valid archive: any attempt to decompress must fail.
    printf 'generated diagnostic archive\n' > "$output"
    printf 'status=%s\n' "${TEST_COMPRESSION_STATUS:-PASS}" \
      > "$results/attempt/compression-entry/compression.env"
    printf 'archive_retained=%s\n' "${TEST_RETAINED:-yes}" >> "$results/attempt/compression-entry/compression.env"
    [[ "${TEST_COMPRESSION_STATUS:-PASS}" == PASS ]] || exit 1
    ;;
  qualify-archive.sh)
    [[ -n "${TEST_EXPECT_COMPARISON:-}" ]] || { echo 'UNEXPECTED DECOMPRESSION' >&2; exit 98; }
    [[ "$results" == */generated-decompression ]] || exit 98
    grep -qx "archive_sha256_comparison=$TEST_EXPECT_COMPARISON" "${results%/*}/checksum.env"
    exit "${TEST_QUALIFIER_EXIT:-0}" ;;
  *) exit 97 ;;
esac
EOF
for worker in storage-preflight.sh host-security-preflight.sh benchmark.sh \
    prepare-entry.sh build-compressor.sh validate-executable.sh \
    compress-entry.sh qualify-archive.sh; do
  cp "$repo/worker-stub.sh" "$repo/$worker"
done
chmod +x "$test_root/bin/docker" "$repo"/*.sh
cat > "$test_root/entry/entry.env" <<'EOF'
ENTRY_FORMAT=self-extracting
EXECUTION_PLATFORM=linux-x86_64
QUALIFICATION_OS=ubuntu-24.04
SOURCE_PACKAGE=source.tar.gz
COMPRESSOR=comp9
COMPRESSOR_FORMAT=executable
COMPRESSOR_ARGUMENTS=comp9.args
ARCHIVE=archive9
ARCHIVE_FORMAT=executable
DECOMPRESSED_OUTPUT=enwik9_uncompressed
EOF
printf 'source placeholder (never executed)\n' > "$test_root/entry/source.tar.gz"
printf 'reference\n' > "$test_root/enwik9"
export TEST_ENTRY="$test_root/entry" PATH="$test_root/bin:$PATH"

# Exercise both archive formats, including digest equality (must not skip the
# qualifier) and inequality (must neither run the submitted archive nor abort).
(
  cp -R "$TEST_ENTRY" "$test_root/first"
  export TEST_ENTRY="$test_root/first"
  for mode in match mismatch separate late partial qualifier-fails; do
    export TEST_WORKER_LOG="$test_root/first-$mode.workers" TEST_EXPECT_COMPARISON=MISMATCH
    export TEST_COMPRESSION_STATUS=PASS TEST_RETAINED=yes TEST_QUALIFIER_EXIT=0
    if [[ "$mode" == match ]]; then
      printf 'generated diagnostic archive\n' > "$TEST_ENTRY/archive9"
      TEST_EXPECT_COMPARISON=MATCH
    else
      printf 'different submitted archive\n' > "$TEST_ENTRY/archive9"
    fi
    if [[ "$mode" == separate ]]; then
      sed -i 's/ENTRY_FORMAT=self-extracting/ENTRY_FORMAT=separate-decompressor/;s/ARCHIVE_FORMAT=executable/ARCHIVE_FORMAT=data/' "$TEST_ENTRY/entry.env"
      printf '%s\n' DECOMPRESSOR=decomp9 DECOMPRESSOR_FORMAT=executable DECOMPRESSOR_ARGUMENTS=decomp9.args >> "$TEST_ENTRY/entry.env"
    fi
    if [[ "$mode" == late || "$mode" == partial ]]; then TEST_COMPRESSION_STATUS=FAIL_TIME; fi
    if [[ "$mode" == partial ]]; then TEST_RETAINED=no; fi
    if [[ "$mode" == qualifier-fails ]]; then TEST_QUALIFIER_EXIT=1; fi
    rc=0
    "$repo/judging_assistance.sh" --compression-first --expected-size 10 --disk-limit-bytes 1000 \
      --work-root "$test_root/work" --results "$test_root/first-$mode-results" "$TEST_ENTRY" "$test_root/enwik9" \
      > "$test_root/first-$mode.log" 2>&1 || rc=$?
    runs=("$test_root/first-$mode-results"/full-*)
    run="${runs[0]}"
    grep -qx 'evaluation_scope=compression_first' "$run/final.env"
    if [[ "$mode" == partial ]]; then
      [[ "$rc" != 0 && ! -e "$run/checksum.env" ]] || fail 'incomplete archive used for comparison'
      ! grep -q '^qualify-archive.sh' "$TEST_WORKER_LOG" || fail 'incomplete archive qualified'
      continue
    fi
    grep -q "Archive SHA-256: $TEST_EXPECT_COMPARISON" "$test_root/first-$mode.log"
    grep -qx "submitted_archive_sha256=$(sha256sum < "$TEST_ENTRY/archive9" | cut -d' ' -f1)" "$run/checksum.env"
    grep -qx "generated_archive_sha256=$(sha256sum < "$run/generated/archive9" | cut -d' ' -f1)" "$run/checksum.env"
    [[ "$(grep -Ec '^qualify-archive.sh' "$TEST_WORKER_LOG")" == 1 ]] || fail 'expected exactly one decompression'
    if [[ "$mode" == match || "$mode" == mismatch ]]; then
      grep -q "^qualify-archive.sh .*--executable archive9 $run/execution/generated-archive " "$TEST_WORKER_LOG"
      cmp "$run/generated/archive9" "$run/execution/generated-archive/archive9"
    else
      grep -q "^qualify-archive.sh .*--payload-file $run/generated/archive9 .* $run/execution/rebuilt " "$TEST_WORKER_LOG"
    fi
    grep -q "Submitted vs generated SHA-256: $TEST_EXPECT_COMPARISON" "$run/final-report.txt"
    if [[ "$mode" == late || "$mode" == qualifier-fails ]]; then
      [[ "$rc" != 0 ]] && grep -qx 'technical_verdict=FAIL' "$run/final.env" || fail 'lost phase failure'
    else
      [[ "$rc" == 0 ]] && grep -qx 'technical_verdict=COMPRESSION_FIRST_PASS' "$run/final.env" || fail 'unexpected verdict'
    fi
  done
)

# Real one-argument front end, with the explicit three-argument compression
# worker still stubbed. Exercise without a prior Results tree or a paid run.
(
  cp -R "$TEST_ENTRY" "$test_root/supplied"
  export TEST_ENTRY="$test_root/supplied" TEST_WORKER_LOG="$test_root/supplied.workers"
  cp "$project_dir/compress-entry.sh" "$repo/compress-supplied-test.sh"
  truncate -s 1000000000 "$repo/enwik9"
  printf '#!/bin/sh\necho Avail\necho 200000000000\n' > "$test_root/bin/df"
  chmod +x "$test_root/bin/df"
  printf 'supplied binary bytes\n' > "$TEST_ENTRY/comp9"
  printf 'submitted archive; never overwrite\n' > "$TEST_ENTRY/archive9"
  expected="$(printf 'generated diagnostic archive\n' | sha256sum | cut -d' ' -f1)"
  printf '%s *./archive9\n%064d  ../other-file\n' "$expected" 0 > "$TEST_ENTRY/SHA256SUMS"
  cd "$repo"
  ./compress-supplied-test.sh ../supplied > "$test_root/supplied.out" 2>&1 || { cat "$test_root/supplied.out"; fail 'one-argument compression failed'; }
  grep -qx 'SHA256SUMS: MATCH' "$test_root/supplied.out"
  grep -q '^prepare-entry.sh ' "$TEST_WORKER_LOG" || fail 'packaged args not prepared'
  grep -q "^compress-entry.sh .*--runtime-exec-policy process-tree .*execution/submitted/comp9 $repo/enwik9$" "$TEST_WORKER_LOG" || fail 'wrong runtime, binary or input'
  ! grep -Eq '^(build-compressor|qualify-archive).sh ' "$TEST_WORKER_LOG" || fail 'unexpected rebuild/decompression'
  cmp "$TEST_ENTRY/comp9" Results/full-*/execution/submitted/comp9
  grep -qx 'submitted archive; never overwrite' "$TEST_ENTRY/archive9"

  # Also usable without any source package when declared args are provided.
  mv "$TEST_ENTRY/source.tar.gz" "$test_root/set-aside.tar.gz"
  : > "$TEST_ENTRY/comp9.args"; : > "$TEST_WORKER_LOG"
  printf '%064d  archive9\n' 0 > "$TEST_ENTRY/SHA256SUMS"
  if ./compress-supplied-test.sh ../supplied > "$test_root/mismatch.out" 2>&1; then fail 'digest mismatch reported success'; fi
  grep -q '^SHA256SUMS: MISMATCH' "$test_root/mismatch.out"
  ! grep -Eq '^(prepare-entry|build-compressor|qualify-archive).sh ' "$TEST_WORKER_LOG" || fail 'source-free diagnostic used source'
  grep -qx 'submitted archive; never overwrite' "$TEST_ENTRY/archive9"
  : > "$TEST_WORKER_LOG"
  printf '%064d  archive9\n' 1 >> "$TEST_ENTRY/SHA256SUMS"
  if ./compress-supplied-test.sh ../supplied > "$test_root/duplicate.out" 2>&1; then fail 'ambiguous digest accepted'; fi
  [[ ! -s "$TEST_WORKER_LOG" ]] || fail 'ambiguous manifest started workers'
  rm -- "$test_root/bin/df"
)

run_diagnostic() {
  "$repo/judging_assistance.sh" --compression-only --cold-cache \
    --expected-size 10 --disk-limit-bytes 1000 --work-root "$test_root/work" \
    --results "$test_root/results-$1" "$test_root/entry" "$test_root/enwik9" \
    > "$test_root/$1.stdout" 2> "$test_root/$1.stderr"
}
for mode in absent present url separate; do
  if [[ "$mode" == present ]]; then
    printf 'unused submitted archive\n' > "$test_root/entry/archive9"
  elif [[ "$mode" == url ]]; then
    sed -i 's#^ARCHIVE=archive9$#ARCHIVE=https://example.invalid/archive9#' "$TEST_ENTRY/entry.env"
    printf 'ARCHIVE_SHA256=%064d\n' 0 >> "$TEST_ENTRY/entry.env"
  elif [[ "$mode" == separate ]]; then
    sed -i 's/ENTRY_FORMAT=self-extracting/ENTRY_FORMAT=separate-decompressor/' "$TEST_ENTRY/entry.env"
    sed -i 's/ARCHIVE_FORMAT=executable/ARCHIVE_FORMAT=data/' "$TEST_ENTRY/entry.env"
    printf '%s\n' DECOMPRESSOR=decomp9 DECOMPRESSOR_FORMAT=executable \
      DECOMPRESSOR_ARGUMENTS=decomp9.args >> "$TEST_ENTRY/entry.env"
  fi
  export TEST_WORKER_LOG="$test_root/$mode.workers"
  run_diagnostic "$mode" || { cat "$test_root/$mode.stderr" >&2; fail "$mode diagnostic failed"; }
  final="$(find "$test_root/results-$mode" -name final.env -print -quit)"
  run="$(dirname "$final")"
  grep -qx 'technical_verdict=COMPRESSION_ONLY_PASS' "$final"
  grep -qx 'evaluation_scope=compression_only' "$final"
  grep -qx 'submitted_qualification=skipped_compression_only' "$final"
  grep -qx 'second_decompression=skipped_compression_only' "$final"
  grep -qx 'job_slots=1' "$final"
  [[ -s "$run/generated/archive9" ]] || fail 'generated archive not retained'
  [[ ! -d "$run/submitted-decompression" && ! -d "$run/generated-decompression" ]] \
    || fail 'decompression stage was created'
  ! grep -q '^qualify-archive.sh' "$TEST_WORKER_LOG" || fail 'decompressor was invoked'
  [[ "$(grep -c '^compress-entry.sh' "$TEST_WORKER_LOG")" == 1 ]] || fail 'compressor not invoked exactly once'
  grep -q '^prepare-entry.sh .*--source-only' "$TEST_WORKER_LOG"
  grep -q '^benchmark.sh' "$TEST_WORKER_LOG" || fail 'automatic calibration skipped'
  grep -q '^storage-preflight.sh' "$TEST_WORKER_LOG" || fail 'storage preflight skipped'
  grep -q '^host-security-preflight.sh' "$TEST_WORKER_LOG" || fail 'security preflight skipped'
  grep '^compress-entry.sh' "$TEST_WORKER_LOG" | grep -q -- '--memory-limit-bytes 10737418240'
  grep '^compress-entry.sh' "$TEST_WORKER_LOG" | grep -q -- '--cold-cache'
  grep -q 'not a full qualification' "$run/final-report.txt"
done

# A timed-out compressor must retain its archive and failed diagnostic verdict;
# compression-only must not turn failures into success or invoke decompression.
export TEST_WORKER_LOG="$test_root/late.workers" TEST_COMPRESSION_STATUS=FAIL_TIME
if run_diagnostic late; then fail 'late compression reported success'; fi
final="$(find "$test_root/results-late" -name final.env -print -quit)"
grep -qx 'technical_verdict=FAIL' "$final"
grep -qx 'failed_stage=compression' "$final"
grep -qx 'evaluation_scope=compression_only' "$final"
[[ -s "$(dirname "$final")/generated/archive9" ]] || fail 'late archive lost'
! grep -q '^qualify-archive.sh' "$TEST_WORKER_LOG" || fail 'late archive decompressed'

if "$repo/judging_assistance.sh" --compression-only --jobs 2 \
    "$TEST_ENTRY" "$test_root/enwik9" > /dev/null 2> "$test_root/jobs.stderr"; then
  fail 'compression-only accepted parallel jobs'
fi
grep -q 'no submitted qualification to run in parallel' "$test_root/jobs.stderr"

# --source-only still qualifies its output: it must reach the deliberately
# failing qualifier rather than silently adopt compression-only behavior.
export TEST_WORKER_LOG="$test_root/source-only.workers" TEST_COMPRESSION_STATUS=PASS
if "$repo/judging_assistance.sh" --source-only --expected-size 10 \
    --disk-limit-bytes 1000 --work-root "$test_root/work" \
    --results "$test_root/results-source-only" "$TEST_ENTRY" "$test_root/enwik9" \
    > "$test_root/source-only.stdout" 2> "$test_root/source-only.stderr"; then
  fail 'source-only no longer qualifies its archive'
fi
grep -q '^qualify-archive.sh' "$TEST_WORKER_LOG" || fail 'source-only qualifier skipped'

# A signal delivered only to the orchestrator (not the whole terminal group)
# must reach a serial worker without waiting for the timed phase to finish.
export TEST_STOP_MARKER="$test_root/stop-marker"
"$repo/judging_assistance.sh" --compression-only --expected-size 10 \
  --disk-limit-bytes 1000 --work-root "$test_root/work" \
  --results "$test_root/results-stop" "$TEST_ENTRY" "$test_root/enwik9" \
  > "$test_root/stop.stdout" 2> "$test_root/stop.stderr" &
parent=$!
for ((i=0; i<100; i++)); do
  [[ -s "$TEST_STOP_MARKER" ]] && break
  sleep 0.05
done
[[ -s "$TEST_STOP_MARKER" ]] || fail 'serial worker did not start'
kill -TERM "$parent"
if wait "$parent"; then fail 'terminated orchestrator reported success'; fi
grep -qx stopped "$TEST_STOP_MARKER" || fail 'serial worker did not handle cancellation'
echo 'compression-only flow tests passed (stubbed workers; no containers or cache eviction)'
