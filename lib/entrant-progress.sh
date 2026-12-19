#!/usr/bin/env bash

# Advisory only. Never echo entrant log text or interpret it as shell/metadata.
# Return integer hundredths of a percent and the write epoch, if attributable
# to the progress record. Other stderr output may have updated the file later.
hp_entrant_sample() {
  local file=$1 before size written skip=0 result
  [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
  before=$(stat -c '%s %Y %y' -- "$file") || return 1
  read -r size written _ <<< "$before"
  (( size > 0 )) || return 1
  if (( size > 65536 )); then skip=$((size-65536)); fi
  result=$(
    { dd if="$file" iflag=skip_bytes,count_bytes skip="$skip" count="$((size-skip))" status=none &&
      printf '!\n'; } | LC_ALL=C awk -v skip="$skip" -v written="$written" '
      BEGIN {RS="\r\n|[\r\n]"}
      # The first fragment of a truncated tail is not a record. Appending !
      # makes an unterminated final fragment ineligible, even if it looks valid.
      {if (NR>1 && !(NR==2 && skip)) {
         terminal=0
         if (last ~ /^progress[ \t]+[0-9][0-9]?[0-9]?([.][0-9][0-9]?)?[ \t]*%$/) {
           sub(/^progress[ \t]+/,"",last)
           if (last+0<=100) {pct=int((last+0)*100+0.5); found=1; terminal=1}
         }
       }
       last=$0
      }
      END {if (!found) exit 1; printf "%d %s\n",pct,(last=="!" && terminal ? written : "unknown")}
    '
  ) || return 1
  [[ "$(stat -c '%s %Y %y' -- "$file")" == "$before" ]] || return 1
  printf '%s\n' "$result"
}

# Finish epoch and signed deadline margin in seconds. All inputs may come
# from copied evidence. Check syntax and bounds before Bash arithmetic.
hp_entrant_estimate() {
  local bp=$1 observed=$2 start=$3 deadline=$4 now=$5 n finish
  [[ "$bp" =~ ^[1-9][0-9]{0,4}$ ]] && (( bp <= 10000 )) || return 1
  for n in "$observed" "$start" "$deadline" "$now"; do
    [[ "$n" =~ ^[1-9][0-9]{0,10}$ ]] || return 1
  done
  (( start < observed && observed <= now && start < deadline )) || return 1
  finish=$((start + ((observed-start)*10000 + bp-1)/bp))
  printf '%s %s\n' "$finish" "$((deadline-finish))"
}
