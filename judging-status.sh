#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: ./judging-status.sh [OPTIONS] [RUN_DIR_OR_RESULTS_DIR]

Summarize judging stages, last observed progress, and artifact availability.
With a Results directory (default: ./Results), select the latest full run.
No archives are downloaded and no contestant program is executed.

Options:
  --instance NAME        Read the cloud host through gcloud compute ssh
  --zone ZONE            Required with --instance
  --project PROJECT      Required with --instance
  --remote-results DIR   Cloud Results directory (default: ~/HutterPrizeJudgingAssistant/Results)
  --launch-record FILE   Use connection details from a saved launch.env record
  --log FILE             Explicit workflow log, useful for older runs
  --watch SECONDS        Refresh liveness and progress (cloud: use a logout-protected launch record)
  --report-only          Print only verdicts, measurements, sizes and checksums
  -h, --help             Show this help

Run sudo ./judging-status.sh RUN_DIR if live evidence is not readable locally.
Cloud queries use passwordless sudo when available, otherwise ordinary reads.
Copied results are snapshots, not proof that a remote process is still running.
Report-only mode omits logs, URLs, host paths and copied entrant scripts. For
completed older runs it calculates missing archive MD5s from retained files;
it never labels an inferred decompressed MD5 as a measured hash.
EOF
}
usage_error() { printf 'error: %s\n\n' "$*" >&2; usage >&2; exit 2; }
# Never execute .env content, including cloud launch records.
value() {
  [[ -f "$1" && -r "$1" && ! -L "$1" ]] || return 0
  awk -v key="$2" 'index($0, key "=") == 1 {print substr($0, length(key)+2); exit}' "$1"
}
instance= zone= project= remote_results= launch_record= log= interval= root= positional=false protected_id=
report_only=false
while (( $# )); do
  case "$1" in
    --instance|--zone|--project|--remote-results|--launch-record|--log|--watch)
      (( $# >= 2 )) || usage_error "$1 requires a value"
      case "$1" in
        --instance) instance="$2" ;; --zone) zone="$2" ;; --project) project="$2" ;;
        --remote-results) remote_results="$2" ;; --launch-record) launch_record="$2" ;;
        --log) log="$2" ;; --watch) interval="$2" ;;
      esac
      shift 2 ;;
    --report-only) report_only=true; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) usage_error "unknown option: $1" ;;
    *) [[ "$positional" == false ]] || usage_error "only one results path is accepted"
       root="$1"; positional=true; shift ;;
  esac
done
[[ -z "$interval" || "$interval" =~ ^[1-9][0-9]*$ ]] || usage_error "--watch requires positive seconds"
[[ "$report_only" != true || -z "$interval" ]] || usage_error "--report-only is a single report; omit --watch"
if [[ -n "$launch_record" ]]; then
  [[ -r "$launch_record" && ! -L "$launch_record" ]] || usage_error "cannot read launch record"
  instance="${instance:-$(value "$launch_record" instance_name)}"
  zone="${zone:-$(value "$launch_record" zone)}"
  project="${project:-$(value "$launch_record" project)}"
  log="${log:-$(value "$launch_record" remote_log)}"
  remote_results="${remote_results:-$(value "$launch_record" remote_results)}"
  remote_results="${remote_results:-${log%/*}}"
fi
if [[ -n "$instance" ]]; then
  [[ "$instance" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || usage_error "invalid instance"
  [[ "$zone" =~ ^[A-Za-z0-9-]+$ && "$project" =~ ^[A-Za-z0-9][A-Za-z0-9:.-]*$ ]] \
    || usage_error "--instance requires valid --zone and --project"
  [[ "$positional" == false ]] || usage_error "use --remote-results for cloud paths"
  command -v gcloud >/dev/null || usage_error "gcloud is not installed"
  if [[ -n "$interval" || -n "$launch_record" ]]; then
    protected_id="$(value "$launch_record" protected_instance_id)"
    if [[ ! "$protected_id" =~ ^[1-9][0-9]*$ || "$(value "$launch_record" ssh_logout_protection)" != verified ]]; then
      printf 'Live check %s: UNKNOWN — SSH logout protection not recorded. No SSH session opened. Use the VM Observability chart or check inside an already-open guest session.\n' \
        "$(date -u +%FT%TZ)" >&2
      exit 2
    fi
  fi
elif [[ -n "$zone$project$remote_results$launch_record" ]]; then
  usage_error "cloud options require --instance or a valid --launch-record"
fi

latest_file() {
  [[ -d "$1" ]] || return 0
  { find -P "$1" -type f -name "$2" -print 2>/dev/null || :; } | LC_ALL=C sort | tail -n1
}
emit_env() {
  printf '@%s\n' "$1"
  [[ -r "$2" && ! -L "$2" ]] && cat -- "$2"
  return 0
}

# Old workers did not record entrant progress in runtime-status.env. Read
# only a bounded tail from the matching live attempt on its execution host.
# A copied log's mtime is not evidence of when the entrant wrote a line.
legacy_entrant_sample() {
  local dir=$1 observed bp sample started deadline now projected finish margin file
  sample=$(hp_entrant_sample "$dir/stderr.log") || return 0
  read -r bp observed <<< "$sample"
  printf 'entrant_progress_bp=%s\n' "$bp"
  for file in started_epoch deadline_epoch; do
    [[ -f "$dir/$file" && ! -L "$dir/$file" ]] || return 0
  done
  IFS= read -r -n 12 started < "$dir/started_epoch" || return 0
  IFS= read -r -n 12 deadline < "$dir/deadline_epoch" || return 0
  now=$(date +%s)
  [[ "$observed" =~ ^[1-9][0-9]{0,10}$ && "$started" =~ ^[1-9][0-9]{0,10}$ ]] \
    && (( started <= observed && observed <= now )) || return 0
  printf 'entrant_sample_epoch=%s\n' "$observed"
  projected=$(hp_entrant_estimate "$bp" "$observed" "$started" "$deadline" "$now") || return 0
  read -r finish margin <<< "$projected"
  printf 'entrant_finish_epoch=%s\nentrant_margin_seconds=%s\n' "$finish" "$margin"
}

# Called on the execution host, including when this script is streamed over
# SSH. Never exec in a container or trust a log/mtime to identify a process.
worker_liveness() {
  local dir="$1" id info state init mountpoint uid rows count present
  local idfile="$dir/container-id"
  if [[ ! -f "$idfile" || -L "$idfile" || ! -r "$idfile" ]] ||
      ! IFS= read -r id < "$idfile" || [[ ! "$id" =~ ^[a-f0-9]{64}$ ]]; then
    echo 'UNKNOWN (no usable container ID for this attempt)'; return
  fi
  if ! info="$(timeout 5 docker container inspect --format \
      '{{.State.Status}} {{.State.Pid}} {{range .Mounts}}{{if eq .Destination "/work/report"}}{{.Source}}{{end}}{{end}}' \
      "$id" 2>/dev/null)"; then
    if present="$(timeout 5 docker container ls -aq --no-trunc --filter "id=$id" 2>/dev/null)" && [[ -z "$present" ]]; then
      echo 'NOT RUNNING (this attempt’s container is gone)'
    else
      echo 'UNKNOWN (Docker inspection unavailable)'
    fi
    return
  fi
  read -r state init mountpoint <<< "$info"
  if [[ "$mountpoint" != "$dir/report" ]]; then
    echo 'UNKNOWN (container does not match this evidence directory)'; return
  fi
  case "$state" in
    paused) echo 'PAUSED (Docker)'; return ;;
    created) echo 'NOT STARTED (container created)'; return ;;
    exited|dead) echo "NOT RUNNING (container $state)"; return ;;
    running) ;;
    *) echo 'UNKNOWN (container transitioning)'; return ;;
  esac
  # docker top reports host UIDs. Translate contestant UID 65532 in case
  # Docker uses a user namespace. Exclude zombies and the trusted supervisor.
  if [[ "$init" =~ ^[1-9][0-9]*$ ]] &&
      uid="$(awk '$1 <= 65532 && 65532-$1 < $3 {printf "%.0f", $2+65532-$1; exit}' \
        "/proc/$init/uid_map" 2>/dev/null)" && [[ "$uid" =~ ^[0-9]+$ ]] &&
      rows="$(timeout 5 docker top "$id" -eo pid,uid:12,stat 2>/dev/null)" &&
      count="$(awk -v uid="$uid" '
        NR==1 {if ($1!="PID" || $2!="UID" || $3!="STAT") exit 1; header=1; next}
        $1 ~ /^[0-9]+$/ && $2==uid && $3 ~ /^[RSDITtWPK]/ {n++}
        END {if (!header) exit 1; print n+0}' <<< "$rows")"; then
    if (( count )); then
      if (( count == 1 )); then echo 'RUNNING (1 contestant process observed)'
      else printf 'RUNNING (%s contestant processes observed)\n' "$count"; fi
    else
      echo 'NO CONTESTANT PROCESS OBSERVED (container running; may be starting or finishing)'
    fi
  else
    echo 'UNKNOWN (container running, contestant process not verified)'
  fi
}

phase_liveness() {
  local attempt="$1" same_host="$2" id
  if [[ -z "$attempt" ]]; then echo 'NO ATTEMPT RECORDED'; return; fi
  if [[ "$same_host" != true ]]; then echo 'UNKNOWN (snapshot; not verified on the execution host)'; return; fi
  local -a workers=()
  for id in "$attempt"/*/container-id; do
    [[ ! -f "$id" || -L "${id%/*}" ]] || workers+=("${id%/*}")
  done
  case "${#workers[@]}" in
    0) echo 'UNKNOWN (attempt recorded; no container ID available)' ;;
    1) worker_liveness "${workers[0]}" ;;
    *) echo 'UNKNOWN (more than one worker identity in this attempt)' ;;
  esac
}

local_snapshot() {
  local selected="${root:-./Results}" parent state lifecycle observation pid ticks current_boot
  local host_matches=false procstat procstate
  local -A attempts=() activity=()
  local phases=(submitted-decompression compression generated-decompression)
  local phase file run_dir sample candidate best_sample live_file pointer
  local worker_dir metric package_file archive_name digest role artifact
  [[ -d "$selected" && "$selected" != *$'\n'* ]] || usage_error "invalid results directory: $selected"
  if [[ "$(basename -- "$selected")" != full-* ]]; then
    selected="$(find -P "$selected" -mindepth 1 -maxdepth 2 -type d -name 'full-*' \
      -printf '%f\t%p\n' | LC_ALL=C sort | tail -n1 | cut -f2-)"
  fi
  if [[ -z "$selected" ]]; then
    if [[ -n "$log" && -f "$log" && ! -L "$log" ]]; then
      printf 'No judging stage results recorded yet; a workflow log is present.\nLive process check — %s: UNKNOWN (no run identity yet)\n' "$(date -u +%FT%TZ)"
      return 0
    fi
    usage_error "no full judging runs found"
  fi
  selected="$(realpath -- "$selected")"
  parent="$(dirname -- "$selected")"
  state="$selected/judging-state.env"
  lifecycle="$(value "$state" lifecycle)"
  observation='UNKNOWN (snapshot; process activity is not confirmed)'
  current_boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || current_boot=
  if [[ -n "$current_boot" && "$(value "$state" host_boot_id)" == "$current_boot" ]]; then
    host_matches=true
  fi
  if [[ "$lifecycle" == exited ]]; then
    local exit_code
    exit_code="$(value "$state" exit_code)"
    [[ "$exit_code" =~ ^[0-9]+$ ]] || exit_code=unknown
    observation="EXITED (recorded code $exit_code)"
  elif [[ "$lifecycle" == running && "$host_matches" == true ]]; then
    pid="$(value "$state" orchestrator_pid)"
    ticks="$(value "$state" orchestrator_start_ticks)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ && "$ticks" =~ ^[0-9]+$ ]]; then
      if procstat="$(cat "/proc/$pid/stat" 2>/dev/null)"; then
        procstat="${procstat##*) }" # Skip PID and (comm), which can contain spaces.
        read -r procstate _ <<< "$procstat"
        if [[ "$procstate" == [ZXx] || "$(awk '{print $20}' <<< "$procstat")" != "$ticks" ]]; then
          observation='NOT RUNNING (recorded process exited or PID reused)'
        else
          observation="ALIVE (PID $pid verified on this host)"
        fi
      else
        observation='NOT CONFIRMED (recorded PID missing or unreadable on this host)'
      fi
    fi
  fi
  [[ "$report_only" == true ]] || printf 'Run: %s\n' "$selected"
  for phase in "${phases[@]}"; do
    attempts[$phase]=""
    if [[ -d "$selected/$phase" && ! -L "$selected/$phase" ]]; then
      attempts[$phase]="$(find -P "$selected/$phase" -mindepth 1 -maxdepth 1 -type d -print | LC_ALL=C sort | tail -n1)"
    fi
    if [[ "$report_only" != true ]]; then
      activity[$phase]="$(phase_liveness "${attempts[$phase]}" "$host_matches")"
    fi
  done
  {
    emit_env state "$state"
    emit_env final "$selected/final.env"
    emit_env checksum "$selected/checksum.env"
    emit_env attention "$selected/operator-attention.env"
    package_file="$(latest_file "$selected/submission-package" package.env)"
    emit_env package "$package_file"
    for phase in calibration dependencies build; do
      case "$phase" in
        calibration) file="$(latest_file "$selected/$phase" calibration.env)" ;;
        dependencies) file="$(latest_file "$selected/$phase" dependency-image.env)" ;;
        build) file="$(latest_file "$selected/$phase" build.env)" ;;
      esac
      emit_env "$phase" "$file"
      printf '@stage\n%s=%s\n' "$phase" "$([[ -n "$file" ]] && echo DONE || echo NOT_RECORDED)"
    done
    printf '@stage\n'
    [[ ! -f "$selected/storage-preflight/summary.env" ]] || printf 'storage-preflight=DONE\n'
    [[ ! -f "$selected/host-security.env" ]] || printf 'host-security=DONE\n'
    [[ -z "$(latest_file "$selected/submission-package" package.env)" ]] || printf 'submission-package=DONE\n'
    for phase in "${phases[@]}"; do
      # Select the latest attempt, not an earlier cancelled or restarted worker.
      run_dir="${attempts[$phase]}"
      if [[ "$phase" == compression ]]; then
        file="$(latest_file "$run_dir" compression.env)"
        emit_env "$phase" "$file"
      else
        file="$run_dir/summary.tsv"
        printf '@%s\n' "$phase"
        if [[ -r "$file" ]]; then
          awk -F '\t' 'NR > 1 && NF >= 2 {print "status=" $2}' "$file"
        fi
      fi
      file="$(latest_file "$run_dir" gnu_time_elapsed_seconds)"
      if [[ -r "$file" ]]; then printf 'completed_wall_seconds=%s\n' "$(< "$file")"; fi
      worker_dir="${file%/*}"
      if [[ -z "$file" ]]; then
        file="$(latest_file "$run_dir" preflight.env)"
        worker_dir="${file%/*}"
      fi
      for metric in peak_rss_bytes gnu_time_peak_rss_bytes process_tree_peak_rss_bytes \
          cgroup_peak_memory_bytes peak_disk_bytes; do
        if [[ -r "$worker_dir/$metric" && ! -L "$worker_dir/$metric" ]]; then
          printf '%s=%s\n' "$metric" "$(< "$worker_dir/$metric")"
        fi
      done
      if [[ -r "$worker_dir/time.txt" && ! -L "$worker_dir/time.txt" ]]; then
        awk -F ': ' '/User time \(seconds\)/ {print "cpu_user_seconds=" $2}
          /System time \(seconds\)/ {print "cpu_system_seconds=" $2}' "$worker_dir/time.txt"
      fi
      emit_env "$phase-configuration" "$worker_dir/preflight.env"
      emit_env "$phase-verification" "$worker_dir/verification.env"
      emit_env "$phase-attention" "$(latest_file "$run_dir" operator-attention.env)"
      best_sample=0; live_file=""
      for pointer in "$selected/live-status/$phase.path" "$selected"/adaptive-control/*status.path; do
        case "$phase:$pointer" in
          submitted-decompression:*/compressor-status.path|submitted-decompression:*/serial-compressor-status.path|compression:*/decompressor-status.path|compression:*/serial-decompressor-status.path|generated-decompression:*/adaptive-control/*) continue ;;
        esac
        [[ -r "$pointer" && ! -L "$pointer" ]] || continue
        IFS= read -r candidate < "$pointer" || continue
        [[ "$candidate" == /*/report/runtime-status.env ]] || continue
        sample="$(value "$candidate" sample_epoch)"
        [[ "$sample" =~ ^[0-9]+$ ]] || continue
        if (( sample > best_sample )); then best_sample="$sample"; live_file="$candidate"; fi
      done
      if [[ -z "$live_file" ]]; then live_file="$(latest_file "$run_dir" runtime-status.env)"; fi
      emit_env "$phase-live" "$live_file"
      if [[ "$report_only" != true && "$host_matches" == true && -n "$run_dir" && -n "$live_file" &&
          -z "$(value "$live_file" entrant_progress_bp)" ]]; then
        for candidate in "$run_dir"/*/report; do
          [[ "$candidate/runtime-status.env" == "$live_file" && ! -L "$candidate" && ! -L "${candidate%/*}" ]] || continue
          legacy_entrant_sample "$candidate"
        done
      fi
    done
    # Only read completed, retained artifacts when explicitly making a report.
    # Ordinary polling reads recorded digests and does not warm artifact caches.
    archive_name="$(value "$state" archive_name)"
    archive_name="${archive_name:-$(value "$package_file" archive_file)}"
    if [[ "$report_only" == true && -r "$selected/final.env" \
        && "$archive_name" =~ ^[A-Za-z0-9._-]+$ \
        && "$archive_name" != . && "$archive_name" != .. ]]; then
      printf '@hashes\n'
      for role in submitted generated; do
        digest="$(value "$selected/final.env" "${role}_archive_md5")"
        if [[ "$role" == submitted ]]; then
          artifact="$selected/execution/submitted/$archive_name"
        else
          artifact="$selected/generated/$archive_name"
        fi
        if [[ -z "$digest" && -f "$artifact" && -r "$artifact" && ! -L "$artifact" ]]; then
          printf '%s_archive_md5=%s\n' "$role" "$(md5sum -- "$artifact" | awk '{print $1}')"
        fi
      done
    fi
    printf '@artifacts\n'
    find -P "$selected/execution/submitted" "$selected/generated" -maxdepth 1 -type f \
      -printf '%p\t%s\n' 2>/dev/null || true
    # Older runs have no orchestration metadata. Extract only the last trusted-
    # format status for each output from the matching log, never transfer logs.
    file="$log"
    if [[ -z "$file" && -r "$parent/workflow.log" ]]; then
      file="$parent/workflow.log"
    fi
    if [[ -z "$file" ]]; then
      for candidate in "$parent"/cloud-*.log; do
        [[ -r "$candidate" ]] || continue
        if grep -Fq -- "$(basename -- "$selected")" "$candidate"; then file="$candidate"; break; fi
      done
    fi
    if [[ "$report_only" != true && -r "$file" ]]; then
      printf '@log\n'
      awk '/^STATUS: / {for(i=1;i<=NF;i++) if($i ~ /^output=/) {split($i,a,"="); last[a[2]]=$0}} END {for(k in last) print last[k]}' "$file"
    fi
  } | LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C awk -v now="$(date +%s)" -v report_only="$report_only" \
    -v orchestrator="$observation" -v checked_at="$(date -u +%FT%TZ)" \
    -v submitted="${activity[submitted-decompression]-}" -v compressor="${activity[compression]-}" \
    -v generated="${activity[generated-decompression]-}" '
    function hms(n, sign) { sign=n<0?"-":""; n=int(n<0?-n:n); return sprintf("%s%02d:%02d:%02d",sign,int(n/3600),int(n%3600/60),n%60) }
    function numeric(n) {return n ~ /^[0-9]+([.][0-9]+)?$/}
    function bytes(n) {return numeric(n) ? n " bytes" : "not recorded"}
    function unit(n, scale, suffix, digits, text) {
      if(!numeric(n)) return "not recorded"
      text=sprintf("%.*f",digits,n/scale); sub(/0+$/,"",text); sub(/[.]$/,"",text)
      return text " " suffix
    }
    function field(s,k) {
      if(data[s,k]!="") return data[s,k]
      if(data[s "-configuration",k]!="") return data[s "-configuration",k]
      if(data["final",k]!="") return data["final",k]
      return ""
    }
    function digest(label,n,size) {
      if(length(n)==size && n ~ /^[0-9a-f]+$/) print "  " label ": " n
      else print "  " label ": not recorded"
    }
    function measurements(s, label, wall, limit, rss, disk) {
      if(data[s,"attempt"]=="" && data[s,"status"]=="") return
      print "\n" label ":"
      if(data[s,"status"] ~ /^(PASS|FAIL_[A-Z_]+)$/) print "  Status: " data[s,"status"]
      wall=data[s,"completed_wall_seconds"]; limit=field(s,"time_limit_seconds")
      print "  Wall time: " (numeric(wall)?hms(wall):"not recorded") "; allowance: " (numeric(limit)?hms(limit):"not recorded")
      if(numeric(wall) && numeric(limit)) print "  Time margin: " (limit-wall>=0?"+":"") hms(limit-wall)
      if(numeric(data[s,"cpu_user_seconds"]) && numeric(data[s,"cpu_system_seconds"])) print "  CPU time (telemetry): " hms(data[s,"cpu_user_seconds"]+data[s,"cpu_system_seconds"])
      print "  Formal peak RSS: " unit(data[s,"peak_rss_bytes"],1073741824,"GiB",10) "; limit: " unit(field(s,"memory_limit_bytes"),1073741824,"GiB",10)
      print "  GNU time peak RSS: " unit(data[s,"gnu_time_peak_rss_bytes"],1073741824,"GiB",10)
      print "  Process-tree peak RSS: " unit(data[s,"process_tree_peak_rss_bytes"],1073741824,"GiB",10)
      print "  Peak allocated work storage (sampled): " unit(data[s,"peak_disk_bytes"],1000000000,"GB",9) "; limit: " unit(field(s,"disk_limit_bytes"),1000000000,"GB",9)
      print "  Cgroup peak memory (includes cache, not RSS): " unit(data[s,"cgroup_peak_memory_bytes"],1073741824,"GiB",10)
    }
    function critical_report( s, verdict, score, limit, md5, sha, source, output_label) {
      print "\nJudging measurements and checksums"
      if(data["final","entry"] ~ /^[A-Za-z0-9._-]+$/) print "Entry: " data["final","entry"]
      verdict=data["final","technical_verdict"]
      if(verdict=="PASS" || verdict=="SOURCE_ONLY_PASS" || verdict=="COMPRESSION_ONLY_PASS" || verdict=="SUPPLIED_COMPRESSION_PASS" || verdict=="COMPRESSION_FIRST_PASS" || verdict=="FAIL") print "Technical verdict: " verdict
      else print "Technical verdict: not recorded"
      if(data["final","evaluation_scope"]=="compression_only" || data["state","compression_only"]=="true") print "Scope: compression only; decompression not tested; not a full qualification."
      if(compression_first) print "Scope: compression and generated-archive qualification; the submitted archive was not executed."
      score=field("submitted-decompression","geekbench5_score")
      if(score=="") score=field("compression","geekbench5_score")
      if(score=="") score=data["calibration","geekbench5_score"]
      print "Geekbench 5 single-core score: " (numeric(score)?score:"not recorded")
      print "Execution-environment RAM: " unit(field("submitted-decompression","execution_environment_memory_bytes"),1073741824,"GiB",10)
      if(field("submitted-decompression","qualification_os") ~ /^ubuntu-[0-9.]+$/) print "Qualification OS: " field("submitted-decompression","qualification_os")
      print "\nSize accounting:"
      print "  Submitted archive: " bytes(data["final","submitted_archive_bytes"]!=""?data["final","submitted_archive_bytes"]:data["package","archive_bytes"])
      print "  Generated archive: " bytes(data["final","generated_archive_bytes"])
      print (supplied ? "  Supplied compressor: " : "  Rebuilt compressor: ") bytes(data["final","compressor_bytes"]!=""?data["final","compressor_bytes"]:data["build","compressor_bytes"])
      print "  Compressor command-line options: " bytes(data["final","command_line_bytes"])
      if(numeric(data["final","decompressor_bytes"]) && data["final","decompressor_bytes"]>0) {
        print "  Separate decompressor: " bytes(data["final","decompressor_bytes"]) "; charged copies: " data["final","decompressor_multiplier"]
        print "  Decompressor command-line options: " bytes(data["final","decompressor_command_line_bytes"])
      }
      print "  Formal size S: " bytes(data["final","formal_total_bytes"])
      print "  Previous record: " bytes(field("submitted-decompression","previous_record_bytes"))
      print "  One-percent threshold: " bytes(field("submitted-decompression","one_percent_threshold_bytes"))
      print "  Improvement: " (data["final","improvement_percent"] ~ /^-?[0-9]+([.][0-9]+)?$/?data["final","improvement_percent"] "%":"not recorded")
      if(data["final","record_status"]=="MEETS_ONE_PERCENT" || data["final","record_status"]=="DOES_NOT_MEET_ONE_PERCENT") print "  Record threshold: " data["final","record_status"]
      measurements("submitted-decompression","Submitted decompression")
      measurements("compression",supplied ? "Supplied compression" : "Rebuilt compression")
      if(supplied && data["checksum","sha256sums_check"] ~ /^(MATCH|MISMATCH|not_provided)$/) {
        print "SHA256SUMS: " data["checksum","sha256sums_check"]
        digest("Generated SHA-256", data["checksum","generated_archive_sha256"], 64)
        digest("Expected SHA-256", data["checksum","expected_archive_sha256"], 64)
      }
      measurements("generated-decompression","Generated-archive decompression")
      if(data["final","second_decompression"]=="skipped_identical") print "\nGenerated-archive decompression: skipped; archive and applicable decompressor were byte-identical to the qualified artifacts."
      if(data["final","second_decompression"]=="skipped_compression_only") print "\nGenerated-archive decompression: skipped by --compression-only (not tested)."
      print "\nArchive checksums:"
      if(data["checksum","archive_sha256_comparison"] ~ /^(MATCH|MISMATCH)$/) print "  Submitted vs generated SHA-256: " data["checksum","archive_sha256_comparison"]
      for(s=1;s<=2;s++) {
        source=s==1?"submitted":"generated"; md5=data["final",source "_archive_md5"]
        if(md5=="") md5=data["hashes",source "_archive_md5"]
        digest(source " archive MD5",md5,32)
        sha=data["final",source "_archive_sha256"]
        if(sha=="") sha=data["checksum",source "_archive_sha256"]
        digest(source " archive SHA-256",sha!=""?sha:(s==1?data["package","archive_sha256"]:data["compression","archive_sha256"]),64)
      }
      for(s=1;s<=2;s++) {
        source=s==1?"submitted-decompression":"generated-decompression"
        if(data[source "-verification","verification"]=="") continue
        print "\n" source " output verification:"
        name=data[source "-verification","output_name"]
        if(name!="") print "  Compared file: " name
        print "  Output size: " bytes(data[source "-verification","output_bytes"])
        sha=data[source "-verification","output_sha256"]
        md5=data[source "-verification","output_md5"]
        if(md5=="" && data[source "-verification","verification"]=="pass" && data[source "-verification","reason"]=="identical" && data[source "-verification","output_bytes"]=="1000000000" && sha=="159b85351e5f76e60cbe32e04c677847a9ecba3adc79addab6f4c6c7aa3744bc" && sha==data[source "-verification","reference_sha256"]) {
          digest("Output MD5 (inferred from verified canonical enwik9)","e206c3450ac99950df65bf70ef61a12d",32)
        } else digest("Output MD5",md5,32)
        digest("Output SHA-256",sha,64)
        if(data[source "-verification","verification"]=="pass" && data[source "-verification","reason"]=="identical") print "  Byte-for-byte comparison: identical to reference"
        else if(data[source "-verification","reason"]=="content_mismatch" || data[source "-verification","reason"]=="size_mismatch") print "  Output differs from reference: " data[source "-verification","reason"]
        else print "  Comparison not completed: " data[source "-verification","reason"]
      }
    }
    /^@/ {section=substr($0,2); next}
    section=="artifacts" {split($0,a,"\t"); artifacts[a[1]]=a[2]; next}
    section=="log" {logs[++nlog]=$0; next}
    index($0,"=") {p=index($0,"="); data[section,substr($0,1,p-1)]=substr($0,p+1)}
    END {
      supplied=(data["state","supplied_compressor"]=="true" || data["final","evaluation_scope"]=="supplied_compressor")
      compression_first=(data["state","compression_first"]=="true" || data["final","evaluation_scope"]=="compression_first")
      if(report_only=="true") {critical_report(); exit}
      stages[1]="storage-preflight"; stages[2]="host-security"; stages[3]="submission-package";
      stages[4]="calibration"; stages[5]="dependencies"; stages[6]="build";
      stages[7]="submitted-decompression"; stages[8]="compression"; stages[9]="generated-decompression"
      if(data["state","current_stage"]!="") print "Orchestrator stage: " data["state","current_stage"]
      if(data["final","technical_verdict"]!="") print "Verdict: " data["final","technical_verdict"]
      if(data["final","failed_stage"]!="") print "Failed stage: " data["final","failed_stage"] " — " data["final","reason"]
      critical_report()
      if(data["attention","reason"]!="") print "OPERATOR ATTENTION: " data["attention","phase"] " — " data["attention","reason"]
      for(i=7;i<=9;i++) {
        if(data[stages[i] "-attention","reason"]!="") print "OPERATOR ATTENTION: " stages[i] " — " data[stages[i] "-attention","reason"]
        if(data[stages[i],"status"]!="") continue
        s=stages[i] "-live"; if(data[s,"sample_epoch"]=="") continue
        print "\n" stages[i] " (last sample age " hms(now-data[s,"sample_epoch"]) "):"
        bp=data[s,"entrant_progress_bp"]
        if(bp ~ /^[0-9]+$/ && bp+0<=10000) {
          observed=data[s,"entrant_sample_epoch"]; finish=data[s,"entrant_finish_epoch"]; margin=data[s,"entrant_margin_seconds"]
          printf "  %s reports %.2f%%", (i==8?"Compressor":"Decompressor"), bp/100
          if(observed ~ /^[0-9]+$/ && observed+0<=now+0) printf " (observed %s; age %s)",strftime("%Y-%m-%dT%H:%M:%SZ",observed,1),hms(now-observed)
          else printf " (sample time unknown)"
          if(finish ~ /^[0-9]+$/ && margin ~ /^-?[0-9]+$/)
            printf "; linear estimated finish %s; deadline margin %s%s",strftime("%Y-%m-%dT%H:%M:%SZ",finish,1),(margin+0>=0?"+":""),hms(margin)
          else printf "; estimated finish unavailable"
          print ""
        }
        print "  Wall elapsed " hms(data[s,"wall_elapsed_seconds"]) "; allowance " hms(data[s,"allowance_seconds"])
        written=data[s,"output_bytes"]; expected=data[s,"expected_output_bytes"]
        print "  " (i==8?"Archive growth":"Output growth") ": " written " / " expected " bytes" \
          (numeric(written) && numeric(expected) && expected+0>0 ? sprintf(" (%.2f%%)",100*written/expected) : "")
        basis=data[s,"projection_basis"]; prefix=basis=="read-cursor"?"read":"output"
        if(data[s,"projection_available"]=="yes") {
          print "  Linear projected total " hms(data[s,prefix "_projected_total_seconds"]) "; margin " hms(data[s,prefix "_projected_margin_seconds"]) " (basis: " basis ")"
        } else print "  Output/read-cursor projection unavailable"
      }
      if(nlog) {
        print "\nWorkflow log telemetry (last observed, may be stale):"
        for(i=1;i<=nlog;i++) {
          delete fields; count=split(logs[i],words," ")
          for(j=1;j<=count;j++) {p=index(words[j],"="); if(p) fields[substr(words[j],1,p-1)]=substr(words[j],p+1)}
          completed=0
          for(j=7;j<=9;j++) if(data[stages[j],"status"]!="" && data[stages[j] "-live","wall_elapsed_seconds"]!="" && fields["wall-elapsed"]==hms(data[stages[j] "-live","wall_elapsed_seconds"])) completed=1
          if(completed) continue
          print "  " fields["output"] "; elapsed " fields["wall-elapsed"] "; remaining " fields["wall-remaining"]
          if(fields["entrant-progress"] ~ /^[0-9]+[.][0-9][0-9]%$/)
            print "    Entrant reported " fields["entrant-progress"] " at " fields["entrant-observed-utc"] "; estimated finish " fields["entrant-estimated-finish-utc"] "; margin " fields["entrant-projected-margin"]
          print "    Output-based progress " fields["linear-progress"] "; projected total " fields["linear-projected-total"] "; margin " fields["linear-projected-margin"]
          if(fields["read-linear-progress"]!="unavailable" && fields["read-linear-progress"]!="")
            print "    Read-cursor progress " fields["read-linear-progress"] "; projected total " fields["read-linear-projected-total"] "; margin " fields["read-linear-projected-margin"]
        }
      }
      print "\nArtifacts (exported files, not live output):"
      for(path in artifacts) print "  " (path ~ /\/execution\/submitted\//?"SUBMITTED":(supplied?"GENERATED":"REBUILT")) " " path " — " artifacts[path] " bytes"
      if(data["state","archive_name"]!="") {
        found=0; for(path in artifacts) if(path ~ /\/generated\// && substr(path,length(path)-length(data["state","archive_name"])+1)==data["state","archive_name"]) found=1
        if(!found) print (supplied?"  Generated archive":"  Rebuilt archive") ": not exported yet"
      }
      # Keep the live rows together at the bottom of every watch refresh.
      print "\nLive process check — " checked_at
      print "Orchestrator: " orchestrator
      printf "%-30s %-19s %s\n","Stage","Recorded result","Worker now"
      for(i=1;i<=9;i++) {
        s=stages[i]; status=(i<=6 ? data["stage",s] : data[s,"status"])
        if(s=="build" && supplied) status="SKIPPED (supplied compressor)"
        if(s=="submitted-decompression" && data["state","source_only"]=="true") status="SKIPPED (source-only)"
        if(s=="submitted-decompression" && compression_first) status="SKIPPED (comparison only)"
        if((s=="submitted-decompression" || s=="generated-decompression") && (data["state","compression_only"]=="true" || data["final","evaluation_scope"]=="compression_only")) status="SKIPPED (compression-only; not tested)"
        if(s=="generated-decompression" && data["final","second_decompression"]=="skipped_identical") status="SKIPPED (byte-identical)"
        failed=data["final","failed_stage"]; gsub(/_/,"-",failed)
        if(status !~ /^FAIL/ && (failed==s || (s=="build" && failed=="compressor-build") || (s=="calibration" && failed=="geekbench"))) status="FAIL (see final verdict)"
        if(status=="" || status=="NOT_RECORDED") status="—"
        if(i<=6) printf "%-30s %s\n",s,status
        else printf "%-30s %-19s %s\n",s,status,(i==7 ? submitted : (i==8 ? compressor : generated))
        if(data[s,"completed_wall_seconds"]!="") print "  Measured wall time: " hms(data[s,"completed_wall_seconds"])
      }
    }'
}
snapshot() {
  if [[ -z "$instance" ]]; then local_snapshot; return; fi
  local remote_command remote_path current_id
  if [[ -n "$protected_id" ]]; then
    # A deleted VM's name can be reused. The old launch's logout protection
    # is not evidence about the replacement. Describe uses no guest session.
    if ! current_id="$(gcloud compute instances describe "$instance" --zone="$zone" --project="$project" --format='value(id)')"; then
      printf 'Live check %s: UNKNOWN — instance identity unavailable. No SSH session opened.\n' "$(date -u +%FT%TZ)" >&2
      [[ -n "$interval" ]] && return 0; return 1
    elif [[ "$protected_id" != "$current_id" ]]; then
      printf 'Live check %s: UNKNOWN — this is not the verified instance. No SSH session opened.\n' "$(date -u +%FT%TZ)" >&2
      return 1
    fi
  fi
  # Arguments belong to both branches; use shell-quoted values, never eval metadata.
  remote_path="$remote_results"
  [[ "$remote_path" != *$'\n'* && "$log" != *$'\n'* ]] || usage_error "invalid remote path"
  if [[ -n "$remote_path" ]]; then
    printf -v remote_path '%q' "$remote_path"
  else
    remote_path='"$HOME/HutterPrizeJudgingAssistant/Results"'
  fi
  local report_flag=""
  [[ "$report_only" != true ]] || report_flag=--report-only
  printf -v remote_command 'if sudo -n true 2>/dev/null; then exec sudo -n bash -s -- %s --log %q %s; else exec bash -s -- %s --log %q %s; fi' \
    "$remote_path" "$log" "$report_flag" "$remote_path" "$log" "$report_flag"
  if ! gcloud compute ssh "$instance" --zone="$zone" --project="$project" --quiet \
      --ssh-flag=-oConnectTimeout=15 --ssh-flag=-oServerAliveInterval=15 --ssh-flag=-oServerAliveCountMax=2 \
      --command="$remote_command" < <(declare -f hp_entrant_sample hp_entrant_estimate; cat -- "${BASH_SOURCE[0]}"); then
    printf 'Live check %s: UNKNOWN — cloud status query failed; previous samples are not current.\n' "$(date -u +%FT%TZ)" >&2
    [[ -n "$interval" ]] || return 1
  fi
}
# SSH runs the script via bash -s with the two trusted helper functions prefixed.
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  source "$(dirname -- "${BASH_SOURCE[0]}")/lib/entrant-progress.sh"
fi
if [[ -n "$interval" ]]; then trap 'exit 130' INT; trap 'exit 143' TERM; fi
while :; do
  snapshot
  [[ -n "$interval" ]] || break
  sleep "$interval"
done
