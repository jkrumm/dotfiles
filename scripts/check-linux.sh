#!/bin/bash
# The Linux-safe suites of `make check` (LINUX_SUITES in the Makefile) as one factory step, "dotfiles linux" (project.yaml
# steps.linux). The suites whose recorded inputs changed since their last green run are selected the way check-run.sh
# selects the others (scripts/check-select.py); the step runs those, on a step host when one takes it, else on the mini.
# A green step stamps its suites here: the step's tree has no record, only the checkout does.
#
# usage: check-linux.sh <make> "<linux suites>"   CHECK_ALL=1 runs every one; CHECK_ALWAYS names the ones that always run.
set -u

MAKE_BIN="$1"
read -r -a suites <<<"$2"
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
store="$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)/check-record"
keep="${CHECK_KEEP_GOING:-}"

lines=""
if [ -z "${CHECK_ALL:-}" ] && [ -d "$store" ] && out=$(python3 -I "$here/check-select.py" select --root "$root" --store "$store" --force "${CHECK_ALWAYS:-}" "${suites[@]}"); then
  lines="$out"
else
  [ -n "${CHECK_ALL:-}" ] || [ -d "$store" ] || echo "  · no check record yet: every Linux suite runs" >&2
  lines=$(for t in "${suites[@]}"; do echo "run $t -"; done)
fi

run=$(awk '$1 == "run" { printf "%s ", $2 }' <<<"$lines")
run="${run% }"
if [ -z "$run" ]; then
  echo "  · dotfiles linux: no Linux suite's inputs changed since a green run (ALL=1 runs every one)"
  exit 0
fi
echo "  · dotfiles linux: $run"

# Inside a factory slot only `--off-mini` may queue the step: a second slot on the mini could wait on the one held.
# It refuses while FACTORY_SLOT_ACTIVE is set, and exits 75 when no host judged the step, which then runs in the held slot.
run_step() {
  local rc
  local step=("$MAKE_BIN" check-linux-step LINUX_RUN="$run" CHECK_KEEP_GOING="$keep")
  if ! command -v factory >/dev/null 2>&1; then
    "${step[@]}"
  elif [ "${FACTORY_SLOT_ACTIVE:-}" != 1 ]; then
    factory slot run --name "dotfiles linux" -- "${step[@]}"
  else
    env -u FACTORY_SLOT_ACTIVE factory slot run --off-mini --name "dotfiles linux" -- "${step[@]}"
    rc=$?
    [ "$rc" -eq 75 ] || return "$rc"
    "${step[@]}"
  fi
}
mark() { # a green step stamps its suites; a red one takes their stamps away, as check-run.sh stamp() does
  local verb t digest
  while read -r verb t digest; do
    [ "$verb" = run ] && [ "$digest" != - ] || continue
    if [ "$1" = 0 ]; then
      mkdir -p "$store/green/$t" && : >"$store/green/$t/$digest"
    else
      rm -f "$store/green/$t/$digest"
    fi
  done <<<"$lines"
}

if run_step; then
  mark 0
  echo "  ✓ dotfiles linux: $run"
  exit 0
else
  rc=$?
  mark 1
  exit "$rc"
fi
