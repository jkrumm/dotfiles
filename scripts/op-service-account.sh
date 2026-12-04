#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
ulimit -c 0 2>/dev/null || true  # a core dump would capture the token

# op-service-account — the mini's 1Password service account (read + write on the vaults of
# headless.refs, no expiry). The token is printed once by 1Password; it goes straight into a
# 1Password item and from there into the sealed secrets cache, never to argv, a file or output.
#
# Usage:
#   scripts/op-service-account.sh create   the MacBook, owner present (make secrets-service-account)
#   scripts/op-service-account.sh check    the mini: op under the cached token is a SERVICE_ACCOUNT
#                                          (exit 0 yes, 3 no token in the cache yet, 1 broken)
#   scripts/op-service-account.sh needed   Errand check: 0 = no token cached, 1 = cached, 126 = cannot tell
#
# Vault access is immutable: a new vault in headless.refs means `create` again, which makes a new
# account and a new item and replaces the ref. Only the tkrumm account's list is read; the work
# list (headless.iu.refs) is never touched.
#
# Bash 3.2.

# ~/.local/bin and Homebrew are not on the PATH of every caller (a non-login ssh).
PATH="${PATH}:$HOME/.local/bin:/opt/homebrew/bin"

SECRETS_PRIVATE_REPO="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
REFS_FILE="$SECRETS_PRIVATE_REPO/headless.refs"
CACHE_FILE="$SECRETS_PRIVATE_REPO/cache/secrets.enc.json"
BACKEND_MARKER="${OP_SA_BACKEND_MARKER:-$HOME/.config/secrets/backend}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEED="${OP_SA_SEED:-$HERE/secrets-seed.sh}"
ACCOUNT=tkrumm
PREFIX=mini-service-account
MIN_VERSION=2.18.0
REF_RE="^op://[^/]+/${PREFIX}-[0-9]+/credential\$"
HEADER="# --- the mini's 1Password service account (dotfiles scripts/op-service-account.sh) ---"
AGENT_SOCK="$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"

die() {
  echo "✗ $*" >&2
  exit 1
}

require_version() {
  local v
  command -v op >/dev/null 2>&1 || die "op (1Password CLI) not installed — brew install --cask 1password-cli"
  v=$(op --version </dev/null) || die "op --version failed"
  awk -v have="$v" -v want="$MIN_VERSION" 'BEGIN {
    split(have, h, "."); split(want, w, ".")
    for (i = 1; i <= 3; i++) { if (h[i] + 0 > w[i] + 0) exit 0; if (h[i] + 0 < w[i] + 0) exit 1 }
    exit 0
  }' || die "op $v at $(command -v op) is older than $MIN_VERSION (service accounts) — brew install --cask 1password-cli"
  OP_VERSION=$v
}

# The newest service-account ref the sealed cache has a key for (keys are plaintext in SOPS-JSON).
cached_ref() {
  local keys
  keys=$(jq -r 'keys[]' "$CACHE_FILE") || return 1
  printf '%s\n' "$keys" | grep -E "$REF_RE" | LC_ALL=C sort -t/ -k4 | tail -n 1 || true
}

cmd_needed() {
  local ref
  command -v jq >/dev/null 2>&1 && [[ -f "$CACHE_FILE" ]] || exit 126
  ref=$(cached_ref 2>/dev/null) || exit 126
  [[ -z "$ref" ]] && exit 0
  exit 1
}

cmd_check() {
  local ref token out cfg rc=0 bound=()
  require_version
  command -v jq >/dev/null 2>&1 || die "jq not installed"
  [[ -f "$CACHE_FILE" ]] || die "no secrets cache at $CACHE_FILE"
  ref=$(cached_ref) || die "cannot read the keys of $CACHE_FILE"
  if [[ -z "$ref" ]]; then
    echo "no service account token in the cache — run on the MacBook: make secrets-service-account"
    exit 3
  fi
  token=$(OP_ACCOUNT="$ACCOUNT" secrets-run read "$ref") || die "cannot read the token from the cache"
  command -v timeout >/dev/null 2>&1 && bound=(timeout 60)
  cfg=$(mktemp -d "${TMPDIR:-/tmp}/op-sa.XXXXXX")
  # Exported in a subshell, never an `env VAR=…` argument. The desktop app is switched off so op
  # cannot raise a biometric or app-data dialog nobody at the mini would answer.
  out=$(
    unset OP_ACCOUNT OP_CONNECT_HOST OP_CONNECT_TOKEN
    export OP_SERVICE_ACCOUNT_TOKEN="$token" OP_CONFIG_DIR="$cfg" OP_CACHE=false
    export OP_LOAD_DESKTOP_APP_SETTINGS=false OP_BIOMETRIC_UNLOCK_ENABLED=false
    ${bound[@]+"${bound[@]}"} op user get --me </dev/null 2>&1
  ) || rc=$?
  rm -rf "$cfg"
  (( rc == 0 )) || die "op user get --me failed under the token (exit $rc): $(printf '%s' "$out" | head -n 1)"
  grep -Eq '^Type:[[:space:]]+SERVICE_ACCOUNT[[:space:]]*$' < <(printf '%s\n' "$out") \
    || die "op user get --me does not report Type: SERVICE_ACCOUNT"
  echo "op $OP_VERSION, Type: SERVICE_ACCOUNT"
}

# The vault names of the list, sorted, one per line, our own ref excluded.
list_vaults() {
  sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$REFS_FILE" \
    | grep '^op://' | grep -Ev "$REF_RE" | awk -F/ '{print $3}' | LC_ALL=C sort -u
}

# The vault holding the most refs of the list: where the token's item goes.
busiest_vault() {
  sed 's/^[[:space:]]*//' "$REFS_FILE" \
    | grep '^op://' | grep -Ev "$REF_RE" | awk -F/ '{n[$3]++} END {for (v in n) print n[v] "\t" v}' \
    | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2 | head -n 1 | cut -f2
}

# Writes the ref into the list, replacing an earlier service-account ref.
set_ref() {  # $1=ref
  local tmp
  grep -qxF -- "$1" "$REFS_FILE" && return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/op-sa-refs.XXXXXX")
  grep -Ev "$REF_RE" "$REFS_FILE" | grep -vxF -- "$HEADER" >"$tmp" || true
  printf '%s\n%s\n' "$HEADER" "$1" >>"$tmp"
  cat "$tmp" >"$REFS_FILE"
  rm -f "$tmp"
}

cmd_create() {
  local backend="" v vaults=() vault_args=() wanted="" items title id vault have found="" old=()
  local name token item_vault ref push_ok=1 rc=0 try saved=0

  [[ -r "$BACKEND_MARKER" ]] && backend=$(tr -d '[:space:]' <"$BACKEND_MARKER")
  [[ "$backend" != cache ]] || die "run this on the MacBook (biometric op) — this machine is the cache backend"
  command -v jq >/dev/null 2>&1 || die "jq not installed"
  require_version
  [[ -f "$REFS_FILE" ]] || die "no headless.refs at $REFS_FILE"
  unset OP_SERVICE_ACCOUNT_TOKEN OP_CONNECT_HOST OP_CONNECT_TOKEN
  [[ -S "$AGENT_SOCK" ]] && export SSH_AUTH_SOCK="$AGENT_SOCK"

  # Vault access cannot change later, so a stale list is not good enough.
  git -C "$SECRETS_PRIVATE_REPO" pull --ff-only || die "cannot fast-forward $SECRETS_PRIVATE_REPO"
  git -C "$SECRETS_PRIVATE_REPO" diff --quiet HEAD -- headless.refs \
    || die "headless.refs has uncommitted changes — commit them first"

  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
      private|personal|employee|shared) die "headless.refs names the built-in vault '$v', which no service account may hold" ;;
    esac
    vaults+=("$v")
    vault_args+=(--vault "$v:read_items,write_items")
    wanted+="${wanted:+,}$v"
  done < <(list_vaults)
  (( ${#vaults[@]} )) || die "headless.refs names no vault"

  op account get --account "$ACCOUNT" >/dev/null 2>&1 || op signin --account "$ACCOUNT"
  for v in "${vaults[@]}"; do
    op vault get "$v" --account "$ACCOUNT" >/dev/null || die "vault '$v' of the list is not in account $ACCOUNT"
  done

  # An item from an earlier run (even one that died before the list was written) with exactly
  # this vault set means the account exists: reuse it, never make a second one.
  items=$(op item list --account "$ACCOUNT" --format json \
    | jq -r --arg p "$PREFIX-" '[.[] | select(.title | startswith($p))] | sort_by(.title) | reverse | .[] | [.title, .id, .vault.name] | @tsv') \
    || die "cannot list items"
  while IFS=$'\t' read -r title id vault; do
    [[ -n "$title" ]] || continue
    have=$(op item get "$id" --vault "$vault" --account "$ACCOUNT" --fields label=vaults --format json </dev/null | jq -r '.value') \
      || die "cannot read item '$title'"
    if [[ -z "$found" && "$have" == "$wanted" ]]; then
      found="op://$vault/$title/credential"
    else
      old+=("$title")
    fi
  done <<<"$items"

  if [[ -n "$found" ]]; then
    ref=$found
    echo "  service account for these vaults exists already — not creating another"
  else
    name="$PREFIX-$(date -u +%Y%m%d%H%M%S)"
    item_vault=$(busiest_vault)
    echo "  creating service account $name (no expiry), read + write on: $wanted"
    echo "  it reaches EVERY item of these vaults, not only the refs the cache holds"
    token=$(op service-account create "$name" --account "$ACCOUNT" --raw "${vault_args[@]}" </dev/null) \
      || die "op service-account create failed"
    [[ "$token" == ops_* ]] || die "op returned no service account token — check 1Password.com → Developer for a stray '$name'"
    for try in 1 2 3; do
      if printf '%s' "$token" | jq -Rs --arg title "$name" --arg vaults "$wanted" '{
            title: $title, category: "API_CREDENTIAL",
            fields: [
              {id: "credential", type: "CONCEALED", label: "credential", value: .},
              {id: "vaults", type: "STRING", label: "vaults", value: $vaults}
            ]}' \
          | op item create --account "$ACCOUNT" --vault "$item_vault" - >/dev/null; then
        saved=1
        break
      fi
      echo "  ! saving the token failed (attempt $try of 3)" >&2
    done
    (( saved )) || die "the token could not be saved and is lost: delete the service account '$name' (1Password.com → Developer), then run again"
    token=""
    ref="op://$item_vault/$name/credential"
    echo "  ✓ token saved as item $name"
  fi

  set_ref "$ref"
  if ! git -C "$SECRETS_PRIVATE_REPO" diff --quiet HEAD -- headless.refs; then
    git -C "$SECRETS_PRIVATE_REPO" commit -q -m "feat(secrets): cache the mini's 1Password service account token" -- headless.refs \
      || die "commit of headless.refs failed"
  fi
  git -C "$SECRETS_PRIVATE_REPO" push -q || push_ok=0

  SECRETS_PRIVATE_REPO="$SECRETS_PRIVATE_REPO" bash "$SEED" --new-only || rc=$?
  # 3 = partial: another ref or the work account was left out. The check below proves ours.
  (( rc == 0 || rc == 3 )) || die "the incremental seal failed (exit $rc) — run again"

  echo "  proving the token on the mini..."
  # shellcheck disable=SC2016  # $HOME expands on the mini
  ${OP_SA_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=8 mini 'bash "$HOME/SourceRoot/dotfiles/scripts/op-service-account.sh" check' \
    || die "the mini cannot use the token yet — see above"

  if (( ${#old[@]} )); then
    echo "  ! replaced accounts: revoke them in 1Password.com → Developer, then delete the items: ${old[*]}"
  fi
  (( push_ok )) || die "dotfiles-private was committed but not pushed — push it, then run again"
  echo "  ✓ the mini holds its service account"
}

case "${1:-}" in
  create) cmd_create ;;
  check) cmd_check ;;
  needed) cmd_needed ;;
  *) echo "usage: op-service-account.sh create|check|needed" >&2; exit 2 ;;
esac
