#!/bin/bash
# Stand-in curl for kuma-push.test.sh: records argv and the -K config it is given.
for a in "$@"; do printf '%s\n' "$a" >> "$KP_ARGV"; done
while [ $# -gt 0 ]; do
  if [ "$1" = "-K" ]; then cat "$2" >> "$KP_CONFIG"; fi
  shift
done
