#!/usr/bin/env bash

# Package the separately validated entry handoff, omitting unused artifacts
# and archives that the VM will download itself. Names come from the strict manifest
# parser; source packages and manifest data are otherwise transferred unchanged.
hp_gcloud_entry_transport_make() {
  local entry="$1" output="$2" archive_transport="$3" scope="$4" format="$5"
  local archive="$6" decompressor="$7" name
  local -a options=(--no-wildcards)
  name="$(basename -- "$entry")"
  if [[ "$archive_transport" != local-entry ]]; then
    options+=(--exclude="$name/$archive")
  fi
  if [[ "$format" == separate-decompressor && ( "$scope" == compression_only || "$scope" == compression_first ) ]]; then
    options+=(--exclude="$name/$decompressor")
  fi
  tar -C "$(dirname -- "$entry")" -czf "$output" "${options[@]}" -- "$name"
}

# Retry idempotent uploads because a newly booted Compute Engine SSH service
# can transiently reset a second connection during key exchange. A retry may
# overwrite a partial remote file; the caller must verify its digest afterward.
hp_gcloud_scp_with_retry() {
  if (( $# != 5 )); then
    echo "error: hp_gcloud_scp_with_retry requires INSTANCE PROJECT ZONE SOURCE DESTINATION" >&2
    return 2
  fi

  local instance="$1" project="$2" zone="$3" source_path="$4" remote_path="$5"
  local attempt status
  local -r maximum_attempts=5

  for ((attempt = 1; attempt <= maximum_attempts; attempt++)); do
    if gcloud compute scp \
        --project="$project" --zone="$zone" --quiet \
        "$source_path" "$instance:$remote_path"; then
      return 0
    else
      status=$?
    fi

    if (( attempt == maximum_attempts )); then
      echo "error: cloud upload failed after $maximum_attempts attempts" >&2
      return "$status"
    fi
    echo "Cloud upload attempt $attempt/$maximum_attempts failed; retrying after $((attempt * 5)) seconds..." >&2
    sleep "$((attempt * 5))"
  done
}

# Retry remote commands only when the caller has made the command idempotent.
# An SSH reset does not prove that the remote command failed to execute, so a
# retry must be safe after either partial or complete prior execution.
hp_gcloud_ssh_with_retry() {
  if (( $# != 5 )); then
    echo "error: hp_gcloud_ssh_with_retry requires INSTANCE PROJECT ZONE COMMAND DESCRIPTION" >&2
    return 2
  fi

  local instance="$1" project="$2" zone="$3" command="$4" description="$5"
  local attempt status
  local -r maximum_attempts=5

  for ((attempt = 1; attempt <= maximum_attempts; attempt++)); do
    if gcloud compute ssh "$instance" \
        --project="$project" --zone="$zone" --quiet --command="$command"; then
      return 0
    else
      status=$?
    fi

    if (( attempt == maximum_attempts )); then
      echo "error: $description failed after $maximum_attempts SSH attempts" >&2
      return "$status"
    fi
    echo "$description SSH attempt $attempt/$maximum_attempts failed; retrying after $((attempt * 5)) seconds..." >&2
    sleep "$((attempt * 5))"
  done
}
