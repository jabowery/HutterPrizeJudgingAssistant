#!/usr/bin/env bash
# Small local integration check; needs a cached trusted judging image. No SSH.
set -Eeuo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
test_dir="$(mktemp -d)"
cid=""
cleanup() {
  [[ -z "$cid" ]] || docker rm -f "$cid" >/dev/null
  rm -rf -- "$test_dir"
}
trap cleanup EXIT
run_results="$test_dir/full-synthetic"
worker="$run_results/submitted-decompression/attempt/submitted"
mkdir -p "$worker/report"
source_only=false HP_ARCHIVE=archive9 HP_COMPRESSOR=comp9
source "$repo/lib/judging-state.sh"
hp_judging_state_write submitted_decompression
cid="$(docker run -d --pull never --read-only --network none --cap-drop ALL \
  --security-opt no-new-privileges --user 65532:65532 --pids-limit 8 \
  --mount "type=bind,source=$worker/report,target=/work/report,readonly" \
  hutter-prize-judging:ubuntu-24.04 /bin/sleep 60)"
printf '%s\n' "$cid" > "$worker/container-id"
assert_status() {
  local out
  out="$(bash "$repo/judging-status.sh" "$run_results")"
  local row
  row="$(awk '$1=="submitted-decompression" {$1=$1; print}' <<< "$out")"
  [[ "$row" == "submitted-decompression — $1"* ]] || { echo "$out" >&2; exit 1; }
}
assert_status RUNNING
docker kill "$cid" >/dev/null
assert_status 'NOT RUNNING (container exited)'
docker rm "$cid" >/dev/null
cid=""
assert_status 'NOT RUNNING (this attempt’s container is gone)'
echo 'live/stopped/removed Docker worker checks passed'
