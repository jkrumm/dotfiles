#!/bin/bash
# iumac-gate.sh — the forced command behind the mini->iumac key: a dispatcher with a shell fallback.
#
# config/ssh/authorized_keys.iumac pins this script with `command=`, so every
# connection that key makes lands here with the requested command in
# $SSH_ORIGINAL_COMMAND. A known verb runs its one fixed action (reachability
# probe, human-queue dialogs, notifications, claude re-login with its
# callback-port forward and code dialog, account snapshots, a dotfiles
# pull, the Herdr glance and claude-account pulls, agent notes, a read-only
# report, a repo fast-forward, usage-tracker and macbook-proof pulls, listing,
# fetching and dropping files). Anything else runs as given:
# `ssh iumac '<cmd>'` runs any command in the login shell, and an empty command
# (`ssh -t iumac`) opens an interactive one. This is not an access boundary: the
# tailnet ACL decides who reaches the door.
#
# Rules:
#   - a request is a verb only when it holds no shell metacharacter (the two
#     iu-portal scrape literals are matched verbatim first) and word 1 names one;
#     it is then split with `read -ra`, its arguments validated, never evaluated;
#   - a verb with arguments it does not take -> "refused: <verb>" on stderr,
#     exit 126 (`true` and `rsync` are also programs: any other form of them
#     goes to the shell);
#   - a verb never inherits an agent socket (unset first); the shell keeps the
#     one the connection brought (`ssh -A`);
#   - one log line per connection (verb or `shell`, allow/refuse, never
#     arguments or stdin; a file transfer adds its direction, never a path or a
#     file name) in ~/Library/Logs/iumac-gate.log.
#
# Test seams (tests only; sshd never sets them): IUMAC_GATE_HOME replaces $HOME
# for every path below so a temp tree of stub scripts can stand in for the real
# repo; IUMAC_GATE_RSYNC / IUMAC_GATE_GIT replace the rsync and git binaries; IUMAC_GATE_IOREG replaces ioreg (the `in-use` probe); IUMAC_GATE_REPORT_TIMEOUT /
# IUMAC_GATE_PULL_TIMEOUT replace the `report` (60 s) and `repo-pull` (300 s) limits; IUMAC_GATE_SSH / IUMAC_GATE_MINI_HOST /
# IUMAC_GATE_LSOF stand in for the ssh binary, its mini alias and lsof of `login-forward`, IUMAC_GATE_FORWARD_MAX (3600 s) is its
# helper timeout, SHELL (which sshd sets) is the fallback's shell, IUMAC_GATE_HC / IUMAC_GATE_PYTHON stand in for hc and /usr/bin/python3 of the file verbs, IUMAC_GATE_DIALOG_SECONDS (900) the one of `login-code`, IUMAC_GATE_ACTIVE_MAX (300 s) the input idle time
# under which the MacBook counts as in use.
#
# Runs on the MacBook under /bin/bash 3.2: no associative arrays, no mapfile.

# Verbs run without an agent socket; run_shell puts back the one the connection brought.
AGENT_SOCK="${SSH_AUTH_SOCK-}"
unset SSH_AUTH_SOCK

H="${IUMAC_GATE_HOME:-$HOME}"
raw="${SSH_ORIGINAL_COMMAND:-}"
LOG="$H/Library/Logs/iumac-gate.log"

log() { # <verb> <allow|refuse> — best effort, never fails the command
  {
    mkdir -p "$H/Library/Logs"
    printf '%s %s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$1" "$2" >>"$LOG"
    local n
    n=$(wc -l <"$LOG")
    if [ "${n:-0}" -gt 2000 ]; then
      tail -n 500 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
  } >/dev/null 2>&1 || true
}

refuse() { # <verb> — a known verb with arguments it does not take
  log "$1" refuse
  printf 'refused: %s\n' "$1" >&2
  exit 126
}

# Anything that is not a verb runs as given; an empty command is an interactive login shell.
run_shell() {
  log shell allow
  [ -z "$AGENT_SOCK" ] || export SSH_AUTH_SOCK="$AGENT_SOCK"
  local sh="${SHELL:-/bin/zsh}"
  [ -n "$raw" ] || exec "$sh" -l
  exec "$sh" -lc "$raw"
}

# run_limited <seconds> <command...> — run it with stderr merged into stdout, stdin closed, a time limit and the output
# cut to 64 KB; sets LIMITED_RC (124 on the time limit). The watchdog has no stdio, so ssh never waits on it.
run_limited() {
  local secs="$1" out pid wd
  shift
  out="$(mktemp "${TMPDIR:-/tmp}/iumac-gate.XXXXXX")" || {
    LIMITED_RC=1
    return
  }
  "$@" >"$out" 2>&1 </dev/null &
  pid=$!
  (
    sleep "$secs"
    kill -0 "$pid" 2>/dev/null || exit 0
    : >"$out.timeout"
    pkill -TERM -P "$pid" 2>/dev/null
    kill -TERM "$pid" 2>/dev/null
    sleep 2
    pkill -KILL -P "$pid" 2>/dev/null
    kill -KILL "$pid" 2>/dev/null
  ) >/dev/null 2>&1 </dev/null &
  wd=$!
  wait "$pid" 2>/dev/null
  LIMITED_RC=$?
  pkill -P "$wd" 2>/dev/null
  kill "$wd" 2>/dev/null
  wait "$wd" 2>/dev/null
  if [ -e "$out.timeout" ]; then
    LIMITED_RC=124
    rm -f "$out.timeout"
  fi
  head -c 65536 "$out"
  # A cut or newline-less output must not swallow the caller's own last line.
  LIMITED_NEEDNL=0
  if [ -s "$out" ] && [ "$(head -c 65536 "$out" | tail -c 1 | wc -l | tr -d ' ')" -eq 0 ]; then LIMITED_NEEDNL=1; fi
  rm -f "$out"
}

[ -n "$raw" ] || run_shell

# --- iu-portal scrape (usage-tracker): exact literals, they contain `&&` ----
SCRAPE='cd ~/.local/share/iu-portal/tool && bun scrape.ts daily monthly'
if [ "$raw" = "$SCRAPE" ] || [ "$raw" = "$SCRAPE --no-latest" ]; then
  log iu-scrape allow
  export PATH="$H/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
  cd "$H/.local/share/iu-portal/tool" || exit 1
  if [ "$raw" = "$SCRAPE" ]; then
    exec bun scrape.ts daily monthly
  fi
  exec bun scrape.ts daily monthly --no-latest
fi

# --- a shell command is never a verb ------------------------------------------
nl=$'\n'
cr=$'\r'
case "$raw" in
  *[\;\&\|\`\$\(\)\<\>\\\"\']* | *"$nl"* | *"$cr"*) run_shell ;;
esac

read -ra words <<<"$raw"
verb="${words[0]:-}"
argc=${#words[@]}

# --- in-use -------------------------------------------------------------------------------------------------------
# 0 = the screen is locked, or cannot be read.
screen_locked() {
  local out
  out="$("${IUMAC_GATE_IOREG:-/usr/sbin/ioreg}" -n Root -d1 -a 2>/dev/null)" || return 0
  [ -n "$out" ] || return 0
  printf '%s' "$out" | tr -d '\n\t ' | grep -q '<key>CGSSessionScreenIsLocked</key><true/>'
}

# Seconds since the last keyboard or mouse input (HIDIdleTime is nanoseconds); rc 1 when it cannot be read.
idle_seconds() {
  local out ns
  out="$("${IUMAC_GATE_IOREG:-/usr/sbin/ioreg}" -c IOHIDSystem 2>/dev/null)" || return 1
  ns="$(printf '%s' "$out" | sed -n 's/.*"HIDIdleTime" = \([0-9][0-9]*\).*/\1/p' | head -n 1)"
  [ -n "$ns" ] || return 1
  printf '%s' "$((ns / 1000000000))"
}

# The MacBook as its owner uses it: active (screen unlocked and input within IUMAC_GATE_ACTIVE_MAX seconds), idle (no recent
# input, or the idle time cannot be read) or locked. The `in-use` verb prints it.
in_use_state() {
  local idle
  if screen_locked; then echo locked; return; fi
  idle="$(idle_seconds)" || { echo idle; return; }
  if [ "$idle" -lt "${IUMAC_GATE_ACTIVE_MAX:-300}" ]; then echo active; else echo idle; fi
}

# git over https with no ssh identity, no agent and no prompt: an ssh remote of github.com is read over https instead.
https_only_git_env() {
  export GIT_SSH_COMMAND=/usr/bin/false GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_COUNT=2
  export GIT_CONFIG_KEY_0="url.https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="git@github.com:"
  export GIT_CONFIG_KEY_1="url.https://github.com/.insteadOf" GIT_CONFIG_VALUE_1="ssh://git@github.com/"
}

# --- files ---------------------------------------------------------------------------------------------------------
# `file-ls`, `file-get`, `file-put`: the mini lists, copies and adds files anywhere on this MacBook (`macbook-file` there),
# with no dialog. Path and data travel on stdin, so a name may hold anything; scripts/lib/macbook-file-serve.py does the
# work. macOS privacy keeps Documents, Desktop, Downloads and other volumes from sshd (no Full Disk Access), so ls, get and
# a put outside the inbox run through the MacBook's core (`hc exec`, covered by Herdr Core.app's grant). `hc exec` carries
# at most 8 MB each way: get has the helper copy into a staging folder outside the protected ones and streams that as a tar
# from here, put receives the tar into staging here and the helper moves it into place. A put into the inbox needs no core.
# A put never replaces a file. Exit 126 refused, 99 core not up, 1 failed. The log gets verb, result and direction, never
# a path or a name.

meta_field() { # <key> — from the helper's meta file
  sed -n "s/^$1=//p" "$FILE_STAGE/meta" 2>/dev/null | head -n 1
}

file_stop() { # <exit> <result word> <direction> [detail]
  log "$verb" "$2 dir=$3"
  case "$1" in 126) printf 'refused: %s\n' "$verb" >&2 ;; *) printf 'failed: %s\n' "$verb" >&2 ;; esac
  printf 'reason: %s%s\n' "${2#*:}" "${4:+: $4}" >&2
  exit "$1"
}

file_failed() { # <helper exit> <direction>
  local reason
  reason="$(meta_field reason)"
  case "$reason" in '' | *[!a-z]*) file_stop 1 fail:error "$2" "exit $1" ;; esac
  [ "$1" -ne 126 ] || file_stop 126 "refuse:$reason" "$2" "$(meta_field detail)"
  file_stop 1 "fail:$reason" "$2" "$(meta_field detail)"
}

# Never start a core from ssh: any hc call would, so the check comes first.
need_core() { # <direction>
  bash "$H/SourceRoot/dotfiles/scripts/lib/core-up.sh" >/dev/null 2>&1 </dev/null || file_stop 99 fail:core-down "$1" "open the Herdr app on the MacBook"
}

file_verb() {
  local op="${verb#file-}" dir=out helper stage_root rc name skipped py hc
  [ "$op" != put ] || dir=in
  helper="$H/SourceRoot/dotfiles/scripts/lib/macbook-file-serve.py"
  py="${IUMAC_GATE_PYTHON:-/usr/bin/python3}"
  hc="${IUMAC_GATE_HC:-$H/.local/bin/hc}"
  [ -r "$helper" ] || file_stop 1 fail:nohelper "$dir"
  stage_root="$H/.local/share/macbook-file/stage"
  (umask 077 && mkdir -p "$stage_root") || file_stop 1 fail:stage "$dir"
  # What a killed transfer left behind.
  find "$stage_root" -mindepth 1 -maxdepth 1 -type d -mmin +1440 -exec rm -rf {} + 2>/dev/null
  FILE_STAGE="$(mktemp -d "$stage_root/XXXXXXXX")" || file_stop 1 fail:stage "$dir"
  trap 'rm -rf "$FILE_STAGE"' EXIT
  trap 'exit 143' TERM HUP INT
  if [ "$op" = put ]; then
    "$py" -I "$helper" receive --home "$H" --stage "$FILE_STAGE"
    rc=$?
    [ "$rc" -eq 0 ] || file_failed "$rc" "$dir"
    if [ "$(meta_field where)" = inbox ]; then
      "$py" -I "$helper" place --home "$H" --stage "$FILE_STAGE" >"$FILE_STAGE/out"
    else
      need_core "$dir"
      "$hc" exec --timeout 600 -- "$py" -I "$helper" place --home "$H" --stage "$FILE_STAGE" >"$FILE_STAGE/out" </dev/null
    fi
    rc=$?
  else
    need_core "$dir"
    "$hc" exec -i --timeout 600 -- "$py" -I "$helper" "$op" --home "$H" --stage "$FILE_STAGE" >"$FILE_STAGE/out"
    rc=$?
  fi
  [ "$rc" -eq 0 ] || file_failed "$rc" "$dir"
  if [ "$op" = get ]; then
    name="$(meta_field name)"
    [ -n "$name" ] || file_stop 1 fail:error "$dir" "no name"
    skipped="$(meta_field skipped)"
    case "$skipped" in '' | 0) ;; *) printf 'note: %s links or special files skipped\n' "$skipped" >&2 ;; esac
    COPYFILE_DISABLE=1 /usr/bin/tar --no-xattrs -C "$FILE_STAGE/payload" -cf - "./$name" || file_stop 1 fail:stream "$dir"
  else
    cat "$FILE_STAGE/out"
  fi
  log "$verb" "allow dir=$dir"
  exit 0
}

RELOGIN_ID_RE='^[a-z0-9_-]+$'

case "$verb" in
  true)
    [ "$argc" -eq 1 ] || run_shell
    log "$verb" allow
    exit 0
    ;;

  gui-run)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    exec bash "$H/SourceRoot/dotfiles/scripts/human-queue.sh" gui-run
    ;;

  notify)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    IFS= read -r title || true
    text="$(head -c 4000 | tr '\n' ' ')"
    title="$(printf '%s' "${title:-}" | head -c 4000 | tr -d '\000-\037\177')"
    text="$(printf '%s' "$text" | tr -d '\000-\037\177')"
    title="${title:0:100}"
    text="${text:0:400}"
    # Same fixed script claude-relogin.sh uses; title/text travel as argv only.
    printf '%s\n' 'on run argv
  display notification (item 2 of argv) with title (item 1 of argv)
end run' | exec osascript - "$title" "$text"
    ;;

  open-url)
    [ "$argc" -eq 1 ] || refuse "$verb"
    IFS= read -r app || true
    IFS= read -r url || true
    [[ "$url" =~ ^https://[^[:space:]]+$ ]] || refuse "$verb"
    if [ -n "$app" ]; then
      [[ "$app" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,60}$ ]] || refuse "$verb"
      log "$verb" allow
      exec open -a "$app" "$url"
    fi
    log "$verb" allow
    exec open "$url"
    ;;

  in-use)
    # active | idle | locked: whether the MacBook is in use (unlocked, input within IUMAC_GATE_ACTIVE_MAX seconds). Read only.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    in_use_state
    exit 0
    ;;

  login-forward)
    # The mini's login finishes on the approve click: the browser here calls back to localhost:<port>, where the mini's
    # `claude auth login` listens. This opens a forward of exactly that port, 127.0.0.1 here to 127.0.0.1 on the mini
    # (our own key to the mini, never the caller's), opens the approval page in the account's browser and holds the
    # forward until stdin closes (the login is over: the mini closes the pipe) or IUMAC_GATE_FORWARD_MAX seconds pass.
    # stdin: app (may be empty), port, URL. Prints "forwarded" once it is up and the page is open; any failure prints
    # "failed: <word>" and exits 1, which tells the mini to use the code dialog instead.
    [ "$argc" -eq 1 ] || refuse "$verb"
    IFS= read -r app || true
    IFS= read -r port || true
    IFS= read -r url || true
    [[ "$url" =~ ^https://[^[:space:]]+$ ]] || refuse "$verb"
    [[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$port" -ge 1024 ] && [ "$port" -le 65535 ] || refuse "$verb"
    redir_re='[?&]redirect_uri=http(%3[Aa]|:)(%2[Ff]|/)(%2[Ff]|/)(localhost|127\.0\.0\.1)(%3[Aa]|:)([0-9]{1,5})(%2[Ff]|/|&|$)'
    [[ "$url" =~ $redir_re ]] && [ "${BASH_REMATCH[6]}" = "$port" ] || refuse "$verb"
    if [ -n "$app" ]; then
      [[ "$app" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,60}$ ]] || refuse "$verb"
    fi
    log "$verb" allow
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    LSOF="${IUMAC_GATE_LSOF:-/usr/sbin/lsof}"
    if "$LSOF" -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
      echo "failed: port-busy"
      exit 1
    fi
    # No ControlMaster: a forward added to a shared master would outlive this verb.
    "${IUMAC_GATE_SSH:-ssh}" -N -o BatchMode=yes -o ConnectTimeout=8 -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 \
      -o ServerAliveCountMax=3 -o ControlMaster=no -o ControlPath=none \
      -L "127.0.0.1:$port:127.0.0.1:$port" "${IUMAC_GATE_MINI_HOST:-mini}" </dev/null >/dev/null 2>&1 &
    fpid=$!
    trap 'kill "$fpid" 2>/dev/null' EXIT
    trap 'exit 143' TERM HUP INT
    up=0
    i=0
    while [ "$i" -lt 50 ]; do
      kill -0 "$fpid" 2>/dev/null || break
      if "$LSOF" -nP -a -p "$fpid" -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then up=1; break; fi
      sleep 0.2
      i=$((i + 1))
    done
    if [ "$up" -ne 1 ]; then
      echo "failed: forward"
      exit 1
    fi
    # stdin stays ours: it is how the mini says the login is over
    if [ -n "$app" ]; then open -a "$app" "$url" </dev/null || { echo "failed: open"; exit 1; }
    else open "$url" </dev/null || { echo "failed: open"; exit 1; }; fi
    echo forwarded
    deadline=$(($(date +%s) + ${IUMAC_GATE_FORWARD_MAX:-3600}))
    while kill -0 "$fpid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do
      # bash 3.2 answers a timeout like an EOF (rc 1): only a read that came back at once is the end of stdin
      t0=$(date +%s)
      if ! IFS= read -r -t 2 _held; then
        [ "$(($(date +%s) - t0))" -ge 2 ] || break
      fi
    done
    exit 0
    ;;

  login-code)
    # The code dialog, for a mini login whose callback cannot be forwarded: a native text field on this MacBook. stdin:
    # the account id. Prints what was typed (one line) and nothing else; cancelled, empty or timed out prints nothing and
    # exits 1. The text and the answer are never logged; the log line has the verb only.
    [ "$argc" -eq 1 ] || refuse "$verb"
    IFS= read -r acct || true
    [[ "$acct" =~ ^[a-z0-9_-]{1,32}$ ]] || refuse "$verb"
    log "$verb" allow
    ans="$(printf '%s\n' 'on run argv
  set r to display dialog (item 2 of argv) with title (item 1 of argv) default answer "" buttons {"Cancel", "OK"} default button "OK" giving up after ((item 3 of argv) as integer)
  if gave up of r then return ""
  return text returned of r
end run' | osascript - "Claude login $acct: paste the code from the page" "Approve in the browser, then paste the code the approval page shows here." "${IUMAC_GATE_DIALOG_SECONDS:-900}" 2>/dev/null)" || exit 1
    ans="$(printf '%s' "$ans" | tr -d '\000-\037\177')"
    ans="${ans:0:600}"
    [ -n "$ans" ] || exit 1
    printf '%s\n' "$ans"
    exit 0
    ;;

  relogin)
    [ "$argc" -eq 2 ] || { [ "$argc" -eq 3 ] && [ "${words[2]}" = "--visible" ]; } || refuse "$verb"
    [[ "${words[1]}" =~ $RELOGIN_ID_RE ]] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$H/.bun/bin:$PATH"
    if [ "$argc" -eq 3 ]; then
      exec bash "$H/SourceRoot/dotfiles/scripts/claude-relogin.sh" "${words[1]}" --machine macbook --visible
    fi
    exec bash "$H/SourceRoot/dotfiles/scripts/claude-relogin.sh" "${words[1]}" --machine macbook
    ;;

  account-usage)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exec "$H/.local/bin/claude-account" usage --json
    ;;

  account-snapshot)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$H/.bun/bin:$PATH"
    exec bash "$H/SourceRoot/dotfiles/scripts/claude-account-snapshot.sh"
    ;;

  account-snapshot-core)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$H/.bun/bin:$PATH"
    bash "$H/SourceRoot/dotfiles/scripts/lib/core-up.sh" >/dev/null 2>&1 || exit 99
    exec hc exec --timeout 30 bash "$H/SourceRoot/dotfiles/scripts/claude-account-snapshot.sh"
    ;;

  dotfiles-sync)
    # Fast-forward the MacBook's dotfiles checkout from the public repo and run the make targets the pulled range
    # touched (config/macbook-sync.tsv). No arguments; refuses a dirty tree, another branch, a diverged master.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exec bash "$H/SourceRoot/dotfiles/scripts/macbook-sync.sh"
    ;;

  herdr-glance-sync)
    # Pull the live factory release's jk-glance through the MacBook's core and reload the Herdr layout when it
    # changed (scripts/herdr-glance-sync.sh). No arguments; the mini's post-deploy hook is the caller.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$PATH"
    exec bash "$H/SourceRoot/dotfiles/scripts/herdr-glance-sync.sh"
    ;;

  claude-account-sync)
    # Bring the MacBook's claude-account (a copy of the factory accounts package's built file) level with the live
    # release on the mini through the core (scripts/claude-account-sync.sh). No arguments; the mini's post-deploy hook is the caller.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$PATH"
    exec bash "$H/SourceRoot/dotfiles/scripts/claude-account-sync.sh"
    ;;

  account-version)
    # `claude-account --version` of this machine, for the mini's doctor row that compares both.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:$H/.bun/bin:$PATH"
    exec "$H/.local/bin/claude-account" --version
    ;;

  term-ls)
    # The MacBook core's terminals that take notes (label jk.notes=accept): id, name, program, state, space. No screen text.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exec bash "$H/SourceRoot/dotfiles/scripts/agent-note.sh" ls-local
    ;;

  term-note)
    # A note from a mini agent to a MacBook agent terminal (agent-note). stdin: target id, sender, body. The script
    # delivers only into a terminal labelled jk.notes=accept, caps and strips the body, rate limits, logs; it prints
    # one JSON line and exits 0 delivered, 75 queued, 64 refused.
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exec bash "$H/SourceRoot/dotfiles/scripts/agent-note.sh" deliver
    ;;

  hc-version)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exec "$H/.local/bin/hc" --version
    ;;

  report)
    # Run one read-only command named in config/macbook-reports.tsv and print its output (stderr merged, 60 s, 64 KB,
    # last line `[exit N]`). Exit 0 whenever the command ran: the caller reads that as "ran", not as the command's verdict.
    [ "$argc" -eq 2 ] || refuse "$verb"
    [[ "${words[1]}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || refuse "$verb"
    tsv="$H/SourceRoot/dotfiles/config/macbook-reports.tsv"
    [ -r "$tsv" ] || refuse "$verb"
    cmd=""
    while IFS=$'\t' read -r name rcmd _; do
      case "$name" in '' | '#'*) continue ;; esac
      if [ "$name" = "${words[1]}" ]; then cmd="$rcmd" && break; fi
    done <"$tsv"
    [ -n "$cmd" ] || refuse "$verb"
    log "$verb" allow
    export PATH="$H/.local/bin:/opt/homebrew/bin:/usr/local/bin:$H/.bun/bin:$PATH"
    run_limited "${IUMAC_GATE_REPORT_TIMEOUT:-60}" env HOME="$H" /bin/bash -c "$cmd"
    [ "$LIMITED_NEEDNL" -eq 1 ] && printf '\n'
    printf '[exit %s]\n' "$LIMITED_RC"
    exit 0
    ;;

  repo-pull)
    # Fast-forward one other checkout under ~/SourceRoot over https with no ssh identity (dotfiles is dotfiles-sync).
    # Exit is git's; a refusal of the name or the checkout is 126.
    [ "$argc" -eq 2 ] || refuse "$verb"
    repo="${words[1]}"
    [[ "$repo" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || refuse "$verb"
    case "$repo" in dotfiles | *..*) refuse "$verb" ;; esac
    [ -e "$H/SourceRoot/$repo/.git" ] || refuse "$verb"
    log "$verb" allow
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    https_only_git_env
    run_limited "${IUMAC_GATE_PULL_TIMEOUT:-300}" "${IUMAC_GATE_GIT:-git}" -C "$H/SourceRoot/$repo" pull --ff-only
    exit "$LIMITED_RC"
    ;;

  file-ls | file-get | file-put)
    # See file_verb above. No arguments: everything is on stdin.
    [ "$argc" -eq 1 ] || refuse "$verb"
    file_verb
    ;;

  rsync)
    # usage-tracker's pull, run with the system rsync from $HOME: `rsync --server --sender <opts> . <usage root>`.
    # Seen from openrsync (macOS /usr/bin/rsync, protocol 29):
    #   rsync --server --sender --delete-before -g -l -o -p -D -r -t --dirs . .claude/projects/
    # and from rsync 3.x with a single bundle such as -logDtpre.iLsfxCIvu. Every other rsync is the shell's.
    src="${words[$((argc - 1))]}"
    SRC_RE='^(\.claude/projects|\.claude/logs|\.codex/sessions(/[0-9]{4}/[0-9]{2})?|\.local/share/usage-tracker|\.local/share/macbook-proof)/$'
    [ "$argc" -ge 6 ] && [ "${words[1]}" = "--server" ] && [ "${words[2]}" = "--sender" ] &&
      [ "${words[$((argc - 2))]}" = "." ] && [[ "$src" =~ $SRC_RE ]] || run_shell
    bin="${IUMAC_GATE_RSYNC:-}"
    if [ -z "$bin" ]; then
      if [ -x /usr/bin/rsync ]; then bin=/usr/bin/rsync; else bin=rsync; fi
    fi
    case "$src" in .codex/sessions/*) root=.codex/sessions ;; *) root="${src%/}" ;; esac
    log "$verb" "allow dir=out root=$root"
    cd "$H" || exit 1
    exec "$bin" "${words[@]:1}"
    ;;

  *)
    run_shell
    ;;
esac
