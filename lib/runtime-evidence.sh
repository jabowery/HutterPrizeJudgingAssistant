#!/usr/bin/env bash
# Only the trusted supervisor sees this mount. The contestant work mount,
# container lifetime, log viewer and host EXIT trap do not own the evidence.
hp_evidence_dir=
hp_wait_pid=
hp_viewer_pid=
hp_worker_signal=

hp_evidence_open() {
  mkdir -m 0700 -- "$1/report"
  (umask 077; set -C; : > "$1/container.log")
  hp_evidence_dir=$1
  hp_report_mount="type=bind,source=$1/report,target=/work/report"
  hp_transcript_mount="type=bind,source=$1/container.log,target=/work/report/.transcript"
}

# Also works with already-built trusted runtime images. Keep the transcript
# owned by the host caller; the container's root group can append to it.
hp_evidence_init=(/bin/sh -ec '
  chown 0:0 /work/report
  chgrp 0 /work/report/.transcript
  chmod 0660 /work/report/.transcript
  exec "$0"
')
hp_evidence_run=(/bin/sh -c 'exec "$0" >>/work/report/.transcript 2>&1')

hp_evidence_created() {
  printf '%s\n' "$active_container" > "$hp_evidence_dir/container-id"
  printf 'Runtime evidence: %s\n' "$hp_evidence_dir" >&2
}

hp_evidence_remove_container() {
  local remaining
  docker rm --force "$active_container" >/dev/null && return 0
  # External removal is harmless to the report mount. Distinguish it from
  # an unreachable daemon: never reorganize files that may still be open.
  remaining="$(docker ps --all --quiet --no-trunc --filter "id=$active_container")" &&
    [[ -z "$remaining" ]]
}

hp_evidence_wait() {
  local code
  docker wait "$active_container" > "$hp_evidence_dir/.docker-wait" \
    2>> "$hp_evidence_dir/container.log" &
  hp_wait_pid=$!
  # The terminal is a reader, never a prerequisite for recording a byte.
  tail -c +1 --follow --sleep-interval=0.1 --pid="$hp_wait_pid" \
    -- "$hp_evidence_dir/container.log" >&2 &
  hp_viewer_pid=$!
  wait "$hp_wait_pid" || return 1
  hp_wait_pid=
  wait "$hp_viewer_pid" || :
  hp_viewer_pid=
  IFS= read -r code < "$hp_evidence_dir/.docker-wait" &&
    [[ "$code" =~ ^[0-9]+$ ]] || return 1
  mv -fT -- "$hp_evidence_dir/.docker-wait" "$hp_evidence_dir/container-exit-code" || return 1
  docker inspect "$active_container" > "$hp_evidence_dir/.inspect" &&
    mv -fT -- "$hp_evidence_dir/.inspect" "$hp_evidence_dir/container-inspect.json"
}

# After the container stops, restore the traditional flat report layout by
# rename on the same filesystem. A failed handoff leaves the originals here.
hp_evidence_publish() {
  local report="$hp_evidence_dir/report"
  if [[ ! -O "$report" && $EUID != 0 ]]; then
    # Rootful Docker invoked by a non-root host user. Use the owner as seen
    # inside the same Docker mapping, not a guessed host or container UID.
    docker run --rm --read-only --network none --cap-drop ALL \
      --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
      --mount "$hp_report_mount" --mount "$hp_transcript_mount,readonly" "$image" /bin/sh -ec '
        find /work/report -maxdepth 1 ! -name .transcript -exec chown --no-dereference --reference=/work/report/.transcript -- {} +
      ' || return 1
  fi
  chmod u+rwx -- "$report" || return 1
  find "$report" -mindepth 1 -maxdepth 1 -type f ! -name .transcript \
    -exec mv -n -t "$hp_evidence_dir" -- {} + || return 1
  rm -f -- "$report/.transcript" || return 1
  rmdir -- "$report"
}

# Called from EXIT even for a failed Docker CLI command. Never mistake a
# killed container's exit code for the contestant executable's exit code.
hp_evidence_cleanup() {
  local rc=$1 state pid
  [[ -n "$hp_evidence_dir" ]] || return 0
  if [[ -n "$active_container" && ( -n "$hp_worker_signal" ||
        ! -s "$hp_evidence_dir/container-inspect.json" ) ]]; then
    printf 'worker_exit=%s\nsignal=%s\n' "$rc" "${hp_worker_signal:-none}" \
      > "$hp_evidence_dir/interruption.env"
    docker kill "$active_container" >/dev/null 2>&1 || :
    if docker inspect "$active_container" > "$hp_evidence_dir/.inspect"; then
      mv -fT -- "$hp_evidence_dir/.inspect" "$hp_evidence_dir/container-inspect.json"
      state="$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$active_container")" || state=
      if [[ "$state" =~ ^(exited|dead)\ ([0-9]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[2]}" > "$hp_evidence_dir/.exit-code" &&
          mv -fT -- "$hp_evidence_dir/.exit-code" "$hp_evidence_dir/container-exit-code"
      fi
    fi
  fi
  for pid in "$hp_viewer_pid" "$hp_wait_pid"; do
    [[ -n "$pid" ]] || continue
    kill -TERM "$pid" 2>/dev/null || :
    wait "$pid" 2>/dev/null || :
  done
  hp_viewer_pid= hp_wait_pid=
}

hp_evidence_close() {
  [[ -n "$hp_evidence_dir" ]] || return 0
  hp_evidence_publish || {
    echo "error: could not finish publishing evidence; retained in $hp_evidence_dir/report" >&2
    return 1
  }
  rm -f -- "$hp_evidence_dir/.docker-wait" "$hp_evidence_dir/.inspect"
  hp_evidence_dir=
}
