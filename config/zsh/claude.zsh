# Claude Code launcher
#
# A bare `claude` typed into an interactive shell also picks the account (the `claude()` function in
# claude-auth.zsh, using the helpers below); c/cs/cf set CLAUDE_ACCOUNT_PICKED so it never picks twice.
#
# Usage: c  [--account <id>] [claude-args...]   — Max subscription; account from `claude-account pick`
#        cs [claude-args...]   — Max subscription, defaults to Sonnet model
#        cf [claude-args...]   — Max subscription, the registry's Fable account (never picked; default account when off), defaults to Fable model
#
# Skills load from ~/.claude/skills/ (global) and <repo>/.claude/skills/ (per-repo)
# automatically. Additionally, if the current git repo ships local plugins under
# plugins/*/.claude-plugin (e.g. basalt-ui), they're loaded live via --plugin-dir so
# skill edits apply without publishing — a no-op in repos without them. Workspace
# detection lives in skills themselves (e.g. SourceRoot/IuRoot 1Password routing).

# Pin Claude Code's own theme to `auto` — its enum is
# ["auto","dark","light","light-daltonized","dark-daltonized","light-ansi",
# "dark-ansi"] and auto is labelled "(match terminal)": it asks the terminal
# for its colour scheme and re-themes live when that changes.
#
# THIS REPLACED A `defaults read -g AppleInterfaceStyle` GUESS, and the guess
# was reading the wrong machine. An agent runs on the headless mini and is
# looked at from the MacBook, so the mini's appearance decided how the
# MacBook's terminal rendered — light-mode MacBook, dark-themed Claude Code,
# near-white text on a near-white background. The terminal is the only party
# that knows, and `auto` is the only value that asks it.
#
# There is no `auto-ansi`, so this gives up the ANSI-only palette the old
# `*-ansi` values pinned. Correct polarity beats palette purity: the failure it
# replaces was unreadable text, not a slightly-off hue.
#
# It CONVERGES rather than writes. ~/.claude.json is also written by every
# running Claude Code session, so the old unconditional rewrite-per-launch
# could clobber a concurrent update; and the temp file is a sibling, because
# mv across filesystems is not atomic.
_CLAUDE_ACCOUNTS_REGISTRY=${${(%):-%x}:A:h:h}/claude-accounts.json

# Every registry account has its own .claude.json (iu: ~/.claude.json, others: <dir>/.claude.json).
_claude_theme_auto() {
  local dir cj
  for dir in $(jq -r '.accounts[] | (.dir // "~")' "$_CLAUDE_ACCOUNTS_REGISTRY" 2>/dev/null || print '~'); do
    dir=${dir/#\~/$HOME}
    cj=$dir/.claude.json
    [[ $dir == $HOME ]] && cj=$HOME/.claude.json
    [[ -f $cj ]] || continue
    [[ "$(jq -r '.theme // ""' "$cj" 2>/dev/null)" == "auto" ]] && continue
    jq '.theme = "auto"' "$cj" > "$cj.tmp" && mv "$cj.tmp" "$cj"
  done
}

# The session id after `--resume|-r <id>` / `--resume=<id>` in the given args, or nothing. `--continue|-c`
# resumes the newest session in the cwd, so it resolves to that session's id (`claude-account latest`, from the
# shared projects/ transcripts); the first of the two flags wins. The lookup takes the physical path (`${PWD:A}`):
# Claude Code keys the transcript dir by the resolved cwd, so a symlinked $PWD would miss it.
_claude_resume_id() {
  while (( $# )); do
    case $1 in
      --continue|-c) claude-account latest "${PWD:A}" 2>/dev/null; return ;;
      --resume|-r) [[ ${2:-} == [A-Za-z0-9]*-* ]] && { print -r -- $2; return } ;;
      --resume=*) print -r -- ${1#--resume=}; return ;;
    esac
    shift
  done
}

# $1 = the output of a pick that answered spill, stderr mixed in: print the picker's reason.
_claude_research_refused() {
  local why=${(F)${(M)${(f)1}:#claude-account: *}}
  print -ru2 -- "claude: research is not started. ${why:-claude-account: no Claude account has room}"
}

# Account for an interactive launch (docs/claude-accounts.md). $1 = forced account id ("" = pick),
# $2 = pick lane (default interactive), $3 = session id being resumed (pins its account unless $1 is set).
# Prints three lines: an eval-safe env line (the picker's, or the forced account's), the account id for
# CLAUDE_ACCOUNT_PICKED and the routing reason for CLAUDE_ACCOUNT_REASON (the picker's `reason=`; `forced` /
# `resume` for an explicit or session-pinned account; empty when unknown). Any pick failure answers `unset CLAUDE_CONFIG_DIR` (account iu); an explicit
# override that fails answers nothing (rc 1). USAGE_PURPOSE goes to the pick as `--purpose`; a `research` launch the
# picker answers with spill answers nothing (rc 3) and says why on stderr.
_claude_account_line() {
  local forced=$1 lane=${2:-interactive} resume_id=${3:-} out line id reason="" rc=0
  # A resumed session stays on the account it ran on: the other account would re-send the whole
  # context cold. An explicit forced account wins; an unknown session falls through to the pick.
  if [[ -z $forced && -n $resume_id ]]; then
    forced=$(claude-account session "$resume_id" 2>/dev/null) || forced=""
    [[ -n $forced ]] && reason=resume
  fi
  if [[ -n $forced ]]; then
    # A forced or resumed account makes no pick, so research asks first: the short-week hold covers every account.
    if [[ ${USAGE_PURPOSE-} == research ]]; then
      out=$(claude-account pick --lane "$lane" --purpose research --dry 2>&1) || rc=$?
      (( rc != 3 )) || { _claude_research_refused "$out"; return 3 }
      rc=0
    fi
    line=$(claude-account env "$forced") || return 1
    id=$forced
    reason=${reason:-forced}
  else
    local -a purpose=()
    [[ -n ${USAGE_PURPOSE-} ]] && purpose=(--purpose "$USAGE_PURPOSE")
    if [[ ${USAGE_PURPOSE-} == research ]]; then
      out=$(claude-account pick --lane "$lane" "${purpose[@]}" --why 2>&1) || rc=$?
      (( rc != 3 )) || { _claude_research_refused "$out"; return 3 }
      out=${(F)${(M)${(f)out}:#(unset *|export *|spill|\# *)}} # the picker's own stdout lines, as in rd's pick_account
    else
      out=$(claude-account pick --lane "$lane" "${purpose[@]}" --why 2>/dev/null) || rc=$?
    fi
    line=${out%%$'\n'*}
    id=${${(M)${(f)out}:#\# picked=*}#\# picked=}; id=${id%% *}
    reason=${${(M)${(f)out}:#\# picked=*reason=*}#*reason=}; reason=${reason%% *}
    # exit 4: the registry was unreadable; the pick still answered `unset` (iu), but never silently
    (( rc == 4 )) && print -u2 "claude: claude-account registry unreadable — launching on the default account (iu)"
    # missing / crashing / silent picker: still non-blocking (iu), but never silent. `spill` is a real answer.
    case $line in
      "unset CLAUDE_CONFIG_DIR" | "export CLAUDE_CONFIG_DIR="* | spill) ;;
      *) print -u2 "claude: account picker failed (rc=$rc) - launching on iu" ;;
    esac
  fi
  case $line in
    "unset CLAUDE_CONFIG_DIR" | "export CLAUDE_CONFIG_DIR="*) ;;
    *) line="unset CLAUDE_CONFIG_DIR"; id=iu ;;
  esac
  [[ $id =~ ^[a-z][a-z0-9-]*$ ]] || id=iu
  [[ $reason =~ ^[a-z][a-z0-9-]*$ ]] || reason=""
  print -r -- $line
  print -r -- $id
  print -r -- $reason
}

# Enter an account chosen by `_claude_account_line` (call inside a subshell: it exports). The marker says
# "the account for this session is decided" — inherited by children, so neither `claude` nor `c` picks again
# (a `claude` under USAGE_PURPOSE=research does, claude-auth.zsh).
# `rd` sets the same variable in its panes (remote-dev.sh agent_pane_setup). $1 = env line, $2 = account id,
# $3 = routing reason (CLAUDE_ACCOUNT_REASON, read by the statusline; unset when empty, never inherited).
_claude_enter_account() {
  eval "$1"
  export CLAUDE_ACCOUNT_PICKED=$2
  typeset -g _CLAUDE_PICKED_HERE=1 # not exported: the `claude` this subshell calls does not pick a second time
  if [[ -n ${3-} ]]; then export CLAUDE_ACCOUNT_REASON=$3; else unset CLAUDE_ACCOUNT_REASON; fi
  # A non-default account must not inherit credentials meant for the default one.
  [[ $1 == "unset CLAUDE_CONFIG_DIR" ]] || unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY
}

# No MCP server from a repo's .mcp.json or a project setting: none is allowed in a coding session (docs/browser.md
# §Strict MCP). The plugin tool (easel), tool search, hooks and /resume are untouched by it.
_CLAUDE_MCP_ARGS=(--strict-mcp-config)
# The one way a session admits a server: `--mcp <name>[,<name>]` names a file in config/mcp/ (one server each). A name
# without a file stops the launch, so a session cannot admit a URL the repo does not list.
_CLAUDE_MCP_DIR=${${(%):-%x}:A:h:h}/mcp

_claude_mcp_names() {
  local -a files=($_CLAUDE_MCP_DIR/*.json(N:t:r))
  print -r -- ${(j:, :)files}
}

# Launch claude on the right account: $1 = model default ("" for none), rest = user args.
# The account is chosen once here and never changes for the session's life; the subshell keeps
# the pick out of the interactive shell's environment.
_claude_launch() {
  local model=$1; shift
  _claude_theme_auto

  local -a args=() plugin_args=()
  local account="" git_root pdir mcp="" name
  local -a mcp_args=() mcp_names=()
  local mcp_set=""
  while (( $# )); do
    case $1 in
      --account) (( $# >= 2 )) || { print -u2 "c: --account needs one of: $(jq -r '.accounts | keys_unsorted | join(", ")' "$_CLAUDE_ACCOUNTS_REGISTRY" 2>/dev/null || print '<id>')"; return 1 }; account=$2; shift 2 ;;
      --account=*) account=${1#--account=}; shift ;;
      --mcp) (( $# >= 2 )) || { print -u2 "c: --mcp needs one or more of: $(_claude_mcp_names)"; return 2 }; mcp+=${mcp:+,}$2; mcp_set=1; shift 2 ;;
      --mcp=*) mcp+=${mcp:+,}${1#--mcp=}; mcp_set=1; shift ;;
      *) args+=("$1"); shift ;;
    esac
  done

  if [[ -n $mcp_set ]]; then
    mcp_names=("${(@s:,:)mcp}")
    for name in "${mcp_names[@]}"; do
      [[ $name =~ ^[a-z0-9-]+$ && -f $_CLAUDE_MCP_DIR/$name.json ]] || { print -u2 "c: unknown --mcp '$name', one of: $(_claude_mcp_names)"; return 2 }
      mcp_args+=(--mcp-config "$_CLAUDE_MCP_DIR/$name.json")
    done
  fi

  git_root=$(git rev-parse --show-toplevel 2>/dev/null)
  if [[ -n "$git_root" ]]; then
    for pdir in "$git_root"/plugins/*/.claude-plugin(/N); do
      plugin_args+=(--plugin-dir "${pdir:h}")
    done
  fi
  [[ -n $model && " ${args[*]} " != *" --model "* ]] && args=(--model $model "${args[@]}")
  args+=(${(f)"$(_claude_effort_args "${args[@]}")"})

  local out line id reason
  local -a parts
  out=$(_claude_account_line "$account" interactive "$(_claude_resume_id "${args[@]}")") || return $?
  parts=("${(@f)out}"); line=$parts[1]; id=$parts[2]; reason=$parts[3]
  (
    _claude_enter_account "$line" "$id" "$reason"
    if (( ${#mcp_names} )); then export CLAUDE_MCP_ALLOW=${(j:,:)mcp_names}; else unset CLAUDE_MCP_ALLOW; fi
    ENABLE_TOOL_SEARCH=true ANTHROPIC_API_KEY="" ANTHROPIC_BASE_URL="" claude --dangerously-skip-permissions "${_CLAUDE_MCP_ARGS[@]}" "${mcp_args[@]}" "${plugin_args[@]}" "${args[@]}"
  )
}

# The four launchers (also the Herdr app's + menu, config/herdr-app/programs.json). Effort comes
# from config/claude-effort.json unless the args carry --effort: c Opus medium, ch Opus high,
# cs Sonnet medium, cf Fable medium. cf never picks: it runs on the registry's Fable account (`claude-account
# fable`; the default account when Fable mode is off or the CLI fails), which every other pick holds back as
# the last resort. A later `--account <id>` still wins, it is parsed last.
c() {
  _claude_launch "opus" "$@"
}

ch() {
  _claude_launch "opus" --effort high "$@"
}

cf() {
  _claude_launch "fable" --account "$(claude-account fable 2>/dev/null || print iu)" "$@"
}

cs() {
  _claude_launch "sonnet" "$@"
}

# `ca`, `cap`, `cdf`, `cdp` are gone (2026-10-24): Herdr sessions and factory agents run on the
# Max subscriptions only (`c`/`cs`/`cf`, account from `claude-account pick`). IU API tokens
# stay for `agw`, OpenCode and Hermes (`oc`) — never for development sessions. `claude_iu`
# (headless `claude -p` on IU) is gone too: no headless claude (docs/agent-platform.md).

# Telemetry resource attributes for `oc` (contract: vps docs/observability.md). The machine name
# comes from the secrets backend marker: cache = the mini, op = the MacBook; absent otherwise.
_oc_resource_attributes() {
  local marker="${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" backend host
  [[ -r "$marker" ]] && backend=$(<"$marker")
  case "$backend" in
    cache) host=mini ;;
    op) host=macbook ;;
  esac
  print -r -- "service.namespace=opencode,deployment.environment.name=prod${host:+,host.name=$host}"
}

# Keychain first (milliseconds, no prompt), the secrets shim second — and the
# shim is time-boxed: on the MacBook it resolves through 1Password and can raise
# a biometric prompt nobody is watching, which would otherwise hang the launch
# on an optional secret.
_oc_secret() {
  local svc="$1" ref="$2" val to
  val=$(security find-generic-password -s "$svc" -w 2>/dev/null)
  if [[ -z "$val" ]]; then
    to=$(command -v timeout || command -v gtimeout)
    if [[ -n "$to" ]]; then
      val=$("$to" 8 secrets-run read "$ref" 2>/dev/null)
    else
      val=$(secrets-run read "$ref" 2>/dev/null)
    fi
  fi
  print -r -- "$val"
}

# `oc` — OpenCode, both routes (gateway on the mini, IU direct on the MacBook):
# it reads the same AGENTS.md, ~/.claude/CLAUDE.md and ~/.claude/skills,
# and gets the always-on rules through `instructions` in config/opencode/opencode.json
# (→ ~/.config/opencode/opencode.json), which holds only {env:IU_*} placeholders —
# no key, no host. Pattern and measured load matrix: docs/agents-md.md.
#
# Creds resolve per call: Keychain first, the time-boxed secrets shim
# second (`_oc_secret`), exported only inside `oc`'s subshell (or
# a pane's own shell) — never `env VAR=…`, so they stay out of `ps auxww`.
#
# The machine-dependent bit is gated at launch, not committed into the shared
# config: the light/dark re-theme (Herdr app terminals only).
# The IU env opencode's `{env:…}` placeholders resolve against, as `export`
# lines. `oc` evals it, so the key never rides argv or an ssh hop.
#
# Where the mini has a door token for caller `oc`, OpenCode goes through the local
# inference gateway (same paths as IU, spends Claude credit first, records every
# request); the token is read with zsh builtins only, so it never rides an argv.
# No `oc=` line (the MacBook has no such file) → IU direct, the only working path
# there until a tailnet door exists.
_oc_env() {
  local key base line tokens="$HOME/.agent-workflows/data/door-tokens"
  if [[ -r "$tokens" ]]; then
    for line in "${(@f)$(<"$tokens")}"; do
      [[ "$line" == oc=* ]] && key=${line#oc=}
    done
  fi
  if [[ -n "$key" ]]; then
    base=http://127.0.0.1:7794/anthropic
  else
    key=$(_oc_secret claude-sdk-api-key op://common/anthropic/API_KEY)
    base=$(_oc_secret claude-sdk-base-url op://common/anthropic/BASE_URL)
  fi
  if [[ -z "$key" || -z "$base" ]]; then
    print -ru2 "oc: IU credentials unresolvable — run 'make setup' in dotfiles"
    return 1
  fi
  base=${base%/}
  local openai="${base%/anthropic}/openai/v1" otel
  otel=$(_oc_resource_attributes)
  print -r -- "export IU_KEY=${(q)key} IU_ANTHROPIC_BASE=${(q)base} IU_OPENAI_BASE=${(q)openai} OTEL_RESOURCE_ATTRIBUTES=${(q)otel}"
  # v2 attaches to ONE shared background service that never saw this shell's env, so the
  # {env:IU_*} placeholders resolve empty there. Hand it the values (env-only, idempotent).
  print -r -- "\"\$HOME/SourceRoot/dotfiles/scripts/opencode-service-env.sh\" || true"
}

oc() {
  local envs
  envs=$(_oc_env) || return 1
  # Re-theme this terminal to the appearance the MacBook last pushed. Herdr app
  # terminals only — a Ghostty client answers OpenCode's own terminal query. Mirrors
  # Claude's SessionStart hook; sends after the TUI is up.
  "$HOME/SourceRoot/dotfiles/scripts/claude-appearance.sh" session >/dev/null 2>&1 || true
  (eval "$envs"; command opencode "$@")
}
