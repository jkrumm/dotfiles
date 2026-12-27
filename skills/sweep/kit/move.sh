#!/bin/zsh
# move.sh <name> <account> <cwd> <out>: start @TAG@-<name> fresh on another account from its resume.md. A cross-account --resume stops at Claude Code's
# "This session belongs to another account" dialog, which nobody answers for the owner.
set -u
n=@TAG@-$1 acc=$2 cwd=$3 out=$4
st=$(hc get $n 2>/dev/null | jq -r '.status.state // empty'); [ "$st" = working ] && { echo "$n is working: wait"; exit 2; }
bash @DIR@/load-wait.sh || exit
hc kill $n >/dev/null 2>&1; sleep 2; hc rm $n >/dev/null 2>&1
hc run --bg --json --name $n --cwd $cwd --no-parent --keep ${=SWEEP_LABELS:-} -- zsh -ic "export USAGE_PURPOSE=research; c --account $acc --effort medium 'Read @DIR@/sessions/$1.md, @DIR@/orders.md (the end first) and @DIR@/out/$out/resume.md. You take this part over from a session that stopped at a usage limit: go on from its next step. A workflow of the old session cannot be resumed by runId; read the result files it left on disk and run only what is missing.'"
