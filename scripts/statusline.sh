#!/bin/bash

# Claude Code Statusline — 2 line layout
#
# Line 1: Auth (MAX/IU) · Model · Effort | Context (usable) | Session tokens | Cache hit | Duration
#         | accounts: <id> <5h>/<wk> per enabled account (own = bold, live), ∑<pool>% (more than one account)
# Line 2: CWD · Git branch & dirty flag
#
# What a render costs (docs/statusline.md, Cost): one jq reads stdin, settings.json, usage_accounts.json and this
# session's token ledger; a transcript is read only from the byte it had reached; git is asked once per worktree every 5 s; the rest is
# shell builtins. A render with nothing new starts two processes: that jq and the transcript size check.

shopt -s extglob

reset="\033[0m"

# ── Stdin (read by the shell, no cat) ──────────────────────────────────────────
IFS= read -r -d '' input

# ── Auth mode (MAX subscription vs IU direct API) ───────────────────────────────
# ANTHROPIC_BASE_URL is set to the IU unified endpoint by ca(), empty for c() (Max subscription).
if [ -n "$ANTHROPIC_BASE_URL" ]; then
  auth_mode="IU"
else
  auth_mode="MAX"
fi

# ── Render caches and the claude-account record (docs/claude-accounts.md) ─────
# `claude-account` is the one resolver, but it is a Bun process: a render only READS the small file it leaves
# per CLAUDE_CONFIG_DIR ("<id> <badge>", then the epoch it was asked); it is rewritten in the background (missing file,
# and by the 60 s quota feed below once it is over an hour old). The badge is empty unless more than one account is enabled.
_SL_DIR="${CLAUDE_SL_DIR:-/tmp/claude_sl}"   # render caches; CLAUDE_SL_DIR is the test seam (scripts/statusline.test.sh)
_USAGE_ACCOUNTS="$_SL_DIR/usage_accounts.json"   # every account, rewritten below from claude-account
_CA_PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH"
_ca_key="${CLAUDE_CONFIG_DIR:-default}"
_ca_file="$_SL_DIR/account_v2_${_ca_key//\//_}"
account_id=""
account_badge=""
_ca_at=""
[ -s "$_ca_file" ] && { IFS=' ' read -r account_id account_badge; read -r _ca_at; } < "$_ca_file"
# Both reach `echo -e` and the jq filter: anything off-pattern is dropped, never rendered.
[[ "$account_id" =~ ^([a-z][a-z0-9-]{0,15}|\?)$ ]] || account_id=""
[[ "$account_badge" =~ ^[A-Z][A-Z0-9-]{0,15}$ ]] || account_badge=""
[[ "$_ca_at" =~ ^[1-9][0-9]*$ ]] || _ca_at=0
_own_id=""
[[ "$account_id" =~ ^[a-z][a-z0-9-]{0,15}$ ]] && _own_id="$account_id"

# Resolve id + badge into $_ca_file.
_ca_resolve() {
  local id badge tmp
  id=$(PATH="$_CA_PATH" claude-account account 2>/dev/null)
  if [ -z "$id" ]; then
    rm -f "$_ca_file"   # drop the placeholder so the next render retries
    return 0
  fi
  badge=$(PATH="$_CA_PATH" claude-account account --badge 2>/dev/null)
  account_id="$id"
  tmp=$(mktemp "${_ca_file}.XXXXXX") || return 0
  printf '%s %s\n%s\n' "$id" "$badge" "$(date +%s)" > "$tmp" && mv "$tmp" "$_ca_file" || rm -f "$tmp"
}
# The quota sample (args: the rate_limits flags). The cached id is used; claude-account is asked again only without one
# (no file, the empty placeholder) or once it is over an hour old.
_ca_record() {
  if [ -z "$account_id" ] || [ $(( _now_s - _ca_at )) -gt 3600 ]; then
    account_id=""
    _ca_resolve
  fi
  [[ "$account_id" =~ ^[a-z][a-z0-9-]{0,15}$ ]] || return 0
  PATH="$_CA_PATH" claude-account record --account "$account_id" "$@" >/dev/null 2>&1
}
if [ ! -e "$_ca_file" ]; then
  mkdir -p "$_SL_DIR"
  # noclobber: only the render that wins the create resolves; the placeholder stops later renders respawning
  if ( set -o noclobber; : > "$_ca_file" ) 2>/dev/null; then
    ( _ca_resolve ) >/dev/null 2>&1 &
    disown 2>/dev/null
  fi
fi

# ── Helpers (pure shell: no process per call) ───────────────────────────────────
_pct_color() {   # sets _pc from a 0-100 figure: green < 50, yellow < 75, red
  if [ "$1" -lt 50 ]; then _pc="\033[32m"; elif [ "$1" -lt 75 ]; then _pc="\033[33m"; else _pc="\033[31m"; fi
}
_num() {         # sets _n: a coloured figure ("\033[39m" resets only the colour, so the bold of the own entry survives)
  if [ -n "$1" ]; then _pct_color "$1"; _n="${_pc}$1\033[39m"; else _n="-"; fi
}
# $1 id ("" = unknown) $2 5h $3 wk $4 stale(1) $5 login failed(1) $6 own(1) $7 mode mark $8 5h sample stale(1) $9 wk sample stale(1): sets _seg
_account_entry() {
  local label="${1:+$1$7 }" body n5 nw
  if [ "$4" = "1" ] || [ "$5" = "1" ]; then
    body="\033[90m${label}${2:--}/${3:--}"
    [ "$5" = "1" ] && body="${body} ✗login"
    body="${body}\033[39m"
  else
    if [ "$8" = "1" ]; then n5="\033[90m${2:--}\033[39m"; else _num "$2"; n5="$_n"; fi
    if [ "$9" = "1" ]; then nw="\033[90m${3:--}\033[39m"; else _num "$3"; nw="$_n"; fi
    body="${label}${n5}/${nw}"
  fi
  if [ "$6" = "1" ]; then _seg="\033[1m${body}@CD@${reset}"; else _seg="${body}${reset}"; fi
}
# One row of the usage file (jq): $1 id $2 5h $3 wk $4 stale $5 login failed $6 mode mark $7 5h stale $8 wk stale.
# The own row takes the session's live figures (stdin, or the pre-first-response fallback) and is bold.
_account_row() {
  local id="$1" o5="$2" ow="$3" ostale="$4" obad="$5" omark="$6" o5old="$7" owold="$8" own=0
  [[ "$id" =~ ^[a-z][a-z0-9-]{0,15}$ ]] || return 0
  if [ "$id" = "$_own_id" ]; then
    own=1
    if [ "$_own_live" = "1" ]; then o5="$_5h_pct"; ow="$_wk_pct"; ostale=0; obad=0; o5old=0; owold=0; _own_done=1; fi
  fi
  if [ -z "$o5$ow" ] && [ "$obad" != "1" ]; then return 0; fi
  _account_entry "$id" "$o5" "$ow" "$ostale" "$obad" "$own" "$omark" "$o5old" "$owold"
  accounts_part="${accounts_part:+$accounts_part · }${_seg}"
}
# A hit ratio (0-1, or already a percentage) as a whole percent, rounded half up: sets _hit
_ratio_to_pct() {
  local r="$1" i f micro
  _hit=0
  [[ "$r" =~ ^([0-9]*)(\.([0-9]*))?$ ]] || return 0
  i="${BASH_REMATCH[1]:-0}"
  f="${BASH_REMATCH[3]}000000"; f="${f:0:6}"
  micro=$(( 10#$i * 1000000 + 10#$f ))
  [ "$micro" -le 1000000 ] && micro=$(( micro * 100 ))
  _hit=$(( (micro + 500000) / 1000000 ))
}
# Token count as 1.2M, 12k or the plain number: sets tokens_fmt (awk only where the count has a unit)
_fmt_tokens() {
  if [ "$1" -ge 1000000 ]; then
    tokens_fmt=$(LC_NUMERIC=C awk "BEGIN {printf \"%.1fM\", $1/1000000}")
  elif [ "$1" -ge 1000 ]; then
    tokens_fmt=$(LC_NUMERIC=C awk "BEGIN {printf \"%.0fk\", $1/1000}")
  else
    tokens_fmt="$1"
  fi
}

# ── Usage refresh (background, once a minute) and the quota feed helpers ────────
# Accounts refresh: a background step, at most once a minute on Max (usage_accounts.stamp), so the render itself
# spawns nothing. Each claude-account read is bounded to 20 s; the file is replaced atomically, so a failed read
# keeps the last good one. _USAGE_JQ shapes the two reads into the file the render and the fallback read.
_USAGE_JQ='
def fresh($age): if $age == null then "none" elif $age <= 600 then "fresh" elif $age <= 1800 then "aging" else "stale" end;
def window($r; $k):
  fresh($r[$k + "_age_s"]) as $f
  | (if $f == "stale" or $f == "none" then null else $r[$k] end) as $u
  | {utilization: $u, resets_at_epoch: (if $u == null then null else $r[$k + "_resets_at"] end),
     age_s: $r[$k + "_age_s"], value: $r[$k], value_resets_at_epoch: $r[$k + "_resets_at"]};
(($s.accounts // []) | map({key: .id, value: {
    mode: {kind: .mode.kind, for: .mode.for, until_at: .mode.until_at, expired: (.mode.expired // false)},
    forecast: (if .forecast then {weekly_at_reset: .forecast.weekly_at_reset, full_at: .forecast.full_at, waste_percent: .forecast.waste_percent} else null end)}})
  | from_entries) as $st
| {default_account: $u.default_account,
   accounts: ($u.accounts | map({key: .id, value: ({
       plan: .plan, five_hour: window(.; "five_hour"), seven_day: window(.; "seven_day"),
       sampled_at: (if .age_s == null then null else $now - .age_s end),
       freshness: fresh(.age_s), source: .source, enabled: .enabled, auth_ok: .auth_ok,
       exhausted_until: .exhausted_until} + ($st[.id] // {}))}) | from_entries),
   fetched_at: $now}'
_refresh_accounts() {
  local ca usage status tmp bound=()
  ca="$HOME/.local/bin/claude-account"
  [ -x "$ca" ] || ca=$(command -v claude-account 2>/dev/null)
  [ -x "$ca" ] || return 0
  if command -v timeout >/dev/null 2>&1; then bound=(timeout 20)
  elif command -v gtimeout >/dev/null 2>&1; then bound=(gtimeout 20)
  else bound=(perl -e 'alarm 20; exec @ARGV'); fi
  usage=$("${bound[@]}" "$ca" usage --json 2>/dev/null) || return 0
  status=$("${bound[@]}" "$ca" status --json 2>/dev/null)
  jq -e . <<<"$status" >/dev/null 2>&1 || status='{"accounts":[]}'
  mkdir -p "$_SL_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$_SL_DIR/.usage_accounts.XXXXXX") || return 0
  if jq -nc --argjson now "$(date +%s)" --argjson u "$usage" --argjson s "$status" "$_USAGE_JQ" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$_USAGE_ACCOUNTS"
  else
    rm -f "$tmp"
  fi
}

# ── One jq: stdin, settings.json, usage_accounts.json, this session's ledger ────
# --rawfile reads a file whole and fromjson? turns a missing or corrupt one into nothing, so a bad file drops only its
# own segment. Output, one record per line (fields joined by unit separators): S (scalars, usage fallback resolved),
# then P (pool) and A (account) rows, then this session's ledger entry as T and F rows.
_set_in="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
[ -f "$_set_in" ] || _set_in=/dev/null
_usage_in="$_USAGE_ACCOUNTS"
[ -f "$_usage_in" ] || _usage_in=/dev/null
# One token ledger per session, so a render reads only its own and no other render overwrites it. The id is matched in
# the shell (the file is needed before jq runs); only a plain id names a file.
_ledger=""
_sid_re='"session_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-]{1,64})"'
[[ "$input" =~ $_sid_re ]] && _ledger="$_SL_DIR/tokens_${BASH_REMATCH[1]}.json"
_ledger_in="$_ledger"
[ -f "$_ledger_in" ] || _ledger_in=/dev/null
# The program lives in a variable, not inside $( ): bash 3.2 mis-parses a long single-quoted program there.
_SL_JQ='
def live($v; $rs; $n): if $v == null then null elif ($rs != null and $rs <= $n) then 0 else ($v | round) end;
. as $in
| (now | floor) as $now
| (($settings | fromjson?) // {}) as $set
| (($usage | fromjson?) // {}) as $u
| (($ledger | fromjson?) // {}) as $led
| ($in.session_id // "" | tostring) as $sid
| ($in.rate_limits.five_hour.used_percentage // "" | if . == "" then . else round end) as $rl5
| ($in.rate_limits.seven_day.used_percentage // "" | if . == "" then . else round end) as $rlw
| ($u.accounts[(if $fbid == "" or $fbid == "?" then ($u.default_account // "") else $fbid end)] // {}) as $row
| (if $rl5 == "" and $auth == "MAX" and $usage != "" then
     {on: true,
      five: ($row.five_hour.utilization // "" | if . == "" then . else round end),
      reset: ($row.five_hour.resets_at_epoch // "" | tostring),
      wk: ($row.seven_day.utilization // "" | if . == "" then . else round end),
      bad: ($row.auth_ok == false)}
   else
     {on: false, five: $rl5, reset: ($in.rate_limits.five_hour.resets_at // "" | tostring), wk: $rlw, bad: false}
   end) as $fb
| [ "S",
    ($in.model.display_name // "Unknown" | tostring),
    ($in.effort.level // "auto" | tostring),
    ($in.thinking.enabled | tostring),
    ($in.workspace.current_dir // "~" | tostring),
    ($in.context_window.context_window_size // 200000 | tostring),
    ($in.context_window.used_percentage // 0 | floor | tostring),
    $sid,
    ($in.transcript_path // "" | tostring),
    ($in.cost.total_duration_ms // 0 | floor | tostring),
    ($rl5 | tostring),
    ($in.rate_limits.five_hour.resets_at // "" | tostring),
    ($rlw | tostring),
    ($in.rate_limits.seven_day.resets_at // "" | tostring),
    ($in.prompt_cache.requests // 0 | tostring),
    ($in.prompt_cache.hit_ratio // "" | tostring),
    ($in.prompt_cache.warm | tostring),
    ($in.model.display_name // "" | tostring),
    ($in.workspace.current_dir // "" | tostring),
    ($set.autoCompactWindow // "" | tostring),
    ($now | tostring),
    ($fb.five | tostring),
    ($fb.reset | tostring),
    ($fb.wk | tostring),
    (if $fb.bad then "1" else "0" end) ] as $S
| (if $auth == "MAX" and $usage != "" then
     ($u.accounts // {}) as $accts
     | [ $accts | to_entries[] | select(.value.enabled != false) | .key as $id | .value as $v
         | { id: $id,
             five: live($v.five_hour.value; $v.five_hour.value_resets_at_epoch; $now),
             wk: (if $id == $own and $fb.wk != "" then $fb.wk else live($v.seven_day.value; $v.seven_day.value_resets_at_epoch; $now) end),
             mult: (($v.plan // "" | ascii_downcase) as $p
                    | if $p == "ultra" then 20 elif $p == "max" then 5
                      else ([$p | scan("([0-9]+)x")[0] | tonumber] | .[0]) end),
             stale: (($v.sampled_at // 0) < ($now - 1800)),
             five_old: (($v.five_hour.utilization == null) and ($v.five_hour.value != null)),
             wk_old: (($v.seven_day.utilization == null) and ($v.seven_day.value != null)),
             bad: ($v.auth_ok == false),
             mark: (if ($v.mode.expired // false) then ""
                    else ({drain: "↓", reserve: "◆", paused: "‖"}[$v.mode.kind // ""] // "") end) } ] as $acc
     | ($acc | all(.mult != null)) as $weighted
     | ($acc | map(select(.wk != null) | . + {w: (if $weighted then .mult else 1 end)})) as $known
     | (if ($acc | length) < 2 or ($known | length) == 0 then ""
        else (($known | map(.w * .wk) | add) / ($known | map(.w) | add) | round | tostring) end) as $pool
     | [["P", $pool]] + ($acc | map(["A", .id, (.five // "" | tostring), (.wk // "" | tostring),
         (if .stale then "1" else "0" end), (if .bad then "1" else "0" end), .mark,
         (if .five_old then "1" else "0" end), (if .wk_old then "1" else "0" end)]))
   else [] end) as $rows
| (if ($led | type) == "object" then
     $led as $e
     | [["T", ($e.total | tostring), ($e.fmt // "" | tostring)]]
       + [(($e.files // {}) | objects | to_entries[]) | select(.value | type == "array" and length == 4)
          | ["F", (.value[0] | tostring), (.value[1] | tostring), (.value[2] | tostring), (.value[3] | tostring), .key]]
   else [] end) as $tok
| ([$S] + $rows + $tok)[] | join("\u001f")
'
_sl=$(jq -r --rawfile settings "$_set_in" --rawfile usage "$_usage_in" --rawfile ledger "$_ledger_in" \
  --arg auth "$auth_mode" --arg own "$_own_id" --arg fbid "$account_id" "$_SL_JQ" <<< "$input")

# ── Parse the jq records ────────────────────────────────────────────────────────
_pool_pct=""
accounts_part=""
pool_part=""
_own_live=0
_own_done=0
L_size=(); L_off=(); L_sum=(); L_last=(); L_path=()
_tot_stored=""
_fmt_stored=""
{
  IFS=$'\x1f' read -r _tag model effort thinking cwd context_size used_percentage session_id transcript_path \
    duration_ms rl_5h rl_5h_reset rl_wk rl_wk_reset cache_requests cache_hit cache_warm feed_model feed_cwd \
    compact_window _now_s _5h_pct _5h_reset _wk_pct fb_bad
  [ -n "$_now_s" ] || _now_s=$(date +%s)
  [ -n "$_5h_pct$_wk_pct" ] && _own_live=1
  [ "$fb_bad" = "1" ] && login_warn="\033[33m⚠ claude.ai login${reset}"
  while IFS= read -r _line; do
    IFS=$'\x1f' read -r _tag _f1 _f2 _f3 _f4 _f5 _f6 _f7 _f8 <<< "$_line"
    case "$_tag" in
      P) _pool_pct="$_f1" ;;
      A) _account_row "$_f1" "$_f2" "$_f3" "$_f4" "$_f5" "$_f6" "$_f7" "$_f8" ;;
      # the ledger is a file other processes write: only numbers reach the arithmetic, only a count-like fmt is rendered
      T) [[ "$_f1" =~ ^(0|[1-9][0-9]*)$ ]] && _tot_stored="$_f1"; [[ "$_f2" =~ ^[0-9.kM]*$ ]] && _fmt_stored="$_f2" ;;
      F) if [[ "$_f1" =~ ^(0|[1-9][0-9]*)$ && "$_f2" =~ ^(0|[1-9][0-9]*)$ && "$_f3" =~ ^(0|[1-9][0-9]*)$ ]]; then
           [[ "$_f4" =~ ^[A-Za-z0-9_-]*$ ]] || _f4=""
           L_size+=("$_f1"); L_off+=("$_f2"); L_sum+=("$_f3"); L_last+=("$_f4"); L_path+=("$_f5")
         fi ;;
    esac
  done
} <<< "$_sl"

# ── Accounts segment (files only) ──────────────────────────────────────────────
# One final segment: every enabled account as <id> <5h>/<wk> in registry order, then ∑<pool>% (plan-weighted weekly use,
# the formula of Tinycast's usage/summary.ts: weight = plan multiple, all 1 when one is unknown). The own account uses
# the session's live numbers and is bold; the others come from usage_accounts.json (the background refresh), grey when
# the sample is over 30 min old or the login failed (✗login). No pool for a single account.
if [ "$auth_mode" = "MAX" ]; then
  if [ "$_own_live" = "1" ] && [ "$_own_done" = "0" ]; then
    _account_entry "$_own_id" "$_5h_pct" "$_wk_pct" 0 0 1
    accounts_part="${_seg}${accounts_part:+ · $accounts_part}"
  fi
  if [ -n "$_pool_pct" ]; then
    _pct_color "$_pool_pct"
    pool_part="∑${_pc}${_pool_pct}%${reset}"
  fi
  [ -n "$pool_part" ] && accounts_part="${accounts_part} · ${pool_part}"
fi

# Stdin figures also feed the host's quota view (agw quota-report) and claude-account's quota sample: throttled to
# once a minute per account, fire-and-forget, nothing spawned on the other renders.
if [ -n "$rl_5h" ] || [ -n "$rl_wk" ]; then
  _push_stamp="$_SL_DIR/usage_push_${_ca_key//\//_}.stamp"   # per account: one account's sessions must not starve the other's POST
  _pushed_at=""
  [ -s "$_push_stamp" ] && read -r _pushed_at < "$_push_stamp"
  if [ $(( _now_s - ${_pushed_at:-0} )) -gt 60 ]; then
    mkdir -p "$_SL_DIR" && echo "$_now_s" > "$_push_stamp"
    # Account: the badge's resolution. Unknown (not resolved yet, "?" for an unregistered dir) means no report: never guess iu.
    _acct="${account_id:-}"
    _agw=$(command -v agw 2>/dev/null || echo "$HOME/.local/bin/agw")
    if [ -n "$rl_5h" ] && [[ "$_acct" =~ ^[a-z][a-z0-9-]{0,15}$ ]] && [ -x "$_agw" ]; then
      _rep=(--five-hour-pct "$rl_5h" --account "$_acct")
      [[ "$rl_5h_reset" =~ ^[0-9]+$ ]] && [ "$rl_5h_reset" -gt "$_now_s" ] && _rep+=(--five-hour-mins-left $(( (rl_5h_reset - _now_s) / 60 )))
      [ -n "$rl_wk" ] && _rep+=(--seven-day-pct "$rl_wk")
      ( "$_agw" quota-report "${_rep[@]}" >/dev/null 2>&1 ) &
    fi
    disown 2>/dev/null
    # Same throttle: resolve the account and feed its quota sample (claude-account record, atomic).
    _rec=()
    [ -n "$rl_5h" ] && _rec+=(--s "$rl_5h")
    [ -n "$rl_5h" ] && [[ "$rl_5h_reset" =~ ^[0-9]+$ ]] && _rec+=(--s-reset "$rl_5h_reset")
    [ -n "$rl_wk" ] && _rec+=(--w "$rl_wk")
    [[ "$rl_wk_reset" =~ ^[0-9]+$ ]] && _rec+=(--w-reset "$rl_wk_reset")
    [ -n "$session_id" ] && _rec+=(--session "$session_id")
    [ -n "$feed_model" ] && _rec+=(--model "$feed_model")
    [ -n "$feed_cwd" ] && _rec+=(--cwd "$feed_cwd")
    ( _ca_record "${_rec[@]}" ) >/dev/null 2>&1 &
    disown 2>/dev/null
  fi
fi

# Refresh of usage_accounts.json: a background step, at most once a minute on Max (usage_accounts.stamp).
if [ "$auth_mode" = "MAX" ]; then
  _acc_at=""
  [ -s "$_SL_DIR/usage_accounts.stamp" ] && read -r _acc_at < "$_SL_DIR/usage_accounts.stamp"
  if [ $(( _now_s - ${_acc_at:-0} )) -gt 60 ]; then
    mkdir -p "$_SL_DIR" && echo "$_now_s" > "$_SL_DIR/usage_accounts.stamp"
    ( _refresh_accounts ) >/dev/null 2>&1 &
    disown 2>/dev/null
  fi
fi

# Ledgers and leftover temp files of killed renders go after a day: a background step, at most once an hour.
# usage_accounts.json stays, its old figures still render (grey).
_pruned_at=""
[ -s "$_SL_DIR/prune.stamp" ] && read -r _pruned_at < "$_SL_DIR/prune.stamp"
[[ "$_pruned_at" =~ ^[1-9][0-9]*$ ]] || _pruned_at=0
if [ $(( _now_s - _pruned_at )) -gt 3600 ]; then
  mkdir -p "$_SL_DIR" && echo "$_now_s" > "$_SL_DIR/prune.stamp"
  # only names this script writes: CLAUDE_SL_DIR could name a directory that holds other files
  ( find "$_SL_DIR/" -maxdepth 1 -type f -mmin +1440 \( -name 'tokens_*.json*' -o -name 'token_ledger.json*' \
      -o -name 'account_v2_*' -o -name 'git_*' -o -name '.usage_accounts.*' -o -name '*.stamp' \) -delete ) >/dev/null 2>&1 &
  disown 2>/dev/null
fi

# Minutes until the own 5h window resets (epoch seconds; anything else is skipped). Rendered after the own
# entry only while the line stays within _MAX_COLS (see the output section).
countdown=""
if [ -n "$_5h_pct" ] && [[ "$_5h_reset" =~ ^[0-9]+$ ]] && [ "$_5h_reset" -gt "$_now_s" ]; then
  countdown=" ↺$(( (_5h_reset - _now_s) / 60 ))m"
fi

# ── Model ───────────────────────────────────────────────────────────────────────
# Effort comes from stdin: it is per-model since 2.1.251, so settings.json's
# effortLevel is not what the session runs at.
[ "$thinking" = "false" ] && effort="${effort} ·no-think"

# ── Working directory ──────────────────────────────────────────────────────────
# Show just the project name (last path segment). For worktrees, the last segment
# is the project (wtp's layout: <repo>.worktrees/<branch>/<repo>), so the basename
# collapses both regular repos and worktree checkouts to the same display.
if [ "$cwd" = "$HOME" ]; then
  cwd_display="~"
else
  _cwd_trim="${cwd%/}"
  if [ -z "$_cwd_trim" ] && [ -n "$cwd" ]; then cwd_display="/"; else cwd_display="${_cwd_trim##*/}"; fi
fi

# ── Context window ─────────────────────────────────────────────────────────────
# Usable = where auto-compaction fires: autoCompactWindow (env wins, then settings), capped at the
# model window; unset -> window minus the ~30k autocompact buffer.
compact_window="${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-$compact_window}"
case "$compact_window" in *[kK]) compact_window=$((${compact_window%[kK]} * 1000)) ;; *[mM]) compact_window=$((${compact_window%[mM]} * 1000000)) ;; esac
if [[ "$compact_window" =~ ^[0-9]+$ ]] && [ "$compact_window" -gt 0 ] && [ "$compact_window" -lt "$context_size" ]; then
  usable_size=$compact_window
else
  usable_size=$((context_size - 30000))
fi
usable_k=$((usable_size / 1000))
used_tokens=$((used_percentage * context_size / 100))
used_k=$((used_tokens / 1000))

if [ "$usable_size" -gt 0 ]; then
  usable_pct=$((used_tokens * 100 / usable_size))
else
  usable_pct=0
fi

if [ "$usable_pct" -lt 50 ]; then
  color="\033[32m"   # green
elif [ "$usable_pct" -lt 75 ]; then
  color="\033[33m"   # yellow
else
  color="\033[31m"   # red
fi
reset="\033[0m"
printf -v pct_colored "${color}%d%%${reset}" "$usable_pct"

# ── Session tokens (main loop + all subagents, cache reads excluded) ───────────
# Subagent transcripts carry the *same* sessionId as their parent and live
# alongside the main transcript at <project>/<sessionId>/subagents/*.jsonl. Sum
# usage across all of them for a true per-session total.
# cache_read_input_tokens is the FULL accumulated prior context re-read from
# cache on every turn, so it is left out: only input + output + cache_creation are new per turn.
# A model call counts once: Claude Code writes one line per content block and repeats the call's usage on each, so an
# assistant line with the message.id of the last counted one is skipped. A line that sums to 0 (REPL tool calls, each
# with its own id, between the lines of one call) is left out first. A line without an id always counts.
# The ledger (tokens_<session>.json, read by the jq above) keeps per file the size seen, the bytes summed so far, their
# tokens and the last counted id (a call can straddle two renders), whole lines only: a line still being written waits for its newline. A render stats
# the files in one process and reads only what each one gained; a file that shrank is read from byte 0.
# jq over a transcript from its offset: "<bytes of whole lines> <tokens summed> <last counted id>"
_TOKEN_DELTA='
  split("\n") as $lines
  | ($lines[:-1]) as $full
  | ($full | map(utf8bytelength + 1) | add // 0) as $consumed
  | (reduce ($full[] | fromjson? | (try (select(.type == "assistant") | .message | select(.usage != null)
       | {id: (.id // "" | tostring),
          n: (.usage | (.input_tokens // 0) + (.output_tokens // 0) + (.cache_creation_input_tokens // 0))}
       | select(.n > 0)) catch empty)) as $m
       ({sum: 0, last: $last};
        if $m.id != "" and $m.id == .last then . else {sum: (.sum + $m.n), last: $m.id} end)) as $r
  | "\($consumed) \($r.sum) \(if ($r.last | test("^[A-Za-z0-9_-]+$")) then $r.last else "" end)"'
tokens_fmt=""
if [ -n "$session_id" ] && [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
  _tdir="${transcript_path%/*}"
  [ "$_tdir" = "$transcript_path" ] && _tdir="."
  shopt -s nullglob
  sub_files=("$_tdir/$session_id/subagents"/*.jsonl)
  shopt -u nullglob
  tok_files=("$transcript_path" "${sub_files[@]}")
  _sizes=$(stat -f%z "${tok_files[@]}" 2>/dev/null)
  sizes=()
  while IFS= read -r _sz; do sizes+=("$_sz"); done <<< "$_sizes"
  _tok_ok=1
  [ "${#sizes[@]}" -eq "${#tok_files[@]}" ] || _tok_ok=0
  for _sz in "${sizes[@]}"; do [[ "$_sz" =~ ^[0-9]+$ ]] || _tok_ok=0; done
  if [ "$_tok_ok" = "1" ]; then
    total_tokens=0
    changed=0
    _rows=()
    for _i in "${!tok_files[@]}"; do
      _f="${tok_files[$_i]}"
      _sz="${sizes[$_i]}"
      _st_sz=-1; _st_off=0; _st_sum=0; _st_last=""
      for _k in "${!L_path[@]}"; do
        if [ "${L_path[$_k]}" = "$_f" ]; then
          _st_sz="${L_size[$_k]}"; _st_off="${L_off[$_k]}"; _st_sum="${L_sum[$_k]}"; _st_last="${L_last[$_k]}"
          break
        fi
      done
      if [ "$_sz" != "$_st_sz" ]; then
        changed=1
        [ "$_sz" -lt "$_st_sz" ] && { _st_off=0; _st_sum=0; _st_last=""; }
        _consumed=0; _dsum=0; _dlast="$_st_last"
        read -r _consumed _dsum _dlast <<< "$(tail -c +$(( _st_off + 1 )) "$_f" 2>/dev/null | jq -Rrs --arg last "$_st_last" "$_TOKEN_DELTA")"
        _st_last="$_dlast"
        _st_off=$(( _st_off + ${_consumed:-0} ))
        _st_sum=$(( _st_sum + ${_dsum:-0} ))
        _st_sz="$_sz"
      fi
      total_tokens=$(( total_tokens + _st_sum ))
      _rows+=("$_sz"$'\x1f'"$_st_off"$'\x1f'"$_st_sum"$'\x1f'"$_st_last"$'\x1f'"$_f")
    done
    if [ "$changed" = "0" ] && [ -n "$_fmt_stored" ] && [ "$total_tokens" = "$_tot_stored" ]; then
      tokens_fmt="$_fmt_stored"
    else
      _fmt_tokens "$total_tokens"
    fi
    if [ "$changed" = "1" ] && [ -n "$_ledger" ]; then
      mkdir -p "$_SL_DIR"
      printf '%s\n' "${_rows[@]}" | jq -Rnc --argjson total "$total_tokens" --arg fmt "$tokens_fmt" '
        {total: $total, fmt: $fmt,
         files: ([inputs | split("\u001f")
                  | {key: .[4], value: [(.[0] | tonumber), (.[1] | tonumber), (.[2] | tonumber), .[3]]}] | from_entries)}
        ' > "$_ledger.$$" && mv "$_ledger.$$" "$_ledger" || rm -f "$_ledger.$$"
    fi
  else
    # a transcript went away between stat and read: keep the ledger's figure, write nothing
    tokens_fmt="$_fmt_stored"
  fi
fi

# ── Duration ───────────────────────────────────────────────────────────────────
duration_s=$((duration_ms / 1000))
hours=$((duration_s / 3600))
minutes=$(((duration_s % 3600) / 60))
if [ "$hours" -ge 1 ]; then
  duration="${hours}h ${minutes}min"
else
  duration="${minutes}min"
fi

# ── Prompt cache ───────────────────────────────────────────────────────────────
# Hit ratio of this session's main loop; `cold` once the TTL has lapsed, i.e. the
# next turn re-writes the whole prefix. Shown only after the first request.
cache_part=""
if [ "${cache_requests:-0}" -gt 0 ] && [ -n "$cache_hit" ]; then
  _ratio_to_pct "$cache_hit"
  if [ "$_hit" -ge 80 ]; then
    _cc="\033[32m"
  elif [ "$_hit" -ge 50 ]; then
    _cc="\033[33m"
  else
    _cc="\033[31m"
  fi
  cache_part="⚡${_cc}${_hit}%${reset}"
  [ "$cache_warm" = "false" ] && cache_part="${cache_part} \033[36mcold${reset}"
fi

# ── Git (one status per worktree, reused for 5 s) ──────────────────────────────
# One `git status --porcelain=v2 --branch` answers the branch and the dirty flag. GIT_OPTIONAL_LOCKS=0: a render
# never takes the index lock from the user's own git command. Sets _gicon: ✓ clean, * dirty (or unborn),
# !! unmerged, - not a repo; and _gbranch.
_git_state() {
  local cache="$_SL_DIR/git_${cwd//\//_}" ts=0 out rc line head="" oid="" unmerged=0 dirty=0
  if [ -s "$cache" ]; then read -r ts _gicon _gbranch < "$cache"; fi
  [[ "$ts" =~ ^[0-9]+$ ]] || ts=0
  if [ -n "$_gicon" ] && [ $(( _now_s - ts )) -ge 0 ] && [ $(( _now_s - ts )) -le 5 ]; then return 0; fi
  out=$(GIT_OPTIONAL_LOCKS=0 git -C "$cwd" -c core.useBuiltinFSMonitor=false status --porcelain=v2 --branch --untracked-files=no 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    _gicon="-"; _gbranch="-"
  else
    while IFS= read -r line; do
      case "$line" in
        "# branch.oid "*) oid="${line#"# branch.oid "}" ;;
        "# branch.head "*) head="${line#"# branch.head "}" ;;
        u\ *) unmerged=1 ;;
        [12]\ *) dirty=1 ;;
      esac
    done <<< "$out"
    _gbranch="$head"
    [ "$head" = "(detached)" ] && _gbranch="HEAD"
    [ "$oid" = "(initial)" ] && _gbranch="HEAD"
    [ -n "$_gbranch" ] || _gbranch="?"
    if [ "$unmerged" = "1" ]; then
      _gicon="!!"
    elif [ "$dirty" = "1" ] || [ "$oid" = "(initial)" ]; then
      _gicon="*"
    else
      _gicon="✓"
    fi
  fi
  printf '%s %s %s\n' "$_now_s" "$_gicon" "$_gbranch" > "$cache.$$" && mv "$cache.$$" "$cache"
}
_git_state
git_section=""
if [ "$_gicon" != "-" ]; then
  branch="$_gbranch"
  # Truncate long branch names at 22 chars
  if [ ${#branch} -gt 22 ]; then
    branch="${branch:0:22}…"
  fi
  git_section=" | ${_gicon} ${branch}"
fi

# ── Output ─────────────────────────────────────────────────────────────────────
# $1 = the own entry's 5h reset countdown (" ↺90m" or ""): kept only while line 1 fits _MAX_COLS.
_MAX_COLS=130
_compose_line1() {
  local l="${auth_mode}${account_badge:+ $account_badge} · ${model} · ${effort} | ${used_k}k/${usable_k}k ${pct_colored}"
  [ -n "$tokens_fmt" ] && l="${l} | Σ${tokens_fmt}"
  [ -n "$cache_part" ] && l="${l} | ${cache_part}"
  l="${l} | ${duration}"
  [ -n "$login_warn" ] && l="${l} | ${login_warn}"
  [ -n "$accounts_part" ] && l="${l} | ${accounts_part//@CD@/$1}"
  line1="$l"
}
# Visible columns of an escaped string, into _vw: colour codes out, then one column per UTF-8 character
# (the C-locale byte count less the continuation bytes), so the width does not depend on the locale.
_visible_width() {
  local LC_ALL=C s
  printf -v s '%b' "$1"
  s="${s//$'\033'\[*([0-9;])m/}"
  s="${s//[$'\200'-$'\277']/}"
  _vw="${#s}"
}
_compose_line1 "$countdown"
if [ -n "$countdown" ]; then
  _visible_width "$line1"
  if [ "$_vw" -gt "$_MAX_COLS" ]; then _compose_line1 ""; fi
fi
echo -e "$line1"
echo -e "${cwd_display}${git_section}"
exit 0
