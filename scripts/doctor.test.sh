#!/bin/bash
# Hermetic suite for doctor.sh's grading: "clean" needs zero warnings, a warning is counted and named in the last line,
# info never counts, and only a failure turns the exit code. Runs single sections (DOCTOR_SECTIONS) against a stub brew.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/cfg/secrets"
printf 'x' > "$TMP/cfg/secrets/backend"   # no mini/MacBook-only sections

pass=0; fail=0
assert_eq() { if [ "$2" = "$3" ]; then echo "  ok  $1"; pass=$((pass + 1)); else echo "  FAIL $1 (expected [$2], got [$3])"; fail=$((fail + 1)); fi; }

# stub brew: `outdated --quiet` lists $OUTDATED packages, `list --pinned` prints $PINNED, plus $CASK_PINNED without --formula
cat > "$TMP/bin/brew" <<'STUB'
#!/bin/sh
case "$1" in
  outdated) i=0; while [ "$i" -lt "${OUTDATED:-0}" ]; do echo "pkg$i"; i=$((i + 1)); done ;;
  list) case "$2" in
      --pinned) for p in $PINNED; do echo "$p"; done
        [ "${3:-}" = --formula ] || for p in ${CASK_PINNED:-}; do echo "$p"; done ;;
      --formula) case " ${INSTALLED:-$PINNED} " in *" $4 "*) echo "$4 1.0" ;; *) exit 1 ;; esac ;;
    esac ;;
esac
STUB
chmod +x "$TMP/bin/brew"
HELD=$(sed -n 's/^HELD=(\(.*\))$/\1/p' "$HERE/brew-upgrade.sh")

# doctor <sections> [ENV=val…] -- [flags]: the human output, or with --json its last line
doctor() { local sections=$1; shift; env PATH="$TMP/bin:$PATH" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS="$sections" "$@" bash "$HERE/doctor.sh" --local; }
last() { printf '%s\n' "$1" | tail -n 1 | sed 's/^ *//'; }

# every pin held, a pile of outdated packages: info, never a warning
out=$(doctor brew PINNED="$HELD" OUTDATED=26); rc=$?
assert_eq "zero warnings: the last line says clean" "2 passed, 1 info — clean." "$(last "$out" | sed -E 's/^[0-9]+ passed/2 passed/')"
assert_eq "zero warnings: exit 0" 0 "$rc"

out=$(doctor brew PINNED="$HELD" CASK_PINNED=tinycast)
assert_eq "a pinned cask is no formula pin drift" "2 passed, 1 info — clean." "$(last "$out" | sed -E 's/^[0-9]+ passed/2 passed/')"

# one injected warning: a pin that is not on the HELD list
out=$(doctor brew PINNED="$HELD foo"); rc=$?
assert_eq "one warning: counted in the last line" "0 passed, 1 warnings, 1 info." "$(last "$out")"
assert_eq "one warning: never says clean" 0 "$(printf '%s\n' "$out" | grep -c 'clean\.')"
assert_eq "one warning: a warning does not fail the run" 0 "$rc"
assert_eq "one warning: --json carries the counts" '{"passed":0,"failed":0,"warnings":1,"info":1}' "$(last "$(env PATH="$TMP/bin:$PATH" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS=brew PINNED="$HELD foo" bash "$HERE/doctor.sh" --local --json)")"

# a held formula this machine does not have is not expected to be pinned (brew-upgrade.sh skips it)
out=$(doctor brew PINNED="caddy" INSTALLED="caddy")
assert_eq "an uninstalled held formula is not a warning" 0 "$(printf '%s\n' "$out" | grep -c 'expected')"

# a held formula whose pin is gone is the same warning
out=$(doctor brew PINNED="caddy" INSTALLED="$HELD")
assert_eq "a missing pin warns too" 1 "$(printf '%s\n' "$out" | grep -c 'expected .*HELD')"

# an unrecognised backend is a warning, named
assert_eq "an unrecognised backend warns" "0 passed, 1 warnings, 0 info." "$(last "$(doctor backend)")"

# a WARN row of claude-accounts-verify is a warning (0 FAIL is not clean), and a failure row still fails the run
mkdir -p "$TMP/dot/scripts/lib"
printf 'core_up() { return 1; }\n' > "$TMP/dot/scripts/lib/core-up.sh"
printf '#!/bin/bash\necho "PASS  auth/iu   fine"\necho "WARN  quota/me   sample is stale"\necho "---"\necho "0 FAIL, 1 WARN"\n' > "$TMP/dot/scripts/claude-accounts-verify.sh"
printf 'cache' > "$TMP/cfg/secrets/backend"
out=$(doctor claude_accounts DOTFILES_DIR="$TMP/dot" HC_TERMINAL_ID=x); rc=$?
assert_eq "a verify WARN row is counted" "0 passed, 1 warnings, 0 info." "$(last "$out")"
assert_eq "a verify WARN row is named" 1 "$(printf '%s\n' "$out" | grep -c 'claude accounts .*sample is stale')"
printf '#!/bin/bash\necho "FAIL  auth/iu   broken"\necho "---"\necho "1 FAIL, 0 WARN"\nexit 1\n' > "$TMP/dot/scripts/claude-accounts-verify.sh"
out=$(doctor claude_accounts DOTFILES_DIR="$TMP/dot" HC_TERMINAL_ID=x); rc=$?
assert_eq "a failure row fails the run" 1 "$rc"


# claude-account version: both machines on the package and equal is a pass; a different MacBook, a mini off the package or a missing gate verb is a warning; an unreachable MacBook is info
printf 'cache' > "$TMP/cfg/secrets/backend"
printf '#!/bin/sh\necho "$CA_MINI"\n' > "$TMP/bin/claude-account"; chmod +x "$TMP/bin/claude-account"
printf '#!/bin/sh\ncase "$*" in *account-version*) [ -n "$SSH_RC" ] && exit "$SSH_RC"; echo "$SSH_OUT" ;; esac\n' > "$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
V='@software-factory/accounts 0.1.0 (4fb2c85f68b3)'
out=$(doctor claude_account_version CA_MINI="$V" SSH_OUT="$V")
assert_eq "account version: equal is a pass" "1 passed, 0 info — clean." "$(last "$out")"
out=$(doctor claude_account_version CA_MINI="$V" SSH_OUT='@software-factory/accounts 0.1.0 (aaaaaaaaaaaa)')
assert_eq "account version: a different MacBook warns" "0 passed, 1 warnings, 0 info." "$(last "$out")"
assert_eq "account version: the warning names the fix" 1 "$(printf '%s\n' "$out" | grep -c 'ssh iumac claude-account-sync')"
out=$(doctor claude_account_version CA_MINI="unknown verb '--version'" SSH_OUT="$V")
assert_eq "account version: a mini off the package warns" 1 "$(printf '%s\n' "$out" | grep -c 'make claude-account-link')"
out=$(doctor claude_account_version CA_MINI="$V" SSH_RC=126)
assert_eq "account version: a gate without the verb warns" 1 "$(printf '%s\n' "$out" | grep -c 'ssh iumac dotfiles-sync')"
out=$(doctor claude_account_version CA_MINI="$V" SSH_RC=255); rc=$?
assert_eq "account version: an unreachable MacBook is info, not a failure" "0 passed, 1 info — clean." "$(last "$out")"
assert_eq "account version: unreachable does not fail the run" 0 "$rc"

# claude-account snapshot: the script's command text against the package's PEER_SCRIPT (a stub package)
printf 'cache' > "$TMP/cfg/secrets/backend"
stub_pkg() { # <PEER_SCRIPT tail>
  printf 'export const HOME_BIN = "$HOME/.local/bin/claude-account"\nexport const PEER_SCRIPT = HOME_BIN + " usage --json"%s\n' "$1" > "$TMP/pkg.ts"
}
mkdir -p "$TMP/snap/scripts"
mkdir -p "$TMP/snap/scripts/lib"; cp "$HERE/lib/bun-bin.sh" "$TMP/snap/scripts/lib/"
printf '#!/bin/bash\n"$HOME/.local/bin/claude-account" usage --json\n' > "$TMP/snap/scripts/claude-account-snapshot.sh"
stub_pkg ''
out=$(doctor claude_account_snapshot DOTFILES_DIR="$TMP/snap" CLAUDE_ACCOUNTS_PKG="$TMP/pkg.ts")
assert_eq "account snapshot: equal text is a pass" "1 passed, 0 info — clean." "$(last "$out")"
stub_pkg ' + "; true"'
out=$(doctor claude_account_snapshot DOTFILES_DIR="$TMP/snap" CLAUDE_ACCOUNTS_PKG="$TMP/pkg.ts")
assert_eq "account snapshot: drift warns" "0 passed, 1 warnings, 0 info." "$(last "$out")"
printf 'throw new Error("broken")\n' > "$TMP/pkg.ts"
out=$(doctor claude_account_snapshot DOTFILES_DIR="$TMP/snap" CLAUDE_ACCOUNTS_PKG="$TMP/pkg.ts")
assert_eq "account snapshot: an unreadable package is not called drift" 1 "$(printf '%s\n' "$out" | grep -c 'could not read PEER_SCRIPT')"
out=$(doctor claude_account_snapshot DOTFILES_DIR="$TMP/snap" CLAUDE_ACCOUNTS_PKG="$TMP/none.ts")
assert_eq "account snapshot: no package is info" "0 passed, 1 info — clean." "$(last "$out")"
assert_eq "account snapshot: the script exports a PATH for \`#!/usr/bin/env bun\`" 1 "$(grep -c '^export PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH"$' "$HERE/claude-account-snapshot.sh")"

# bun: the system Bun against .bun-version
mkdir -p "$TMP/bun/scripts/lib" "$TMP/bun/bin"; cp "$HERE/lib/bun-bin.sh" "$TMP/bun/scripts/lib/"
printf '#!/bin/sh\necho 1.4.5\n' > "$TMP/bun/bin/bun"; chmod +x "$TMP/bun/bin/bun"
printf '1.4.5\n' > "$TMP/bun/.bun-version"
out=$(doctor bun DOTFILES_DIR="$TMP/bun" BUN_BIN_BREW_DIR="$TMP/bun/bin"); rc=$?
assert_eq "bun: the pinned version is a pass" "1 passed, 0 info — clean." "$(last "$out")"
assert_eq "bun: a pass exits 0" 0 "$rc"
printf '1.5.0\n' > "$TMP/bun/.bun-version"
out=$(doctor bun DOTFILES_DIR="$TMP/bun" BUN_BIN_BREW_DIR="$TMP/bun/bin"); rc=$?
assert_eq "bun: a differing version fails" 1 "$rc"
assert_eq "bun: the failure names both versions" 1 "$(printf '%s\n' "$out" | grep -c 'is 1.4.5, .bun-version pins 1.5.0')"
rm "$TMP/bun/.bun-version"
out=$(doctor bun DOTFILES_DIR="$TMP/bun" BUN_BIN_BREW_DIR="$TMP/bun/bin"); rc=$?
assert_eq "bun: no pin file fails" 1 "$rc"

# sudoers list: a matching host is a pass; a differing one is a warning that names the missing line and the fix
mkdir -p "$TMP/su/scripts"
printf 'cache' > "$TMP/cfg/secrets/backend"
printf '#!/bin/bash\necho "  ✓ listed: /usr/bin/true x"\n' > "$TMP/su/scripts/sudoers.sh"
out=$(doctor sudoers DOTFILES_DIR="$TMP/su")
assert_eq "sudoers: a matching host is a pass" "1 passed, 0 info — clean." "$(last "$out")"
printf '#!/bin/bash\necho "  ✗ missing: /usr/bin/true x"\nexit 1\n' > "$TMP/su/scripts/sudoers.sh"
out=$(doctor sudoers DOTFILES_DIR="$TMP/su"); rc=$?
assert_eq "sudoers: a missing line warns" "0 passed, 1 warnings, 0 info." "$(last "$out")"
assert_eq "sudoers: the missing line is named" 1 "$(printf '%s\n' "$out" | grep -c 'missing: /usr/bin/true x')"
assert_eq "sudoers: a warning does not fail the run" 0 "$rc"

# agent notes: the command on PATH and the path to the other machine; an unreachable MacBook is a warning, never a failure
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/agent-note"; chmod +x "$TMP/bin/agent-note"
printf '#!/bin/sh\ncase "$*" in *term-ls*) [ -n "$SSH_RC" ] && exit "$SSH_RC"; echo "$SSH_OUT" ;; esac\n' > "$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
printf 'cache' > "$TMP/cfg/secrets/backend"
out=$(doctor agent_notes SSH_OUT='[{"id":"t7"}]'); rc=$?
assert_eq "agent notes: term-ls answers" "2 passed, 0 info — clean." "$(last "$out")"
out=$(doctor agent_notes SSH_RC=255 TAILSCALE_BIN=/usr/bin/true)
assert_eq "agent notes: on the tailnet with ssh dead names the :2222 door" 1 "$(printf '%s\n' "$out" | grep -c 'make tailnet-sshd-status')"
out=$(doctor agent_notes SSH_RC=255 TAILSCALE_BIN=/usr/bin/false); rc=$?
assert_eq "agent notes: MacBook unreachable is a warning" "1 passed, 1 warnings, 0 info." "$(last "$out")"
assert_eq "agent notes: …and does not fail the run" 0 "$rc"
out=$(doctor agent_notes SSH_RC=126)
assert_eq "agent notes: a gate without term-ls is a warning that names the fix" 1 "$(printf '%s\n' "$out" | grep -c 'ssh iumac dotfiles-sync')"
out=$(doctor agent_notes SSH_OUT='oops')
assert_eq "agent notes: a non-list answer warns" "1 passed, 1 warnings, 0 info." "$(last "$out")"
rm -f "$TMP/bin/agent-note"
out=$(env PATH="/usr/bin:/bin" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS=agent_notes bash "$HERE/doctor.sh" --local); rc=$?
assert_eq "agent notes: a missing command fails the run" 1 "$rc"

# registry: a budget WARN must not cut the summary that names an unread probe
mkdir -p "$TMP/reg/scripts/lib"
printf '#!/bin/bash\necho "%s"\n' "$TMP/bin" > "$TMP/reg/scripts/lib/bun-bin.sh"
cat > "$TMP/bin/bun" <<'STUB'
#!/bin/sh
[ "$2" = check ] || exit 0
echo "WARN over budget: pg 2 MiB of 1"
echo "registry: 1 finding(s) over 3 services, probes failed: docker (what depends on them is not graded) (make mini-ps)"
exit 2
STUB
chmod +x "$TMP/bin/bun"
printf 'cache' > "$TMP/cfg/secrets/backend"
out=$(doctor registry DOTFILES_DIR="$TMP/reg")
assert_eq "registry: the budget warning and the unread probe both warn" "0 passed, 2 warnings, 0 info." "$(last "$out")"
assert_eq "registry: the unread probe is named" 1 "$(printf '%s\n' "$out" | grep -c '⚠.*probes failed: docker\|registry .*probes failed: docker')"
# registry: an unloaded core service of another repo fails make doctor, warns make verify; this repo's own fails both
not_loaded() {
  printf '#!/bin/sh\n[ "$2" = check ] || exit 0\necho "FAIL service not loaded [%s]: svc (l is installed)"\necho "registry: 1 finding(s) over 3 services (make mini-ps)"\nexit 1\n' "$1" > "$TMP/bin/bun"
  chmod +x "$TMP/bin/bun"
}
verify_registry() { env PATH="$TMP/bin:$PATH" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS=registry DOTFILES_DIR="$TMP/reg" bash "$HERE/doctor.sh" --local --verify 2>&1; }
not_loaded vps
out=$(verify_registry); rc=$?
assert_eq "registry: --verify passes another repo's unloaded service" 0 "$rc"
assert_eq "registry: --verify counts it as a warning" "0 passed, 1 warnings, 0 info." "$(last "$out")"
out=$(doctor registry DOTFILES_DIR="$TMP/reg"); rc=$?
assert_eq "registry: doctor fails it" 1 "$rc"
not_loaded dotfiles
out=$(verify_registry); rc=$?
assert_eq "registry: --verify fails this repo's unloaded service" 1 "$rc"
rm -f "$TMP/bin/bun"

# launchagents: a broken agent whose plist points into this checkout fails make verify, another repo's only warns
command -v git >/dev/null || { echo "git missing"; exit 1; }
own=$(cd "$TMP" && pwd -P)/own; agents="$TMP/agents"; mkdir -p "$own" "$agents" "$TMP/elsewhere"
git init -q "$own"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/launchctl"; chmod +x "$TMP/bin/launchctl"
agent() { # <label> <program>
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>%s</string><key>Program</key><string>%s</string></dict></plist>\n' "$1" "$2" > "$agents/com.jkrumm.$1.plist"
}
verify_agents() { env PATH="$TMP/bin:$PATH" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS=launchagents DOTFILES_DIR="$own" LAUNCHAGENTS_DIR="$agents" bash "$HERE/doctor.sh" --local --verify 2>&1; }
printf 'x' > "$TMP/cfg/secrets/backend"
agent outside "$TMP/elsewhere/gone.sh"
out=$(verify_agents); rc=$?
assert_eq "launchagents: --verify passes another repo's broken agent" 0 "$rc"
assert_eq "launchagents: --verify counts it as a warning" "0 passed, 1 warnings, 0 info." "$(last "$out")"
agent inside "$own/gone.sh"
out=$(verify_agents); rc=$?
assert_eq "launchagents: --verify fails this checkout's broken agent" 1 "$rc"
assert_eq "launchagents: one failure and one warning" "0 passed, 1 FAILED, 1 warnings, 0 info." "$(last "$out")"

# launchagents: exit 78 fails only while the job has no pid; with one it is an earlier start's and only information
rm -f "$agents"/com.jkrumm.*.plist
printf '#!/bin/sh\n' > "$own/ok.sh"; chmod +x "$own/ok.sh"
agent inside "$own/ok.sh"
printf '#!/bin/sh\nprintf "\\tstate = running\\n\\truns = 2\\n\\tpid = 4242\\n\\tlast exit code = 78: EX_CONFIG\\n"\n' > "$TMP/bin/launchctl"
out=$(verify_agents); rc=$?
assert_eq "launchagents: exit 78 with a running pid passes" 0 "$rc"
assert_eq "launchagents: exit 78 with a running pid is information" "0 passed, 1 info — clean." "$(last "$out")"
assert_eq "launchagents: the earlier exit is still said" 1 "$(printf '%s\n' "$out" | grep -c 'running (pid 4242); an earlier start exited 78')"
printf '#!/bin/sh\nprintf "\\tstate = spawn scheduled\\n\\truns = 2\\n\\tlast exit code = 78: EX_CONFIG\\n"\n' > "$TMP/bin/launchctl"
out=$(verify_agents); rc=$?
assert_eq "launchagents: exit 78 without a pid fails" 1 "$rc"
rm -f "$TMP/bin/launchctl"

# worktrees: the scan is make doctor's, never make verify's
mkdir -p "$TMP/wta/scripts"
printf '#!/bin/bash\ntouch "%s"\necho "worktrees: none reclaimable"\n' "$TMP/wta/ran" > "$TMP/wta/scripts/worktree-audit.sh"
env PATH="$TMP/bin:$PATH" XDG_CONFIG_HOME="$TMP/cfg" DOCTOR_SECTIONS=worktrees DOTFILES_DIR="$TMP/wta" bash "$HERE/doctor.sh" --local --verify >/dev/null
assert_eq "--verify never starts worktree-audit.sh" no "$([ -e "$TMP/wta/ran" ] && echo yes || echo no)"
doctor worktrees DOTFILES_DIR="$TMP/wta" >/dev/null
assert_eq "a plain run starts it" yes "$([ -e "$TMP/wta/ran" ] && echo yes || echo no)"

# host-agent: what was thrown away in the last 24 h (the rotated log too) against a failure that is retried
mkdir -p "$TMP/ha/Library/Logs" "$TMP/ha/agents"
: > "$TMP/ha/agents/com.jkrumm.host-agent.plist"
printf '#!/bin/sh\necho "state = running"\n' > "$TMP/bin/launchctl"
printf '#!/bin/sh\ncase "$*" in *4417*) printf 200 ;; esac\n' > "$TMP/bin/curl"
chmod +x "$TMP/bin/launchctl" "$TMP/bin/curl"
errlog="$TMP/ha/Library/Logs/host-agent.err"
ago() { # <seconds>: a collector timestamp that long ago
  local t=$(( $(date +%s) - $1 ))
  date -r "$t" '+%Y-%m-%dT%H:%M:%S.000%z' 2>/dev/null || date -d "@$t" '+%Y-%m-%dT%H:%M:%S.000%z'
}
line() { # <seconds ago> <message> <error> [dropped_items]
  printf '%s\terror\tinternal/x.go:1\t%s\t{"error": "%s"%s}\n' "$(ago "$1")" "$2" "$3" "${4:+, \"dropped_items\": $4}"
}
gone='responded with HTTP Status Code 404'
host_agent() { doctor host_agent HOME="$TMP/ha" LAUNCHAGENTS_DIR="$TMP/ha/agents"; }
row() { printf '%s\n' "$1" | grep "$2 "; }

line 72000 'Exporting failed. Dropping data.' "$gone" 11 > "$errlog"
first=$(cut -c1-16 "$errlog") # read back: a second clock read can land in the next minute
out=$(host_agent)
assert_eq "host-agent: a drop 20 h ago warns with the count, status and first time" 1 \
  "$(row "$out" 'host-agent drops' | grep -c "11 items in 1 batches .*HTTP status 404), first $first")"

mv "$errlog" "$errlog.1"
line 3600 'Exporting failed. Dropping data.' 'responded with HTTP Status Code 400' 5 > "$errlog"
out=$(host_agent)
assert_eq "host-agent: the rotated log counts too" 1 "$(row "$out" 'host-agent drops' | grep -c '16 items in 2 batches .*HTTP status 404, 400)')"
rm "$errlog.1"

line 108000 'Exporting failed. Dropping data.' "$gone" 11 > "$errlog"
out=$(host_agent)
assert_eq "host-agent: a drop 30 h ago is not counted" 1 "$(row "$out" 'host-agent drops' | grep -c 'nothing thrown away')"

line 120 'Exporting failed. Will retry the request after interval.' 'responded with HTTP Status Code 502' > "$errlog"
out=$(host_agent)
assert_eq "host-agent: a retried failure is no drop" 1 "$(row "$out" 'host-agent drops' | grep -c 'nothing thrown away')"
assert_eq "host-agent: a retried failure still going on warns" 1 "$(row "$out" 'host-agent export' | grep -c 'failing within the last 10 min')"

line 120 'Exporting failed. Dropping data.' 'interrupted due to shutdown: failed to make an HTTP request' 136 > "$errlog"
out=$(host_agent)
assert_eq "host-agent: a shutdown keeps the batch, no drop" 1 "$(row "$out" 'host-agent drops' | grep -c 'nothing thrown away')"
assert_eq "host-agent: a shutdown is no failure still going on" 1 "$(row "$out" 'host-agent export' | grep -c 'no retried export failure')"
rm -f "$TMP/bin/launchctl" "$TMP/bin/curl"

echo
if [ "$fail" -ne 0 ]; then echo "$fail failed, $pass passed"; exit 1; fi
echo "all $pass passed"
