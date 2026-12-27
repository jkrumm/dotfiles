#!/usr/bin/env bash
# fresh-mini.test.sh — a new mini: backend cache, no factory release yet, and agents a first `make setup`
# installed under the default `op` backend. The setup goals that used to stop there or keep them exit 0.
#
# Hermetic: a copy of the checkout in a temp git repo (deploy-guard refuses -setup goals in a linked
# worktree), a scratch HOME, launchctl, hc, colima and brew stubbed. Never runs `make setup` itself.

set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/repo" "$T/home/.config/secrets" "$T/home/Library/LaunchAgents" "$T/home/.local/bin"
cp -R "$root/Makefile" "$root/config" "$root/scripts" "$root/hooks" "$root/launchd" "$T/repo/"
git init -q "$T/repo" || exit 2
echo cache >"$T/home/.config/secrets/backend"

for c in launchctl colima; do printf '#!/bin/sh\necho "%s $*" >>"$T/calls"\n' "$c" >"$T/bin/$c"; done
printf '#!/bin/sh\necho "hc $*" >>"$T/calls"\nexit 1\n' >"$T/bin/hc"
printf '#!/bin/sh\necho /opt/homebrew\n' >"$T/bin/brew"
chmod +x "$T/bin/"*
: >"$T/calls"
export T

agents="$T/home/Library/LaunchAgents"
labels="com.jkrumm.appearance-sync com.jkrumm.runner-mode com.jkrumm.basalt-lab-install"
for l in $labels; do : >"$agents/$l.plist"; done
ln -s "$T/repo/scripts/runner-mode.sh" "$T/home/.local/bin/runner-mode"

rc=0 n=0 out='' code=0
run() {
	out="$(env -u MAKEFLAGS -u MFLAGS -u MAKEOVERRIDES -u FACTORY_DIR HOME="$T/home" PATH="$T/bin:$PATH" \
		make -C "$T/repo" --no-print-directory "$1" 2>&1)"
	code=$?
}
ok() { n=$((n + 1)); if ! eval "$2"; then echo "  ✗ $1 (exit $code): $out"; rc=1; fi; }

run claude-accounts-setup
ok "claude-accounts-setup goes on without a release" '[ $code -eq 0 ] && [[ $out == *"claude-account link skipped"* ]]'
run claude-accounts-poll-setup
ok "the poller is skipped by name" '[ $code -eq 0 ] && [[ $out == *"claude-accounts-poll skipped"* ]]'
run _setup-appearance-sync
ok "appearance-sync is removed" '[ $code -eq 0 ] && [[ $out == *skipping* ]] && [ ! -e "$agents/com.jkrumm.appearance-sync.plist" ]'
run runner-mode-setup
ok "runner-mode is removed" '[ $code -eq 0 ] && [[ $out == *"runner-mode is MacBook-only"* ]] && [ ! -e "$agents/com.jkrumm.runner-mode.plist" ] && [ ! -L "$T/home/.local/bin/runner-mode" ]'
run basalt-lab-setup
ok "basalt-lab-install is removed" '[ $code -eq 0 ] && [[ $out == *"basalt-lab-install is MacBook-only"* ]] && [ ! -e "$agents/com.jkrumm.basalt-lab-install.plist" ]'
for l in $labels; do ok "$l is unloaded" "grep -q 'launchctl unload .*/$l.plist' \"\$T/calls\""; done

# Nothing installed: a later setup on the mini touches no agent and no VM.
: >"$T/calls"
for goal in _setup-appearance-sync runner-mode-setup basalt-lab-setup; do
	run "$goal"
	ok "$goal again is quiet" '[ $code -eq 0 ] && [ ! -s "$T/calls" ]'
done

[ $rc -eq 0 ] && echo "  ✓ fresh-mini: $n checks"
exit $rc
