#!/usr/bin/env bash

# Called after the orchestrator has prepared the execution environment. Never
# consume a rebuilt executable, submitted archive payload, or previous result.
run_supplied_compression() {
  local binary="$submission_entry_dir/$HP_COMPRESSOR"
  local validated="$run_results/execution/submitted/$HP_COMPRESSOR"
  local archive="$run_results/generated/$HP_ARCHIVE"
  local digest= check=not_provided worker_status=0
  local -a projection=()
  if [[ -f "$submission_entry_dir/$HP_ARCHIVE" && ! -L "$submission_entry_dir/$HP_ARCHIVE" && -s "$submission_entry_dir/$HP_ARCHIVE" ]]; then
    projection=(--expected-output-size "$(stat -c %s -- "$submission_entry_dir/$HP_ARCHIVE")")
  fi
  hp_judging_state_write compressor_validation
  "$script_dir/validate-executable.sh" --format "$HP_COMPRESSOR_FORMAT" --image "$image" \
    --results "$run_results/validation/submitted-compressor" --output "$validated" "$binary" >/dev/null \
    || stage_fail compressor_validation "could not validate supplied $HP_COMPRESSOR"

  hp_judging_state_write compression
  echo "Running supplied $HP_COMPRESSOR on enwik9; output: $archive" >&2
  compression_container_file="$run_results/compression-container-id"
  run_serial_worker compression_pid "$script_dir/compress-entry.sh" "${common_limits[@]}" \
    "${projection[@]}" --container-id-file "$compression_container_file" \
    --status-path-file "$run_results/live-status/compression.path" \
    --results "$run_results/compression" --output "$archive" \
    "$entry_dir" "$validated" "$reference_path" || worker_status=$?
  [[ -f "$archive" && ! -L "$archive" ]] || stage_fail compression "no generated $HP_ARCHIVE"
  digest="$(sha256sum < "$archive" | awk '{print $1}')"
  if [[ -n "$expected_archive_digest" ]]; then
    if [[ "$digest" == "$expected_archive_digest" ]]; then check=MATCH; else check=MISMATCH; fi
  fi
  {
    echo "generated_archive_sha256=$digest"
    echo "expected_archive_sha256=${expected_archive_digest:-not_provided}"
    echo "sha256sums_check=$check"
  } > "$run_results/checksum.env"
  printf '%s  %s\n' "$digest" "$archive"
  printf 'SHA256SUMS: %s' "$check"
  [[ "$check" != MISMATCH ]] || printf ' (expected %s)' "$expected_archive_digest"
  printf '\n'
  (( worker_status == 0 )) || stage_fail compression "supplied compressor failed; archive retained: $archive"
  [[ "$check" != MISMATCH ]] || stage_fail checksum "generated $HP_ARCHIVE differs from SHA256SUMS"
  {
    echo 'technical_verdict=SUPPLIED_COMPRESSION_PASS'
    echo 'evaluation_scope=supplied_compressor'
    echo 'second_decompression=skipped_compression_only'
    echo "entry=$entry_name"
    echo "qualification_os=$qualification_os"
    echo "geekbench5_score=$geekbench_score"
    echo "time_limit_seconds=$time_limit_seconds"
    echo "command_line_bytes=$command_line_bytes"
    echo "compressor_bytes=$(stat -c %s -- "$validated")"
    echo "generated_archive_bytes=$(stat -c %s -- "$archive")"
    cat "$run_results/checksum.env"
  } > "$run_results/final.env"
  "$script_dir/judging-status.sh" --report-only "$run_results" > "$run_results/final-report.txt"
  hp_judging_state_write complete
}
