#!/bin/bash
# Prints what the other machine reads for `claude-account health`: usage and
# expiry, separated by `@@` lines. Runs on the peer behind the iumac-gate verbs
# account-snapshot / account-snapshot-core.
# Must stay in sync with PEER_SCRIPT of the accounts package
# (`make doctor`, "account snapshot", compares them with the live release).
# PATH: the old inline hc-exec script exported it first; `claude-account` is
# `#!/usr/bin/env bun`, and a forced-command ssh session has a minimal PATH.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:$HOME/.bun/bin:$PATH"
"$HOME/.local/bin/claude-account" usage --json; echo '@@'; "$HOME/.local/bin/claude-account" expiry --json; echo '@@'
