#!/usr/bin/env bash
set -Eeuo pipefail

instance=""
zone=""
project=""
remote_log=""
launch_record=""
poll_seconds=60

usage() {
  cat <<'EOF'
Usage: ./scripts/watch-cloud-judging.sh OPTIONS

Check the existing log immediately, then poll for wall-time limits and
operator-attention notices. Ring the bell, notify the desktop when available,
and exit 3 on the first alert. A failed check raises a warning and is retried.
Monitoring never stops the judging job or the VM.

Options:
  --launch-record FILE  Use the run's launch.env instead of the four options below
  --instance NAME       Compute Engine instance
  --zone ZONE           Instance zone
  --project PROJECT     Google Cloud project
  --remote-log FILE     Absolute remote log path
  --poll-seconds N      Default: 60
  -h, --help            Show this help
EOF
}

die() { echo "error: cloud watchdog: $*" >&2; exit 2; }
usage_error() {
  echo "error: cloud watchdog: $*" >&2
  echo >&2
  usage >&2
  exit 2
}

while (( $# > 0 )); do
  case "$1" in
    --instance) (( $# >= 2 )) || usage_error "$1 requires a value"; instance="$2"; shift 2 ;;
    --zone) (( $# >= 2 )) || usage_error "$1 requires a value"; zone="$2"; shift 2 ;;
    --project) (( $# >= 2 )) || usage_error "$1 requires a value"; project="$2"; shift 2 ;;
    --remote-log) (( $# >= 2 )) || usage_error "$1 requires a value"; remote_log="$2"; shift 2 ;;
    --launch-record) (( $# >= 2 )) || usage_error "$1 requires a value"; launch_record="$2"; shift 2 ;;
    --poll-seconds) (( $# >= 2 )) || usage_error "$1 requires a value"; poll_seconds="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage_error "unknown option: $1" ;;
  esac
done

if [[ -n "$launch_record" ]]; then
  [[ -z "$instance$zone$project$remote_log" ]] || usage_error "use either --launch-record or individual connection options"
  [[ -f "$launch_record" && -r "$launch_record" && ! -L "$launch_record" ]] || die "unreadable launch record"
  record_value() { awk -v k="$1=" 'index($0,k)==1 {print substr($0,length(k)+1); exit}' "$launch_record"; }
  instance="$(record_value instance_name)" zone="$(record_value zone)"
  project="$(record_value project)" remote_log="$(record_value remote_log)"
fi
[[ "$instance" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "invalid --instance"
[[ "$zone" =~ ^[A-Za-z0-9-]+$ ]] || die "invalid --zone"
[[ "$project" =~ ^[A-Za-z0-9][A-Za-z0-9:.-]*$ ]] || die "invalid --project"
[[ "$remote_log" == /* && "$remote_log" != *$'\n'* ]] || die "invalid --remote-log"
[[ "$poll_seconds" =~ ^[1-9][0-9]*$ ]] || die "invalid --poll-seconds"
command -v gcloud >/dev/null || die "gcloud is not installed or is not in PATH"

printf -v remote_log_quoted '%q' "$remote_log"
# Late subscribers must see an earlier timeout, even if an advisory came first.
filter='
  /^FAIL_TIME: [A-Za-z0-9._-]+ (exceeded its [0-9]+-second allowance and remains running; press Ctrl-C to terminate it\.|completed after its [0-9]+-second allowance\.)$/ {
    sub(/ and remains running; press Ctrl-C to terminate it\.$/, " while running.")
    print; timed_out=1; exit
  }
  /^STATUS: wall-elapsed=[0-9]+:[0-5][0-9]:[0-5][0-9] wall-remaining=00:00:00 / {
    at_limit="WALL LIMIT: " $2 "; worker reported zero wall time remaining (not a final verdict)."
  }
  /^OPERATOR_ATTENTION: phase=[A-Za-z0-9_-]+ reason=[A-Za-z0-9_-]+([; ]|$)/ {
    reason=$3; sub(/;.*/, "", reason); advisory=$1 " " $2 " " reason
  }
  END {if (!timed_out) {if (at_limit) print at_limit; else if (advisory) print advisory}}
'
remote_command="LC_ALL=C awk '$filter' $remote_log_quoted"
alert() {
  printf '\a%s\n' "$2" >&2
  if command -v notify-send >/dev/null; then
    notify-send --urgency=critical "$1" "$2" >/dev/null 2>&1 || :
  fi
}
echo "Watching $instance:$remote_log for wall-time limits and operator attention..." >&2
unreachable=false
while :; do
  problem=""
  if attention="$(timeout -k 5s 60s gcloud compute ssh "$instance" \
    --zone="$zone" --project="$project" \
    --quiet --command="$remote_command")"; then
    case "$attention" in
      FAIL_TIME:*|'WALL LIMIT:'*|OPERATOR_ATTENTION:*)
        alert 'Hutter Prize judging needs attention' "$attention"
        exit 3 ;;
      '')
        printf '%s: Log checked; no timeout or operator-attention notice recorded.\n' "$(date -u +%FT%TZ)" >&2
        unreachable=false ;;
      *) problem='unexpected response from log query' ;;
    esac
  else
    problem="log query failed (exit $?)"
  fi
  if [[ -n "$problem" ]]; then
    warning="$(date -u +%FT%TZ): Cannot monitor $instance: $problem. The VM may still be billable; retrying in ${poll_seconds}s."
    if [[ "$unreachable" == false ]]; then alert 'Hutter Prize monitoring unavailable' "$warning"
    else printf '%s\n' "$warning" >&2; fi
    unreachable=true
  fi
  sleep "$poll_seconds"
done
