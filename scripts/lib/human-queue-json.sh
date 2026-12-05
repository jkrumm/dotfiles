#!/usr/bin/env bash
# human-queue-json.sh — JSON helpers shared by ask-human.sh (mini) and
# human-queue.sh (MacBook). Extracted 2026-08-06: both scripts run out of a
# full `dotfiles` checkout regardless of which machine they're on, so "the two
# scripts run on different machines, sharing via source isn't an option" — the
# comment that used to justify copy-pasting these — was never actually true.
#
# No `jq` hard dependency: the mini's cache-backend allowlist is narrow and
# must not gain a package requirement for a queue file. jq is used
# opportunistically when present, hand-rolled JSON otherwise.
#
# Usage:
#   # shellcheck source=lib/human-queue-json.sh
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/human-queue-json.sh"
# Callers must already define their own `die()` — json_field's
# escape-sequence refusal calls it.

# JSON-string-encode $1, quotes included in the output — so every call site is
# `"field":$(json_escape "$value")`, never hand-adding the surrounding quotes.
# jq -Rs (raw input, slurp) turns arbitrary text into one valid JSON string;
# the fallback covers the four bytes that break a hand-built JSON string
# (backslash, double quote, newline, tab, CR) — everything else in a shell
# command or a short text note is printable ASCII.
json_escape() {
  local s="$1"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$s" | jq -Rs '.'
    return
  fi
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"\n' "$s"
}

# Read one string field out of a flat (non-nested) JSON string. Good enough
# for our own request/result shape, not a general parser. Takes the JSON BODY
# as $1, not a file path — the two former copies of this function disagreed
# on exactly that (one read a file, one read a string); a caller reading from
# disk now passes `"$(cat "$file")"` so both ask-human.sh (request files on
# the mini) and human-queue.sh (a string already fetched over ssh) go through
# one interface instead of two that could quietly drift apart.
json_field() {
  local json="$1" field="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -r --arg f "$field" '.[$f] // empty' 2>/dev/null
    return
  fi
  # The sed pattern below can't tell an escaped quote (\") from the real
  # closing one, so a value carrying one would come back silently truncated
  # and wrong instead of merely incomplete — worse than failing. Refuse
  # instead of guessing: `jq` is in the Brewfile, this path is a last resort.
  if printf '%s' "$json" | grep -qE "\"$field\"[[:space:]]*:[[:space:]]*\"[^\"]*\\\\"; then
    die "jq is required to read a request whose \"$field\" value contains an escape sequence"
  fi
  printf '%s' "$json" | sed -n "s/.*\"$field\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -n1
}

# Strip control bytes out of a field before it ever reaches a terminal.
#
# WHY THIS EXISTS: every field this queue displays was WRITTEN ON THE MINI —
# the design's own stated adversary — and human-queue.sh shows it immediately
# before a typed-'yes' prompt that then executes with the human's full
# privileges. json_escape above only guards the four bytes that break a
# hand-built JSON string; a raw ESC (0x1B) or other control byte sails through
# it untouched. A crafted ANSI/OSC escape sequence in a `cmd` or `text` field
# can therefore make the terminal SHOW something different from what actually
# runs once confirmed — which defeats the entire point of the confirmation
# step. Keeping `[:print:]` plus newline/tab (so multi-line text stays
# legible) closes that gap.
#
# Display only. The value that gets executed (`bash -c "$cmd_value"` in
# human-queue.sh's cmd_run) must stay the untouched original — callers
# compare the printable() output against the raw value and warn when they
# differ, rather than silently running something other than what was shown.
# The class is spelled out as explicit C0 bytes rather than `-dc '[:print:]'`
# because `tr` is BYTE-wise and `[:print:]` is locale-dependent: under the C
# locale a LaunchAgent inherits, every byte of a UTF-8 multibyte character is
# "non-printable", so `Prüfung` becomes `Prfung` and print_req fires its "what
# you see is NOT what would execute" banner on a perfectly benign request with
# an umlaut in it. A banner that cries wolf on ordinary German text is a banner
# a human learns to click past — which costs exactly the protection it exists
# to give. Deleting C0 (minus tab/newline) plus DEL keeps every UTF-8 byte
# (0x80-0xFF) untouched and is identical in every locale.
#
# Beyond C0/DEL, the UTF-8 encodings of the invisible and direction-changing
# code points are removed too (byte sequences, so the filter is locale-proof
# like the tr above): C1 controls U+0080-009F, zero-width U+200B-200D / U+2060 /
# U+FEFF, direction marks and overrides U+200E/F, U+202A-202E, U+2066-2069, and
# the line/paragraph separators U+2028/9. What a human reads must be what runs.
printable() {
  local e2=$'\xe2' c2=$'\xc2' ef=$'\xef' bb=$'\xbb' bf=$'\xbf'
  local b80=$'\x80' b81=$'\x81' b8b=$'\x8b' b8f=$'\x8f' b9f=$'\x9f'
  local ba0=$'\xa0' ba6=$'\xa6' ba8=$'\xa8' ba9=$'\xa9' bae=$'\xae'
  printf '%s' "$1" | LC_ALL=C tr -d '\000-\010\013\014\016-\037\177' \
    | LC_ALL=C sed \
        -e "s/${e2}${b80}[${b8b}-${b8f}${ba8}-${bae}]//g" \
        -e "s/${e2}${b81}[${ba0}${ba6}-${ba9}]//g" \
        -e "s/${c2}[${b80}-${b9f}]//g" \
        -e "s/${ef}${bb}${bf}//g"
}

# The optional mission dialog (`ask --title --mission [--lang de]`), checked on both
# sides: `ask` refuses before anything is written, gui-run refuses to show it (the
# mini authors the request, and an unbounded mission could push the command out of
# sight). Prints the reason and returns 1 when the three values are not usable.
DIALOG_TITLE_MAX=40
DIALOG_MISSION_MAX=200

# Characters, not bytes, whatever locale the caller runs in.
char_count() {
  local LC_ALL=en_US.UTF-8
  local s="$1"
  printf '%s' "${#s}"
}

dialog_refusal() {
  local title="$1" mission="$2" lang="$3" rest
  [[ -n "$title$mission$lang" ]] || return 0
  if [[ -z "$title" || -z "$mission" ]]; then
    echo "--title and --mission go together (--lang needs both)"; return 1
  fi
  [[ -z "$lang" || "$lang" == de ]] || { echo "--lang takes only: de"; return 1; }
  if [[ "$title" == *[$'\n\r\t']* || "$(printable "$title")" != "$title" ]]; then
    echo "--title must be one line without hidden or control characters"; return 1
  fi
  if [[ "$mission" == *[$'\r\t']* || "$(printable "$mission")" != "$mission" ]]; then
    echo "--mission must not contain hidden or control characters"; return 1
  fi
  rest="${mission#*$'\n'}"
  if [[ "$mission" == *$'\n'* && "$rest" == *$'\n'* ]]; then
    echo "--mission is at most two lines"; return 1
  fi
  local n
  n="$(char_count "$title")"
  (( n <= DIALOG_TITLE_MAX )) || { echo "--title is $n characters, at most $DIALOG_TITLE_MAX"; return 1; }
  n="$(char_count "$mission")"
  (( n <= DIALOG_MISSION_MAX )) || { echo "--mission is $n characters, at most $DIALOG_MISSION_MAX"; return 1; }
}

# A request id is always <date>T<time>-<RANDOM> from ask-human.sh. Shared by
# both scripts: human-queue.sh validates ids that arrive FROM the mini (the
# design's stated adversary) before embedding them in a remote command
# STRING; ask-human.sh validates its own `push <id>` argument before using it
# to build a local queue path. Extracted here rather than defined twice —
# same rationale as json_escape/json_field/printable above. Callers must
# already define `die()`.
validate_id() {
  [[ "$1" =~ ^[0-9]{8}T[0-9]{6}-[0-9]+$ ]] || die "invalid request id: $1"
}

# The result payload shape, shared by write_result (ssh'd back to the mini
# after an interactive `run`), and gui-run's own stdout (read by ask-human.sh's
# `push`, running ON the mini, which persists it locally with no extra hop).
# Both callers already validate the id before reaching here.
build_result_json() {
  local id="$1" status="$2" exit_code="$3" ran_at="$4" output_tail="$5" terminal="${6:-}"
  local exit_json="null"
  [[ -n "$exit_code" ]] && exit_json="$exit_code"
  printf '{'
  printf '"id":%s,' "$(json_escape "$id")"
  printf '"status":%s,' "$(json_escape "$status")"
  printf '"exit":%s,' "$exit_json"
  [[ -n "$terminal" ]] && printf '"terminal":%s,' "$(json_escape "$terminal")"
  printf '"ran_at":%s,' "$(json_escape "$ran_at")"
  printf '"output_tail":%s' "$(json_escape "$output_tail")"
  printf '}\n'
}

# The first 20 and last 20 lines of a file (all of it when it is no longer), each
# line cut at 400 chars and carriage returns dropped: what the result carries back.
head_tail_lines() {
  local file="$1" total
  total="$(wc -l < "$file" | tr -d ' ')"
  if (( total <= 40 )); then
    tr -d '\r' < "$file" | cut -c1-400
    return
  fi
  {
    head -n 20 "$file"
    printf '... (%d lines omitted) ...\n' "$(( total - 40 ))"
    tail -n 20 "$file"
  } | tr -d '\r' | cut -c1-400
}

