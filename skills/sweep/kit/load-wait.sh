#!/bin/bash
# load-wait.sh: run before every worker start. Exit 0 when the mini's one-minute load is under the factory's ceiling. It waits while it is not and
# exits 75 after LOAD_WAIT_SECS: start nothing, run it again. All callers share one reading, so the factory server is asked at most about every 30 s.
dir=${LOAD_WAIT_DIR:-@DIR@}
cache=$dir/.load try=$dir/.load.try end=$((SECONDS + ${LOAD_WAIT_SECS:-540}))
age() { echo $(($(date +%s) - $(stat -f %m "$1" 2>/dev/null || echo 0))); }
while :; do
  if [ "$(age "$try")" -ge 30 ]; then
    touch "$try"
    factory capacity get --format json | jq -er '.host | "\(.load) \(.loadCeiling)"' >"$cache.$$" && mv "$cache.$$" "$cache"
    rm -f "$cache.$$"
  fi
  # a reading older than 90 s is no reading: unreadable load holds the start, like a high one
  if [ "$(age "$cache")" -lt 90 ] && read -r load ceiling <"$cache"; then
    awk -v l="$load" -v c="$ceiling" 'BEGIN { exit !(l < c) }' && exit 0
    state="load $load, ceiling $ceiling"
  else
    state="load unreadable (factory capacity get)"
  fi
  [ "$SECONDS" -ge "$end" ] && { echo "$state: start nothing, run load-wait.sh again" >&2; exit 75; }
  sleep $((${LOAD_WAIT_STEP:-20} + RANDOM % 10))
done
