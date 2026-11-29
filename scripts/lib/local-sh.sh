#!/bin/bash
# local-sh — stands in for `ssh <options> <host> <command>` when the caller already is that host: runs the last argument
# here. planned-restart.sh on the mini.
for last; do :; done
cd "$HOME" || exit 255 # where an ssh command starts
exec /bin/bash -c "$last"
