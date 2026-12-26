#!/usr/bin/env bash
set -euo pipefail

# ask-human — enqueue present-human work from the mini (or any machine with no
# path back to a human). The mini can `ssh iumac` (dedicated key, see
# ssh_config) and run any command there; SSH gives it reach, not a fingerprint.
# This channel is for what actually still needs a *present human*: biometric `op` (`make secrets-seed`), the Tailscale ACL
# push, or any decision only a person can make. Before this, an agent on the
# mini signalled blocked-on-human work by editing prose handover docs, which
# the human might not read for days.
#
# This is the async channel instead: an agent here writes a small request file,
# and a human either drains it on their own schedule (`make human-queue` on the
# MacBook, over the existing MacBook→mini ssh) or this script triggers the
# approval itself — the DEFAULT since 2026-09-15 (owner: "I don't ever want to
# hear again it needs me; execute it yourself, I'm here and can approve"):
# `ask` pushes right away (or `push <id>` for an already-enqueued request) and
# opens `ssh iumac` — the mini's own dedicated key, see
# docs/remote-dev.md → *mini → iumac* — and sends the `gui-run`
# verb, which runs `human-queue.sh gui-run` there and shows the exact request in a native
# macOS dialog on the MacBook and only executes on a click. A command that needs
# no human is no request: run it with `ssh iumac '<cmd>'`. The dialog is a second gate next to the
# typed-'yes' TTY gate `run` already requires, not a bypass of it: `gui-run` is
# the human-approved path for work that needs the human, one
# request at a time. The result lands back here either way (written
# locally by `push`, or written by `human-queue.sh` over ssh after a manual
# drain) for a waiting agent to pick up. No new credential beyond what already
# exists.
#
# Since 2026-11-13 the factory holds the live list: `ask` first posts the request
# as an Errand (`factory errand request`, source ask-human), which runs its
# `--check` hourly, expires it and lets a newer request with the same key replace
# it; the dialog push is unchanged and its answer closes the Errand. The queue
# file below is the OFFLINE FALLBACK only: written when the factory does not
# answer, and posted to the factory (the file resolved as superseded) by a later
# ask/list/reap once it does. `HUMAN_QUEUE_ERRANDS=0` turns the factory path off.
# A lead's request (`lead-<issue>-<attempt>`) names its Issue, which the factory
# joins to the Errand without a wait, so this script tells the lead how it ended
# (`factory session note`, through a watch file). A lead's queued file is sent with
# that Issue by any lead's shell; elsewhere after ten minutes, without an Issue.
#
# Queue root: ${XDG_STATE_HOME:-$HOME/.local/state}/human-queue/, mode 700.
# One request is two files: <id>.req (written here) and <id>.res (written by
# human-queue.sh once a human has acted). "Pending" means a .req with no
# matching .res yet.
#
# Needs `jq`, which macOS ships (/usr/bin/jq).
#
# Self-cleaning: `ask --key K` supersedes every older pending request with key K,
# a producer's success path calls `clear K`, and every request expires (default 3d
# without a waiter, 14d when FACTORY_SESSION is set; `--expires`). `reap` (also
# run quietly by ask/list/status) writes expired ones off as denied/expired and
# logs them to events.log; an answered request's files are deleted after 14 days (HUMAN_QUEUE_PRUNE_DAYS). A request enqueued under FACTORY_SESSION is reported
# back to that lead once, via `factory session note`, when its result lands; any other session asking from an
# hc terminal gets the line there (agent-note), for a queue file as for an Errand (one <errand>.<asker>.watch file each).

QUEUE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/human-queue"
ID_RE='^[0-9]{8}T[0-9]{6}-[0-9]+$'
KEY_RE='^[A-Za-z0-9._:/@-]{1,80}$'
DEFAULT_TTL="${HUMAN_QUEUE_DEFAULT_TTL:-3d}"
WAITER_TTL=14d
NOTIFY_MAX_TRIES=5
# An hc terminal id: where an asking session that is no lead gets its result (notify_sweep), through agent-note.
TERM_ID_RE='^t[0-9a-z]{1,6}$'
AGENT_NOTE="${HUMAN_QUEUE_AGENT_NOTE:-$HOME/.local/bin/agent-note}"
PRUNE_DAYS="${HUMAN_QUEUE_PRUNE_DAYS:-14}"

# The MacBook-side ssh alias `push` targets — see `Host iumac` in
# config/ssh_config (port 2222, IdentityAgent none, no agent forwarding).
# Overridable for the test harness; `local` = this IS the MacBook, run gui-run directly instead of ssh.
MAC_HOST="${HUMAN_QUEUE_MAC_HOST:-iumac}"
# 1 = `ask` pushes the dialog immediately (the default); 0 = enqueue only.
# Tests set 0 so no ask ever opens a real ssh connection.
PUSH_DEFAULT="${HUMAN_QUEUE_PUSH:-1}"
PUSH_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

# The factory CLI (also what notify_sweep calls) and the errand path's switch.
FACTORY_CMD="${HUMAN_QUEUE_FACTORY:-factory}"
ERRANDS_ON="${HUMAN_QUEUE_ERRANDS:-1}"
FACTORY_TO=()
if command -v timeout >/dev/null 2>&1; then FACTORY_TO=(timeout 20)
elif command -v gtimeout >/dev/null 2>&1; then FACTORY_TO=(gtimeout 20); fi
ERRAND_ID_RE='^errand_[A-Za-z0-9-]{1,80}$'
# A lead's FACTORY_SESSION; the first group is its Issue.
LEAD_RE='^lead-([1-9][0-9]*)-[1-9][0-9]*$'
# How long a lead's queued file waits for a lead's shell to send it with its Issue, so a factory restarting has
# time and the owner is not asked twice.
LEAD_WAIT_SECONDS=600

die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
note() { printf '\033[2m%s\033[0m\n' "$*" >&2; }

# json_escape, json_field, printable — shared with human-queue.sh, which
# displays these same fields on the MacBook right before a typed-'yes'
# execution prompt.
# shellcheck source=lib/human-queue-json.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/human-queue-json.sh"

ensure_queue_dir() {
  mkdir -p "$QUEUE_DIR"
  chmod 700 "$QUEUE_DIR"
}

# --- the factory path ------------------------------------------------------
# Exit 7 from factory_call = the factory path is unavailable here (switched off,
# no jq, no CLI) or did not answer: every caller falls back to the queue file.
factory_enabled() {
  [[ "$ERRANDS_ON" != 0 ]] && command -v jq >/dev/null 2>&1 && command -v "$FACTORY_CMD" >/dev/null 2>&1
}

factory_run() { ${FACTORY_TO[@]+"${FACTORY_TO[@]}"} "$FACTORY_CMD" "$@" </dev/null 2>>"${FACTORY_ERR_FILE:-/dev/null}"; }

# factory <args>: stdout and exit code pass through. A session's agent token may
# not read or close an Errand (exit 3, auth). Outside a factory session the call is
# repeated once with the token cleared: the CLI then resolves the owner's own. Under
# FACTORY_SESSION (a lead) an empty token resolves the agent token again, so the
# repeat would be refused the same way: the refusal is returned as it is.
factory_call() {
  factory_enabled || return 7
  local out rc=0
  out="$(factory_run "$@")" || rc=$?
  if (( rc == 3 )) && [[ -z "${FACTORY_SESSION:-}" ]]; then
    rc=0
    out="$(FACTORY_TOKEN='' factory_run "$@")" || rc=$?
  fi
  printf '%s' "$out"
  return "$rc"
}

# ISO 8601 UTC time <seconds> from now.
iso_in() { date -u -r "$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }

# Posts one request as an Errand; prints its id on stdout. $1 text, $2 cmd, $3 key,
# $4 check, $5 expires (ISO, `never` or empty = the factory's rule), $6 need
# (secret|hands|place or empty), $7 the Issue of a lead's request (empty = none), $8 the product (repo), $9 the plan (empty = none).
# Non-zero = fall back to the queue file, except 8: the factory refused the request
# ("Nothing was raised", HTTP 422) and printed why on stderr; queueing it would only
# hide the answer. 9: the factory knows no such Issue.
post_errand() {
  local text="$1" cmd="$2" key="$3" check="$4" expires="$5" need="${6:-}" issue="${7:-}" repo="${8:-}" plan="${9:-}"
  local args=(errand request --source ask-human --text "$text")
  # In a lead's session the CLI fills in that lead's Issue when none is named: a request
  # that has none is sent under a session name that is no lead's (still the agent token).
  local as="${FACTORY_SESSION:-}"
  if [[ -n "$issue" ]]; then args+=(--issue "$issue")
  elif [[ "$as" =~ $LEAD_RE ]]; then as=ask-human
  fi
  [[ -n "$cmd" ]] && args+=(--command "$cmd" --where macbook)
  [[ -n "$key" ]] && args+=(--key "$key")
  [[ -n "$check" ]] && args+=(--check "$check")
  [[ -n "$expires" ]] && args+=(--expires "$expires")
  [[ -n "$need" ]] && args+=(--need "$need")
  [[ -n "$repo" ]] && args+=(--repo "$repo")
  [[ -n "$plan" ]] && args+=(--plan "$plan")
  args+=(--format json)
  local out rc=0 id errf reason
  errf="$(mktemp "${TMPDIR:-/tmp}/ask-human-err.XXXXXX")" || errf=/dev/null
  out="$(FACTORY_SESSION="$as" FACTORY_ERR_FILE="$errf" factory_call "${args[@]}")" || rc=$?
  if (( rc != 0 )); then
    reason="$(cat "$errf" 2>/dev/null || true)"
    [[ "$errf" == /dev/null ]] || rm -f "$errf"
    if [[ "$reason" == *"Nothing was raised"* ]]; then
      refusal_text "$reason" >&2
      return 8
    fi
    if [[ -n "$issue" && "$reason" == *"no Issue issue_$issue"* ]]; then
      note "the factory knows no Issue $issue"
      return 9
    fi
    (( rc == 7 )) || note "factory errand request failed (rc $rc) — queued locally, a later ask/list/reap posts it"
    return "$rc"
  fi
  [[ "$errf" == /dev/null ]] || rm -f "$errf"
  id="$(jq -r '.errand.id // empty' <<<"$out" 2>/dev/null)" || id=""
  [[ "$id" =~ $ERRAND_ID_RE ]] || { note "factory answered without an errand id — queued locally"; return 1; }
  printf '%s\n' "$id"
}

# The factory's refusal as plain text: the `message` (or `error`) of its JSON error line, else the raw text.
refusal_text() {
  local raw="$1" msg=""
  msg="$(jq -r 'select(type == "object") | (.message // .error // empty) | if type == "string" then . else tojson end' <<<"$raw" 2>/dev/null | head -n 1)" || msg=""
  printf 'ask-human: the factory refused the request: %s\n' "${msg:-$raw}"
}

# The open ask-human Errands as one JSON array on stdout; `all` as $1 keeps every
# open Errand, an Issue's included (source null), which `push` takes by id.
factory_open_json() {
  local out rc=0 filter='[.errands[]? | select(.source == "ask-human")]'
  [[ "${1:-}" == all ]] && filter='[.errands[]?]'
  out="$(factory_call errand list --open yes --format json)" || rc=$?
  (( rc == 0 )) || return "$rc"
  jq -c "$filter" <<<"$out" 2>/dev/null || return 1
}

# Closes an Errand: $1 id, $2 done|not_needed, $3 note, $4 confirmed-by (done only).
# A session's agent token may close a done Errand its operator confirmed
# (`--confirmed-by`, recorded as the orchestrator); that is tried first, so a
# dialog answer closes its Errand without the owner token. A refusal falls back to
# the plain call (outside a factory session, factory_call then retries with the owner's
# token; a lead has no such repeat). Never fatal.
close_errand() {
  local id="$1" outcome="$2" note_text="${3:0:500}" confirmed="${4:-}" args
  args=(errand "done" "$id" --note "$note_text" --format json)
  [[ "$outcome" == not_needed ]] && args+=(--outcome not_needed)
  if [[ -n "$confirmed" && "$outcome" == "done" ]]; then
    factory_call "${args[@]}" --confirmed-by "${confirmed:0:300}" >/dev/null && return 0
  fi
  factory_call "${args[@]}" >/dev/null || { note "could not close $id in the factory — it stays open (its check or expiry ends it)"; return 1; }
}

# The dialog's answer (gui-run's result JSON) closes the Errand it was for.
errand_answer() {
  local errand="$1" status="$2" out="$3" tail_text exit_code by="ask-human: the owner clicked Run in the MacBook dialog"
  tail_text="$(json_field "$out" output_tail 2>/dev/null || true)"
  exit_code="$(json_field "$out" exit 2>/dev/null || true)"
  case "$status" in
    denied) close_errand "$errand" not_needed "denied on the MacBook" || true ;;
    failed) close_errand "$errand" "done" "ran on the MacBook and failed (exit ${exit_code:-?}): $tail_text" "$by" || true ;;
    *) close_errand "$errand" "done" "answered on the MacBook (exit ${exit_code:-0}): $tail_text" "$by" || true ;;
  esac
}

# The Issue of a lead's session name, empty for any other.
lead_issue() { [[ "$1" =~ $LEAD_RE ]] && printf '%s' "${BASH_REMATCH[1]}"; return 0; }

# The product a checkout belongs to: the `name:` of the project.yaml at its git top, empty outside a project checkout.
# A request with no product is still raised; the factory files it under the product it is given, if any.
product_of() { # <dir>
  local top name
  [[ -n "$1" ]] || return 0
  top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 0
  [[ -f "$top/project.yaml" ]] || return 0
  name="$(sed -n -e '/^name:/{s/^name:[[:space:]]*//;s/[[:space:]]*#.*$//;p;q;}' "$top/project.yaml" | tr -d '\042\047 ')"
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,200}$ ]] && printf '%s' "$name"
  return 0
}

# Seconds since a queue file was written: its `created`, else the file's mtime.
request_age() { # <file> <json>
  local epoch
  epoch="$(iso_to_epoch "$(json_field "$2" created 2>/dev/null || true)")"
  [[ -n "$epoch" ]] || epoch="$(stat -f %m "$1" 2>/dev/null || date +%s)"
  printf '%s' "$(( $(date +%s) - epoch ))"
}

# The newest Errand under <key> raised after <created>, empty for none. Non-zero: the factory
# could not be read, which is no "none".
newer_errand() { # <key> <created>
  local out
  out="$(factory_call errand list --format json --limit 200)" || return 1
  jq -r --arg key "$1" --arg since "$2" '[.errands[]? | select(.requestKey == $key)
    | select((.raisedAt | sub("\\.[0-9]+Z$"; "Z")) > $since)] | sort_by(.raisedAt) | last | .id // empty' <<<"$out" 2>/dev/null
}

# A queued lead's request that will never be sent: written off with a line in events.log.
# Marked notified first: there is no lead to tell.
drop_lead_request() { # <id> <why>
  : > "$QUEUE_DIR/$1.notified"
  resolve_one "$1" denied "$2" 1 || return 0
  printf '%s dropped %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" >> "$QUEUE_DIR/events.log"
  note "request $1 not sent: $2"
}

# Posts every queue-file request written while the factory was down and resolves
# its file superseded. A lead's file goes with its Issue from a lead's shell, and
# from any other one (or with no Issue in its name) without, after LEAD_WAIT_SECONDS.
# Stops at the first failure, so a dead factory costs one call.
replay_pending() {
  factory_enabled || return 0
  [[ -d "$QUEUE_DIR" ]] || return 0
  local f id json session text cmd key expires check need eid prc repo plan
  for f in "$QUEUE_DIR"/*.req; do
    [[ -e "$f" ]] || continue
    id="$(basename "$f" .req)"
    [[ -f "$QUEUE_DIR/$id.res" ]] && continue
    json="$(cat "$f")"
    session="$(json_field "$json" session 2>/dev/null || true)"
    local issue=""
    if [[ -n "$session" ]]; then
      [[ "${FACTORY_SESSION:-}" =~ $LEAD_RE ]] && issue="$(lead_issue "$session")"
      [[ -n "$issue" ]] || (( $(request_age "$f" "$json") >= LEAD_WAIT_SECONDS )) || continue
    fi
    text="$(json_field "$json" text 2>/dev/null)" || continue
    cmd="$(json_field "$json" cmd 2>/dev/null || true)"
    key="$(json_field "$json" key 2>/dev/null || true)"
    expires="$(json_field "$json" expires 2>/dev/null || true)"
    check="$(json_field "$json" check 2>/dev/null || true)"
    need="$(json_field "$json" need 2>/dev/null || true)"
    plan="$(json_field "$json" plan 2>/dev/null || true)"
    repo="$(product_of "$(json_field "$json" cwd 2>/dev/null || true)")"
    [[ -n "$expires" ]] || expires=never
    prc=0
    local title mission lang
    title="$(json_field "$json" title 2>/dev/null || true)"
    mission="$(json_field "$json" mission 2>/dev/null || true)"
    lang="$(json_field "$json" lang 2>/dev/null || true)"
    local terminal
    terminal="$(json_field "$json" terminal 2>/dev/null || true)"
    # An Issue that cannot be read here is left to the post, which refuses an unknown one.
    if [[ -n "$issue" ]]; then
      local state
      state="$(factory_call issue show "$issue" --format json 2>/dev/null | jq -r '.state // empty' 2>/dev/null)" || state=""
      if [[ "$state" == closed ]]; then
        drop_lead_request "$id" "Issue $issue is closed"
        continue
      fi
    fi
    local shown
    shown="$(titled "$title" "$text")"
    [[ -z "$session" || -n "$issue" ]] || shown+=" (asked by $session)"
    # A file sent late must not replace a request raised under its key since it was written:
    # that one stands, and this asker hears how it ends.
    local created newer=""
    created="$(json_field "$json" created 2>/dev/null || true)"
    if [[ -n "$key" && -n "$created" ]]; then
      newer="$(newer_errand "$key" "$created")" || return 0
      if [[ -n "$newer" ]]; then
        watch_errand "$newer" "$terminal" "$shown" "$session"
        [[ -z "$session$terminal" ]] || : > "$QUEUE_DIR/$id.notified"
        resolve_one "$id" superseded "replaced by $newer" 1 || true
        continue
      fi
    fi
    eid="$(post_errand "$shown" "$cmd" "$key" "$check" "$expires" "$need" "$issue" "$repo" "$plan" 2>/dev/null)" || prc=$?
    if (( prc == 9 )); then
      drop_lead_request "$id" "the factory knows no Issue $issue"
      continue
    fi
    # The factory refused it for good: write it off here instead of asking it again on every call.
    if (( prc == 8 )); then
      resolve_one "$id" denied "refused by the factory" 1 || true
      continue
    fi
    (( prc == 0 )) || return 0
    save_dialog "$eid" "$title" "$mission" "$lang" || note "could not keep the mission for $eid: a later push shows the plain dialog"
    # The asker hears the Errand's end, not this file's: a lead whose request went with its
    # Issue by a session note (the join wakes nobody), anyone else in the asking terminal.
    if [[ -n "$session$terminal" ]]; then
      if [[ -n "$issue" || -z "$terminal" ]]; then watch_errand "$eid" "" "$shown" "$session"
      else watch_errand "$eid" "$terminal" "$shown"; fi
      : > "$QUEUE_DIR/$id.notified"
    fi
    resolve_one "$id" superseded "moved to the factory as $eid" 1 || true
  done
  return 0
}

# The text the factory, the notify hook and `list` show: the title names the mission first.
titled() { # <title> <text>
  printf '%s' "${1:+$1: }$2"
}

# The factory's Errand has no title or mission field, so a later `push <errand>` reads
# them from <errand>.dialog. A request without them removes an older file.
save_dialog() { # <errand> <title> <mission> <lang>
  [[ "$1" =~ $ERRAND_ID_RE ]] || return 0
  if [[ -z "$2" ]]; then
    rm -f "$QUEUE_DIR/$1.dialog"
    return 0
  fi
  ensure_queue_dir
  ( umask 077; printf '{"title":%s,"mission":%s,"lang":%s}\n' \
    "$(json_escape "$2")" "$(json_escape "$3")" "$(json_escape "$4")" > "$QUEUE_DIR/$1.dialog" )
}

# One request object, the shape of a <id>.req file.
# $1 id $2 text $3 cmd $4 key $5 expires_json $6 session_json $7 check $8 need $9 terminal
# $10 title $11 mission $12 lang (the last three only appear when set)
req_json() {
  local cmd_json="null" key_json="null" check_json="null" need_json="null" terminal_json="null"
  [[ -n "${9:-}" ]] && terminal_json="$(json_escape "$9")"
  [[ -n "${8:-}" ]] && need_json="$(json_escape "$8")"
  [[ -n "$3" ]] && cmd_json="$(json_escape "$3")"
  [[ -n "$4" ]] && key_json="$(json_escape "$4")"
  [[ -n "$7" ]] && check_json="$(json_escape "$7")"
  printf '{'
  printf '"id":%s,' "$(json_escape "$1")"
  printf '"created":%s,' "$(json_escape "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
  printf '"host":%s,' "$(json_escape "$(hostname -s 2>/dev/null || hostname)")"
  printf '"cwd":%s,' "$(json_escape "$PWD")"
  printf '"text":%s,' "$(json_escape "$2")"
  printf '"cmd":%s,' "$cmd_json"
  printf '"key":%s,' "$key_json"
  printf '"check":%s,' "$check_json"
  printf '"need":%s,' "$need_json"
  printf '"expires":%s,' "$5"
  printf '"session":%s,' "$6"
  printf '"terminal":%s' "$terminal_json"
  [[ -n "${10:-}" ]] && printf ',"title":%s,"mission":%s' "$(json_escape "${10}")" "$(json_escape "${11:-}")"
  [[ -n "${12:-}" ]] && printf ',"lang":%s' "$(json_escape "${12}")"
  [[ -n "${13:-}" ]] && printf ',"plan":%s' "$(json_escape "${13}")"
  printf '}\n'
}

# Waits for a factory-held request: prints the Errand and returns 0 when the
# owner did it, 1 when it closed any other way, 3 on timeout (the id is printed).
poll_errand() {
  local errand="$1" seconds="$2" waited=0 out row
  while (( waited < seconds )); do
    if out="$(factory_call errand list --format json --limit 200)"; then
      row="$(jq -c --arg id "$errand" '[.errands[]? | select(.id == $id)][0] // empty' <<<"$out" 2>/dev/null || true)"
      if [[ -n "$row" && "$(jq -r '.doneAt // empty' <<<"$row")" != "" ]]; then
        printf '%s\n' "$row"
        case "$(jq -r '.closedKind // "done"' <<<"$row")" in done) return 0 ;; *) return 1 ;; esac
      fi
    fi
    sleep 5
    waited=$(( waited + 5 ))
  done
  printf '%s\n' "$errand"
  return 3
}

format_age() {
  local s="$1"
  if (( s < 60 )); then
    printf '%ds' "$s"
  elif (( s < 3600 )); then
    printf '%dm' "$(( s / 60 ))"
  elif (( s < 86400 )); then
    printf '%dh' "$(( s / 3600 ))"
  else
    printf '%dd' "$(( s / 86400 ))"
  fi
}

# Fire-and-forget on purpose: backgrounding inside a subshell means this
# function returns immediately regardless of what the hook does, so a hook
# that hangs, crashes, or was never wired can never delay or fail the enqueue
# — the request is already durably on disk by the time this runs. `|| true`
# is belt-and-braces on top of that for the case where even the background
# launch itself fails (e.g. a non-executable file that slipped past -x).
fire_notify_hook() {
  local id="$1" text="$2"
  local hook="${XDG_CONFIG_HOME:-$HOME/.config}/human-queue/notify-hook"
  if [[ -x "$hook" ]]; then
    ( "$hook" "$id" "$text" >/dev/null 2>&1 & ) || true
  else
    note "no notify hook at $hook — request $id enqueued with no push (see docs/remote-dev.md → Human queue notifications)"
  fi
}

# Poll <id>.res every 5s. Prints the result and returns 0/1/2 for
# done/denied/failed on arrival, or prints the id and returns 3 on timeout —
# callers that don't care about the distinction can just check `$?`.
poll_for_result() {
  local id="$1" seconds="$2" waited=0
  local res_file="$QUEUE_DIR/$id.res"
  while (( waited < seconds )); do
    if [[ -f "$res_file" ]]; then
      cat "$res_file"
      local status
      status="$(json_field "$(cat "$res_file")" status)"
      case "$status" in
        done) return 0 ;;
        denied) return 1 ;;
        *) return 2 ;;
      esac
    fi
    sleep 5
    waited=$(( waited + 5 ))
  done
  printf '%s\n' "$id"
  return 3
}

# --wait defaults to 0 (return at once). The median time to a resolution is
# about seven days — the human drains this queue when a MacBook session happens
# to be open, not on any schedule — so a polling default only ever produced a
# timeout after a wasted quarter hour. A caller that genuinely wants to block
# passes an explicit budget: `--wait 600`. Pushing is the default: the approval
# dialog opens on the MacBook right after enqueueing (see push_request below),
# and --wait is ignored — push resolves synchronously over one ssh round trip.
# --no-push (or HUMAN_QUEUE_PUSH=0) enqueues only. The notify hook (the ntfy
# "Human needed" message) fires only when the push did not resolve the request —
# MacBook unreachable, dialog unanswered — or pushing was turned off; a request
# the owner clicked through never reaches ntfy. --push is still accepted.
cmd_ask() {
  [[ $# -ge 1 ]] || die "ask requires <text> [--cmd <command> | --need secret|hands|place] [--title <short> --mission <text> [--lang de]] [--key <key>] [--expires <dur|never>] [--check <sh>] [--wait <seconds>] [--no-push]"
  local text="$1"; shift
  local cmd="" wait_seconds=0 push_after="$PUSH_DEFAULT" key="" expires_arg="" check="" need="" plan=""
  local title="" mission="" lang=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --need)
        [[ $# -ge 2 ]] || die "--need requires a value"
        [[ "$2" =~ ^(secret|hands|place)$ ]] || die "invalid --need: $2 (allowed: secret, hands, place)"
        need="$2"
        shift 2
        ;;
      --plan)
        [[ $# -ge 2 && -n "$2" ]] || die "--plan requires a value"
        [[ "$2" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && ${#2} -le 200 ]] || die "invalid --plan: $2 (allowed: <project>/<plan>, 1-200 chars)"
        plan="$2"
        shift 2
        ;;
      --title)
        [[ $# -ge 2 && -n "$2" ]] || die "--title requires a value"
        title="$2"
        shift 2
        ;;
      --mission)
        [[ $# -ge 2 && -n "$2" ]] || die "--mission requires a value"
        mission="$2"
        shift 2
        ;;
      --lang)
        [[ $# -ge 2 && -n "$2" ]] || die "--lang requires a value"
        lang="$2"
        shift 2
        ;;
      --cmd)
        [[ $# -ge 2 ]] || die "--cmd requires a value"
        cmd="$2"
        shift 2
        ;;
      --key)
        [[ $# -ge 2 ]] || die "--key requires a value"
        [[ "$2" =~ $KEY_RE ]] || die "invalid --key: $2 (allowed: A-Za-z0-9._:/@- , 1-80 chars)"
        key="$2"
        shift 2
        ;;
      --expires)
        [[ $# -ge 2 ]] || die "--expires requires a value"
        expires_arg="$2"
        shift 2
        ;;
      --check)
        [[ $# -ge 2 ]] || die "--check requires a value"
        check="$2"
        shift 2
        ;;
      --wait)
        # An optional numeric seconds arg follows; anything starting with
        # `--` is the next flag, not a value, so leave it for the next loop.
        # A bare --wait keeps the 0 default and is a no-op, deliberately.
        if [[ $# -ge 2 && "$2" != --* ]]; then
          wait_seconds="$2"
          shift 2
        else
          shift
        fi
        ;;
      --push)
        push_after=1
        shift
        ;;
      --no-push)
        push_after=0
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done

  local refusal
  refusal="$(dialog_refusal "$title" "$mission" "$lang")" || die "$refusal"
  local shown
  shown="$(titled "$title" "$text")"

  # A lead (FACTORY_SESSION) that enqueues without waiting will not come back to
  # collect the answer: the notify sweep tells it. Only a safe-charset session
  # name is recorded (it reaches an argv and json_field).
  local session=""
  if [[ -n "${FACTORY_SESSION:-}" ]] && (( wait_seconds <= 0 )) && [[ "$FACTORY_SESSION" =~ $KEY_RE ]]; then
    session="$FACTORY_SESSION"
  fi

  # A session in an hc terminal that does not wait: notify_sweep sends the result there, unless a
  # session is recorded, which gets a session note (a lead's file sent from elsewhere keeps its terminal).
  local terminal=""
  if [[ "${HC_TERMINAL_ID:-}" =~ $TERM_ID_RE ]] && (( wait_seconds <= 0 )); then
    terminal="$HC_TERMINAL_ID"
  fi
  local issue
  issue="$(lead_issue "${FACTORY_SESSION:-}")"
  local repo
  repo="$(product_of "$PWD")"

  # The factory refuses a request with no command whose words name no secret and no physical step unless it states
  # its need: say so here, before anything is written.
  if [[ -z "$cmd" && -z "$need" ]] && [[ -z "$session" || -n "$issue" ]] && factory_enabled; then
    die "a request with no --cmd needs --need secret|hands|place (secret: a 1Password or biometric step; hands: a device, portal or click; place: a command on the MacBook)"
  fi

  # Validate the duration before anything is written.
  # An explicit --expires is also what the factory is given; with none it applies
  # its own rule (7 days, or until the --check says otherwise).
  local expires_json="null" ttl_secs factory_expires=""
  if [[ "$expires_arg" != never ]]; then
    local ttl="$DEFAULT_TTL"
    [[ -n "$session" ]] && ttl="$WAITER_TTL"
    [[ -n "$expires_arg" ]] && ttl="$expires_arg"
    ttl_secs="$(parse_dur "$ttl")" || exit 1
    expires_json="$(json_escape "$(iso_in "$ttl_secs")")"
    [[ -n "$expires_arg" ]] && factory_expires="$(iso_in "$ttl_secs")"
  else
    factory_expires=never
  fi

  ensure_queue_dir
  reap_quiet
  replay_pending

  local session_json="null"
  [[ -n "$session" ]] && session_json="$(json_escape "$session")"

  local id
  id="$(date +%Y%m%dT%H%M%S)-$RANDOM"

  # The factory first. A lead's request names its Issue and its end reaches the lead as a
  # `factory session note`; a session that is no numbered lead but is one of the factory's
  # stays a queue file.
  local errand="" prc=1
  if [[ -z "$session" || -n "$issue" ]]; then
    prc=0
    errand="$(post_errand "$shown" "$cmd" "$key" "$check" "$factory_expires" "$need" "$issue" "$repo" "$plan")" || prc=$?
  fi
  # 8: the factory refused the request and printed why; nothing was raised and nothing is queued.
  (( prc == 8 )) && return 1
  if (( prc == 0 )); then
    printf '%s\n' "$errand"
    # An older queued file under the same key is this request's predecessor: a later replay must not replace it.
    if [[ -n "$key" ]]; then
      local older older_json
      while IFS= read -r older; do
        # Its asker now hears how the newer request ends.
        older_json="$(cat "$QUEUE_DIR/$older.req")"
        watch_errand "$errand" "$(json_field "$older_json" terminal 2>/dev/null || true)" "$shown" \
          "$(json_field "$older_json" session 2>/dev/null || true)"
        : > "$QUEUE_DIR/$older.notified"
        resolve_one "$older" superseded "replaced by $errand" 1 || true
      done < <(pending_with_key "$key" "$id")
    fi
    # Who hears the end later: a session by a note, else the asking terminal.
    local watch_terminal="$terminal"
    [[ -z "$session" ]] || watch_terminal=""
    save_dialog "$errand" "$title" "$mission" "$lang" || note "could not keep the mission for $errand: a later push shows the plain dialog"
    if (( push_after )); then
      local fx_tmp frc=0
      fx_tmp="$(mktemp "$QUEUE_DIR/.${id}.fx.XXXXXX")"
      req_json "$id" "$text" "$cmd" "$key" "$expires_json" "$session_json" "$check" "$need" "$terminal" "$title" "$mission" "$lang" "$plan" > "$fx_tmp"
      chmod 600 "$fx_tmp"
      push_request "$id" "$fx_tmp" "$errand" || frc=$?
      rm -f "$fx_tmp"
      # Still open (unanswered, unreachable, running there): the caller has no result yet.
      case "$frc" in 69 | 75 | 76) watch_errand "$errand" "$watch_terminal" "$shown" "$session" ;; esac
      # 75 unanswered / 69 unreachable: the Errand stays open, nudge the phone.
      (( frc == 75 || frc == 69 )) && fire_notify_hook "$errand" "$shown"
      return "$frc"
    fi
    watch_errand "$errand" "$watch_terminal" "$shown" "$session"
    fire_notify_hook "$errand" "$shown"
    (( wait_seconds > 0 )) && { poll_errand "$errand" "$wait_seconds"; return $?; }
    return 0
  fi

  # temp + mv (chmod on the temp file, before it has the final name) so a
  # concurrent `list` never observes a request file that is both present and
  # world-readable, even for an instant.
  local req_file="$QUEUE_DIR/$id.req" tmp_file
  tmp_file="$(mktemp "$QUEUE_DIR/.${id}.req.XXXXXX")"
  req_json "$id" "$text" "$cmd" "$key" "$expires_json" "$session_json" "$check" "$need" "$terminal" "$title" "$mission" "$lang" "$plan" > "$tmp_file"
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$req_file"

  if [[ -n "$key" ]]; then
    local old
    while IFS= read -r old; do
      resolve_one "$old" superseded "replaced by $id" 1 || true
    done < <(pending_with_key "$key" "$id")
  fi

  printf '%s\n' "$id"

  if (( push_after )); then
    local rc=0
    # A synchronous answer reaches the caller as the exit code, so the lead needs
    # no note: mark it notified up front (the push's own result write sweeps),
    # and take the marker off again when the request stays pending.
    [[ -n "$session$terminal" ]] && : > "$QUEUE_DIR/$id.notified"
    push_request "$id" || rc=$?
    # 76 (running in a MacBook terminal) keeps the marker on purpose: the owner just
    # clicked Run and the caller has the exit code and the terminal id, so no hook.
    # 75 unanswered / 69 unreachable: still pending, so fall back to the hook.
    # A terminal that is no lead has no result at 76 either.
    (( rc == 76 )) && [[ -z "$session" && -n "$terminal" ]] && rm -f "$QUEUE_DIR/$id.notified"
    if (( rc == 75 || rc == 69 )); then
      rm -f "$QUEUE_DIR/$id.notified"
      fire_notify_hook "$id" "$shown"
    fi
    return "$rc"
  fi

  fire_notify_hook "$id" "$shown"

  if (( wait_seconds > 0 )); then
    poll_for_result "$id" "$wait_seconds"
    return $?
  fi
}

# Persists a result JSON already fetched from the MacBook (gui-run's stdout,
# see push_request) into this machine's own queue — no extra ssh hop, unlike
# write_result on the MacBook side, because this function already runs ON the
# mini, where the queue lives. Same temp+mv+chmod pattern as cmd_ask's own
# .req write, for the same reason: a concurrent `list`/`status` must never see
# a partially-written .res.
write_local_result() {
  local id="$1" result_json="$2"
  local res_file="$QUEUE_DIR/$id.res" tmp_file
  tmp_file="$(mktemp "$QUEUE_DIR/.${id}.res.XXXXXX")"
  printf '%s\n' "$result_json" > "$tmp_file"
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$res_file"
  rm -f "$QUEUE_DIR/$id.queued"
  notify_sweep || true
}

# Where a still-pending request is answered: the factory's Console for an Errand, the queue otherwise.
pending_where() {
  if [[ -n "$1" ]]; then echo "answer it in the factory Console (Needs you) or push $1 again"; else echo "run 'make human-queue' on the MacBook"; fi
}

# Triggers the approval itself: ssh to the MacBook (its own dedicated key,
# see docs/remote-dev.md → *mini → iumac*; no
# agent forwarding, so this borrows no other credential) and send the `gui-run`
# verb, which runs `human-queue.sh gui-run` there, piping the request's OWN .req file to it over stdin — never
# as a command-string argument, same reason write_result on the MacBook side
# pipes rather than interpolates. The gate on the MacBook sets PATH.
#
# Exit codes: the command's own exit code on done, 1 on denied, 75 on
# unanswered (dialog timed out, or too long to show — request stays pending,
# unchanged, for `make human-queue`), 69 on an ssh failure or a response this
# script cannot make sense of (also leaves the request pending), 76 when the
# approved command is still running in a MacBook terminal at its wait (pending,
# the terminal id is on stderr; no result is written).
#
# A factory-held request passes its own temp request file and the Errand id: the
# answer then closes the Errand and no queue file is touched.
push_request() {
  local id="$1" req_file="${2:-}" errand="${3:-}"
  validate_id "$id"
  ensure_queue_dir

  local res_file="$QUEUE_DIR/$id.res"
  [[ -n "$req_file" ]] || req_file="$QUEUE_DIR/$id.req"
  [[ -f "$req_file" ]] || die "no such request: $id"
  [[ -z "$errand" && -f "$res_file" ]] && die "request $id already has a result — refusing to push twice"

  local remote_cmd='gui-run'

  # `|| rc=$?`, never a bare `rc=$?` after the assignment: under `set -e` a failed
  # ssh would end the script right there, with ssh's 255 instead of the documented
  # 69 and the request's state unexplained. Only the LAST line is the result — a
  # login shell on the MacBook may print before the command runs.
  local out rc=0
  if [[ "$MAC_HOST" == local ]]; then
    # Already on the MacBook (a session there, through ask-human-local.sh): no ssh self-loop, run the same
    # gui-run here. human-queue.sh refuses on the mini, which surfaces below as the usual "no response" (69).
    out="$(bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/human-queue.sh" gui-run < "$req_file" 2>/dev/null | tail -n 1)" || rc=$?
  else
    # shellcheck disable=SC2029
    out="$(ssh "${PUSH_SSH_OPTS[@]}" "$MAC_HOST" "$remote_cmd" < "$req_file" 2>/dev/null | tail -n 1)" || rc=$?
  fi

  if (( rc != 0 )) || [[ -z "$out" ]]; then
    note "push $id: could not reach $MAC_HOST or got no response (ssh rc=$rc) — request stays pending, $(pending_where "$errand")"
    # Remembered for `list --json` (state "queued"); cleared when a result lands or a later push reaches the MacBook.
    [[ -n "$errand" ]] || : > "$QUEUE_DIR/$id.queued" 2>/dev/null || true
    return 69
  fi

  local resp_id resp_status
  resp_id="$(json_field "$out" id)"
  resp_status="$(json_field "$out" status)"

  if [[ "$resp_id" != "$id" ]]; then
    note "push $id: response id mismatch (got '$resp_id') — ignoring, request stays pending"
    return 69
  fi

  # The MacBook answered (even "unanswered"), so it is no longer unreachable.
  rm -f "$QUEUE_DIR/$id.queued"

  case "$resp_status" in
    done|failed|denied)
      if [[ -n "$errand" ]]; then
        errand_answer "$errand" "$resp_status" "$out"
        notify_sweep || true
      else
        write_local_result "$id" "$out"
      fi
      # The command's own output goes to the caller.
      local output
      output="$(printable "$(json_field "$out" output_tail 2>/dev/null || true)")"
      [[ -z "$output" ]] || printf '%s\n' "$output"
      if [[ "$resp_status" == denied ]]; then
        note "push $id: denied on the MacBook"
        return 1
      fi
      local exit_code
      exit_code="$(json_field "$out" exit)"
      if [[ "$exit_code" =~ ^[0-9]+$ ]]; then
        return "$exit_code"
      fi
      return 0
      ;;
    pending)
      # Approved and started, but still running in a MacBook terminal when the wait
      # ended (an interactive prompt such as sudo's Password:). Not a failure and no
      # result yet: the request stays open, and a second push would run it again.
      note "push $id: still running in MacBook terminal $(json_field "$out" terminal) — finish it there (hc read/wait $(json_field "$out" terminal)); output so far: $(json_field "$out" output_tail)"
      return 76
      ;;
    unanswered)
      note "push $id: unanswered ($(json_field "$out" output_tail)) — request stays pending, $(pending_where "$errand")"
      return 75
      ;;
    *)
      note "push $id: unrecognized response status '$resp_status' — request stays pending"
      return 69
      ;;
  esac
}

cmd_push() {
  local id="${1:-}"
  [[ -n "$id" ]] || die "push requires <id>"
  if [[ "$id" =~ $ERRAND_ID_RE ]]; then
    # A factory-held Errand, a request's or an Issue's: build the request file from
    # its summary and command and push that.
    local open row tmp rc=0 lid
    open="$(factory_open_json all)" || die "the factory did not answer — cannot look up $id"
    row="$(jq -c --arg id "$id" '[.[] | select(.id == $id)][0] // empty' <<<"$open")"
    [[ -n "$row" ]] || die "no open errand: $id"
    ensure_queue_dir
    lid="$(date +%Y%m%dT%H%M%S)-$RANDOM"
    tmp="$(mktemp "$QUEUE_DIR/.${lid}.fx.XXXXXX")"
    local dialog="{}"
    [[ ! -f "$QUEUE_DIR/$id.dialog" ]] || dialog="$(cat "$QUEUE_DIR/$id.dialog")"
    req_json "$lid" "$(jq -r '.summary' <<<"$row")" "$(jq -r '.command // empty' <<<"$row")" \
      "$(jq -r '.requestKey // empty' <<<"$row")" null null "" "" "" \
      "$(json_field "$dialog" title)" "$(json_field "$dialog" mission)" "$(json_field "$dialog" lang)" > "$tmp"
    chmod 600 "$tmp"
    push_request "$lid" "$tmp" "$id" || rc=$?
    rm -f "$tmp"
    return "$rc"
  fi
  push_request "$id"
}

# Epoch seconds of an ISO 8601 UTC timestamp (BSD date, like the stat -f below); empty on a malformed one.
iso_to_epoch() {
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || true
}

# One JSON array on stdout, every request with no result yet. All-or-nothing:
# the array is assembled first, so a request json_field cannot read
# (no valid JSON) fails the command instead of dropping a row.
# askedAt is the request's own `created`; ageSeconds counts from it (the file's
# mtime stands in when `created` is missing or malformed). state is "queued"
# once a push found the MacBook unreachable (the .queued marker, dropped when
# any later push reaches it), else "pending"; consumers ignore unknown states.
# [] is an empty queue; a non-zero exit with empty stdout is a read failure.
# BSD date/stat only (macOS), like the rest of this script.
cmd_list_json() {
  ensure_queue_dir
  reap_quiet
  replay_pending
  local f now rows="" sep=""
  now="$(date +%s)"
  for f in "$QUEUE_DIR"/*.req; do
    [[ -e "$f" ]] || continue
    local id
    id="$(basename "$f" .req)"
    [[ -f "$QUEUE_DIR/$id.res" ]] && continue
    local json text cmd_value created asked_epoch asked_at age state cmd_json="null"
    local key_value expires_value key_json="null" expires_json="null" title_value title_json=""
    json="$(cat "$f")"
    text="$(json_field "$json" text)" || return 1
    key_value="$(json_field "$json" key)" || return 1
    expires_value="$(json_field "$json" expires)" || return 1
    title_value="$(json_field "$json" title)" || return 1
    [[ -z "$title_value" ]] || title_json=",\"title\":$(json_escape "$title_value")"
    [[ -n "$key_value" ]] && key_json="$(json_escape "$key_value")"
    [[ -n "$expires_value" ]] && expires_json="$(json_escape "$expires_value")"
    cmd_value="$(json_field "$json" cmd)" || return 1
    created="$(json_field "$json" created)" || return 1
    asked_epoch="$(iso_to_epoch "$created")"
    if [[ -n "$asked_epoch" ]]; then
      asked_at="$created"
    else
      asked_epoch="$(stat -f %m "$f" 2>/dev/null || echo "$now")"
      asked_at="$(date -u -r "$asked_epoch" +%Y-%m-%dT%H:%M:%SZ)"
    fi
    age=$(( now - asked_epoch ))
    (( age < 0 )) && age=0
    state=pending
    [[ -e "$QUEUE_DIR/$id.queued" ]] && state=queued
    [[ -n "$cmd_value" ]] && cmd_json="$(json_escape "$cmd_value")"
    rows+="$sep{\"id\":$(json_escape "$id"),\"text\":$(json_escape "$text"),\"cmd\":$cmd_json,\"askedAt\":$(json_escape "$asked_at"),\"ageSeconds\":$age,\"state\":\"$state\",\"key\":$key_json,\"expires\":$expires_json$title_json}"
    sep=","
  done
  notify_sweep || true
  local local_json="[$rows]" open
  if open="$(factory_open_json 2>/dev/null)"; then
    jq -c --argjson now "$now" --argjson local "$local_json" '
      (map({id, text: .summary, cmd: .command, askedAt: .raisedAt,
            ageSeconds: ([0, ($now - (.raisedAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601))] | max),
            state: "pending", key: .requestKey, expires: .expiresAt,
            host, checkNote, where: "factory"})) + $local' <<<"$open"
  else
    printf '%s\n' "$local_json"
  fi
}

cmd_list() {
  local as_json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) as_json=1; shift ;;
      *) note "error: unknown argument to list: $1 (usage: ask-human.sh list [--json])"; exit 2 ;;
    esac
  done
  if (( as_json )); then
    cmd_list_json
    return
  fi
  ensure_queue_dir
  reap_quiet
  replay_pending
  notify_sweep || true
  local f found=0 open frow
  if open="$(factory_open_json 2>/dev/null)"; then
    while IFS= read -r frow; do
      [[ -n "$frow" ]] || continue
      found=1
      local fcmd
      fcmd=""; [[ -n "$(jq -r '.command // empty' <<<"$frow")" ]] && fcmd="[cmd]"
      printf '%s\t%s\t%-60s\t%s\n' "$(jq -r .id <<<"$frow")" \
        "$(format_age "$(( $(date +%s) - $(jq -r '.raisedAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' <<<"$frow") ))")" \
        "$(printable "$(jq -r '.summary' <<<"$frow")" | cut -c1-60)" "$fcmd"
    done < <(jq -c '.[]' <<<"$open")
  fi
  for f in "$QUEUE_DIR"/*.req; do
    [[ -e "$f" ]] || continue
    local id
    id="$(basename "$f" .req)"
    [[ -f "$QUEUE_DIR/$id.res" ]] && continue
    found=1
    local json text cmd_value marker mtime now age text_disp
    json="$(cat "$f")"
    text="$(json_field "$json" text)"
    cmd_value="$(json_field "$json" cmd)"
    marker=""
    [[ -n "$cmd_value" ]] && marker="[cmd]"
    mtime="$(stat -f %m "$f" 2>/dev/null || echo 0)"
    now="$(date +%s)"
    age="$(format_age "$(( now - mtime ))")"
    # Sanitize before truncating — a raw ESC in the request could otherwise
    # begin a multi-byte escape sequence that the 60-char cut slices in half,
    # plus the same terminal-injection risk print_req (human-queue.sh) exists
    # to close (see printable() in scripts/lib/human-queue-json.sh).
    text_disp="$(printable "$(titled "$(json_field "$json" title)" "$text")")"
    printf '%s\t%s\t%-60s\t%s\n' "$id" "$age" "${text_disp:0:60}" "$marker"
  done
  (( found )) || echo "no pending requests"
}

cmd_status() {
  local id="${1:-}"
  [[ -n "$id" ]] || die "status requires <id>"
  if [[ "$id" =~ $ERRAND_ID_RE ]]; then
    local all row
    all="$(factory_call errand list --format json --limit 200)" || die "the factory did not answer"
    row="$(jq -c --arg id "$id" '[.errands[]? | select(.id == $id)][0] // empty' <<<"$all")"
    [[ -n "$row" ]] || die "no such request: $id"
    printf '%s\n' "$row"
    return 0
  fi
  ensure_queue_dir
  reap_quiet
  local req="$QUEUE_DIR/$id.req"
  local res="$QUEUE_DIR/$id.res"
  [[ -f "$req" ]] || die "no such request: $id"
  cat "$req"
  [[ -f "$res" ]] && cat "$res"
  return 0
}

# The owner's answer to a request without the MacBook (the factory's fleet view
# calls this; dotfiles stays the queue's only writer). Writes <id>.res the way a
# real answer is written (temp, chmod, then publish) but NEVER runs the request's
# command. `done` = satisfied by other means, status done / exit 0. `denied` and
# `superseded` both read as "not run": status denied, so a waiting `ask --wait`
# caller gets the refused-request code (1) and human-queue.sh/push read it like
# a dialog Deny; resolvedAs keeps which of the two it was. Publishing uses a
# hard link, which fails when <id>.res exists, so two racing resolves cannot
# both win. A real answer (write_local_result, human-queue.sh) still overwrites
# silently: an owner who clicks Run while a resolve lands can have the command
# run and replace the resolve's result. Exit 2 with one line on any refusal.
cmd_resolve() {
  local id="" as="" note_text="" have_note=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --as)
        [[ $# -ge 2 ]] || { note "error: --as requires done|denied|superseded"; exit 2; }
        as="$2"; shift 2 ;;
      --note)
        [[ $# -ge 2 ]] || { note "error: --note requires a value"; exit 2; }
        note_text="$2"; have_note=1; shift 2 ;;
      --*) note "error: unknown argument to resolve: $1"; exit 2 ;;
      *)
        [[ -z "$id" ]] || { note "error: resolve takes one <id> (got extra: $1)"; exit 2; }
        id="$1"; shift ;;
    esac
  done
  [[ -n "$id" ]] || { note "error: resolve requires <id> --as done|denied|superseded [--note <text>]"; exit 2; }
  case "$as" in
    done|denied|superseded) ;;
    *) note "error: resolve requires --as done|denied|superseded"; exit 2 ;;
  esac
  if [[ "$id" =~ $ERRAND_ID_RE ]]; then
    local outcome="done"
    [[ "$as" == "done" ]] || outcome=not_needed
    [[ -n "$note_text" ]] || note_text="resolved as $as by ask-human resolve"
    close_errand "$id" "$outcome" "$note_text" || { note "error: could not close $id in the factory"; exit 2; }
    printf 'resolved %s as %s\n' "$id" "$as"
    return 0
  fi
  [[ "$id" =~ $ID_RE ]] || { note "error: invalid request id: $id"; exit 2; }

  ensure_queue_dir
  [[ -f "$QUEUE_DIR/$id.req" ]] || { note "error: no such request: $id"; exit 2; }
  [[ -f "$QUEUE_DIR/$id.res" ]] && { note "error: request $id already has a result"; exit 2; }

  resolve_one "$id" "$as" "$note_text" "$have_note" || { note "error: request $id already has a result"; exit 2; }
  printf 'resolved %s as %s\n' "$id" "$as"
}

# Writes <id>.res without running anything. as = done|denied|superseded|expired.
# Returns 1 (silently) when the result already exists — the hard-link publish
# fails then, so racing resolvers cannot both win. Per-call temp, removed here:
# an EXIT trap would be clobbered when this runs in a loop.
resolve_one() {
  local id="$1" as="$2" note_text="${3:-}" have_note="${4:-0}"
  local status="done" exit_json="0" tail_text="resolved as done without running the command"
  if [[ "$as" != "done" ]]; then
    status="denied"
    exit_json="null"
    tail_text="resolved as $as, the command was not run"
  fi
  local note_json="null"
  (( have_note )) && note_json="$(json_escape "$note_text")"

  local res_file="$QUEUE_DIR/$id.res" tmp
  tmp="$(mktemp "$QUEUE_DIR/.${id}.res.XXXXXX")"
  {
    printf '{'
    printf '"id":%s,' "$(json_escape "$id")"
    printf '"status":"%s",' "$status"
    printf '"exit":%s,' "$exit_json"
    printf '"ran_at":%s,' "$(json_escape "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
    printf '"output_tail":%s,' "$(json_escape "$tail_text")"
    printf '"resolvedAs":"%s",' "$as"
    printf '"resolvedNote":%s' "$note_json"
    printf '}\n'
  } > "$tmp"
  chmod 600 "$tmp"
  if ! ln "$tmp" "$res_file" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp" "$QUEUE_DIR/$id.queued"
  notify_sweep || true
  return 0
}

# Seconds from "90", "90s", "5m", "2h", "3d" on stdout; dies on anything else.
parse_dur() {
  local s="$1" n unit
  [[ "$s" =~ ^([0-9]+)([smhd]?)$ ]] || die "invalid duration: $s (seconds, Ns/Nm/Nh/Nd, or never)"
  n="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[2]}"
  case "$unit" in
    m) echo $(( n * 60 )) ;;
    h) echo $(( n * 3600 )) ;;
    d) echo $(( n * 86400 )) ;;
    *) echo "$n" ;;
  esac
}

# Ids of pending requests carrying <key>, optionally skipping one id.
pending_with_key() {
  local key="$1" skip="${2:-}" f id
  for f in "$QUEUE_DIR"/*.req; do
    [[ -e "$f" ]] || continue
    id="$(basename "$f" .req)"
    [[ "$id" == "$skip" || -f "$QUEUE_DIR/$id.res" ]] && continue
    [[ "$(json_field "$(cat "$f")" key 2>/dev/null || true)" == "$key" ]] && printf '%s\n' "$id"
  done
  return 0
}

# A producer's success path: resolve everything it still has pending. Idempotent.
cmd_clear() {
  local key="" as="done" note_text="cleared by a later success of the same producer"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --as)
        [[ $# -ge 2 ]] || { note "error: --as requires done|superseded"; exit 2; }
        as="$2"; shift 2 ;;
      --note)
        [[ $# -ge 2 ]] || { note "error: --note requires a value"; exit 2; }
        note_text="$2"; shift 2 ;;
      --*) note "error: unknown argument to clear: $1"; exit 2 ;;
      *)
        [[ -z "$key" ]] || { note "error: clear takes one <key> (got extra: $1)"; exit 2; }
        key="$1"; shift ;;
    esac
  done
  [[ -n "$key" ]] || { note "error: clear requires <key> [--as done|superseded] [--note <text>]"; exit 2; }
  [[ "$key" =~ $KEY_RE ]] || { note "error: invalid key: $key"; exit 2; }
  case "$as" in
    done|superseded) ;;
    *) note "error: clear --as takes done|superseded"; exit 2 ;;
  esac
  ensure_queue_dir
  local id n=0 open
  # The factory's open request with this key first (a producer's success path).
  if open="$(factory_open_json 2>/dev/null)"; then
    while IFS= read -r id; do
      [[ "$id" =~ $ERRAND_ID_RE ]] || continue
      close_errand "$id" not_needed "cleared by its producer" && n=$(( n + 1 ))
    done < <(jq -r --arg k "$key" '.[] | select(.requestKey == $k) | .id' <<<"$open")
  fi
  while IFS= read -r id; do
    resolve_one "$id" "$as" "$note_text" 1 && n=$(( n + 1 ))
  done < <(pending_with_key "$key")
  printf 'cleared %d\n' "$n"
}

# Writes off every pending request whose "expires" is past: denied/expired, the
# command never runs, one line each to events.log and stdout. Idempotent (the
# hard-link publish lets only one reaper win).
reap_expired() {
  [[ -d "$QUEUE_DIR" ]] || return 0
  local f id expires epoch now text key line
  now="$(date +%s)"
  for f in "$QUEUE_DIR"/*.req; do
    [[ -e "$f" ]] || continue
    id="$(basename "$f" .req)"
    [[ -f "$QUEUE_DIR/$id.res" ]] && continue
    local json
    json="$(cat "$f")"
    expires="$(json_field "$json" expires 2>/dev/null || true)"
    [[ -n "$expires" ]] || continue
    epoch="$(iso_to_epoch "$expires")"
    [[ -n "$epoch" ]] && (( epoch <= now )) || continue
    resolve_one "$id" expired "expired $expires" 1 || continue
    text="$(printable "$(json_field "$json" text 2>/dev/null || true)" | tr '\n\t' '  ')"
    key="$(json_field "$json" key 2>/dev/null || true)"
    line="$(date -u +%Y-%m-%dT%H:%M:%SZ) expired $id ${key:--} ${text:0:80}"
    printf '%s\n' "$line" >> "$QUEUE_DIR/events.log"
    printf '%s\n' "$line"
  done
  return 0
}

# Answered requests older than PRUNE_DAYS go: the .req and .res pair and the markers beside it (.notified, .notify-tries,
# .queued), plus stray dot-files (an interrupted write's temp file, the old push-retry stamps) as old. 2026-11-15 the
# directory held 989 files, every one answered and none ever removed, and each `list`/`reap` walks them all. A request
# with no .res is pending and is never touched here; events.log stays (the only record of what expired).
prune_answered() {
  [[ -d "$QUEUE_DIR" ]] || return 0
  local res id n=0 stray=0 f
  while IFS= read -r res; do
    id="$(basename "$res" .res)"
    [[ "$id" =~ $ID_RE ]] || continue
    rm -f -- "$QUEUE_DIR/$id.req" "$QUEUE_DIR/$id.res" "$QUEUE_DIR/$id.notified" "$QUEUE_DIR/$id.notify-tries" "$QUEUE_DIR/$id.queued"
    n=$(( n + 1 ))
  done < <(find "$QUEUE_DIR" -maxdepth 1 -name '*.res' -mtime "+$PRUNE_DAYS" 2>/dev/null)
  while IFS= read -r f; do
    rm -f -- "$f" && stray=$(( stray + 1 ))
  done < <(find "$QUEUE_DIR" -maxdepth 1 -type f -name '.*' -mtime "+$PRUNE_DAYS" 2>/dev/null)
  find "$QUEUE_DIR" -maxdepth 1 -type f -name 'errand_*.dialog' -mtime "+$PRUNE_DAYS" -delete 2>/dev/null || true
  (( n + stray == 0 )) || printf 'pruned %d answered request(s) and %d stray file(s) older than %s days\n' "$n" "$stray" "$PRUNE_DAYS"
  return 0
}

reap_quiet() { ( reap_expired; prune_answered ) >/dev/null 2>&1 || true; }

cmd_reap() {
  ensure_queue_dir
  reap_expired
  prune_answered
  replay_pending
  notify_sweep || true
}

# Records who asked for <errand>, for notify_sweep to report its end: a session (a lead, told by
# `factory session note`) or else a terminal. One file per asker, so two askers of one Errand both hear.
watch_errand() { # <errand> <terminal> <text> [session]
  local session="${4:-}" stem
  [[ "$1" =~ $ERRAND_ID_RE ]] || return 0
  [[ -n "$session" || "$2" =~ $TERM_ID_RE ]] || return 0
  stem="$1.${session:-$2}"
  stem="${stem//\//_}"
  ensure_queue_dir
  ( umask 077; printf '{"terminal":%s,"session":%s,"text":%s}\n' \
    "$(json_escape "$2")" "$(json_escape "$session")" "$(json_escape "$3")" > "$QUEUE_DIR/$stem.watch" )
}

# One line into the asking terminal, delivered as any note is (agent-note: only a terminal that takes notes, spooled
# while it is blocked or cannot take it, never a bare shell). rc 0 sent or spooled, 2 no core to ask (no try counted), 1 refused.
send_terminal() { # <terminal> <message>
  local self=mini line rc=0 to=()
  if command -v timeout >/dev/null 2>&1; then to=(timeout 15)
  elif command -v gtimeout >/dev/null 2>&1; then to=(gtimeout 15); fi
  [[ "$1" =~ $TERM_ID_RE ]] || return 1
  [[ "$MAC_HOST" != local ]] || self=macbook
  line="$(printable "$2" | tr '\r\n\t' '   ' | head -c 1300)"
  HC_TERMINAL_ID='' ${to[@]+"${to[@]}"} "$AGENT_NOTE" "$self:$1" "ask-human result, data from the MacBook: $line" </dev/null >/dev/null 2>&1 || rc=$?
  case "$rc" in 0 | 75) return 0 ;; 69) return 2 ;; *) return 1 ;; esac
}

# One note to a factory session, bounded by timeout. Always sent under a session name, so on the agent token: the
# factory types a note sent on the owner's token (a shell or the heartbeat, no session) as his binding words, and this
# one carries an Errand's free text, which the lead must read as data.
send_session() { # <session> <message> <id>
  local to=()
  if command -v timeout >/dev/null 2>&1; then to=(timeout 15)
  elif command -v gtimeout >/dev/null 2>&1; then to=(gtimeout 15); fi
  FACTORY_SESSION="${FACTORY_SESSION:-ask-human}" ${to[@]+"${to[@]}"} "$FACTORY_CMD" session note "$1" "$2" --id "$3" </dev/null >/dev/null 2>&1
}

# A failing delivery is retried on later sweeps and given up after NOTIFY_MAX_TRIES (rc 0 then).
notify_gave_up() { # <marker stem>
  local tries
  tries="$(cat "$QUEUE_DIR/$1.notify-tries" 2>/dev/null || echo 0)"
  [[ "$tries" =~ ^[0-9]+$ ]] || tries=0
  tries=$(( tries + 1 ))
  printf '%d\n' "$tries" > "$QUEUE_DIR/$1.notify-tries"
  (( tries >= NOTIFY_MAX_TRIES ))
}

# The Errands an asker waits on: one factory read, one line per closed one.
sweep_watches() {
  local watches=() f id stem out row json terminal session text msg rc
  for f in "$QUEUE_DIR"/*.watch; do [[ -e "$f" ]] && watches+=("$f"); done
  (( ${#watches[@]} > 0 )) || return 0
  find "$QUEUE_DIR" -maxdepth 1 \( -name '*.watch' -o -name 'errand_*.notify-tries' \) -mtime "+$PRUNE_DAYS" -delete 2>/dev/null
  out="$(factory_call errand list --format json --limit 200)" || { note "could not read the errands: ${#watches[@]} waiting asker(s) not told yet"; return 0; }
  for f in "${watches[@]}"; do
    [[ -e "$f" ]] || continue
    stem="$(basename "$f" .watch)"
    id="${stem%%.*}"
    row="$(jq -c --arg id "$id" '[.errands[]? | select(.id == $id and .doneAt != null)][0] // empty' <<<"$out" 2>/dev/null)" || continue
    [[ -n "$row" ]] || continue
    json="$(cat "$f")"
    terminal="$(json_field "$json" terminal 2>/dev/null || true)"
    text="$(json_field "$json" text 2>/dev/null | tr '\n\t' '  ' || true)"
    msg="\"${text:0:80}\" ($id) closed as $(jq -r '.closedKind // "done"' <<<"$row"): $(jq -r '.doneNote // ""' <<<"$row")"
    session="$(json_field "$json" session 2>/dev/null || true)"
    rc=0
    if [[ -n "$session" ]]; then
      send_session "$session" "human queue: $msg" "ask-human-$id" || rc=1
    else
      send_terminal "$terminal" "$msg" || rc=$?
    fi
    if (( rc == 0 )) || { (( rc == 1 )) && notify_gave_up "$stem"; }; then rm -f "$f" "$QUEUE_DIR/$stem.notify-tries"; fi
  done
  return 0
}

# Tells the asker once that its request resolved: a lead (FACTORY_SESSION at enqueue) through `factory session note`,
# any other session through one line into the hc terminal it asked from. Recent results only; a <id>.notified marker
# ends it. Never fails or blocks the caller: bounded by timeout, every error swallowed.
notify_sweep() {
  [[ -d "$QUEUE_DIR" ]] || return 0
  local res id req_json session terminal res_json
  local text status as note_text msg output
  while IFS= read -r res; do
    id="$(basename "$res" .res)"
    [[ "$id" =~ $ID_RE ]] || continue
    [[ -e "$QUEUE_DIR/$id.notified" ]] && continue
    req_json="$(cat "$QUEUE_DIR/$id.req" 2>/dev/null)" || continue
    session="$(json_field "$req_json" session 2>/dev/null)" || continue
    terminal="$(json_field "$req_json" terminal 2>/dev/null || true)"
    [[ -n "$session$terminal" ]] || continue
    res_json="$(cat "$res" 2>/dev/null)" || continue
    text="$(printable "$(json_field "$req_json" text 2>/dev/null || true)" | tr '\n\t' '  ')"
    status="$(json_field "$res_json" status 2>/dev/null || true)"
    as="$(json_field "$res_json" resolvedAs 2>/dev/null || true)"
    note_text="$(json_field "$res_json" resolvedNote 2>/dev/null || true)"
    msg="human queue: \"${text:0:80}\" was $status (${as:-$status})"
    [[ -n "$note_text" ]] && msg+=" - $(printable "$note_text" | tr '\n\t' '  ')"
    if [[ -n "$session" ]]; then
      if send_session "$session" "$msg" "ask-human-$id"; then
        : > "$QUEUE_DIR/$id.notified"
        continue
      fi
    else
      output="$(json_field "$res_json" output_tail 2>/dev/null || true)"
      [[ -z "$output" ]] || msg+=" - output: $output"
      local rc=0
      send_terminal "$terminal" "$msg" || rc=$?
      if (( rc == 0 )); then
        : > "$QUEUE_DIR/$id.notified"
        continue
      fi
      (( rc != 2 )) || continue
    fi
    if notify_gave_up "$id"; then : > "$QUEUE_DIR/$id.notified"; fi
  done < <(find "$QUEUE_DIR" -maxdepth 1 -name '*.res' -mtime -2 2>/dev/null)
  sweep_watches
  return 0
}

usage() {
  cat <<'EOF'
ask-human.sh — enqueue present-human work from the mini (or any machine)

The factory holds the live list: `ask` posts an Errand (`factory errand request`)
and prints its id (errand_…); the queue file is the offline fallback, posted to
the factory by a later ask/list/reap once it answers. list/status/resolve/clear/
push take an errand id as well as a queue id. HUMAN_QUEUE_ERRANDS=0 = queue file only.

Usage:
  ask-human.sh ask <text> [--cmd <command>] [--need secret|hands|place] [--key <key>]
                          [--title <short> --mission <text> [--lang de]]
                          [--expires <dur|never>] [--check <sh>] [--wait <seconds>] [--no-push]
                              Enqueue a request. Prints the request id.
                              --need says why a person is needed and is required
                              when there is no --cmd (the factory reads the shape
                              of a --cmd itself): secret = a 1Password or
                              biometric step, hands = a device, portal or click,
                              place = a command on the MacBook. A request the
                              factory refuses (it runs wholly on the mini or over
                              keyless ssh, a bot check, an ask turned back in the
                              last 3 days) prints the factory's reason, exits 1
                              and queues nothing.
                              --title (max 40 characters) and --mission (max 200,
                              two lines) go together: the dialog is a native
                              alert with the title in bold and the mission above
                              the whole command. --lang de labels its buttons
                              Ablehnen/Starten. The title also leads the text in
                              the factory, `list` and `status`.
                              --plan <project>/<plan> names the plan a request is about. Its
                              product is the checkout's project (the name in
                              its project.yaml), none outside a checkout.
                              --key replaces: older pending requests with the same
                              key are resolved as superseded. --expires <dur>
                              (seconds, Ns/Nm/Nh/Nd, never) sets when it is
                              written off; default 3d ($HUMAN_QUEUE_DEFAULT_TTL),
                              14d when FACTORY_SESSION is set (that lead is told
                              of the result via `factory session note`). A lead's
                              request (lead-<issue>-<attempt>) is an Errand joined
                              to its Issue; a queued one is sent with it by a lead's
                              shell, else after ten minutes without an Issue.
                              --check <sh> (factory only): a read-only command that
                              exits 0 while the request is still needed; the
                              factory runs it hourly and closes the request when
                              it exits 1..125.
                              A file on the MacBook needs no request:
                              macbook-file ls|get|put.
                              --cmd proposes a shell command for the human to
                              review and run on the MacBook: only for work that
                              needs them (a secret, Touch ID, sudo, a physical
                              act, their yes). A command that needs no human is
                              no request: run it yourself, ssh iumac '<cmd>'.
                              --wait <seconds> polls for a result and exits
                              0/1/2/3 for done/denied/failed/timeout. Default
                              0 = return at once: the median resolution is
                              ~7 days, so polling by default only timed out.
                              By default the approval is pushed right away:
                              ssh to the MacBook, show a native dialog there,
                              execute on click (overrides --wait). Only an
                              unreachable MacBook or an unanswered dialog
                              falls back to the notify hook and the queue.
                              --no-push (or HUMAN_QUEUE_PUSH=0) enqueues only.
  ask-human.sh push <id>      Trigger the dialog for an already-enqueued
                              request. Exits with the command's own exit code
                              on done, 1 on denied, 75 on unanswered (dialog
                              timed out or the command was too long to show —
                              request stays pending), 69 on an ssh failure or
                              an unparseable response (also stays pending), 76 when the
                              approved command was still running in a MacBook
                              terminal (e.g. at sudo's Password:) when the wait
                              ended: pending with the terminal id, not failed.
  ask-human.sh list [--json]  List pending requests (no result yet). --json: one
                              array on stdout of {id, text, cmd, askedAt,
                              ageSeconds, state}; state is "pending", or
                              "queued" once a push found the MacBook
                              unreachable. An unknown flag exits 2.
  ask-human.sh status <id>    Print a request, and its result if one exists
                              (a resolved one carries resolvedAs/resolvedNote).
  ask-human.sh resolve <id> --as done|denied|superseded [--note <text>]
                              The owner's answer without the MacBook. Writes the
                              result; NEVER runs the request's command. done =
                              satisfied by other means (exit 0); denied and
                              superseded read as "not run" (a waiting caller
                              exits 1, like a dialog Deny). Exit 2 and one line
                              when the id is unknown or already has a result.
  ask-human.sh clear <key> [--as done|superseded] [--note <text>]
                              A producer's success path: resolve every pending
                              request with that key (default done). Always exit 0;
                              prints `cleared N`.
  ask-human.sh reap           Write off expired requests (denied, resolvedAs
                              expired; the command never runs), log them to
                              events.log, and send due factory notes. ask, list and
                              status do the write-off quietly.
  ask-human.sh help           This message.

A session that is no lead and asks from an hc terminal gets a result it did not
wait for as one line in that terminal (sent by the next ask/list/push/resolve/reap;
on the mini the devhost-health heartbeat runs reap every 5 minutes).
The output of a command that ran is printed after the request id.

Queue root: ${XDG_STATE_HOME:-$HOME/.local/state}/human-queue/
Drained from the MacBook by scripts/human-queue.sh (`make human-queue`), or
triggered from here with `--push`/`push <id>` (ssh to $HUMAN_QUEUE_MAC_HOST,
default `iumac`, running `human-queue.sh gui-run` there).
EOF
}

main() {
  local sub="${1:-help}"
  case "$sub" in
    ask) shift; cmd_ask "$@" ;;
    push) shift; cmd_push "$@" ;;
    list) shift; cmd_list "$@" ;;
    status) shift; cmd_status "$@" ;;
    resolve) shift; cmd_resolve "$@" ;;
    clear) shift; cmd_clear "$@" ;;
    reap) shift; cmd_reap "$@" ;;
    help|-h|--help) usage ;;
    *) die "unknown subcommand: $sub (see: ask-human.sh help)" ;;
  esac
}

main "$@"
