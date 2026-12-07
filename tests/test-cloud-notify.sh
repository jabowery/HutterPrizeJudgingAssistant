#!/usr/bin/env bash
# Exercise the actual remote log filter without logging in to any VM.
set -Eeuo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
t="$(mktemp -d)"
trap 'rm -rf -- "$t"' EXIT
mkdir "$t/bin"
export TEST_LOG="$t/workflow log" TEST_COUNT="$t/queries" TEST_ALERTS="$t/alerts"
export TIMEOUT_LINE='FAIL_TIME: archive9 exceeded its 194144-second allowance and remains running; press Ctrl-C to terminate it.'
cat > "$t/bin/gcloud" <<'EOF'
#!/usr/bin/env bash
echo checked >> "$TEST_COUNT"
[[ "$(wc -l < "$TEST_COUNT")" -le 2 ]] || exit 88
if [[ ${TEST_FAIL_ONCE:-} && "$(wc -l < "$TEST_COUNT")" == 1 ]]; then exit 255; fi
for arg do
  case "$arg" in --command=*) exec bash -c "${arg#--command=}" ;; esac
done
exit 89
EOF
cat > "$t/bin/sleep" <<'EOF'
#!/usr/bin/env bash
[[ "$(wc -l < "$TEST_COUNT")" == 1 ]] || exit 90
echo "$TIMEOUT_LINE" >> "$TEST_LOG"
EOF
cat > "$t/bin/notify-send" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_ALERTS"
EOF
chmod +x "$t/bin/"*
printf 'instance_name=test-vm\nzone=test-zone\nproject=test-project\nremote_log=%s\n' "$TEST_LOG" > "$t/launch.env"
run() {
  : > "$TEST_COUNT"; : > "$TEST_ALERTS"
  local rc=0
  PATH="$t/bin:$PATH" bash "$repo/scripts/watch-cloud-judging.sh" --launch-record "$t/launch.env" \
    --poll-seconds 1 > "$t/out" 2>&1 || rc=$?
  [[ "$rc" == 3 ]] || { cat "$t/out" >&2; return 1; }
}
# A late subscriber sees the timeout ahead of even an older attention notice.
printf '%s\n' 'OPERATOR_ATTENTION: phase=compressor reason=unobservable' "$TIMEOUT_LINE" > "$TEST_LOG"
run
grep -Fq 'FAIL_TIME: archive9 exceeded its 194144-second allowance' "$TEST_ALERTS"
[[ "$(wc -l < "$TEST_COUNT")" == 1 ]]
# First check healthy, second crosses the limit; the initial sample projects
# an overrun but has not actually timed out.
echo 'STATUS: wall-elapsed=01:00:00 wall-remaining=00:00:02 linear-projected-margin=-01:00:00' > "$TEST_LOG"
run
grep -Fq 'Log checked; no timeout' "$t/out"
grep -Fq 'FAIL_TIME:' "$TEST_ALERTS"
[[ "$(wc -l < "$TEST_COUNT")" == 2 ]]
# The reported Wolk sample without the one-shot worker notice.
echo 'STATUS: wall-elapsed=65:33:38 wall-remaining=00:00:00 cpu-used=65:30:00' > "$TEST_LOG"
run
grep -Fq 'WALL LIMIT: wall-elapsed=65:33:38' "$TEST_ALERTS"
! grep -q 'FAIL_TIME:' "$TEST_ALERTS" || exit 1
echo 'FAIL_TIME: comp9 completed after its 1-second allowance.' > "$TEST_LOG"
run
grep -Fq 'comp9 completed after its 1-second allowance' "$TEST_ALERTS"
# Both a failed SSH and a failed remote open must alert, then recover.
TEST_FAIL_ONCE=yes run
grep -Fq 'Hutter Prize monitoring unavailable' "$TEST_ALERTS"
grep -Fq 'comp9 completed after' "$TEST_ALERTS"
rm -- "$TEST_LOG"
run
grep -Fq 'Hutter Prize monitoring unavailable' "$TEST_ALERTS"
grep -Fq 'FAIL_TIME:' "$TEST_ALERTS"
echo 'cloud timeout notification tests passed'
