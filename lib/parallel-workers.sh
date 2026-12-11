#!/usr/bin/env bash

# Both jobs have passed the start gate. Their exit codes affect qualification,
# never each other's lifetime. Do not drop either PID before reaping it.
hp_wait_parallel_workers() {
  qualification_exit=0
  compression_exit=0
  while [[ -n "$qualification_pid" || -n "$compression_pid" ]]; do
    if [[ -n "$qualification_pid" ]] && ! kill -0 "$qualification_pid" 2>/dev/null; then
      wait "$qualification_pid" || qualification_exit=$?
      qualification_pid=""
      if (( qualification_exit != 0 )) && [[ -n "$compression_pid" ]] && kill -0 "$compression_pid" 2>/dev/null; then
        emit_operator_attention compression peer_failed
      fi
    fi
    if [[ -n "$compression_pid" ]] && ! kill -0 "$compression_pid" 2>/dev/null; then
      wait "$compression_pid" || compression_exit=$?
      compression_pid=""
      if (( compression_exit != 0 )) && [[ -n "$qualification_pid" ]] && kill -0 "$qualification_pid" 2>/dev/null; then
        emit_operator_attention submitted_decompression peer_failed
      fi
    fi
    if [[ -n "$qualification_pid" || -n "$compression_pid" ]]; then sleep 1; fi
  done
}
