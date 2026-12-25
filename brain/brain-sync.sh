#!/usr/bin/env bash
# Continuous sync of the brain vault through GitHub — every 5 minutes under
# launchd (com.jkrumm.brain-sync) on BOTH the mini and the MacBook.
#
# GitHub is the hub and this script is the ONLY thing that pushes to it. The
# obsidian-git plugin is deliberately not installed: a plugin auto-committing on
# its own timer alongside a LaunchAgent doing the same is two committers racing
# for .git/index.lock, which is obsidian-git's single most-reported failure. One
# mechanism, one lock, one place to look when it breaks.
#
# Two roles, auto-detected from the secrets-backend marker (`cache` = the mini,
# `op` = the MacBook) — the same signal remote-dev.sh routes off, so there is
# exactly one definition of "which machine am I" across this setup:
#
#   source (mini)     pull --rebase --autostash, then push if the branch is
#                     ahead. It NEVER commits. Committing on the mini stays
#                     deliberate: Claude Code sessions commit their own work and
#                     the nightly brain-backup.sh (03:30) sweeps whatever they
#                     left dirty. The pull is what makes MacBook edits show up;
#                     the conditional push rescues a session that committed and
#                     never pushed.
#   mirror (MacBook)  pull, commit any dirty tree, push. Nothing else on this
#                     machine tends the vault, so if this does not commit,
#                     nothing does.
#
# Conflicts are never auto-resolved — the rebase is aborted and a human picks
# the side. Full access model: ~/SourceRoot/brain/docs/brain-access.md.
set -euo pipefail

# launchd hands agents a minimal PATH — make sure git/security/curl resolve
# either way. The same export brain-backup.sh needs, for the same reason.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

# A credential prompt under launchd is a hang, not a question: there is no
# terminal to answer it and the job would sit there holding the lock until the
# next reboot. Fail fast instead.
export GIT_TERMINAL_PROMPT=0

# GIT_TERMINAL_PROMPT only covers HTTPS credential prompts, and this vault's
# remote is SSH — so a stalled handshake or a black-holed route hangs git
# forever. launchd does not kill StartInterval jobs, so that one process would
# hold the lock and every later tick would quietly skip with no heartbeat at
# all: dead sync, no red light, until the missed-beat alert. BatchMode kills the
# passphrase prompt, ConnectTimeout kills the black hole.
CALLER_SSH_COMMAND="${GIT_SSH_COMMAND:-}"
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10}"

# This MacBook has NO key files in ~/.ssh — GitHub auth goes through the
# 1Password SSH agent. launchd hands agents the *system* ssh-agent socket
# (/var/run/com.apple.launchd.*/Listeners), which holds none of those keys, so
# every tick died with "Please make sure you have the correct access rights"
# until this was added. Point at 1Password's socket when it exists; machines
# that use an ordinary key (the mini) have no such socket and keep whatever
# launchd gave them.
OP_AGENT_SOCK="$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
if [ -S "$OP_AGENT_SOCK" ]; then
  export SSH_AUTH_SOCK="$OP_AGENT_SOCK"
fi

# The 1Password agent refuses while 1Password is locked, so about one MacBook
# tick in ten failed with "access rights" (measured 2026-11-07: 20 of 184 in two
# days) and the vault lagged behind. A dedicated deploy key for this one repo
# (write, created 2026-11-07, title "brain-sync-macbook") needs no agent. When
# the file exists it wins; IdentityAgent none keeps ssh from asking 1Password.
BRAIN_SYNC_KEY="$HOME/.ssh/id_ed25519_brain_sync"
if [ -z "$CALLER_SSH_COMMAND" ] && [ -f "$BRAIN_SYNC_KEY" ]; then
  export GIT_SSH_COMMAND="ssh -i $BRAIN_SYNC_KEY -o IdentityAgent=none -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10"
fi

# Belt to that braces: bound the network calls themselves. `timeout` is
# coreutils, not macOS base (Homebrew installs it as `gtimeout`), so degrade to
# running them bare when neither exists — loudly, see warn below.
NET=()
_to=$(command -v timeout || command -v gtimeout || true)
[ -n "$_to" ] && NET=("$_to" 120)

# Resolved BEFORE the cd into the vault, because $BASH_SOURCE is relative when
# the script is invoked by a relative path and dirname would then point at the
# vault instead of at dotfiles/brain.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# One line every 5 minutes into an append-only log is unreadable without a
# timestamp — unlike the nightly backup, "which run was this?" is a real question here.
log()  { printf '%s brain-sync: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }
warn() { log "$*" >&2; }
[ "${#NET[@]}" -gt 0 ] || warn "neither timeout nor gtimeout found — network calls run unbounded"

# --- arguments ---------------------------------------------------------------

ROLE=""
for arg in "$@"; do
  case "$arg" in
    --role=source|--role=mirror) ROLE="${arg#--role=}" ;;
    *) warn "unknown argument '$arg' (expected --role=source|--role=mirror)"; exit 2 ;;
  esac
done

# --- vault guards ------------------------------------------------------------
#
# Quiet exit 0, not an error: `make setup` may run on a machine that has no
# vault, and a LaunchAgent that reports failure every 5 minutes on such a
# machine trains you to ignore the log.

VAULT="${BRAIN_VAULT:-$HOME/SourceRoot/brain}"
cd "$VAULT" 2>/dev/null || { log "vault not found at $VAULT — skipping"; exit 0; }

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || { log "$VAULT is not a git work tree — skipping"; exit 0; }

GIT_DIR="$(git rev-parse --git-dir)"

# --- heartbeat ---------------------------------------------------------------
#
# Third caller of the shared lib — exactly what it was extracted for. Unlike the
# health-check scripts a missing push URL is NOT an error here: sync must work on
# a machine that never got a Kuma monitor. The URL file is the established
# mini-local convention (chmod 600, outside the secrets cache: a monitor must not
# depend on the thing it monitors).
# shellcheck source-path=SCRIPTDIR source=../scripts/lib/kuma-push.sh
source "$SCRIPT_DIR/../scripts/lib/kuma-push.sh"

PUSH_URL_FILE="${BRAIN_SYNC_PUSH_URL_FILE:-$HOME/.config/uptime-kuma/brain-sync-push-url}"
push_url=""
if [ -n "${BRAIN_SYNC_PUSH_URL:-}" ] || [ -f "$PUSH_URL_FILE" ]; then
  push_url="$(kuma_resolve_push_url "${BRAIN_SYNC_PUSH_URL:-}" "$PUSH_URL_FILE")" || push_url=""
fi

# Non-fatal on purpose: a heartbeat that cannot be delivered must not take the
# sync down with it. Kuma's own missed-heartbeat alert covers the silence.
beat() { [ -n "$push_url" ] && kuma_push "$push_url" "$1" "$2" >/dev/null 2>&1 || true; }

# Set by fail() and by the final success beat, and read by the EXIT trap so a
# specific message is never clobbered by the trap's generic one.
beat_sent=""

fail() { warn "$*"; beat down "$*"; beat_sent="yes"; exit 1; }

# --- transient tolerance ------------------------------------------------------
#
# A failure that a later tick fixes on its own must not page. Two classes of
# failure land here and only one is worth a human:
#
#   TRANSIENT  network down, GitHub 503, a torn fetch that leaves the remote
#              ref half-written ("Kann Rebase nicht auf mehrere Branches
#              ausfuehren"). Every one of these clears itself on the next 5-min
#              tick. Between 2026-09-06 14:07 and 2026-09-07 07:01 exactly one
#              such condition produced TWELVE Slack DOWN alerts, because a push
#              monitor at maxretries=0 turns every alternating fail/succeed tick
#              into a fresh DOWN edge.
#   HANDS      a rebase or autostash CONFLICT. Nothing clears that but a human,
#              so it keeps `fail` and pages on the first occurrence.
#
# Same shape as scripts/devhost-health-check.sh's DEVHOST_TRANSIENT_FAILS: a
# streak counter, not a timer, so it costs one small file and no clock skew.
# The script still EXITS non-zero on the first failure — this only withholds the
# Kuma DOWN beat. If the condition is real the streak reaches the threshold two
# ticks later (~10 min), and if it never does, Kuma's own missed-heartbeat still
# covers "the sync stopped running at all".
STREAK_FILE="${BRAIN_SYNC_STREAK_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/brain-sync/fail-streak}"
TRANSIENT_FAILS="${BRAIN_SYNC_TRANSIENT_FAILS:-3}"

reset_streak() { rm -f "$STREAK_FILE" 2>/dev/null || true; }

fail_transient() {
  local n
  mkdir -p "$(dirname "$STREAK_FILE")" 2>/dev/null || true
  n="$(cat "$STREAK_FILE" 2>/dev/null || echo 0)"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  printf '%s' "$n" >"$STREAK_FILE" 2>/dev/null || true
  warn "$* (consecutive failure $n/$TRANSIENT_FAILS)"
  if [ "$n" -ge "$TRANSIENT_FAILS" ]; then
    beat down "$* (persisted $n runs)"
  else
    # No beat at all rather than a fake `up`: a green beat here would reset
    # Kuma's clock and hide a sync that is failing every single tick.
    log "withholding the DOWN beat until $TRANSIENT_FAILS consecutive failures"
  fi
  beat_sent="yes"
  # An unreachable network is the line's fault, not the job's: linewatch and the
  # Kuma streak above already cover it, and exiting 1 made jobs-grade file a
  # "job needs a fix" Issue for every home-line outage (2026-11-15: 85 min with
  # github.com unresolvable, 5 failed ticks, a factory Issue, and the next tick
  # was green with nothing to fix). A non-network failure still exits 1.
  [ -n "${OFFLINE:-}" ] && exit 0
  exit 1
}

# True when git's output says the network, not the repo or the credentials, is
# the problem. Matches git's own English and German text plus curl's wording.
is_offline() {
  grep -qiE 'could not resolve host|konnte nicht aufgel|failed to connect|connection timed out|operation timed out|network is unreachable|netzwerk ist nicht erreichbar|no route to host|connection refused|couldn.t connect to server|ssh: connect to host' < <(printf '%s' "$1")
}

# --- single instance ---------------------------------------------------------
#
# launchd coalesces StartInterval firings for a running job, but a manual run,
# a `launchctl kickstart`, or a run that outlives its interval are all real —
# and two of these pushing at once is a force-push argument nobody wants to have.
# mkdir is the atomic primitive here; flock is Linux-only and shlock's PID file
# has the same reuse problem without the liveness check.

LOCK_DIR="${BRAIN_SYNC_LOCK_DIR:-$HOME/Library/Caches/brain-sync.lock}"

# `mkdir` is the atomic primitive: it fails if the directory exists, and unlike
# a PID file it cannot half-exist. Do NOT be tempted to build the lock elsewhere
# and `mv` it into place to close the write-the-pid-afterwards window — `mv` of
# a directory ONTO an existing directory succeeds by moving it INSIDE, so the
# lock silently never detects a held lock at all. (Found by testing exactly
# that: a live holder was ignored and two runs proceeded together.)
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  holder="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  # `kill -0` returns EPERM — not ESRCH — for a live pid owned by another user,
  # and cannot tell the two apart. A pid absent from `ps` is genuinely gone,
  # whoever owns it.
  if [ -n "$holder" ] && ps -p "$holder" >/dev/null 2>&1; then
    # Not a failure and deliberately not a DOWN beat: the run that holds the
    # lock is alive and will beat for both of us.
    log "another run (pid $holder) still going — skipping this tick"
    exit 0
  fi
  # A lock with no pid file is ambiguous: either a run that died between mkdir
  # and the write, or one that is *mid-publish right now*. Age decides. Treating
  # a fresh pidless lock as abandoned is how two runs end up sharing it — and
  # then the first one's EXIT trap deletes the second's lock and admits a third.
  lock_born="$(stat -f %m "$LOCK_DIR" 2>/dev/null || true)"
  lock_age=$(( $(date +%s) - ${lock_born:-0} ))
  if [ -z "$holder" ] && [ "$lock_age" -lt 60 ]; then
    log "$LOCK_DIR has no pid yet and is only ${lock_age}s old — another run is claiming it; skipping this tick"
    exit 0
  fi
  warn "reclaiming the lock left by pid ${holder:-unknown} (${lock_age}s old) — no such process, so the previous run was killed mid-flight"
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || { warn "lost the race for $LOCK_DIR — another run took it; skipping this tick"; exit 0; }
fi
printf '%s' "$$" >"$LOCK_DIR/pid"
# Any death under `set -e` — a rejected commit hook, a full disk, an unreadable
# file — would otherwise exit non-zero having sent NO heartbeat, which on Kuma
# is indistinguishable from a MacBook with a closed lid. Only a NON-ZERO exit
# beats DOWN, so the deliberate quiet exits above (no vault, not a work tree,
# lock held by a live run) stay silent; and `fail` sets beat_sent so its
# specific message is not immediately overwritten by this generic one.
on_exit() {
  local st=$?
  if [ "$st" -ne 0 ] && [ -z "$beat_sent" ]; then
    beat down "unexpected failure (exit $st) — see ~/Library/Logs/brain-sync.log"
  fi
  rm -rf "$LOCK_DIR"
}
trap on_exit EXIT
trap 'warn "aborting on an unhandled error at line $LINENO"' ERR

# --- role --------------------------------------------------------------------
#
# Hard error rather than a default. Guessing wrong in one direction turns the
# mini into a committer (the thing this design exists to avoid); guessing wrong
# in the other leaves MacBook edits uncommitted and invisible until someone
# notices weeks of work never left the laptop.

if [ -z "$ROLE" ]; then
  MARKER="${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend"
  case "$(cat "$MARKER" 2>/dev/null || true)" in
    cache) ROLE="source" ;;
    op)    ROLE="mirror" ;;
    *)     fail "cannot determine role: $MARKER is missing or holds an unknown backend — pass --role=source|mirror" ;;
  esac
fi

# --- stale index.lock --------------------------------------------------------
#
# A crashed git leaves .git/index.lock behind and every later run fails on it
# until someone clears it by hand — which for a 5-minute agent means silence
# until the missed-heartbeat alert. Clearing it is only safe when the owner is
# gone, and there is no owner recorded in the file, so age is the proxy: any git
# operation on this vault finishes in well under a second, so a five-minute-old
# lock is a corpse. A FRESH one is never touched — that would corrupt a live
# commit from brain-backup's 03:30 sweep or a Claude Code session.

INDEX_LOCK="$GIT_DIR/index.lock"
if [ -e "$INDEX_LOCK" ]; then
  lock_mtime="$(stat -f %m "$INDEX_LOCK" 2>/dev/null || true)"
  lock_age=$(( $(date +%s) - ${lock_mtime:-$(date +%s)} ))
  if [ "$lock_age" -gt 300 ]; then
    warn "clearing a stale $INDEX_LOCK (${lock_age}s old — left behind by a crashed git)"
    rm -f "$INDEX_LOCK"
  else
    log "$INDEX_LOCK is only ${lock_age}s old — a live git owns it; skipping this tick"
    exit 0
  fi
fi

# --- pull --------------------------------------------------------------------

git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1 \
  || fail "no upstream branch configured for $(git rev-parse --abbrev-ref HEAD) — this clone cannot sync"

# An autostash that could not be re-applied stays in the stash list. The unmerged
# check below keeps failing while the conflict is open, but once the tree is clean
# again nothing else mentions the entry. Every tick therefore reads the list; only
# a person drops an entry, this script never pops or drops one.
autostashes() { git stash list --format='%H %gs' | awk 'NF == 2 && $2 == "autostash" { print $1 }'; }
stashes_before="$(autostashes)"

pull_rc=0
pull_out="$("${NET[@]}" git pull --rebase --autostash 2>&1)" || pull_rc=$?

# A torn FETCH_HEAD ("Kann Rebase nicht auf mehrere Branches ausfuehren") clears
# within seconds, so one retry absorbs it before the streak counter sees a failure.
# Only when no rebase is in progress and no path is unmerged: a real conflict is
# never retried, it goes straight to the handling below.
if [ "$pull_rc" -ne 0 ] && [ -z "$(git ls-files --unmerged)" ] \
  && [ ! -d "$GIT_DIR/rebase-merge" ] && [ ! -d "$GIT_DIR/rebase-apply" ]; then
  sleep 3
  pull_rc=0
  pull_out="$("${NET[@]}" git pull --rebase --autostash 2>&1)" || pull_rc=$?
fi

# THE trap in this script. `git pull --rebase --autostash` exits ZERO when the
# rebase succeeds but re-applying the autostash conflicts — git reports it as a
# warning, not a failure. Trusting the exit code alone means the mirror walks
# straight into `git add -A`, commits a file full of <<<<<<< markers, pushes it
# to origin and beats UP; and the source leaves the same wreckage in place with
# a green monitor and an orphan stash nobody is told about. Unmerged paths are
# the ground truth, so ask git for them directly rather than reading its prose.
if [ -n "$(git ls-files --unmerged)" ]; then
  unmerged="$(git diff --name-only --diff-filter=U | tr '\n' ' ')"
  # --abort only applies while a rebase is actually in progress. After a clean
  # rebase whose autostash failed to re-apply, the conflict lives in the working
  # tree with the stash still on the stack — nothing to abort, and throwing the
  # tree away would discard the local edit. Leave it for hands, and say where.
  if [ -d "$GIT_DIR/rebase-merge" ] || [ -d "$GIT_DIR/rebase-apply" ]; then
    git rebase --abort 2>/dev/null \
      || warn "git rebase --abort failed — $VAULT is stuck mid-rebase and needs hands"
    fail "REBASE CONFLICT against origin — aborted, tree untouched. Resolve by hand in $VAULT: ${unmerged}"
  fi
  stashes="$(git stash list | head -1)"
  warn "$pull_out"
  fail "AUTOSTASH CONFLICT — the rebase landed but your local edits could not be re-applied. NOT committing. Fix by hand in $VAULT: ${unmerged}${stashes:+ (parked: $stashes)}"
fi

if [ "$pull_rc" -ne 0 ]; then
  pull_tail="$(printf '%s' "$pull_out" | tail -3 | tr '\n' ' ')"
  if [ -d "$GIT_DIR/rebase-merge" ] || [ -d "$GIT_DIR/rebase-apply" ]; then
    # Never attempt auto-resolution. Both sides are somebody's prose and a
    # machine picking one is data loss that looks like a successful sync.
    # --abort restores the autostash too, so the tree is left exactly as it was.
    git rebase --abort 2>/dev/null \
      || warn "git rebase --abort failed — $VAULT is stuck mid-rebase and needs hands"
    # The CONFLICT lines name the files, which is the only part of git's output
    # worth carrying into a 60-character Kuma message; `tail` alone lands on
    # git's advice hints.
    conflicts="$(printf '%s\n' "$pull_out" | grep '^CONFLICT' | tr '\n' ' ' || true)"
    fail "REBASE CONFLICT against origin — aborted, tree untouched. Resolve by hand in $VAULT: ${conflicts:-$pull_tail}"
  fi
  # No rebase in progress: offline, auth, or the autostash failed to re-apply
  # after an otherwise clean rebase — in that last case the work is safe but
  # parked, hence the pointer at the stash list.
  OFFLINE=""
  is_offline "$pull_out" && OFFLINE=1
  fail_transient "git pull failed (offline? auth? check 'git stash list' for a parked autostash): $pull_tail"
fi

# --- parked autostashes ------------------------------------------------------

stashes_after="$(autostashes)"
parked=""
new_stash=""
for sha in $stashes_after; do
  grep -qxF "$sha" <<<"$stashes_before" || new_stash=1
  files="$(git -c core.quotepath=false diff --name-only "$sha^1" "$sha" | paste -sd, - | sed 's/,/, /g')"
  parked="${parked:+$parked; }$(git log -1 --format=%cs "$sha"): $files"
done

# --- commit (mirror only) ----------------------------------------------------

# Deterministic message from the staged diff: no network, no credentials, nothing
# that can hang while holding the single-instance lock.
commit_message() {
  local status added modified deleted renamed areas
  status="$(git diff --cached --name-status)"
  added="$(printf '%s\n' "$status" | grep -c '^A' || true)"
  modified="$(printf '%s\n' "$status" | grep -c '^[MT]' || true)"
  deleted="$(printf '%s\n' "$status" | grep -c '^D' || true)"
  renamed="$(printf '%s\n' "$status" | grep -c '^R' || true)"
  areas="$(git diff --cached --name-only | awk -F/ 'NF>1{print $1}' | sort -u | awk 'NR<=3' | paste -sd, - | sed 's/,/, /g')"
  printf '%s' "chore(brain): vault sync (+$added ~$modified -$deleted r$renamed${areas:+; $areas})"
}

summary="pulled"

if [ "$ROLE" = "mirror" ] && [ -n "$new_stash" ]; then
  # The pull just parked local edits: the tree is not what was written, so
  # committing it now would record the half without them.
  log "a new autostash appeared during the pull — not committing in this run"
elif [ "$ROLE" = "mirror" ]; then
  if [ -n "$(git status --porcelain)" ]; then
    # git add -A respects .gitignore, so plugin data.json files and anything
    # else excluded there stay out of the commit.
    git add -A
    if git diff --cached --quiet; then
      log "only ignored or empty changes — nothing to commit"
    else
      msg="$(commit_message)"
      git commit -q -m "$msg"
      log "committed: $msg"
      summary="$summary, committed"
    fi
  fi
elif [ -n "$(git status --porcelain)" ]; then
  # Source role never commits — say so rather than looking like it missed something.
  log "tree is dirty; leaving it for a session commit or the 03:30 brain-backup sweep"
fi

# --- push --------------------------------------------------------------------

ahead="$(git rev-list --count '@{u}..HEAD')"
if [ "$ahead" -gt 0 ]; then
  push_rc=0
  push_out="$("${NET[@]}" git push -q 2>&1)" || push_rc=$?
  if [ "$push_rc" -ne 0 ]; then
    OFFLINE=""
    is_offline "$push_out" && OFFLINE=1
    warn "$push_out"
    fail_transient "push failed with $ahead commit(s) waiting — origin unreachable or the branch diverged"
  fi
  log "pushed $ahead commit(s)"
  summary="$summary, pushed $ahead"
else
  summary="$summary, nothing to push"
fi

log "$ROLE: $summary"
reset_streak
# With an address: down but exit 0, since the sync ran and only a person can settle
# this. Without one (the MacBook) nobody hears the beat, so the run exits 1 and the
# jobs grade shows it.
if [ -n "$parked" ]; then
  msg="edits parked in the stash of $VAULT, apply or drop them by hand (git stash list) — $parked"
  warn "$msg"
  beat down "$msg"
  beat_sent="yes"
  [ -n "$push_url" ] || exit 1
else
  beat up "$ROLE: $summary"
  beat_sent="yes"
fi
