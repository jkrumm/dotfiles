#!/usr/bin/env bash
set -uo pipefail

# remote-dev — drive the mini's herdr-core terminals and Claude agents.
#
# The three-layer model (Tailscale / herdr-core / Caddy) is about *getting a
# terminal*. This script is the layer above it: preparing and steering the work
# itself, without needing a terminal at all. That distinction is the whole point
# — the Herdr app is how you go and look; everything here you can do from
# the MacBook while attached to nothing.
#
# Routing is deliberate and invisible: every subcommand runs on the dev host,
# whether you are sitting at it or a hop away. There is one definition of "am I
# the dev host" (the secrets backend marker, same signal `git-headless`
# keys off) so the two machines can share one command surface.
#
# The MacBook's sanctioned repos are dotfiles/dotfiles-private/brain —
# no project repos. `work` resolves paths ON the host, which
# is why it takes no path — a MacBook-side project-repo path would be
# meaningless.

HOST="${REMOTE_DEV_HOST:-mini}"

# Colour codes only on a terminal: a piped stderr (an agent's) must not carry ESC bytes.
err_line() { if [[ -t 2 ]]; then printf '\033[31merror:\033[0m %s\n' "$*" >&2; else printf 'error: %s\n' "$*" >&2; fi; }
usage_die() { err_line "$@"; exit 2; } # a malformed command line: exit 2, nothing started
die()  { err_line "$@"; exit 1; }
note() { printf '\033[2m%s\033[0m\n' "$*"; }
# " --effort '<level>'" for a spawned agent: RD_EFFORT wins, then the factory role's effort ($2),
# else the per-model default from config/claude-effort.json (Sonnet, Opus and Fable medium); empty
# when none applies.
rd_effort_flag() { # <model> [role-effort]
  local level
  if [[ -n "${RD_EFFORT:-}" ]]; then
    level=$RD_EFFORT
  elif [[ -n "${2:-}" ]]; then
    level=$2
  else
    level=$(jq -r --arg m "$(printf %s "$1" | tr '[:upper:]' '[:lower:]')" 'del(._note) | if $m == "" then .default else (to_entries | map(select(.key as $k | $k != "default" and ($m | contains($k)))) | .[0].value) end // empty' \
      "${CLAUDE_EFFORT_TABLE:-$HOME/SourceRoot/dotfiles/config/claude-effort.json}" 2>/dev/null) || level=""
    [[ -z "$level" ]] && return 0
  fi
  case "$level" in
    low|medium|high|xhigh|max) printf " --effort '%s'" "$level" ;;
    *) die "RD_EFFORT must be low|medium|high|xhigh|max (got '$level')" ;;
  esac
}

# --- role table (FL4) ---------------------------------------------------------
# `--role <role>` reads tier + effort from the factory's role table (`factory role get`). It is a
# client lookup that fails open: a dead, missing, slow or off-schema factory costs one stderr line and the
# spawn keeps today's defaults. Only a factory that ANSWERS "no such role" (or a malformed role name)
# is a usage error, exit 2.
ROLE=""            # --role given on the command line
ROLE_TIER=""       # resolved tier alias (haiku|sonnet|opus), empty when the lookup failed open
ROLE_EFFORT=""     # resolved effort, empty when the lookup failed open
ROLE_TIMEOUT_S=2
SPAWN_MODEL=""; SPAWN_EFFORT=""; SPAWN_EFFORT_FLAG=""
PICK_ENV=()
# --mcp <name>[,<name>]: MCP servers this agent admits (config/mcp/ files, the launchers' rule). MCP_BAD names the first unknown one.
MCP_NAMES=""
MCP_BAD=""
MCP_DIR=""
MCP_KNOWN=""
MCP_LOADED=""

role_usage_error() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 2; }

# True when a factory reply says the role does not exist: error.kind "not_found" or an "unknown role"
# message. A bare "unknown command" (a factory without the verb yet) is NOT this — that fails open.
role_not_found() { # <text>
  jq -e '(try (.error | objects) catch null // {}) | (.kind == "not_found") or ((.message // "") | test("unknown role|no such role"; "i"))' \
    <<<"$1" >/dev/null 2>&1
}

rd_role_resolve() { # <role>
  local role=$1 out err efile rc=0 why=""
  ROLE_TIER=""; ROLE_EFFORT=""
  [[ $role =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || role_usage_error "invalid role name '$role' — see factory role list (lead|implementer|verifier|reviewer|Explore)"
  efile=$(mktemp "${TMPDIR:-/tmp}/rd-role.XXXXXX") || efile=/dev/null
  # The timeout binary is resolved on the host (coreutils is `timeout` or Homebrew's `gtimeout`); without one the
  # lookup runs unbounded rather than failing.
  out=$(host_run "PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:\$PATH\"; t=\$(command -v timeout || command -v gtimeout); \${t:+\"\$t\"} \${t:+$ROLE_TIMEOUT_S} factory role get '$role' --format json" 2>"$efile") || rc=$?
  err=$(cat "$efile" 2>/dev/null); [[ $efile == /dev/null ]] || rm -f "$efile"

  if (( rc == 0 )); then
    if jq -e --arg r "$role" '.role == $r and (.tier | IN("haiku","sonnet","opus")) and (.effort | IN("low","medium","high","xhigh","max"))' \
         <<<"$out" >/dev/null 2>&1; then
      ROLE_TIER=$(jq -r .tier <<<"$out"); ROLE_EFFORT=$(jq -r .effort <<<"$out")
      return 0
    fi
    why="its answer did not match the role schema"
  elif role_not_found "$out" || role_not_found "$err"; then
    role_usage_error "unknown role '$role' — see factory role list (lead|implementer|verifier|reviewer|Explore)"
  elif (( rc == 124 )); then why="no answer within ${ROLE_TIMEOUT_S} s"
  elif (( rc == 127 )); then why="factory is not installed"
  else why="factory exited $rc"
  fi
  echo "rd: factory role '$role' unavailable ($why) - using the default model and effort" >&2
  return 0
}

# True only when a factory reply is the structured answer "this does not exist" (error.kind "not_found"). Message
# text is not matched: "config not found" is a fault, not an answer about the spawn or session asked for.
factory_not_found() { # <text>
  jq -e '(try (.error | objects) catch null // {}) | .kind == "not_found"' <<<"$1" >/dev/null 2>&1
}

# Model and effort for a spawn: RD_MODEL / RD_EFFORT, then the --role (or the verb's default
# role, $1), then today's defaults ($2: the fallback model, empty for `work`). Sets SPAWN_MODEL
# and SPAWN_EFFORT (empty, or the bare model / level for claude's argv). The lookup is skipped only when
# both env vars already decide everything and no --role was asked for.
rd_spawn_flags() { # <default-role> <fallback-model>
  local role=${ROLE:-${1:-}} model
  ROLE_TIER=""; ROLE_EFFORT=""
  if [[ -n $role ]] && { [[ -n $ROLE ]] || [[ -z ${RD_MODEL:-} || -z ${RD_EFFORT:-} ]]; }; then
    rd_role_resolve "$role"
  fi
  model=${RD_MODEL:-${ROLE_TIER:-${2:-}}}
  SPAWN_EFFORT_FLAG=""; SPAWN_EFFORT=""; SPAWN_MODEL=$model
  if [[ -n $model || -n ${RD_EFFORT:-} || -n $ROLE_EFFORT ]]; then
    SPAWN_EFFORT_FLAG=$(rd_effort_flag "$model" "$ROLE_EFFORT") || exit 1 # a bad RD_EFFORT dies in the subshell: stop here too
    SPAWN_EFFORT=${SPAWN_EFFORT_FLAG#* \'}; SPAWN_EFFORT=${SPAWN_EFFORT%\'} # the bare level, for claude's argv
  fi
}

# --- routing -----------------------------------------------------------------

on_dev_host() {
  [[ "$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" 2>/dev/null)" == "cache" ]]
}

# Run a command string on the dev host. Local exec when we are already there,
# one ssh hop otherwise. ControlMaster makes the hop ~free and, more to the
# point, keeps it to a single biometric approval per 10 minutes.
host_run() {
  if on_dev_host; then
    bash -c "$1"
  else
    # SC2029: remote-side expansion is the intent — $HOME differs between the
    # two machines ($USER differs), so these must expand THERE, not here.
    # shellcheck disable=SC2029
    ssh "$HOST" "$1"
  fi
}

# --- herdr-core (hc) -----------------------------------------------------------
#
# Every agent lives in herdr-core (docs/herdr-core.md §Port design). Three rules hold for all of it:
#  - Nothing here may START a core. Any `hc` call, `hc connect` included, auto-starts one when none runs, and a core
#    born in an ssh session has no keychain. So `require_core` asks launchd first, and nothing calls `hc update`,
#    `hc server restart|stop` or `hc machine update`.
#  - A spawn goes over the API (`hc connect`, JSON-RPC `terminal.run`), because the CLI's `hc run` cannot pass `env`
#    and a core's own environment is every terminal's environment (docs/herdr-core.md §Spawn contract).
#  - `hc` runs on the dev host: the MacBook hops over ssh like for everything else.
APP_DOC=herdr-app
HC_PRE='PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH";'
CORE_OK=""

# `hc <args…>` on the dev host; every argument is quoted for the far shell, so text arrives byte-identical. Bounded by
# the host's `timeout`/`gtimeout` (RD_HC_TIMEOUT_S, default 30 s; the discovery factory_host uses): rc 124 = timed out.
# A host with neither runs it unbounded rather than not at all: hc is the only path left.
hc_host() {
  local args="" a
  for a in "$@"; do args+=" $(printf '%q' "$a")"; done
  # Two one-word expansions, not \${t:+\$t 30}: over ssh this runs in the mini's login shell (zsh), which does not
  # word-split an unquoted expansion, so "timeout 30" would be looked up as one command name (rc 127).
  host_run "$HC_PRE t=''; for c in ${RD_TIMEOUT_CMDS:-timeout gtimeout}; do t=\$(command -v \$c) && break; done; \${t:+\"\$t\"} \${t:+${RD_HC_TIMEOUT_S:-30}} hc$args"
}

# Die unless the dev host's core is up as scripts/lib/core-up.sh defines it (launchd job running AND its socket answers;
# never an hc call). HC_SESSION names another core (a scratch one in tests): the caller owns it, but only on the dev host
# itself: a MacBook's HC_SESSION is not forwarded over ssh, so the mini's core is still the one.
require_core() {
  [[ -z $CORE_OK ]] || return 0
  if [[ -z ${HC_SESSION:-} ]] || ! on_dev_host; then
    local out rc=0
    if on_dev_host; then
      out=$(bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/core-up.sh" 2>&1) || rc=$?
    else
      out=$(host_run 'bash "$HOME/SourceRoot/dotfiles/scripts/lib/core-up.sh"' 2>&1) || rc=$?
    fi
    (( rc == 255 )) \
      && die "no answer from $HOST — nothing ran there at all; check the ssh hop with 'make doctor'"
    (( rc == 127 )) \
      && die "$HOST has no scripts/lib/core-up.sh: its dotfiles checkout is behind (git pull there)"
    (( rc == 0 )) \
      || die "herdr-core is not up on $HOST (any hc call would start a stray one): ${out:-no reason given} — or run 'make doctor'"
  fi
  CORE_OK=1
}

# One JSON-RPC call over `hc connect`. Prints the answer line ({result} or {error}); rc 1 when nothing usable came back
# (HC_RPC_RC = the transport's exit code, 124 when the call timed out).
HC_RPC_RC=0
hc_rpc() { # <method> [params-json]
  local params=${2:-} req out rc=0
  [[ -n $params ]] || params='{}'
  # params on stdin: a document can outgrow argv
  req=$(jq -c --arg m "$1" '{jsonrpc:"2.0",id:1,method:$m,params:.}' <<<"$params") || return 1
  out=$(printf '%s\n' "$req" | hc_host connect 2>/dev/null) || rc=$?
  HC_RPC_RC=$rc
  (( rc == 0 )) || return 1
  out=$(jq -c 'select(.id == 1)' <<<"$out" 2>/dev/null | head -1)
  [[ -n $out ]] || return 1
  printf '%s' "$out"
}
# The kind of an error answer ("conflict", "not_found", …); empty for a result.
rpc_kind() { jq -r 'if .error then (.error.data.kind // "error") else empty end' <<<"$1" 2>/dev/null; }
rpc_message() { jq -r '.error.message // "no reason given"' <<<"$1" 2>/dev/null; }

# The live terminals as a JSON array (full records: labels, parent, status, argv, cwd). Dies naming the core.
# HC_ROSTER holds the dev host's own terminals: a linked machine's (`mini/t3`, `macbook/t1`) is not ours to close, read,
# steer or count. HC_ROSTER_ALL keeps them, for the listing.
HC_ROSTER="[]"
HC_ROSTER_ALL="[]"
hc_roster() {
  local resp
  if ! resp=$(hc_rpc terminal.list) || ! jq -e '.result.terminals | arrays' <<<"$resp" >/dev/null 2>&1; then
    die "could not read the terminal roster from $HOST — the core, not the agent ('hc ls' there, or 'make doctor')"
  fi
  HC_ROSTER_ALL=$(jq -c '.result.terminals' <<<"$resp")
  HC_ROSTER=$(jq -c '[.[] | select((.address | tostring | contains("/")) | not)]' <<<"$HC_ROSTER_ALL")
}

# An agent is a terminal that reports a status or runs claude itself: a plain shell is not.
HC_JQ_DEFS='def prog: ((.foreground.argv // .argv // [])[0] // "") | split("/") | last;
def agent: ((.status // null) != null) or (prog == "claude");
def base: (.cwd // "") | split("/") | last;'

# hc refuses a terminal name that reads like an address (`t7`); such a name is escaped with a short hash of itself
# (HcRunner's terminalName, so the factory and rd agree).
sha12() { printf %s "$1" | shasum -a 256 | cut -c1-12; }
hc_terminal_name() {
  case $1 in
    t[0-9]*) printf 'f-%s-%s' "$(sha12 "$1" | cut -c1-6)" "${1:0:22}" ;;
    *) printf %s "$1" ;;
  esac
}

# Addresses of the live agents a token names: an address (t7), a terminal name, a repo name (the basename of the
# agent's cwd), a full cwd path, or a factory key. $1 token  $2 roster JSON.
hc_match() {
  jq -r --arg t "$1" --arg e "$(hc_terminal_name "$1")" "$HC_JQ_DEFS"'.[] | select(agent)
    | select(.address == $t or .name == $t or .name == $e or .cwd == $t or base == $t or (.labels["factory.key"] // "") == $t)
    | .address' <<<"$2" 2>/dev/null
}

# The roster an error message prints: address, repo, name, status. $2 restricts it to a set of addresses.
hc_roster_text() { # <roster> [addresses…]
  local json=$1; shift
  jq -r --arg only "$*" "$HC_JQ_DEFS"'($only | split(" ") | map(select(length > 0))) as $o
    | .[] | select(agent) | select(($o | length) == 0 or (.address as $a | $o | index($a)))
    | "    \(.address)  \(base)  \(.name // "?")  \(.status.state // "?")"' <<<"$json" 2>/dev/null
}

# The Herdr app's space for a repo, HcRunner's rule (software-factory hc-runner.ts spaceId) so that rd-direct spawns and
# the factory's land in the same one: the app's own `herdr-app` doc entry whose folder is the repo root, else a stable
# id from the full root (so ~/SourceRoot/x and ~/IuRoot/x differ). Dies when the doc cannot be read: a space is never
# made up on the strength of a call that told nothing.
hc_main_root() { # <path>: the main checkout root, never a linked worktree (a worktree's git common dir is the main .git)
  local root
  root=$(host_run "cd $(printf '%q' "$1") 2>/dev/null && { c=\$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ \"\${c##*/}\" = .git ] && printf %s \"\${c%/.git}\" || pwd -P; }") || root=""
  [[ -n $root ]] || root=$1
  printf %s "$root"
}

hc_space_id() { # <repo path>
  local root doc id
  root=$(hc_main_root "$1")
  if ! doc=$(hc_rpc doc.get "$(jq -nc --arg n "$APP_DOC" '{name:$n}')"); then
    die "could not read the $APP_DOC document from $HOST — refusing to guess a space"
  fi
  if [[ -n $(rpc_kind "$doc") && $(rpc_kind "$doc") != not_found ]]; then
    die "could not read the $APP_DOC document from $HOST ($(rpc_message "$doc")) — refusing to guess a space"
  fi
  id=$(jq -r --arg a "$1" --arg b "$root" '((.result.value | objects | .spaces | arrays) // [])
    | map(select(type == "object" and ((.folder // "") | . == $a or . == $b))) | .[0].id // empty' <<<"$doc" 2>/dev/null)
  if [[ -n $id ]]; then printf %s "$id"; return 0; fi
  printf 'sp-%s-%s' "$(basename "$root")" "$(sha12 "$root")"
}

# Give a space we are about to create its doc entry (id, name = the main checkout's basename, folder = the main checkout
# root): left alone, the app adopts the first terminal's cwd as the folder and names nothing, so a spawn from a worktree
# showed up as a space called after the worktree. No-op when the space exists or the doc is not a {spaces: [...]} object.
# Compare-and-set, retried on `conflict`; best effort, never failing the spawn.
hc_seed_space() { # <space id> <repo path>
  local doc version value resp root
  root=$(hc_main_root "$2")
  for _ in 1 2 3; do
    doc=$(hc_rpc doc.get "$(jq -nc --arg n "$APP_DOC" '{name:$n}')") || return 0
    [[ -z $(rpc_kind "$doc") ]] || return 0
    version=$(jq -r '.result.version // empty' <<<"$doc")
    [[ -n $version ]] || return 0
    value=$(jq -c --arg id "$1" --arg name "$(basename "$root")" --arg folder "$root" '.result.value
      | if type == "object" and ((.spaces | type) == "array") and ((.spaces | map(select(type == "object" and .id == $id)) | length) == 0)
        then .spaces += [{id: $id, name: $name, folder: $folder, tabs: []}]
        else empty end' <<<"$doc" 2>/dev/null)
    [[ -n $value ]] || return 0
    resp=$(hc_rpc doc.set "$(jq -c --arg n "$APP_DOC" --argjson ver "$version" '{name:$n,version:$ver,value:.}' <<<"$value")") || return 0
    [[ -n $(rpc_kind "$resp") ]] || return 0
    [[ $(rpc_kind "$resp") == conflict ]] || return 0
  done
  return 0
}

# Name a tab we made once the app has an entry for it: compare-and-set on the doc, retried on `conflict`. Best effort,
# never failing the spawn (HcRunner's nameTab): the app adopts a tab only after it has seen the terminal, so often there
# is no entry yet and the tab stays numbered.
hc_name_tab() { # <tab id> <name>
  local doc version value resp
  for _ in 1 2 3; do
    doc=$(hc_rpc doc.get "$(jq -nc --arg n "$APP_DOC" '{name:$n}')") || return 0
    [[ -z $(rpc_kind "$doc") ]] || return 0
    version=$(jq -r '.result.version // empty' <<<"$doc")
    [[ -n $version ]] || return 0
    value=$(jq -c --arg id "$1" --arg n "$2" '.result.value
      | if type == "object" and ((.spaces | type) == "array")
           and any(.spaces[] | objects | .tabs | arrays | .[] | objects; .id == $id and .name != $n)
        then .spaces |= map(if type == "object" and ((.tabs | type) == "array")
                             then .tabs |= map(if type == "object" and .id == $id then .name = $n else . end) else . end)
        else empty end' <<<"$doc" 2>/dev/null)
    [[ -n $value ]] || return 0
    resp=$(hc_rpc doc.set "$(jq -c --arg n "$APP_DOC" --argjson ver "$version" '{name:$n,version:$ver,value:.}' <<<"$value")") || return 0
    [[ -n $(rpc_kind "$resp") ]] || return 0
    [[ $(rpc_kind "$resp") == conflict ]] || return 0
  done
  return 0
}

# claude's argv as a JSON array: ["claude", flags…, "<prompt>"] (the prompt is the last argument; nothing is typed later).
# Model and effort come from rd_spawn_flags (SPAWN_MODEL / SPAWN_EFFORT).
CLAUDE_MCP_ARGS=(--strict-mcp-config) # no repo .mcp.json server in any session (docs/browser.md §Strict MCP)
# claude runs on the dev host, so the admitted names and their directory are the host's, asked there once (host_run:
# one ssh hop from the MacBook). Only a spawn with --mcp asks.
mcp_load() { # sets MCP_DIR (the host's config/mcp) and MCP_KNOWN (its names, one a line); a host that cannot answer is fatal
  local out
  [[ -n $MCP_LOADED ]] && return 0
  out=$(host_run 'd="$HOME/SourceRoot/dotfiles/config/mcp"; printf "%s\n" "$d"; for f in "$d"/*.json; do [ -f "$f" ] && { f=${f##*/}; printf "%s\n" "${f%.json}"; }; done') \
    || die "cannot read config/mcp on $HOST"
  MCP_DIR=${out%%$'\n'*}
  MCP_KNOWN=$(sed 1d <<<"$out")
  MCP_LOADED=1
}
mcp_available() { # the admitted names, ", "-separated, for a usage message
  tr '\n' ' ' <<<"$MCP_KNOWN" | sed 's/ *$//; s/ /, /g'
}
# MCP_NAMES is a comma list of admitted names; the first that is not one goes to MCP_BAD.
mcp_check() {
  local -a names=()
  local n
  [[ -n $MCP_NAMES ]] || return 0
  mcp_load
  [[ $MCP_NAMES =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]] || { MCP_BAD=$MCP_NAMES; return 1; }
  IFS=, read -ra names <<<"$MCP_NAMES"
  for n in "${names[@]}"; do
    grep -qxF -- "$n" <<<"$MCP_KNOWN" || { MCP_BAD=$n; return 1; }
  done
}
claude_argv() { # <skip-permissions 1|0> [prompt]
  local -a a=(claude)
  (( $1 )) && a+=(--dangerously-skip-permissions)
  a+=("${CLAUDE_MCP_ARGS[@]}")
  if [[ -n $MCP_NAMES ]]; then
    local -a names
    local n
    IFS=, read -ra names <<<"$MCP_NAMES"
    for n in "${names[@]}"; do a+=(--mcp-config "$MCP_DIR/$n.json"); done
  fi
  [[ -n $SPAWN_MODEL ]] && a+=(--model "$SPAWN_MODEL")
  [[ -n $SPAWN_EFFORT ]] && a+=(--effort "$SPAWN_EFFORT")
  [[ -n ${2:-} ]] && a+=("$2")
  jq -nc '$ARGS.positional' --args -- "${a[@]}"
}

# The spawn's environment, as JSON. The core's own environment is every terminal's, so the account is chosen here:
# CLAUDE_CONFIG_DIR is set for a Claude account and ABSENT for iu (never empty, never inherited). FACTORY_SESSION turns
# the account-wide hooks on for this session; PICK_ENV (pick_account) carries the account and its marker.
spawn_env() { # <agent> <role> <usage lane>
  {
    printf 'FACTORY_SESSION=%s\n' "$1"
    [[ -n $2 ]] && printf 'FACTORY_ROLE=%s\n' "$2"
    [[ -n $3 ]] && printf 'USAGE_LANE=%s\n' "$3"
    [[ -n ${USAGE_PURPOSE:-} ]] && printf 'USAGE_PURPOSE=%s\n' "$USAGE_PURPOSE"
    [[ -n ${RD_STARTED_BY:-} ]] && printf 'RD_STARTED_BY=%s\n' "$RD_STARTED_BY" # hooks/hermes-notify.ts speaks only for a Hermes start
    [[ -n ${MCP_NAMES:-} ]] && printf 'CLAUDE_MCP_ALLOW=%s\n' "$MCP_NAMES"
    (( ${#PICK_ENV[@]} )) && printf '%s\n' "${PICK_ENV[@]}"
  } | jq -Rn '[inputs | select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}] | add // {}'
}

# Start Claude in a labelled tab of the repo's space (rd's hc-direct spawn, §Spawn contract), no parent. Sets SPAWNED_ADDR
# and SPAWNED_SPACE; returns 1 with HC_START_ERR set when it did not start (a timeout is "uncertain": never retried here).
#   $1 agent  $2 cwd  $3 role (FACTORY_ROLE, may be empty)  $4 usage lane (may be empty)  $5 skip-permissions 1|0  $6 prompt (may be empty)
#   $7 the repo whose space the tab goes in
hc_start_agent() {
  local agent=$1 cwd=$2 role=$3 lane=$4 skip=$5 prompt=$6 spath=$7
  local argv env name labels tab resp kind
  HC_START_ERR=""
  [[ $prompt != -* ]] || die "a prompt cannot start with '-' (claude would read it as an option)"
  argv=$(claude_argv "$skip" "$prompt") || { HC_START_ERR="could not build claude's argv"; return 1; }
  env=$(spawn_env "$agent" "$role" "$lane") || { HC_START_ERR="could not build the spawn environment"; return 1; }
  name=$(hc_terminal_name "$agent")
  hc_pretrust "$cwd"

  SPAWNED_SPACE=$(hc_space_id "$spath") || { HC_START_ERR="could not resolve the space of $spath (above)"; return 1; }
  hc_seed_space "$SPAWNED_SPACE" "$spath"
  tab="tb-$(sha12 "$agent")"
  labels=$(jq -nc --arg s "$SPAWNED_SPACE" --arg t "$tab" '{"herdr.space":$s,"herdr.tab":$t}')
  resp=$(hc_rpc terminal.run "$(jq -nc --arg name "$name" --arg cwd "$cwd" --argjson argv "$argv" --argjson env "$env" \
    --argjson labels "$labels" \
    '{argv:$argv,cwd:$cwd,env:$env,labels:$labels,keep:true,name:$name,no_parent:true}')") \
    || {
      if (( HC_RPC_RC == 124 )); then
        HC_START_ERR="uncertain — hc did not answer within ${RD_HC_TIMEOUT_S:-30} s while starting '$agent' on $HOST; 'rd agents' shows whether it exists. Not retrying"
      else
        HC_START_ERR="uncertain — no answer from hc while starting '$agent' on $HOST; 'rd agents' shows whether it exists. Not retrying"
      fi
      return 1
    }
  kind=$(rpc_kind "$resp")
  [[ -z $kind ]] || { HC_START_ERR="hc could not start '$agent': $(rpc_message "$resp")"; return 1; }
  SPAWNED_ADDR=$(jq -r '.result.address // empty' <<<"$resp")
  [[ -n $SPAWNED_ADDR ]] || { HC_START_ERR="hc started '$agent' but returned no address: $resp"; return 1; }
  hc_name_tab "$tab" "$agent"
}

# The folder-trust dialog blocks a fresh account's first start in a path; accept it everywhere first. Best effort.
hc_pretrust() { # <path>
  host_run "bash \"\$HOME/SourceRoot/dotfiles/scripts/claude-pretrust.sh\" $(printf '%q' "$1")" >/dev/null 2>&1 \
    || note "   could not pre-accept the folder-trust dialog for $1 — a fresh account may stop at it"
}


# Repo names, not paths: the two roots live under a different $HOME on the mini
# ($USER differs), so resolution has to happen on the far side.
resolve_repo() {
  local name=$1 path
  # A repo name is interpolated into the far shell's command: only plain names are repos.
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  path=$(host_run "for r in \"\$HOME/SourceRoot\" \"\$HOME/IuRoot\"; do
      if [ -d \"\$r/$name/.git\" ]; then echo \"\$r/$name\"; exit 0; fi
    done; exit 1") || return 1
  [[ -n $path ]] || return 1
  echo "$path"
}

# hc validates terminal names: 1-32 of [a-z0-9_-] (and not one that reads like an address,
# see hc_terminal_name). Repo names are not so constrained — `work jkrumm.com` is
# normalised here, before anything is created.
agent_name() {
  local s
  s=$(printf %s "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')
  s=$(printf %s "$s" | sed 's/^[^a-z]*//')
  printf %s "${s:0:32}"
}

# --- the factory ---------------------------------------------------------------
#
# `work --role` and `say` go through the software factory (docs/remote-dev.md §rd and the factory); `say` falls back
# to hc directly when it does not answer. Every call is bounded.
FACTORY_HEALTH_S=3
FACTORY_CALL_S=15
FACTORY_UP=""

# Run `factory <args…>` on the dev host, bounded by <secs>. rc 124 = timed out, 127 = not installed, 126 = the host
# has no timeout binary (`timeout` or Homebrew's `gtimeout`; RD_TIMEOUT_CMDS overrides the names): an unbounded call
# could hang on a factory that is down, so without a bound there is no factory path.
factory_host() { # <secs> <args…>
  local secs=$1 args="" a; shift
  for a in "$@"; do args+=" $(printf '%q' "$a")"; done
  # No token wrapper: on the mini a bare `factory` resolves the owner token itself (a set FACTORY_TOKEN wins).
  host_run "PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:\$PATH\"; t=''; for c in ${RD_TIMEOUT_CMDS:-timeout gtimeout}; do t=\$(command -v \$c) && break; done; [ -n \"\$t\" ] || exit 126; \$t $secs factory$args </dev/null"
}

# True when the factory answers `factory health` within FACTORY_HEALTH_S. Asked once per command; RD_NO_FACTORY=1
# skips it (the escape hatch for a factory that answers but misbehaves).
factory_up() {
  if [[ -z $FACTORY_UP ]]; then
    FACTORY_UP=0
    [[ ${RD_NO_FACTORY:-} == 1 ]] || ! factory_host "$FACTORY_HEALTH_S" health get >/dev/null 2>&1 || FACTORY_UP=1
  fi
  [[ $FACTORY_UP == 1 ]]
}

# --- agent resolution ----------------------------------------------------------
#
# A token (address, name, repo name, cwd, factory key) resolves to exactly one agent, or the command stops: steering the
# wrong one silently is worse than asking which. A token hc does not know is an error, never a guess. Three states stay
# distinguishable from the error text alone:
#
#   core unreachable        → `require_core` / `hc_roster`, which name the core
#   up, but token unknown   → `die_no_agent`, which prints the roster
#   token matches several   → `resolve_target`, which lists the candidates

die_no_agent() { # <token>
  local token=$1 hc
  hc=$(hc_roster_text "$HC_ROSTER")
  {
    printf '\033[31merror:\033[0m no agent matches '\''%s'\''\n' "$token"
    if [[ -n $hc ]]; then
      printf '  address one by id or repo name:\n'
      printf '%s\n' "$hc"
    else
      printf "  herdr-core is running on %s with no agents at all — 'rd work <repo>' starts one\n" "$HOST"
    fi
  } >&2
  exit 1
}

# Resolve to exactly one hc agent or exit. Sets TARGET (an hc address) and leaves HC_ROSTER behind for the caller.
resolve_target() { # <token>
  local token=$1 hits n
  hc_roster
  hits=$(hc_match "$token" "$HC_ROSTER")
  n=$(printf '%s\n' "$hits" | grep -c . || true)
  if (( n == 1 )); then TARGET=$hits; return 0; fi
  if (( n > 1 )); then
    { printf '\033[31merror:\033[0m '\''%s'\'' matches %s agents — address one by id:\n' "$token" "$n"
      hc_roster_text "$HC_ROSTER" $hits; } >&2
    exit 1
  fi
  die_no_agent "$token"
}

# --- subcommands -------------------------------------------------------------

cmd_repos() {
  (( $# <= 1 )) || usage_die "usage: repos [filter]   (got $# arguments)"
  local filter="${1:-}"
  # shellcheck disable=SC2016  # $HOME/$d/$n expand on the dev host, not here
  host_run 'for r in "$HOME/SourceRoot" "$HOME/IuRoot"; do
      [ -d "$r" ] || continue
      for d in "$r"/*/; do
        [ -d "$d/.git" ] || continue
        n=$(basename "$d")
        b=$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null)
        dirty=$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d " ")
        printf "%-14s %-30s %-22s %s\n" "$(basename "$r")" "$n" "$b" \
          "$([ "$dirty" != 0 ] && echo "±$dirty" || echo "")"
      done
    done' | if [[ -n $filter ]]; then grep -i -- "$filter"; else cat; fi
}

# `--kind claude` (opencode is rejected), `--role` and `--tab` for `work`: sets AGENT_KIND, ROLE, TAB and leaves the
# remaining words in REST. Flags are consumed only in the two slots the usage
# lines allow — before the repo and right after it. The first word after that
# starts the prompt, so a prompt that itself contains `--kind` stays intact.
AGENT_KIND=claude
TAB=""
REST=()
# Consume leading --kind flags from "$@"; sets FLAGS_USED to the words eaten.
parse_kind_flags() {
  FLAGS_USED=0
  while (( $# )); do
    case $1 in
      --kind)   [[ -n ${2:-} ]] || die "--kind needs a value (claude)"; AGENT_KIND=$2; shift 2; FLAGS_USED=$((FLAGS_USED+2)) ;;
      --kind=*) AGENT_KIND=${1#--kind=}; shift; FLAGS_USED=$((FLAGS_USED+1)) ;;
      --role)   [[ -n ${2:-} ]] || die "--role needs a value (lead|implementer|verifier|reviewer|Explore; factory role list)"; ROLE=$2; shift 2; FLAGS_USED=$((FLAGS_USED+2)) ;;
      --role=*) ROLE=${1#--role=}; [[ -n $ROLE ]] || die "--role needs a value (lead|implementer|verifier|reviewer|Explore; factory role list)"; shift; FLAGS_USED=$((FLAGS_USED+1)) ;;
      --tab)    [[ -n ${2:-} ]] || usage_die "--tab needs a label"; TAB=$2; shift 2; FLAGS_USED=$((FLAGS_USED+2)) ;;
      --tab=*)  TAB=${1#--tab=}; [[ -n $TAB ]] || usage_die "--tab needs a label"; shift; FLAGS_USED=$((FLAGS_USED+1)) ;;
      --mcp)    [[ -n ${2:-} ]] || usage_die "--mcp needs one or more names of the files in config/mcp/"; MCP_NAMES=$2; shift 2; FLAGS_USED=$((FLAGS_USED+2)) ;;
      --mcp=*)  MCP_NAMES=${1#--mcp=}; [[ -n $MCP_NAMES ]] || usage_die "--mcp needs one or more names of the files in config/mcp/"; shift; FLAGS_USED=$((FLAGS_USED+1)) ;;
      *)        break ;;
    esac
  done
}
parse_kind() {
  REST=()
  parse_kind_flags "$@"
  shift "$FLAGS_USED"
  if (( $# )); then
    REST+=("$1"); shift
    parse_kind_flags "$@"
    shift "$FLAGS_USED"
    (( $# )) && REST+=("$@")
  fi
  case $AGENT_KIND in
    claude) ;;
    opencode) die "--kind opencode is gone: Herdr agents run on the Max subscriptions only, never IU API tokens" ;;
    *) die "unknown --kind '$AGENT_KIND' — only claude" ;;
  esac
}

# Account for a bulk spawn (docs/claude-accounts.md): `claude-account pick --lane <lane>` on the host.
# Sets PICK_ENV (an array of KEY=VALUE pairs for the spawn's `env`: CLAUDE_CONFIG_DIR for a Claude account, absent for iu;
# the CLAUDE_ACCOUNT_PICKED marker, set for every non-spill pick, iu included, makes a `claude` wrapper skip a second
# pick so one spawn = one pick-log line; CLAUDE_ACCOUNT_REASON, the picker's reason for the statusline, rides along),
# PICK_SPILL (1 = no Claude account has room: the caller pauses — never IU),
# PICK_NOTE (the pick reason, for the output line) and PICK_ID (the account id). A failing picker means
# "default account", never a failed spawn.
pick_account() {
  local lane=$1 out line why
  PICK_ENV=(); PICK_SPILL=0; PICK_NOTE="default account (picker unavailable)"; PICK_ID=iu; PICK_REASON=""
  local rc=0 cmd held=""
  cmd="PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:\$PATH\" claude-account pick --lane '$lane' --why"
  [[ -z ${USAGE_PURPOSE:-} ]] || cmd+=" --purpose $(printf '%q' "$USAGE_PURPOSE")"
  if [[ ${USAGE_PURPOSE:-} == research ]]; then
    # stderr carries the picker's reason for a held research pick; keep only the picker's own lines of both streams.
    out=$(host_run "$cmd" 2>&1) || rc=$?
    held=$(sed -n 's/^claude-account: //p' <<<"$out")
    out=$(sed -n '/^unset /p;/^export /p;/^spill$/p;/^# /p' <<<"$out")
    (( rc != 3 )) || out=spill
  else
    out=$(host_run "$cmd" 2>/dev/null) || rc=$?
  fi
  line=$(sed -n 1p <<<"$out"); why=$(sed -n 2p <<<"$out")
  PICK_ID=$(sed -n 's/^# picked=\([a-z][a-z0-9-]*\).*/\1/p' <<<"$why"); PICK_ID=${PICK_ID:-iu}
  PICK_REASON=$(sed -n 's/^# picked=[a-z][a-z0-9-]* reason=\([a-z][a-z0-9-]*\).*/\1/p' <<<"$why")
  # exit 4: registry unreadable. The pick still answered iu, but the line says why.
  (( rc == 4 )) && { why="# reason=registry-error"; PICK_REASON=registry-error; }
  case $line in
    spill)
      PICK_SPILL=1; PICK_NOTE=${held:-"no Claude account has room (${why#\# })"} ;;
    "export CLAUDE_CONFIG_DIR="*)
      local dir=${line#export CLAUDE_CONFIG_DIR=}; dir=${dir#\'}; dir=${dir%\'}
      PICK_ENV=("CLAUDE_CONFIG_DIR=$dir"); PICK_NOTE="${why#\# }" ;;
    "unset CLAUDE_CONFIG_DIR")
      PICK_NOTE="${why:+${why#\# }}"; PICK_NOTE=${PICK_NOTE:-default account} ;;
  esac
  (( PICK_SPILL )) && return 0
  PICK_ENV+=("CLAUDE_ACCOUNT_PICKED=$PICK_ID")
  [[ -n $PICK_REASON ]] && PICK_ENV+=("CLAUDE_ACCOUNT_REASON=$PICK_REASON")
  return 0
}

# `work` is idempotent on purpose. Two Claude agents in one checkout race each
# other's edits — the same hazard the CLAUDE.md file-ownership rule describes,
# except across terminals where you cannot see it happening. So a second `work argo`
# reports the first rather than stacking a terminal on the same tree. `--tab <label>` is for work that does not edit
# the checkout: it is idempotent on its own agent name instead.
cmd_work() {
  parse_kind "$@"
  local name="${REST[0]:-}"
  local prompt="${REST[*]:1}"
  [[ -n $name ]] || die "usage: work <repo> [--kind claude] [--role R] [--tab L] [<prompt…>]   (see 'repos')"
  # Spelled out, not [a-z]: a collating locale lets a range match capitals.
  [[ $TAB != *[!abcdefghijklmnopqrstuvwxyz0123456789-]* ]] \
    || usage_die "--tab label '$TAB': only lowercase letters, digits and dashes"
  mcp_check || usage_die "unknown --mcp '$MCP_BAD', one of: $(mcp_available)"
  # Refused, never cut: two labels cut to one name would report each other as already running.
  [[ -z $TAB ]] || (( ${#name} + 1 + ${#TAB} <= 32 )) \
    || usage_die "--tab label '$TAB': '$name-$TAB' is over the 32 characters of an agent name — shorten the label"
  require_core

  local path
  path=$(resolve_repo "$name") \
    || die "no git repo named '$name' under ~/SourceRoot or ~/IuRoot on $HOST — try 'repos $name'"

  local agent
  agent=$(agent_name "$name${TAB:+-$TAB}")

  local existing
  hc_roster
  if [[ -n $TAB ]]; then
    # By terminal name alone: hc_match would also take a repo or cwd of that name.
    existing=$(jq -r --arg n "$(hc_terminal_name "$agent")" "$HC_JQ_DEFS"'.[] | select(agent and .name == $n) | .address' <<<"$HC_ROSTER" | head -1)
  else
    existing=$(hc_match "$path" "$HC_ROSTER" | head -1)
  fi

  if [[ -n $existing ]]; then
    echo "→ already running: agent $existing  ($path)"
    note "   'rd read $existing' to see it, or open the Herdr app"
    return 0
  fi

  [[ -n $agent ]] || die "'$name' has no usable agent name — rename the repo or start it by hand"

  # `work` passes a model and effort only when --role asks for them; otherwise today's bare start. Resolved
  # before anything is created: an unknown role is a usage error, not a half-made terminal.
  if [[ -n $ROLE ]]; then rd_spawn_flags "" ""; fi

  # A human sits in front of this one, so no --dangerously-skip-permissions. An optional prompt is claude's last
  # argument, its first message.
  pick_account interactive
  (( PICK_SPILL )) && die "paused: $PICK_NOTE. Retry after a reset; work never spills to IU API tokens"
  if [[ -n ${RD_DRY_RUN:-} ]]; then
    echo "would start $AGENT_KIND '$agent' in a new tab of the space for $path${PICK_NOTE:+  [$PICK_NOTE]}"
    return 0
  fi
  hc_start_agent "$agent" "$path" "$ROLE" "" 0 "$prompt" "$path" || die "$HC_START_ERR"
  echo "→ started $AGENT_KIND '$agent' as $SPAWNED_ADDR in space $SPAWNED_SPACE  ($path)${PICK_NOTE:+  [$PICK_NOTE]}"
  note "   'rd read $agent' to watch · 'rd say $agent \"...\"' to steer"
}

# `claude agents --json` across every enabled Claude account, merged into one JSON array: a background
# daemon is bound to one identity (docs/claude-accounts.md), so one query sees one account's sessions.
# Runs on the dev host (the registry and the claude binary live there).
claude_agents_json() {
  host_run 'python3 - <<"PY"
import json, os, subprocess, sys
reg = os.path.expanduser("~/SourceRoot/dotfiles/config/claude-accounts.json")
try:
    dirs = [a.get("dir") for a in json.load(open(reg))["accounts"].values() if a.get("enabled")]
except Exception as e:
    print(f"rd: claude-accounts registry unreadable ({e}); listing the default account only", file=sys.stderr)
    dirs = [None]
out = []
for d in dirs:
    env = {k: v for k, v in os.environ.items() if k != "CLAUDE_CONFIG_DIR"}
    if d is not None:
        for k in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"):
            env.pop(k, None)  # credentials for the default account must not follow another account dir
        env["CLAUDE_CONFIG_DIR"] = os.path.expanduser(d)
    label = d or "default account"
    try:
        r = subprocess.run(["claude", "agents", "--json"], capture_output=True, text=True, env=env)
        if r.returncode != 0:
            print(f"rd: claude agents --json failed for {label}: {(r.stderr or r.stdout).strip()[:160]}", file=sys.stderr)
            continue
        out += json.loads(r.stdout)
    except Exception as e:
        print(f"rd: claude agents --json failed for {label}: {e}", file=sys.stderr)
print(json.dumps(out))
PY'
}

# One view over every lane, because "is my work still running" should not depend
# on remembering which lane you started it in. One line per agent: name and status word
# (`working`, `idle`, `done`, `blocked`, …). Tooling greps this text (a watcher looks for the
# agent names and the word `blocked`), so the shape is a contract: tests pin it.
cmd_agents() {
  (( $# == 0 )) || usage_die "usage: agents   (takes no arguments; got '$*')"
  require_core
  local hc_json claude_json
  hc_roster
  hc_json=$HC_ROSTER_ALL # the listing includes linked machines (`mini/t3`); every verb that acts does not
  claude_json=$(claude_agents_json)

  # Files, never argv or env: macOS caps both together at about 1 MB and a busy host's listing is larger.
  python3 - <(printf '%s' "$hc_json") <(printf '%s' "$claude_json") <<'PY'
import json, os, sys, datetime

def load(name, path):
    try:
        with open(name, encoding="utf-8") as f:
            d = json.load(f)
        for k in path:
            d = d[k]
        return d
    except Exception:
        return []

hc = load(sys.argv[1], [])
claude = load(sys.argv[2], [])

def short(p):
    return (p or "").replace("/Users/jkrumm/", "~/").replace(
        os.path.expanduser("~") + "/", "~/")

def clip(s, n):
    s = s or "?"
    return s if len(s) <= n else s[: n - 1] + "…"

def is_agent(t):
    # The foreground program first: a Claude resumed inside a kept login shell (argv = zsh) is still an agent.
    argv = (t.get("foreground") or {}).get("argv") or t.get("argv") or [""]
    return t.get("status") is not None or os.path.basename(argv[0] or "") == "claude"

# A Claude running in a hc terminal is ONE process that several lanes report. Deduping on the session id (the
# jk.claude.session label the SessionStart hook sets) keeps it from looking like two agents fighting over one
# checkout, which is a scary thing to see and a wrong thing to believe.
seen = {t.get("labels", {}).get("jk.claude.session") for t in hc}
seen.discard(None)

rows = []
for t in hc:
    if not is_agent(t):
        continue
    status = (t.get("status") or {}).get("state") or ("done" if t.get("turn") else "?")
    rows.append(("hc", clip(t.get("name") or t.get("title") or t.get("address"), 32), status,
                 short(t.get("cwd")), t.get("address", "")))

for a in claude:
    if a.get("sessionId") in seen:
        continue
    bg = a.get("kind") == "background"
    ts = datetime.datetime.fromtimestamp(a["startedAt"] / 1000).strftime("%m-%d %H:%M")
    # A --bg agent is named after its prompt, which is unusable as a column and
    # is not what you address it by anyway — `claude stop` wants the short id.
    ref = (a.get("sessionId") or "")[:8] if bg else ts
    rows.append(("bg" if bg else "interactive", clip(a.get("name"), 24),
                 a.get("status", "?"), short(a.get("cwd")), ref))

if not rows:
    print("  no agents running on the dev host")
else:
    w = max([26] + [len(r[1]) for r in rows])
    print(f"  {'SOURCE':<12} {'NAME':<{w}} {'STATUS':<9} {'CWD':<30} {'ID / SINCE'}")
    for lane, name, status, cwd, extra in rows:
        print(f"  {lane:<12} {name:<{w}} {status:<9} {cwd:<30} {extra}")

    if any(r[0] == "interactive" for r in rows):
        print()
        print("  \033[33mnote:\033[0m 'interactive' agents die with their connection.")
        print("        Long work belongs in 'rd work' (an hc terminal that outlives the connection).")
PY
}

# Watch without attaching — the reason the socket API matters. Reading an agent
# from the MacBook costs nothing and does not disturb the pane.
cmd_read() {
  (( $# <= 2 )) || usage_die "usage: read <agent> [src]   (got $# arguments)"
  local name="${1:-}"
  [[ -n $name ]] || die "usage: read <agent>   (see 'agents')"

  # The two lanes need completely different read paths, and getting this wrong
  # was actively misleading: a `claude --bg` daemon hands you a session id, but that id is not
  # an hc terminal — the launcher terminal is gone the moment the daemon exists —
  # so the core answered not-found for an agent that was running perfectly well.
  #
  # `claude logs` is not the alternative. It attaches a full-screen TUI, so it
  # cannot be piped, read from another machine, or used by an agent. The
  # scriptable surface is the session transcript Claude Code already writes per
  # project, which is append-only and readable while the daemon runs.
  local sid
  sid=$(claude_agents_json | TARGET="$name" python3 -c "
import json, os, sys
t = os.environ['TARGET']
try: agents = json.load(sys.stdin)
except Exception: sys.exit(0)
for a in agents:
    if a.get('kind') != 'background':
        continue
    if a.get('id') == t or (a.get('sessionId') or '').startswith(t):
        print(a['sessionId']); break
" 2>/dev/null)

  # $sid is interpolated into a remote shell command below: only a bare session uuid may pass.
  [[ -z $sid || $sid =~ ^[0-9a-f-]{36}$ ]] || die "refusing malformed session id from 'claude agents': '${sid:0:60}'"

  if [[ -n $sid ]]; then
    # shellcheck disable=SC2016  # $HOME expands on the dev host, not here
    host_run "tail -n 300 \"\$(ls -1 \"\$HOME\"/.claude*/projects/*/$sid.jsonl 2>/dev/null | head -1)\" 2>/dev/null" | python3 -c '
import json, sys
out = []
for line in sys.stdin:
    try: d = json.loads(line)
    except Exception: continue
    if d.get("type") != "assistant": continue
    for b in d.get("message", {}).get("content", []):
        if b.get("type") == "text" and b.get("text", "").strip():
            out.append(b["text"].strip())
        elif b.get("type") == "tool_use":
            out.append("\033[2m· " + str(b.get("name")) + "\033[0m")
print("\n\n".join(out[-12:]) if out else "  (no assistant output yet)")
'
    return 0
  fi

  # Not a bg session, so it is an hc terminal — addressable by repo name here for the same reason `work` is: repo
  # names are what you remember, addresses churn.
  #
  # Resolved only once the bg lane has come up empty: a `--bg` daemon is readable with the core flat on its face (it
  # reparented to PID 1 and its transcript is a file), so gating the whole subcommand on the core would break the
  # one lane built to outlive it.
  require_core
  resolve_target "$name"
  # [src]: a number of history lines above the screen, `visible` for the screen alone, else a default.
  local lines=200
  case ${2:-recent} in
    visible) lines=0 ;;
    ''|*[!0-9]*) ;;
    *) lines=$2 ;;
  esac
  hc_host read --lines "$lines" -- "$TARGET"
}

say_fail() { # $1 agent  $2 reason
  printf '\033[31mNOT delivered:\033[0m %s — check with: rd read %s\n' "$2" "$1" >&2
  exit 1
}

# Steer a running agent without attaching. For an hc terminal the text goes in with `hc send`, which pastes it and
# presses Enter once nobody is typing; a blocked program is refused, because the text would answer its dialog instead
# of reaching the agent. A working agent takes the text as a queued message.
cmd_say() {
  local name="${1:-}"; shift || true
  local text="${*:-}"
  [[ -n $name && -n $text ]] || die "usage: say <agent> <text…>"

  require_core
  resolve_target "$name"

  # Resolution is the whole risk surface here: this types into a live session, so
  # everything that can be wrong should be wrong BEFORE the send, not after it
  # landed in someone else's terminal. RD_DRY_RUN stops exactly here — it is how the
  # resolver gets exercised without steering a running agent.
  [[ -n ${RD_DRY_RUN:-} ]] && { echo "$TARGET"; return 0; }

  local agent key rec status program
  rec=$(jq -c --arg a "$TARGET" '.[] | select(.address == $a)' <<<"$HC_ROSTER")
  agent=$(jq -r '.name // .address' <<<"$rec")
  key=$(jq -r '.labels["factory.key"] // .name // ""' <<<"$rec")
  status=$(jq -r '.status.state // ""' <<<"$rec")

  # The state is checked BEFORE either delivery path (the factory note or hc send): a blocked program would read the text
  # as the answer to its dialog, and one that has not reported is not at a prompt yet. No --force, ever.
  program=$(jq -r "$HC_JQ_DEFS"'prog' <<<"$rec")
  [[ $program == claude ]] \
    || say_fail "$agent" "$TARGET runs '${program:-nothing}', not claude — rd never types prompt text into a shell"
  if [[ $status == blocked ]]; then
    say_fail "$agent" "it is blocked on a dialog, and the text would answer the dialog - 'rd read $agent', answer it by hand"
  fi
  case $status in
    idle|done|working) ;;
    *) say_fail "$agent" "not at a prompt yet (status '${status:-none}') — 'rd read $agent', then say it again" ;;
  esac

  # The factory holds a note while the agent works, types it at its next prompt and confirms it by the next
  # turn, which is what the direct path below can only approximate. An agent without a name is no factory session.
  if [[ -n $key ]] && factory_up; then
    local nrc=0 nout
    nout=$(factory_host "$FACTORY_CALL_S" session note "$key" "$text" 2>&1) || nrc=$?
    case $nrc in
      0) echo "noted: the factory holds it while $agent works and types it at its next prompt"; return 0 ;;
    esac
    # Only a definite "no such session" falls back: any other failure may have recorded the note, and a
    # duplicate instruction is worse than a visible miss.
    if ! factory_not_found "$nout"; then
      say_fail "$agent" "the factory note failed (exit $nrc: $(head -c 200 <<<"$nout" | tr '\n' ' ')), so it may be recorded - not re-sent directly"
    fi
    echo "rd: the factory has no session '$key' - sending directly" >&2
  fi

  local out hrc=0
  out=$(hc_host send -- "$TARGET" "$text" 2>&1) || hrc=$?
  if (( hrc != 0 )); then
    # Only an explicit error answer from the core says nothing was typed. A timeout, a dropped hop or any other exit may
    # come after the text was pasted: never advise a plain retry.
    local ekind
    ekind=$(jq -r '.error.kind // empty' <<<"$out" 2>/dev/null | head -1)
    case $ekind in
      refused|not_found|blocked|status_mismatch|finished)
        say_fail "$agent" "hc send failed: $(head -c 300 <<<"$out" | tr '\n' ' ')" ;;
    esac
    printf '\033[31mdelivery unconfirmed:\033[0m hc send %s — '"'"'rd read %s'"'"' before retrying (a re-send may duplicate it)\n' \
      "$( ((hrc == 124)) && echo "did not answer within ${RD_HC_TIMEOUT_S:-30} s" || echo "ended with exit $hrc and no error answer")" "$agent" >&2
    exit 1
  fi
  if [[ $status == working ]]; then
    echo "queued: agent busy — $agent was working, the message waits behind its turn"
  else
    echo "delivered"
  fi
}

# The janitor: closes finished, clean, pushed terminals; messages dirty ones. All logic lives in
# hc-reap.py (also what com.jkrumm.hc-reap runs); this is the routing hop.
cmd_reap() {
  local args="" a
  for a in "$@"; do
    case $a in
      --dry-run|-n) args+=" --dry-run" ;;
      *) usage_die "usage: reap [--dry-run]   (REAP_IDLE_H=<hours> overrides the 12 h idle threshold)" ;;
    esac
  done
  # shellcheck disable=SC2016  # $HOME expands on the host
  host_run "d=\"\$HOME/SourceRoot/dotfiles/scripts\"; export REAP_IDLE_H='${REAP_IDLE_H:-12}'; \
    python3 \"\$d/hc-reap.py\"$args"
}

# The reference for the command line: `rd --help` (every verb) and `rd <verb> --help` (one in full). Both print to stdout,
# exit 0 and run nothing: help is answered before the dispatch, so no core is contacted and no agent is started.
usage() {
  cat <<'EOF'

  rd — drive the mini's herdr-core agents from anywhere

  Usage: rd <verb> [args]        rd <verb> --help   one verb in full

  Verbs:
    rd work <repo> [--kind K] [--role R] [--tab L] [--mcp N] [<prompt…>]
        labelled tab + claude for that repo (idempotent: already running is reported, not duplicated; --tab: a second
        agent for work that does not edit the checkout)
    rd agents
        every agent on the host: SOURCE NAME STATUS CWD ID (hc, bg, interactive)
    rd read <agent> [src]
        read an agent's output without attaching (src: a number of history lines, or 'visible')
    rd say <agent> <text…>
        send a prompt to a running agent (refused while it is blocked on a dialog)
    rd repos [filter]
        every git repo under ~/SourceRoot and ~/IuRoot on the host: ROOT NAME BRANCH ±DIRTY (filter = case-insensitive grep)
    rd reap [--dry-run]
        the janitor by hand (what com.jkrumm.hc-reap runs every 30 min): closes finished, clean, pushed agent terminals,
        messages a dirty one; --dry-run (-n) only reports

  <agent> is a repo name, an hc address or terminal name (t7, iris-w3) or a bg session id prefix —
  whichever of them 'agents' put in front of you. A name hc does not know is an error.
  A verb that takes no more arguments exits 2 on extras. Everything runs on the dev host, from either machine.

  Retired (exit 2, points at the factory CLI): rd issue · rd issues · rd signal

  Environment: REMOTE_DEV_HOST (ssh host when not on the dev host, default mini) · RD_DRY_RUN=1 (work/say: resolve and
  print what would happen, start and send nothing) · RD_EFFORT (low|medium|high|xhigh|max for a spawned agent) ·
  REAP_IDLE_H (reap: idle hours before a finished terminal closes, default 12)
  Exit: 0 ok · 1 failed · 2 usage error.

  Lanes for starting agent work (docs/agent-platform.md):
    Issue         `factory issue new --repo <repo> --title … --facts @file` — work for a repo that should ship on its own
                  (`factory issue list`, `factory signal file`, `factory issue schema` for the contract)
    @implementer  native subagent — the edit must land in this session's live tree

  Getting a terminal is a different layer:
    the Herdr app (MacBook) · `ssh -t mini hc` as a terminal-only fallback

  It persists on the mini regardless. You only need a terminal to watch.

EOF
}

# One verb in full; returns 1 for a word that is not a verb (the caller then falls through to the real dispatch).
usage_verb() {
  case "${1:-}" in
    work) cat <<'EOF'
rd work <repo> [--kind K] [--role R] [--tab L] [--mcp N] [<prompt…>]

  <repo>       a repo name under ~/SourceRoot or ~/IuRoot on the host (never a path; `rd repos <filter>` finds it)
  --kind K     the agent kind; only `claude` exists (opencode is rejected: Herdr agents run on the Max subscriptions only)
  --role R     tier + effort from the factory role table: lead|implementer|verifier|reviewer|Explore (`factory role list`);
               a dead factory only costs one stderr line, an unknown role exits 2
  --tab L      a further agent in its own tab, named <repo>-<L> (over 32 characters exits 2), beside any that already runs.
               For work that does not edit the checkout (a planning sitting): two editing agents in one tree still race.
               L is lowercase letters, digits and dashes, else exit 2. Idempotent on that name, not on the repo.
  --mcp N      a named MCP server admitted beside --strict-mcp-config: N is one name or a,b (files in config/mcp/); an unknown
               name exits 2 and lists them. The names ride in the spawn env (CLAUDE_MCP_ALLOW) and the terminal's label.
  <prompt…>    claude's first message; the first word after the repo starts it, so a prompt may itself contain --kind
  --kind, --role and --tab are read only before the repo and right after it.

Opens a labelled tab in the repo's space and starts claude there on the account the picker chooses (interactive lane).
Idempotent: a repo that already has an agent (a --tab one too) prints `already running: agent <addr>` and starts nothing.
Paused when no account has headroom (`paused: …`): work never spills to IU API tokens.
RD_DRY_RUN=1 prints `would start …` and starts nothing. RD_EFFORT=<level> overrides the effort.
EOF
      ;;
    agents) cat <<'EOF'
rd agents

  Takes no arguments. One line per agent across every lane, shape: SOURCE NAME STATUS CWD ID
  (STATUS: working, idle, done, blocked, …; tooling greps this text, so the shape is a contract).
  Sources: hc terminals, background sessions of every enabled Claude account, interactive sessions.
EOF
      ;;
    read) cat <<'EOF'
rd read <agent> [src]

  <agent>   repo name, hc address or terminal name, or a bg session id prefix (what `rd agents` printed)
  src       a number = that many history lines above the screen (default 200); `visible` = the screen alone
Reads without attaching and without sending a key. A background session prints the last assistant text and tool names
of its transcript; an hc terminal prints its screen. A name hc does not know is an error.
EOF
      ;;
    say) cat <<'EOF'
rd say <agent> <text…>

  <agent>   as for `rd read`
  <text…>   every remaining word, sent as one message
Types into a live session: the text is pasted and Enter pressed once nobody is typing. A working agent queues it
(`queued: agent busy`); a blocked one is refused (the text would answer its dialog) with `NOT delivered`, exit 1.
`rd say --help` is help; `rd say <agent> --help` sends the text `--help`.
RD_DRY_RUN=1 resolves the target, prints it and sends nothing.
EOF
      ;;
    repos) cat <<'EOF'
rd repos [filter]

  filter   optional, a case-insensitive grep over the lines
One line per git repo under ~/SourceRoot and ~/IuRoot on the host: ROOT NAME BRANCH ±N (N = dirty files). Read-only.
EOF
      ;;
    reap) cat <<'EOF'
rd reap [--dry-run | -n]

  --dry-run, -n   report what would be closed or messaged; touch nothing
The janitor (scripts/hc-reap.py, also com.jkrumm.hc-reap every 30 min): closes finished factory-spawned agent terminals
(idle past REAP_IDLE_H hours, default 12; clean and pushed tree), messages a dirty one, closes orphan shells.
Never a working agent.
EOF
      ;;
    issue | issues | signal) cat <<'EOF'
rd issue | rd issues | rd signal — retired. Use the factory CLI:
  factory issue new | factory issue list | factory signal file --from agent:<repo>; `factory issue schema` prints the filing contract.
EOF
      ;;
    *) return 1 ;;
  esac
}

# Sourced (by the test suite) rather than run: define the functions, dispatch nothing.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

# Help before dispatch, so it never reaches a verb: `rd work --help` starts no agent. Only the word right after the verb counts,
# so `rd say <agent> --help` still sends the text `--help` and a `work` prompt may contain it.
case "${1:-}" in
  help) usage_verb "${2:-}" || usage; exit 0 ;;
esac
case "${2:-}" in
  --help|-h) if usage_verb "${1:-}"; then exit 0; fi ;;
esac

case "${1:-}" in
  repos)  shift; cmd_repos "$@" ;;
  work)   shift; cmd_work "$@" ;;
  issue|issues|signal) usage_die "rd $1 is retired: use the factory CLI (factory issue new | factory issue list | factory signal file --from agent:<repo>; factory issue schema prints the filing contract)" ;;
  agents) shift; cmd_agents "$@" ;;
  reap)   shift; cmd_reap "$@" ;;
  read)   shift; cmd_read "$@" ;;
  say)    shift; cmd_say "$@" ;;
  ""|-h|--help|help) usage ;;
  *) usage_die "unknown subcommand '$1' — run 'rd help'" ;;
esac
