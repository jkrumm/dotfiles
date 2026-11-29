#!/bin/bash
# iumac-gate.sh — the forced command behind the mini->iumac key.
#
# config/ssh/authorized_keys.iumac pins this script with `command=`, so every
# connection that key makes lands here with the requested command in
# $SSH_ORIGINAL_COMMAND. The key's job is a short list of named operations
# (reachability probe, human-queue dialogs, notifications, claude re-login (with its callback-port forward and its code dialog),
# account snapshots, a granted catalogue command with no dialog (auto-run), a dotfiles pull with its link targets, the Herdr glance and claude-account pulls, agent notes (term-ls, term-note), a read-only report, a repo fast-forward,
# usage-tracker and macbook-proof pulls, listing, fetching and dropping files in granted folders); this gate maps each verb to its one
# fixed action and refuses everything else. Least privilege: the mini's
# outbound credential can do what the mini needs and no more.
#
# Rules:
#   - the original command is never evaluated: it is split into words with
#     `read -ra` and dispatched on word 1; arguments are validated, never run;
#   - any shell metacharacter in the raw string refuses the request, for every
#     verb (the two iu-portal scrape literals are matched verbatim first);
#   - unknown verb or unexpected arity -> "refused: <verb>" on stderr, exit 126;
#   - the 1Password agent socket is never inherited (unset first);
#   - one log line per decision (verb + allow/refuse only, never arguments or
#     stdin; a file transfer adds direction and root, never a file name) in
#     ~/Library/Logs/iumac-gate.log.
#
# Test seams (tests only; sshd never sets them): IUMAC_GATE_HOME replaces $HOME
# for every path below so a temp tree of stub scripts can stand in for the real
# repo; IUMAC_GATE_RSYNC / IUMAC_GATE_GIT replace the rsync and git binaries; IUMAC_GATE_IOREG replaces ioreg (the auto-run lock probe); IUMAC_GATE_REPORT_TIMEOUT /
# IUMAC_GATE_PULL_TIMEOUT replace the `report` (60 s) and `repo-pull` (300 s) limits; IUMAC_GATE_SSH / IUMAC_GATE_MINI_HOST /
# IUMAC_GATE_LSOF stand in for the ssh binary, its mini alias and lsof of `login-forward`, IUMAC_GATE_FORWARD_MAX (3600 s) is its
# helper timeout, IUMAC_GATE_HC / IUMAC_GATE_PYTHON stand in for hc and /usr/bin/python3 of the file verbs, IUMAC_GATE_DIALOG_SECONDS (900) the one of `login-code`, IUMAC_GATE_ACTIVE_MAX (300 s) the input idle time
# under which the MacBook counts as in use.
#
# Runs on the MacBook under /bin/bash 3.2: no associative arrays, no mapfile.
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

# A verb name that is safe to print and log, whatever the caller sent.
safe_verb() {
  local v="${1:-}"
  case "$v" in
    '' | *[!A-Za-z0-9._-]*) printf '?' ;;
    *) printf '%s' "${v:0:32}" ;;
  esac
}

refuse() { # <verb>
  local v
  v="$(safe_verb "${1:-}")"
  log "$v" refuse
  printf 'refused: %s\n' "$v" >&2
  exit 126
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

if [ -z "$raw" ]; then
  log "(none)" refuse
  echo "refused" >&2
  exit 126
fi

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

# --- universal metacharacter rule -------------------------------------------
nl=$'\n'
cr=$'\r'
case "$raw" in
  *[\;\&\|\`\$\(\)\<\>\\\"\']* | *"$nl"* | *"$cr"*)
    read -ra _w <<<"${raw%%[[:space:]]*}"
    refuse "${_w[0]:-}"
    ;;
esac

read -ra words <<<"$raw"
verb="${words[0]:-}"
argc=${#words[@]}

[ -n "$verb" ] || refuse ""

# --- auto-run ----------------------------------------------------------------------------------------------
# `auto-run`: one request JSON on stdin (the same file `gui-run` gets); when its command matches a template (byte for byte outside its slots) of
# config/macbook-auto-classes.tsv, the template's class is granted on THIS MacBook (~/.config/jk/auto-run.consent, written
# only by `human-queue.sh consent grant`, never by a gate verb) and the kill switch (~/.config/jk/auto-run.off) is absent,
# the command runs with no dialog. Stdout carries exactly one result JSON line, like gui-run, plus "via":"auto-run" and
# "class":"<class>" (a dialog's line has neither; the factory counts and labels the run by them). Exit 77: not a class, not
# granted or switched off (the caller falls back to the dialog); 75: a biometric class on a locked screen (nothing runs, the
# request stays pending). The log gets the verb, a fixed reason word or the class and the exit, never the command.
AUTO_DIR="$H/.config/jk"

auto_refuse() { # <exit> <reason word>
  log auto-run "refuse:$2"
  printf 'auto-run refused: %s\n' "$2" >&2
  exit "$1"
}

# A consent file counts only when it is owned by this user and writable by nobody else.
consent_file_ok() {
  local mode
  mode="$(stat -f %Lp "$1" 2>/dev/null)"
  [ -f "$1" ] && [ -O "$1" ] && ! case "$mode" in ?[2367]? | ??[2367]) true ;; *) false ;; esac
}

# 0 = the screen is locked, or cannot be read (a biometric prompt would only time out).
auto_screen_locked() {
  local out
  out="$("${IUMAC_GATE_IOREG:-/usr/sbin/ioreg}" -n Root -d1 -a 2>/dev/null)" || return 0
  [ -n "$out" ] || return 0
  printf '%s' "$out" | tr -d '\n\t ' | grep -q '<key>CGSSessionScreenIsLocked</key><true/>'
}

# Seconds since the last keyboard or mouse input (HIDIdleTime is nanoseconds); rc 1 when it cannot be read.
auto_idle_seconds() {
  local out ns
  out="$("${IUMAC_GATE_IOREG:-/usr/sbin/ioreg}" -c IOHIDSystem 2>/dev/null)" || return 1
  ns="$(printf '%s' "$out" | sed -n 's/.*"HIDIdleTime" = \([0-9][0-9]*\).*/\1/p' | head -n 1)"
  [ -n "$ns" ] || return 1
  printf '%s' "$((ns / 1000000000))"
}

# The MacBook as its owner uses it: active (screen unlocked and input within IUMAC_GATE_ACTIVE_MAX seconds), idle (no recent
# input, or the idle time cannot be read) or locked. The `in-use` verb prints it; a class that `needs active` runs only on active.
in_use_state() {
  local idle
  if auto_screen_locked; then echo locked; return; fi
  idle="$(auto_idle_seconds)" || { echo idle; return; }
  if [ "$idle" -lt "${IUMAC_GATE_ACTIVE_MAX:-300}" ]; then echo active; else echo idle; fi
}

# A template as an anchored ERE: the literal text escaped, the slots replaced by fixed patterns, none of which can hold a
# shell metacharacter (a <URL> holds & and ?, but its only template quotes it); rc 1 on any other <slot>.
#   <N>    1 to 4 digits                          <ID>   an account id
#   <REPO> a checkout name under ~/SourceRoot     <PATH> a path under the home directory, written from ~
#   <LOG>  a path below ~/Library/Logs            <TOOL> a program name (auto_tool_ok decides which)
#   <URL>  an https address
# A command holding `..` matches no template (auto_match), so no slot can climb out of its directory.
auto_template_regex() {
  local t="$1" esc rest s
  local n='[0-9]{1,4}' id='[a-z0-9][a-z0-9_-]{0,31}' repo='[A-Za-z0-9][A-Za-z0-9._-]{0,63}' tool='[A-Za-z][A-Za-z0-9._+-]{0,40}'
  local path='~(/[A-Za-z0-9._@+=,-]+)*/?' logf='[A-Za-z0-9._@+=,-]+(/[A-Za-z0-9._@+=,-]+)*'
  local url='https://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?([/?#][A-Za-z0-9._~/?#&=%:@,+-]*)?'
  rest="$t"
  for s in '<N>' '<ID>' '<REPO>' '<PATH>' '<LOG>' '<TOOL>' '<URL>'; do rest="${rest//$s/}"; done
  case "$rest" in *'<'* | *'>'*) return 1 ;; esac
  esc="$(printf '%s' "$t" | sed 's/[][\\.*^$+?(){}|]/\\&/g')"
  esc="${esc//<N>/$n}"
  esc="${esc//<ID>/$id}"
  esc="${esc//<REPO>/$repo}"
  esc="${esc//<PATH>/$path}"
  esc="${esc//<LOG>/$logf}"
  esc="${esc//<TOOL>/$tool}"
  printf '^%s$' "${esc//<URL>/$url}"
}

# `<TOOL> --version` starts a program nobody listed, so only one expected to answer the flag and exit: an installed one
# (Homebrew, /usr/local, ~/.local/bin, ~/.bun/bin) or one of a few system developer tools, since macOS's own programs
# ignore an unknown flag and act (pbpaste prints the clipboard). Never a privilege, power, delete or endless verb, and
# nothing that resolves into ~/SourceRoot (a script of ours may ignore the flag too). Resolved on the command's PATH.
auto_tool_ok() {
  local p real
  # The shell would run a builtin or a keyword of that name, not the program resolved below.
  case "$(type -t -- "$1")" in builtin | keyword) return 1 ;; esac
  p="$(type -P -- "$1")" || return 1
  case "$p" in
    /opt/homebrew/bin/* | /opt/homebrew/sbin/* | /usr/local/bin/* | "$H/.local/bin/"* | "$H/.bun/bin/"*) ;;
    /bin/bash | /bin/zsh | /usr/bin/clang | /usr/bin/curl | /usr/bin/git | /usr/bin/make | /usr/bin/python3 | /usr/bin/rsync | /usr/bin/ruby | /usr/bin/sqlite3 | /usr/bin/swift) ;;
    *) return 1 ;;
  esac
  real="$(readlink -f "$p" 2>/dev/null)" || return 1
  case "$real" in "$H/SourceRoot/"*) return 1 ;; esac
  for p in "$1" "${real##*/}"; do
    case "$p" in sudo | su | doas | reboot | shutdown | halt | rm | srm | yes | login | logout | pbpaste | pbcopy) return 1 ;; esac
  done
}

# Calls `<fn> <class> <template> <needs> <limit>` for every usable catalogue row, until one returns 0.
auto_each_row() {
  local fn="$1" c t n l
  while IFS=$'\t' read -r c t n l _; do
    case "$c" in '' | '#'*) continue ;; esac
    [[ "$c" =~ ^[a-z0-9][a-z0-9-]*$ ]] || continue
    case "$n" in none | biometric | active) ;; *) continue ;; esac
    [[ "$l" =~ ^[0-9]{1,4}$ ]] || continue
    auto_template_regex "$t" >/dev/null || continue
    if "$fn" "$c" "$t" "$n" "$l"; then return 0; fi
  done <"$AUTO_CATALOGUE"
  return 1
}

auto_row_matches() { # <class> <template> <needs> <limit>; the command is M_CMD
  local re repo tool
  re="$(auto_template_regex "$2")"
  [[ "$M_CMD" =~ $re ]] || return 1
  case "$2" in
    *'<REPO>'*)
      # Every <REPO> of one template names the same repo.
      repo="${M_CMD#"${2%%<REPO>*}"}"
      repo="${repo%% *}"
      re="$(auto_template_regex "${2//<REPO>/$repo}")" || return 1
      [[ "$M_CMD" =~ $re ]] || return 1
      ;;
    '<TOOL>'*)
      tool="${M_CMD%% *}"
      auto_tool_ok "$tool" || return 1
      ;;
  esac
  M_CLASS="$1" M_NEEDS="$3" M_LIMIT="$4"
}

# auto_match <command>: the first row the whole command equals sets M_CLASS, M_NEEDS, M_LIMIT.
auto_match() {
  M_CMD="$1" M_CLASS="" M_NEEDS="" M_LIMIT=""
  case "$M_CMD" in '' | *..*) return 1 ;; esac
  auto_each_row auto_row_matches
}

# Several `collect` forms joined by `;` run as one line when every part matches by itself (at most 8; the longest time
# limit holds; the exit is the last part's).
auto_match_joined() {
  local rest="$1;" part count=0 limit=0
  case "$1" in *';'*) ;; *) return 1 ;; esac
  while [ -n "$rest" ]; do
    part="${rest%%;*}"
    rest="${rest#*;}"
    part="${part# }"
    part="${part% }"
    auto_match "$part" && [ "$M_CLASS" = collect ] || return 1
    [ "$M_LIMIT" -le "$limit" ] || limit="$M_LIMIT"
    count=$((count + 1))
    [ "$count" -le 8 ] || return 1
  done
  M_CLASS=collect M_NEEDS=none M_LIMIT="$limit"
}

# For a command no row matches: the forms nearest to it (most literal words in common), else one of each class. They go
# to stderr as `auto-run form: <class>: <template>`; ask-human.sh hands them to the asker.
auto_score_row() { # <class> <template> ...
  local w x score=0
  local tw=()
  read -ra tw <<<"$2"
  for w in "${tw[@]}"; do
    case "$w" in *'<'*) continue ;; esac
    for x in "${CMD_WORDS[@]}"; do
      if [ "$x" = "$w" ]; then score=$((score + 1)); break; fi
    done
  done
  [ "${tw[0]}" != "${CMD_WORDS[0]:-}" ] || score=$((score + 2))
  printf '%s\t%s: %s\n' "$score" "$1" "$2"
  return 1
}

auto_nearest() {
  local scored near
  CMD_WORDS=()
  read -ra CMD_WORDS <<<"$1"
  [ "${#CMD_WORDS[@]}" -gt 0 ] || return 0
  scored="$(auto_each_row auto_score_row)"
  near="$(printf '%s\n' "$scored" | awk -F'\t' '$1 > 0' | sort -s -t$'\t' -k1,1nr | head -n 3 | cut -f2)"
  [ -n "$near" ] || near="$(printf '%s\n' "$scored" | cut -f2 | awk -F': ' '!seen[$1]++')"
  printf '%s\n' "$near" | sed 's/^/auto-run form: /' >&2
}

# git over https with no ssh identity, no agent and no prompt: an ssh remote of github.com is read over https instead.
https_only_git_env() {
  export GIT_SSH_COMMAND=/usr/bin/false GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_COUNT=2
  export GIT_CONFIG_KEY_0="url.https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="git@github.com:"
  export GIT_CONFIG_KEY_1="url.https://github.com/.insteadOf" GIT_CONFIG_VALUE_1="ssh://git@github.com/"
}

auto_run() {
  local req id text cmd class needs limit consent st
  [ -e "$AUTO_DIR/auto-run.off" ] && auto_refuse 77 killswitch
  req="$(head -c 20000)"
  die() { auto_refuse 77 input; }
  # shellcheck source=lib/human-queue-json.sh
  [ -r "$H/SourceRoot/dotfiles/scripts/lib/human-queue-json.sh" ] || auto_refuse 77 nolib
  source "$H/SourceRoot/dotfiles/scripts/lib/human-queue-json.sh"
  id="$(json_field "$req" id)"
  validate_id "$id"
  cmd="$(json_field "$req" cmd)"
  [ -n "$cmd" ] || auto_refuse 77 nocmd
  [ "$(printf '%s' "$cmd" | LC_ALL=C tr -d '\000-\037\177')" = "$cmd" ] || auto_refuse 77 control
  AUTO_CATALOGUE="$H/SourceRoot/dotfiles/config/macbook-auto-classes.tsv"
  [ -r "$AUTO_CATALOGUE" ] || auto_refuse 77 nocatalogue
  # The PATH the command runs with, also what `<TOOL>` is resolved on.
  export PATH="$H/.local/bin:/opt/homebrew/bin:/usr/local/bin:$H/.bun/bin:$PATH"
  if ! auto_match "$cmd" && ! auto_match_joined "$cmd"; then
    auto_nearest "$cmd"
    auto_refuse 77 nomatch
  fi
  class="$M_CLASS" needs="$M_NEEDS" limit="$M_LIMIT"
  consent="$AUTO_DIR/auto-run.consent"
  # Granted: listed in a consent file consent_file_ok accepts.
  { consent_file_ok "$consent" && grep -qxF -- "$class" "$consent"; } || auto_refuse 77 notgranted
  if [ "$needs" = biometric ] && auto_screen_locked; then auto_refuse 75 locked; fi
  if [ "$needs" = active ]; then
    st="$(in_use_state)"
    [ "$st" = active ] || auto_refuse 75 "$st"
  fi

  local tmp tmp2 rc terminal="" ran_at output_tail
  ran_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  text="$(json_field "$req" text)"
  # A repo class raises no prompt: its git reads over https with no ssh identity, as the `repo-pull` verb does.
  case "$class" in repo-sync | repo-proof) https_only_git_env ;; esac
  tmp="$(mktemp "${TMPDIR:-/tmp}/iumac-auto.XXXXXX")" || auto_refuse 77 tmp
  tmp2="$tmp.f"
  run_limited "$limit" env HOME="$H" /bin/bash -c "$cmd" >"$tmp"
  rc="$LIMITED_RC"
  log auto-run "ran:$class exit=$rc"
  # hc leaves a command running past its --timeout (exit 124, "still running as <id>"): pending, not failed.
  if [ "$rc" -eq 124 ] && [[ "$(cat "$tmp")" =~ still\ running\ as\ (t[0-9a-z]+) ]]; then terminal="${BASH_REMATCH[1]}"; fi
  grep -v '^\[hc\] ' "$tmp" >"$tmp2" || true
  if [ "$class" = collect ]; then
    # Collected facts come back whole, not as the first and last 20 lines.
    output_tail="$(head -c 32000 "$tmp2")"
    [ "$(wc -c <"$tmp2" | tr -d ' ')" -le 32000 ] || output_tail="$output_tail"$'\n''... (cut at 32000 bytes: ask for less)'
  else
    output_tail="$(head_tail_lines "$tmp2")"
  fi
  rm -f "$tmp" "$tmp2"
  text="$(printable "$text" | tr '\n' ' ' | cut -c1-120)"
  printf '%s\n' 'on run argv
  display notification (item 2 of argv) with title (item 1 of argv)
end run' | osascript - "iumac auto-run" "ran $class for ${text:-a request}" >/dev/null 2>&1 || true
  if [ -n "$terminal" ]; then
    build_result_json "$id" pending "" "$ran_at" "$output_tail" "$terminal" auto-run "$class"
  else
    st="done"
    [ "$rc" -eq 0 ] || st=failed
    build_result_json "$id" "$st" "$rc" "$ran_at" "$output_tail" "" auto-run "$class"
  fi
  exit 0
}

# --- files ---------------------------------------------------------------------------------------------------------
# `file-ls`, `file-get`, `file-put`: the mini lists and copies from the folders of config/macbook-read-roots.tsv and adds
# files to its inbox, with no dialog, once the owner granted the list (`human-queue.sh consent grant file-roots`). Path and
# data travel on stdin, so a name may hold anything; scripts/lib/macbook-file-serve.py holds all containment. ssh cannot
# open Documents, Desktop or Downloads (TCC, and sshd gets no Full Disk Access), so ls and get run through the MacBook's
# core (`hc exec`, covered by Herdr Core.app's grant). `hc exec` carries at most 8 MB each way, so get has the helper copy
# into a staging folder outside the protected ones and streams that as a tar from here; the staging folder is removed on
# exit. put writes only into the inbox, which ssh reaches, and needs no core. Exit 126 refused, 99 core not up, 1 failed.
# The log gets verb, result, direction and root, never a path or a name.

meta_field() { # <key> — from the helper's meta file
  sed -n "s/^$1=//p" "$FILE_STAGE/meta" 2>/dev/null | head -n 1
}

file_stop() { # <exit> <result word> <direction> <root> [detail]
  log "$verb" "$2 dir=$3 root=${4:--}"
  case "$1" in 126) printf 'refused: %s\n' "$verb" >&2 ;; *) printf 'failed: %s\n' "$verb" >&2 ;; esac
  printf 'reason: %s%s\n' "${2#*:}" "${5:+: $5}" >&2
  exit "$1"
}

file_verb() {
  local op="${verb#file-}" dir=out helper stage_root rc root reason skipped name py
  [ "$op" != put ] || dir=in
  AUTO_DIR="$H/.config/jk"
  [ -e "$AUTO_DIR/auto-run.off" ] && file_stop 126 refuse:killswitch "$dir" ""
  consent_file_ok "$AUTO_DIR/file-roots.consent" || file_stop 126 refuse:notgranted "$dir" "" "the owner has not granted the file roots"
  helper="$H/SourceRoot/dotfiles/scripts/lib/macbook-file-serve.py"
  py="${IUMAC_GATE_PYTHON:-/usr/bin/python3}"
  [ -r "$helper" ] || file_stop 1 fail:nohelper "$dir" ""
  stage_root="$H/.local/share/macbook-file/stage"
  (umask 077 && mkdir -p "$stage_root") || file_stop 1 fail:stage "$dir" ""
  # What a killed transfer left behind.
  find "$stage_root" -mindepth 1 -maxdepth 1 -type d -mmin +1440 -exec rm -rf {} + 2>/dev/null
  FILE_STAGE="$(mktemp -d "$stage_root/XXXXXXXX")" || file_stop 1 fail:stage "$dir" ""
  trap 'rm -rf "$FILE_STAGE"' EXIT
  trap 'exit 143' TERM HUP INT
  if [ "$op" = put ]; then
    "$py" -I "$helper" put --home "$H" --stage "$FILE_STAGE" >"$FILE_STAGE/out"
    rc=$?
  else
    # Never start a core from ssh: any hc call would, so the check comes first.
    bash "$H/SourceRoot/dotfiles/scripts/lib/core-up.sh" >/dev/null 2>&1 </dev/null || file_stop 99 fail:core-down "$dir" "" "open the Herdr app on the MacBook"
    "${IUMAC_GATE_HC:-$H/.local/bin/hc}" exec -i --timeout 600 -- "$py" -I "$helper" "$op" --home "$H" --stage "$FILE_STAGE" >"$FILE_STAGE/out"
    rc=$?
  fi
  root="$(meta_field root)"
  if [ "$rc" -ne 0 ]; then
    reason="$(meta_field reason)"
    case "$reason" in '' | *[!a-z]*) file_stop 1 fail:error "$dir" "$root" "exit $rc" ;; esac
    if [ "$rc" -eq 126 ]; then file_stop 126 "refuse:$reason" "$dir" "$root" "$(meta_field detail)"; fi
    file_stop 1 "fail:$reason" "$dir" "$root" "$(meta_field detail)"
  fi
  if [ "$op" = get ]; then
    name="$(meta_field name)"
    [ -n "$name" ] || file_stop 1 fail:error "$dir" "$root" "no name"
    skipped="$(meta_field skipped)"
    case "$skipped" in '' | 0) ;; *) printf 'note: %s links or special files skipped\n' "$skipped" >&2 ;; esac
    COPYFILE_DISABLE=1 /usr/bin/tar --no-xattrs -C "$FILE_STAGE/payload" -cf - "./$name" || file_stop 1 fail:stream "$dir" "$root"
  else
    cat "$FILE_STAGE/out"
  fi
  log "$verb" "allow dir=$dir root=${root:--}"
  exit 0
}

RELOGIN_ID_RE='^[a-z0-9_-]+$'

case "$verb" in
  true)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    exit 0
    ;;

  gui-run)
    [ "$argc" -eq 1 ] || refuse "$verb"
    log "$verb" allow
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    exec bash "$H/SourceRoot/dotfiles/scripts/human-queue.sh" gui-run
    ;;

  auto-run)
    # A catalogue command a granted class may run with no dialog (see auto_run above). Needs the request JSON on stdin.
    [ "$argc" -eq 1 ] || refuse "$verb"
    auto_run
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
    # usage-tracker's pull: `rsync --server --sender <opts> . <source>`. Seen
    # from openrsync (macOS /usr/bin/rsync, protocol 29):
    #   rsync --server --sender --delete-before -g -l -o -p -D -r -t --dirs . .claude/projects/
    # and from rsync 3.x: a single bundle such as -logDtpre.iLsfxCIvu. Filters
    # (--include/--exclude) travel over the protocol, not argv.
    [ "$argc" -ge 6 ] || refuse "$verb"
    [ "${words[1]}" = "--server" ] && [ "${words[2]}" = "--sender" ] || refuse "$verb"
    i=3
    while [ "$i" -lt "$argc" ] && [ "${words[$i]}" != "." ]; do
      tok="${words[$i]}"
      case "$tok" in
        --delete | --delete-before | --delete-during | --dirs | --ignore-errors | --numeric-ids) ;;
        --timeout=*) [[ "${tok#--timeout=}" =~ ^[0-9]+$ ]] || refuse "$verb" ;;
        --*) refuse "$verb" ;;
        -*)
          # Short-flag bundle, optionally with rsync 3's `e.<capabilities>`
          # suffix. Letters that take an argument or follow/rewrite paths are
          # refused: L k K (symlink following), T B M f F (argument-taking
          # filters/dirs), C, e (outside the suffix). z (compression) stays:
          # real clients send it with -z and it touches no file.
          flags="$tok"
          suffix=""
          case "$tok" in *e.*) flags="${tok%%e.*}"; suffix="e.${tok#*e.}" ;; esac
          [[ "$flags" =~ ^-[a-zA-Z0-9]+$ ]] || refuse "$verb"
          case "${flags#-}" in *[LkKTBMfFCe]*) refuse "$verb" ;; esac
          if [ -n "$suffix" ]; then [[ "$suffix" =~ ^e\.[A-Za-z0-9]+$ ]] || refuse "$verb"; fi
          ;;
        *) refuse "$verb" ;;
      esac
      i=$((i + 1))
    done
    # exactly: "." then one source path, nothing after
    [ "$((i + 2))" -eq "$argc" ] || refuse "$verb"
    src="${words[$((i + 1))]}"
    SRC_RE='^(\.claude/projects|\.claude/logs|\.codex/sessions(/[0-9]{4}/[0-9]{2})?|\.local/share/usage-tracker|\.local/share/macbook-proof)/$'
    [[ "$src" =~ $SRC_RE ]] || refuse "$verb"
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
    refuse "$verb"
    ;;
esac
