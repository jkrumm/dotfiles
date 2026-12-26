#!/bin/bash
# hc-core-resume.sh <session id> <config dir> <mcp names> [--model m] [--effort e]
#
# The command a conversation reports to the core (OSC 7577, hooks/hc-session-label.ts). The core runs it in place of a
# login shell after the terminal's holder died or the Mac rebooted. It runs the resume line in an interactive shell (the
# claude function is defined there) and leaves a login shell when Claude ends.
dir=$(cd "$(dirname "$0")" && pwd)
line=$(bun "$dir/hc-core-resume.ts" "$@") && [ -n "$line" ] && zsh -ic "$line"
exec zsh -l
