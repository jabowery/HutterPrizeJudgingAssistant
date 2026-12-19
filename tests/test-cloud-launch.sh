#!/usr/bin/env bash
set -Eeuo pipefail

readonly project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly test_root="$(mktemp -d)"
trap 'rm -rf -- "$test_root"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

grep -q '^machine_type=t2d-standard-8$' \
  "$project_dir/launch-cloud-judging.sh" \
  || fail "cloud launcher does not default to the 32 GiB adaptive shape"
grep -q '^machine_type=t2d-standard-8$' \
  "$project_dir/provision-gcp-instance.sh" \
  || fail "cloud provisioner does not default to the 32 GiB adaptive shape"

fake_bin="$test_root/bin"
mkdir -p -- "$fake_bin"
cat > "$fake_bin/gcloud" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$GCLOUD_TEST_LOG"
case "$*" in
  *"compute instances list"*)
    exit 0
    ;;
  *"compute machine-types list"*)
    printf '%s\n' \
      'https://www.googleapis.com/compute/v1/projects/example/zones/us-central1-a' \
      'https://www.googleapis.com/compute/v1/projects/example/zones/us-central1-b' \
      'https://www.googleapis.com/compute/v1/projects/example/zones/us-east1-b'
    ;;
  *"compute machine-types describe"*)
    printf '%s\n' 16384
    ;;
  *"compute instances create"*)
    [[ " $* " == *" --zone=${GCLOUD_AVAILABLE_ZONE:-us-east1-b} "* ]]
    exit $?
    ;;
  *"compute instances describe"*)
    exit 0
    ;;
  *"compute scp"*)
    if [[ ! -e "$GCLOUD_SCP_STATE" ]]; then
      : > "$GCLOUD_SCP_STATE"
      exit 255
    fi
    exit 0
    ;;
  *"compute ssh"*)
    if [[ ! -e "$GCLOUD_SSH_STATE" ]]; then
      : > "$GCLOUD_SSH_STATE"
      exit 255
    fi
    exit 0
    ;;
  *)
    echo "unexpected fake gcloud invocation: $*" >&2
    exit 90
    ;;
esac
EOF
chmod 0500 -- "$fake_bin/gcloud"

export GCLOUD_TEST_LOG="$test_root/gcloud.log"
export GCLOUD_SCP_STATE="$test_root/scp-state"
export GCLOUD_SSH_STATE="$test_root/ssh-state"
selected_zone="$(
  PATH="$fake_bin:$PATH" "$project_dir/provision-gcp-instance.sh" \
    --project example-project \
    --name test-hutter-system \
    --machine-type t2d-standard-4 \
    --threads-per-core 1 --local-ssd-nvme \
    --boot-disk-size 240GB \
    --tags wg-node \
    2>"$test_root/provision.stderr"
)" || fail "provisioner rejected the fake capacity fallback"
[[ "$selected_zone" == us-east1-b ]] \
  || fail "provisioner did not continue to the successful zone in another region"
grep -q 'instances create test-hutter-system.*--zone=us-central1-a' \
  "$GCLOUD_TEST_LOG" || fail "first candidate zone was not attempted"
grep -q 'instances create test-hutter-system.*--zone=us-central1-b' \
  "$GCLOUD_TEST_LOG" || fail "second candidate zone was not attempted"
grep -q 'instances create test-hutter-system.*--zone=us-east1-b' \
  "$GCLOUD_TEST_LOG" || fail "candidate zone in another region was not attempted"
grep -q 'machine-types list .*--filter=name=t2d-standard-4 --sort-by=zone' \
  "$GCLOUD_TEST_LOG" || fail "default discovery was not unrestricted across regions"
grep -q 'Candidate zones.*us-central1-a us-central1-b us-east1-b' \
  "$test_root/provision.stderr" || fail "complete candidate list was not reported"
grep -q -- '--boot-disk-size=240GB' "$GCLOUD_TEST_LOG" \
  || fail "disk-size override was not forwarded"
grep -q -- '--tags=wg-node' "$GCLOUD_TEST_LOG" \
  || fail "network tags were not forwarded"
grep -q -- '--threads-per-core=1' "$GCLOUD_TEST_LOG" \
  || fail "physical-thread override was not forwarded"
grep -q -- '--local-ssd=interface=NVME' "$GCLOUD_TEST_LOG" \
  || fail "NVMe Local SSD was not requested"
grep -q -- 'metadata-from-file=startup-script=.*/cloud/mount-local-ssd-work.sh' "$GCLOUD_TEST_LOG" \
  || fail "Local SSD work-root startup script was not requested"
grep -q -- '--no-service-account' "$GCLOUD_TEST_LOG" \
  || fail "instance was not stripped of its service account"
grep -q -- '--no-scopes' "$GCLOUD_TEST_LOG" \
  || fail "instance OAuth scopes were not disabled"
grep -q -- '--metadata=block-project-ssh-keys=TRUE,serial-port-enable=FALSE' \
  "$GCLOUD_TEST_LOG" || fail "project SSH keys or the serial port were not disabled"
grep -q -- '--shielded-secure-boot' "$GCLOUD_TEST_LOG" \
  || fail "Shielded VM Secure Boot was not requested"
grep -q -- '--shielded-vtpm' "$GCLOUD_TEST_LOG" \
  || fail "Shielded VM vTPM was not requested"
grep -q -- '--shielded-integrity-monitoring' "$GCLOUD_TEST_LOG" \
  || fail "Shielded VM integrity monitoring was not requested"

region_log="$test_root/region-gcloud.log"
selected_zone="$(
  PATH="$fake_bin:$PATH" GCLOUD_TEST_LOG="$region_log" \
    GCLOUD_AVAILABLE_ZONE=us-central1-b \
    "$project_dir/provision-gcp-instance.sh" \
    --project example-project --name regional-test \
    --region us-central1 2>"$test_root/region.stderr"
)" || fail "explicit regional discovery failed"
[[ "$selected_zone" == us-central1-b ]] \
  || fail "regional discovery did not return the successful zone"
grep -q 'machine-types list .*zone~\^us-central1-' "$region_log" \
  || fail "regional discovery did not apply the requested filter"
if grep -q 'instances create.*--zone=us-east1-b' "$region_log"; then
  fail "regional discovery attempted a zone outside the requested region"
fi

zones_log="$test_root/zones-gcloud.log"
selected_zone="$(
  PATH="$fake_bin:$PATH" GCLOUD_TEST_LOG="$zones_log" \
    "$project_dir/provision-gcp-instance.sh" \
    --project example-project --name explicit-zone-test \
    --zone us-east1-b --zone us-central1-a 2>"$test_root/zones.stderr"
)" || fail "explicit zone discovery failed"
[[ "$selected_zone" == us-east1-b ]] \
  || fail "explicit zone ordering was not preserved"
if grep -q 'machine-types list\|instances create.*--zone=us-central1-a' "$zones_log"; then
  fail "explicit zone selection discovered extra zones or continued after success"
fi

cat > "$fake_bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SLEEP_TEST_LOG"
EOF
chmod 0500 -- "$fake_bin/sleep"
export SLEEP_TEST_LOG="$test_root/sleep.log"
source "$project_dir/lib/gcloud-transfer.sh"
PATH="$fake_bin:$PATH" hp_gcloud_scp_with_retry \
  test-hutter-system example-project us-central1-b \
  "$test_root/source" /tmp/destination \
  >"$test_root/scp.stdout" 2>"$test_root/scp.stderr" \
  || fail "cloud upload was not retried successfully"
[[ "$(grep -c 'compute scp' "$GCLOUD_TEST_LOG")" == 2 ]] \
  || fail "cloud upload did not stop after the successful retry"
grep -q 'attempt 1/5 failed' "$test_root/scp.stderr" \
  || fail "cloud upload retry was not reported"
grep -q '^5$' "$SLEEP_TEST_LOG" \
  || fail "cloud upload retry did not back off"

: > "$SLEEP_TEST_LOG"
PATH="$fake_bin:$PATH" hp_gcloud_ssh_with_retry \
  test-hutter-system example-project us-central1-b \
  'sha256sum /tmp/upload' 'Verifying test upload' \
  >"$test_root/ssh.stdout" 2>"$test_root/ssh.stderr" \
  || fail "idempotent cloud SSH operation was not retried successfully"
[[ "$(grep -c 'compute ssh' "$GCLOUD_TEST_LOG")" == 2 ]] \
  || fail "cloud SSH operation did not stop after the successful retry"
grep -q 'SSH attempt 1/5 failed' "$test_root/ssh.stderr" \
  || fail "cloud SSH retry was not reported"
grep -q '^5$' "$SLEEP_TEST_LOG" \
  || fail "cloud SSH retry did not back off"

make_entry() {
  local entry_dir="$1"
  mkdir -p -- "$entry_dir"
  printf 'source\n' > "$entry_dir/source.tar.gz"
  cat > "$entry_dir/entry.env" <<'EOF'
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
}

source_entry="$test_root/SourceOnly"
make_entry "$source_entry"
source_plan="$test_root/source-plan"
"$project_dir/launch-cloud-judging.sh" --dry-run \
  --machine-type n4d-highmem-2 --threads-per-core 1 --local-ssd-nvme --tmux-history-lines 100000 \
  --reuse-instance \
  "$source_entry" > "$source_plan"
grep -q '^machine_type=n4d-highmem-2$' "$source_plan" \
  || fail "launcher did not retain its machine override"
grep -q '^region=all$' "$source_plan" \
  || fail "launcher did not default to discovery across all regions"
grep -q '^archive_present=no$' "$source_plan" \
  || fail "launcher did not detect an absent archive"
grep -q '^execution_mode=source_only$' "$source_plan" \
  || fail "launcher did not select source-only execution"
grep -q '^reuse_instance=true$' "$source_plan" \
  || fail "launcher did not retain its resume selection"
grep -q '^threads_per_core=1$' "$source_plan" \
  || fail "launcher did not retain the physical-thread override"
grep -q '^local_ssd_nvme=true$' "$source_plan" \
  || fail "launcher did not retain NVMe Local SSD selection"
grep -q '^enwik9_transport=official-download$' "$source_plan" \
  || fail "launcher did not default to cloud-side enwik9 download"
grep -q '^judging_command=.*--source-only' "$source_plan" \
  || fail "source-only command did not include --source-only"
grep -q '^judging_command=.*\.\./HutterPrizeSubmissions/SourceOnly' \
  "$source_plan" \
  || fail "cloud run did not keep the entry outside the cloned repository"

full_entry="$test_root/FullSubmission"
make_entry "$full_entry"
printf 'archive\n' > "$full_entry/archive9"
full_plan="$test_root/full-plan"
"$project_dir/launch-cloud-judging.sh" --dry-run \
  "$full_entry" > "$full_plan"
grep -q '^archive_present=yes$' "$full_plan" \
  || fail "launcher did not detect a submitted archive"
grep -q '^execution_mode=full_submission$' "$full_plan" \
  || fail "launcher did not select the full workflow"
if grep -q '^judging_command=.*--source-only' "$full_plan"; then
  fail "full-submission command unexpectedly included --source-only"
fi
grep -q '^judging_command=.*\.\./HutterPrizeSubmissions/FullSubmission' \
  "$full_plan" \
  || fail "full cloud run did not use the external submission directory"

url_entry="$test_root/URLSubmission"
make_entry "$url_entry"
sed -i 's#^ARCHIVE=archive9$#ARCHIVE=https://downloads.example.invalid/releases/archive9#' \
  "$url_entry/entry.env"
printf '%s\n' \
  'ARCHIVE_SHA256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef' \
  >> "$url_entry/entry.env"
url_plan="$test_root/url-plan"
"$project_dir/launch-cloud-judging.sh" --dry-run \
  "$url_entry" > "$url_plan"
grep -q '^archive_present=yes$' "$url_plan" \
  || fail "launcher did not treat an HTTPS ARCHIVE as a submitted archive"
grep -q '^archive_transport=cloud-download$' "$url_plan" \
  || fail "launcher did not select cloud archive download"
grep -q '^archive_source_url=https://downloads.example.invalid/releases/archive9$' "$url_plan" \
  || fail "launcher did not retain the declared archive URL"
grep -q '^execution_mode=full_submission$' "$url_plan" \
  || fail "URL archive unexpectedly selected source-only execution"
if grep -q '^judging_command=.*--source-only' "$url_plan"; then
  fail "URL archive command unexpectedly included --source-only"
fi

# Compression-only takes precedence over a present or URL-declared archive.
# No submitted artifact needs to be fetched before the cloud run can start.
for entry in "$source_entry" "$full_entry" "$url_entry"; do
  plan="$test_root/compression-only-$(basename "$entry")"
  "$project_dir/launch-cloud-judging.sh" --dry-run --compression-only \
    --machine-type c2d-highcpu-8 --threads-per-core 1 --local-ssd-nvme \
    --boot-disk-size 90GB "$entry" > "$plan"
  grep -qx 'execution_mode=compression_only' "$plan" \
    || fail 'compression-only scope was lost'
  grep -qx 'archive_transport=not-required' "$plan" \
    || fail 'compression-only would fetch an unused archive'
  grep -q '^judging_command=.*--compression-only' "$plan" \
    || fail 'compression-only was not forwarded to the remote orchestrator'
  if grep -q '^judging_command=.*--source-only' "$plan"; then
    fail 'compression-only was replaced with source-only qualification'
  fi
done

for entry in "$full_entry" "$url_entry"; do
  plan="$test_root/first-$(basename "$entry")"
  "$project_dir/launch-cloud-judging.sh" --dry-run --compression-first "$entry" > "$plan"
  grep -qx 'execution_mode=compression_first' "$plan"
  grep -qx 'archive_present=yes' "$plan"
  grep -Fxq "judging_command=./judging_assistance.sh --work-root /var/lib/hutter-prize-work --compression-first ../HutterPrizeSubmissions/$(basename "$entry") ./enwik9" "$plan"
done
grep -qx 'archive_transport=local-entry' "$test_root/first-FullSubmission"
grep -qx 'archive_transport=cloud-download' "$test_root/first-URLSubmission"
for invalid in missing conflicting; do
  args=(--compression-first "$source_entry")
  if [[ "$invalid" == conflicting ]]; then args=(--compression-first --compression-only "$full_entry"); fi
  # Use the mock CLI, without --dry-run, to prove the rejection happens before any cloud call.
  if PATH="$fake_bin:$PATH" GCLOUD_TEST_LOG="$test_root/unexpected-cloud-call" \
      "$project_dir/launch-cloud-judging.sh" "${args[@]}" > "$test_root/$invalid.log" 2>&1; then
    fail "$invalid compression-first plan was accepted"
  fi
  [[ ! -e "$test_root/unexpected-cloud-call" ]] || fail 'invalid plan contacted gcloud'
done
grep -q 'requires the submitted archive' "$test_root/missing.log"
grep -q 'cannot be combined' "$test_root/conflicting.log"

# Verify the actual transport archive, not just the plan: unused archive and
# separate decompressor bytes must never be uploaded in compression-only mode.
printf 'unused decoder\n' > "$full_entry/decomp9"
hp_gcloud_entry_transport_make "$full_entry" "$test_root/compression-entry.tar.gz" \
  not-required compression_only separate-decompressor archive9 decomp9
tar -tzf "$test_root/compression-entry.tar.gz" > "$test_root/compression-members"
grep -qx 'FullSubmission/source.tar.gz' "$test_root/compression-members" \
  || fail 'source package excluded from compression-only transport'
grep -qx 'FullSubmission/entry.env' "$test_root/compression-members" \
  || fail 'manifest excluded from compression-only transport'
if grep -Eq '/(archive9|decomp9)$' "$test_root/compression-members"; then
  fail 'unused submitted artifacts included in compression-only upload'
fi
hp_gcloud_entry_transport_make "$full_entry" "$test_root/full-entry.tar.gz" \
  local-entry full_submission separate-decompressor archive9 decomp9
tar -tzf "$test_root/full-entry.tar.gz" > "$test_root/full-members"
grep -qx 'FullSubmission/archive9' "$test_root/full-members" \
  || fail 'full workflow no longer uploads its submitted archive'
grep -qx 'FullSubmission/decomp9' "$test_root/full-members" \
  || fail 'full workflow no longer uploads its submitted decompressor'
for transport in local-entry cloud-download; do
  hp_gcloud_entry_transport_make "$full_entry" "$test_root/first.tar.gz" \
    "$transport" compression_first separate-decompressor archive9 decomp9
  tar -tzf "$test_root/first.tar.gz" > "$test_root/first-members"
  grep -qx 'FullSubmission/source.tar.gz' "$test_root/first-members"
  grep -qx 'FullSubmission/entry.env' "$test_root/first-members"
  if grep -qx 'FullSubmission/decomp9' "$test_root/first-members"; then fail 'unused decoder uploaded'; fi
  if [[ "$transport" == local-entry ]]; then
    grep -qx 'FullSubmission/archive9' "$test_root/first-members" || fail 'comparison archive omitted'
  elif grep -qx 'FullSubmission/archive9' "$test_root/first-members"; then
    fail 'cloud-download archive also included in upload'
  fi
done

grep -q '^readonly enwik9_zip_bytes=322592222$' \
  "$project_dir/cloud/fetch-enwik9.sh" \
  || fail "cloud fetcher does not pin the official ZIP size"
grep -q '^readonly enwik9_bytes=1000000000$' \
  "$project_dir/cloud/fetch-enwik9.sh" \
  || fail "cloud fetcher does not pin the canonical extracted size"
grep -q '^readonly enwik9_md5=e206c3450ac99950df65bf70ef61a12d$' \
  "$project_dir/cloud/fetch-enwik9.sh" \
  || fail "cloud fetcher does not pin the canonical MD5"
grep -q '^readonly enwik9_sha256=159b85351e5f76e60cbe32e04c677847a9ecba3adc79addab6f4c6c7aa3744bc$' \
  "$project_dir/cloud/fetch-enwik9.sh" \
  || fail "cloud fetcher does not pin the repository's canonical SHA-256"
grep -q 'unzip util-linux' "$project_dir/cloud/bootstrap-ubuntu.sh" \
  || fail "cloud bootstrap does not install the ZIP extractor"

cat > "$fake_bin/tmux" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TMUX_TEST_LOG"
subcommand=""
config=""
while (( $# > 0 )); do
  case "$1" in
    -L) shift 2 ;;
    -f) config="$2"; shift 2 ;;
    has-session|new-session|show-options) subcommand="$1"; break ;;
    *) shift ;;
  esac
done
case "$subcommand" in
  has-session) exit 1 ;;
  show-options) printf '%s\n' "$TMUX_EXPECTED_HISTORY" ;;
  new-session)
    grep -qx "set-option -g history-limit $TMUX_EXPECTED_HISTORY" "$config" \
      || exit 91
    exit 0
    ;;
  *) exit 90 ;;
esac
EOF
chmod 0500 -- "$fake_bin/tmux"
tmux_home="$test_root/home"
tmux_work="$test_root/work"
mkdir -p -- "$tmux_home" "$tmux_work"
printf '%s\n' 'set-option -g history-limit 250000' \
  'set-option -g mouse on' > "$tmux_home/.tmux.conf"
cp -- "$tmux_home/.tmux.conf" "$test_root/operator-tmux.conf"
export TMUX_TEST_LOG="$test_root/tmux.log"
export TMUX_EXPECTED_HISTORY=100000
PATH="$fake_bin:$PATH" HOME="$tmux_home" \
  "$project_dir/scripts/run-in-tmux.sh" \
    --session cloud-test --history-limit 100000 --workdir "$tmux_work" \
    -- printf '%s\n' hello > "$test_root/tmux.stdout"
cmp -s -- "$test_root/operator-tmux.conf" "$tmux_home/.tmux.conf" \
  || fail "tmux runner modified the operator's tmux configuration"
[[ ! -e "$tmux_home/.tmux.hutter-prize.conf" ]] \
  || fail "tmux runner left a configuration fragment in the operator's home"
grep -q '^-L hutter-prize-cloud-test -f .* new-session -d -s cloud-test ' \
  "$TMUX_TEST_LOG" \
  || fail "detached tmux session was not requested"
grep -q '^-L hutter-prize-cloud-test show-options -gv history-limit$' \
  "$TMUX_TEST_LOG" \
  || fail "dedicated tmux server history was not verified"
generated_runner="$tmux_home/.local/state/hutter-prize-cloud/cloud-test/run.sh"
bash -n "$generated_runner" || fail "generated tmux command script is invalid"
grep -q 'tee ' "$generated_runner" || fail "tmux command does not retain a log"
grep -Fq "printf '%s\\n' Judging" "$generated_runner" \
  || fail "generated tmux start notice does not contain a line feed"
# A retained cloud host has a prior run.sh that is deliberately mode 0500.
# Creating the next run must replace that inode rather than fail reopening it.
rm -f -- "$tmux_home/.tmux.conf"
PATH="$fake_bin:$PATH" HOME="$tmux_home" \
  "$project_dir/scripts/run-in-tmux.sh" \
    --session cloud-test --history-limit 100000 --workdir "$tmux_work" \
  -- printf '%s\n' retry > "$test_root/tmux-retry.stdout" \
  || fail "tmux runner could not replace a prior mode-0500 run script"
[[ ! -e "$tmux_home/.tmux.conf" ]] \
  || fail "tmux runner created an operator configuration when none existed"

chmod 0700 -- "$fake_bin/gcloud"
cat > "$fake_bin/gcloud" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'OPERATOR_ATTENTION: phase=compression reason=test'
EOF
cat > "$fake_bin/notify-send" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$WATCHDOG_NOTIFY_LOG"
EOF
chmod 0500 -- "$fake_bin/gcloud" "$fake_bin/notify-send"
export WATCHDOG_NOTIFY_LOG="$test_root/watchdog-notify.log"
set +e
PATH="$fake_bin:$PATH" "$project_dir/scripts/watch-cloud-judging.sh" \
  --instance cloud-test --zone us-central1-a --project example-project \
  --remote-log /home/operator/results.log --poll-seconds 1 \
  >"$test_root/watchdog.stdout" 2>"$test_root/watchdog.stderr"
watchdog_exit=$?
set -e
[[ "$watchdog_exit" == 3 ]] \
  || fail "desktop watchdog did not stop with its attention status"
grep -q 'OPERATOR_ATTENTION: phase=compression reason=test' \
  "$test_root/watchdog.stderr" \
  || fail "desktop watchdog did not display the operator-attention record"
grep -q 'Hutter Prize judging needs attention' "$WATCHDOG_NOTIFY_LOG" \
  || fail "desktop watchdog did not request a desktop notification"

echo "cloud launch tests passed"
