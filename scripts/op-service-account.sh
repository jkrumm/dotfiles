#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
ulimit -c 0 2>/dev/null || true  # a core dump would capture the token

# op-service-account — the mini's 1Password service account (the vaults of headless.refs, read +
# write unless service-account.grants says less; no expiry). The token is printed once by 1Password; it goes straight into a
# 1Password item and from there into the sealed secrets cache, never to argv, a file or output.
#
# Usage:
#   scripts/op-service-account.sh create   the MacBook, owner present (make secrets-service-account)
#   scripts/op-service-account.sh check    the mini: op under the cached token is a SERVICE_ACCOUNT
#                                          (exit 0 yes, 3 no token in the cache yet, 1 broken)
#   scripts/op-service-account.sh needed   Errand check: 0 = no token cached, 1 = cached, 126 = cannot tell
#
#   scripts/op-service-account.sh check --cut
#                                          the mini, after `create` with a cut: the token's account is
#                                          refused every `none` vault, the cache holds their listed refs
#                                          and no older account item is left
#
# Grants: the optional service-account.grants beside headless.refs, one line a vault
# (`<vault> write|read|none`, `#` starts the reason) or `drop <ref>` (a cached, unlisted ref nothing
# on the mini reads). A vault without a line gets read + write; no file means read + write on all.
#
# Vault access is immutable: a new vault in headless.refs or a changed grant means `create` again,
# which makes a new account and a new item and replaces the ref. Only the tkrumm account's list is
# read; the work list (headless.iu.refs) is never touched.
#
# Bash 3.2.

# ~/.local/bin and Homebrew are not on the PATH of every caller (a non-login ssh).
PATH="${PATH}:$HOME/.local/bin:/opt/homebrew/bin"

SECRETS_PRIVATE_REPO="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
REFS_FILE="$SECRETS_PRIVATE_REPO/headless.refs"
CACHE_FILE="$SECRETS_PRIVATE_REPO/cache/secrets.enc.json"
GRANTS_FILE="$SECRETS_PRIVATE_REPO/service-account.grants"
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

# op under the token in $SA_TOKEN, exported in a subshell, never an `env VAR=…` argument. The desktop
# app is switched off so op cannot raise a biometric or app-data dialog nobody at the mini would answer.
sa_op() {
  local bound=()
  command -v timeout >/dev/null 2>&1 && bound=(timeout 60)
  (
    unset OP_ACCOUNT OP_CONNECT_HOST OP_CONNECT_TOKEN
    export OP_SERVICE_ACCOUNT_TOKEN="$SA_TOKEN" OP_CONFIG_DIR="$SA_CFG" OP_CACHE=false
    export OP_LOAD_DESKTOP_APP_SETTINGS=false OP_BIOMETRIC_UNLOCK_ENABLED=false
    ${bound[@]+"${bound[@]}"} op "$@" </dev/null
  )
}

# What the account in use was made with must cut: every `none` vault refused, their listed refs
# cached, no older account item left. Prints vault names and verdicts, never a value.
check_cut() {  # $1=ref of the token's item
  local rest vault title have v out rc n missing titles none=() entries=() keys older bad=0
  rest="${1#op://}"; vault="${rest%%/*}"; rest="${rest#*/}"; title="${rest%%/*}"
  have=$(sa_op item get "$title" --vault "$vault" --fields label=vaults --format json 2>/dev/null | jq -r '.value') \
    || die "cannot read the grants of the token's own item '$title'"
  IFS=, read -r -a entries <<<"$have"
  for v in ${entries[@]+"${entries[@]}"}; do
    [[ "$v" == *:none ]] && none+=("${v%:none}")
  done
  (( ${#none[@]} )) || die "the account in use was made with no cut (its vaults: $have) — run make secrets-service-account on the MacBook"
  keys=$(jq -r 'keys[]' "$CACHE_FILE") || die "cannot read the keys of $CACHE_FILE"

  for v in "${none[@]}"; do
    rc=0
    out=$(sa_op vault get "$v" 2>&1) || rc=$?
    if (( rc == 0 )); then
      echo "✗ $v: the token still reaches it"; bad=1
    elif (( rc != 124 )) && ! grep -Eqi 'too many requests|rate.?limit|429' <<<"$out" \
        && grep -Eqi "isn't a vault|vault .*not found|not authorized|forbidden|permission" <<<"$out"; then
      echo "✓ $v: refused"
    else
      echo "✗ $v: no proof that it is refused (op exit $rc)"; bad=1
    fi
    missing=$(listed_refs | refs_of_vaults "$v" | grep -vxF -f <(printf '%s\n' "$keys")) || (( $? == 1 )) || die "cannot compare the refs"
    if [[ -n "$missing" ]]; then
      n=$(printf '%s\n' "$missing" | wc -l | tr -d ' ')
      echo "✗ $v: $n listed ref(s) not in the cache"; bad=1
    else
      echo "✓ $v: every listed ref is in the cache"
    fi
  done

  titles=$(sa_op item list --format json 2>/dev/null | jq -r '.[].title') || die "cannot list items under the token"
  older=$(grep -E "^${PREFIX}-[0-9]+\$" <<<"$titles" | grep -vxF -- "$title") || (( $? == 1 )) || die "cannot compare the item titles"
  if [[ -n "$older" ]]; then
    echo "✗ an older ${PREFIX} item is left — revoke that account on 1Password.com → Developer and delete its item"; bad=1
  else
    echo "✓ no older ${PREFIX} item"
  fi
  (( bad == 0 )) || exit 1
}

cmd_check() {  # [--cut]
  local ref out rc=0 cut=0
  case "${1:-}" in
    "") ;;
    --cut) cut=1 ;;
    *) die "unknown check flag '$1'" ;;
  esac
  require_version
  command -v jq >/dev/null 2>&1 || die "jq not installed"
  [[ -f "$CACHE_FILE" ]] || die "no secrets cache at $CACHE_FILE"
  ref=$(cached_ref) || die "cannot read the keys of $CACHE_FILE"
  if [[ -z "$ref" ]]; then
    echo "no service account token in the cache — run on the MacBook: make secrets-service-account"
    exit 3
  fi
  SA_TOKEN=$(OP_ACCOUNT="$ACCOUNT" secrets-run read "$ref") || die "cannot read the token from the cache"
  SA_CFG=$(mktemp -d "${TMPDIR:-/tmp}/op-sa.XXXXXX")
  trap 'rm -rf "$SA_CFG"' EXIT
  out=$(sa_op user get --me 2>&1) || rc=$?
  (( rc == 0 )) || die "op user get --me failed under the token (exit $rc): $(printf '%s' "$out" | head -n 1)"
  grep -Eq '^Type:[[:space:]]+SERVICE_ACCOUNT[[:space:]]*$' < <(printf '%s\n' "$out") \
    || die "op user get --me does not report Type: SERVICE_ACCOUNT"
  echo "op $OP_VERSION, Type: SERVICE_ACCOUNT"
  (( cut )) && check_cut "$ref"
  return 0
}

# The grants file without comments and blank lines.
grant_lines() {
  [[ -f "$GRANTS_FILE" ]] || return 0
  sed 's/[[:space:]]#.*$//;s/^[[:space:]]*#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//' "$GRANTS_FILE" | grep . || true
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

grant_of() {  # $1=vault → write|read|none, empty without a line
  local line want out=""
  want=$(lower "$1")
  while IFS= read -r line; do
    [[ -n "$line" && "$line" != "drop "* ]] || continue
    [[ "$(lower "${line%[[:space:]]*}" | sed 's/[[:space:]]*$//')" == "$want" ]] && out="${line##*[[:space:]]}"
  done < <(grant_lines)
  printf '%s' "$out"
}

# Every line is a grant for a vault of the list or a drop; a typo would silently keep write access.
validate_grants() {
  local line v known
  [[ ! -e "$GRANTS_FILE" || -r "$GRANTS_FILE" ]] || die "cannot read $GRANTS_FILE"
  known=$(list_vaults | tr '[:upper:]' '[:lower:]')
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    case "$line" in
      "drop op://"*) continue ;;
      *[[:space:]]write | *[[:space:]]read | *[[:space:]]none) ;;
      *) die "service-account.grants: not '<vault> write|read|none' or 'drop <ref>': $line" ;;
    esac
    v=$(lower "${line%[[:space:]]*}" | sed 's/[[:space:]]*$//')
    grep -qxF -- "$v" <<<"$known" || die "service-account.grants names '$v', which is no vault of headless.refs"
  done < <(grant_lines)
}

listed_refs() {
  sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$REFS_FILE" | grep '^op://' | grep -Ev "$REF_RE" || true
}

# Filters refs on stdin to those of the vaults in $1 (comma separated, any case).
refs_of_vaults() {
  V="$1" awk -F/ 'BEGIN { n = split(tolower(ENVIRON["V"]), a, ","); for (i = 1; i <= n; i++) s[a[i]] = 1 }
    /^op:/ && (tolower($3) in s)'
}

mini_cache_keys() {
  # shellcheck disable=SC2016  # $HOME expands on the mini
  ${OP_SA_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=8 mini \
    'PATH="$PATH:/opt/homebrew/bin" jq -r "keys[]" "$HOME/SourceRoot/dotfiles-private/cache/secrets.enc.json"'
}

# The vault names of the list, sorted, one per line, our own ref excluded.
list_vaults() {
  sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$REFS_FILE" \
    | grep '^op://' | grep -Ev "$REF_RE" | awk -F/ '{print $3}' | LC_ALL=C sort -u
}

# The write vault holding the most refs of the list: where the token's item goes.
busiest_vault() {  # $1=write vaults, comma separated
  listed_refs | refs_of_vaults "$1" \
    | awk -F/ '{n[$3]++} END {for (v in n) print n[v] "\t" v}' \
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
  local backend="" v g vaults=() vault_args=() wanted="" writes="" nones="" unlined="" keys="" unlisted="" missing="" items title id vault have found="" old=()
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
  [[ -z "$(git -C "$SECRETS_PRIVATE_REPO" status --porcelain -- headless.refs service-account.grants)" ]] \
    || die "headless.refs or service-account.grants has uncommitted changes — commit them first"
  validate_grants

  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
      private|personal|employee|shared) die "headless.refs names the built-in vault '$v', which no service account may hold" ;;
    esac
    g=$(grant_of "$v")
    if [[ -z "$g" && -f "$GRANTS_FILE" ]]; then unlined+="${unlined:+, }$v"; fi
    case "${g:-write}" in
      write) vaults+=("$v"); vault_args+=(--vault "$v:read_items,write_items"); writes+="${writes:+,}$v"; wanted+="${wanted:+,}$v" ;;
      read) vaults+=("$v"); vault_args+=(--vault "$v:read_items"); wanted+="${wanted:+,}$v:read" ;;
      none) nones+="${nones:+,}$v"; wanted+="${wanted:+,}$v:none" ;;
    esac
  done < <(list_vaults)
  [[ -n "$wanted" ]] || die "headless.refs names no vault"
  [[ -n "$writes" ]] || die "the grants leave no write vault for the token's item"
  if [[ -f "$GRANTS_FILE" ]]; then
    echo "  grants (service-account.grants): ${wanted//,/, }"
    [[ -z "$unlined" ]] || echo "  ! no line, read + write as before: $unlined"
  fi

  # A seal drops unlisted refs, and the new account cannot read those of a `none` vault again.
  if [[ -n "$nones" ]]; then
    keys=$(mini_cache_keys) || die "cannot read the keys of the mini's cache — nothing was made"
    unlisted=$(printf '%s\n' "$keys" | refs_of_vaults "$nones" \
      | grep -vxF -f <(listed_refs; grant_lines | sed -n 's/^drop[[:space:]]*//p')) || (( $? == 1 )) || die "cannot compare the refs"
    [[ -z "$unlisted" ]] || die "the mini's cache holds refs of a 'none' vault that headless.refs does not list — list each, or add 'drop <ref>' to service-account.grants if nothing reads it; nothing was made:
$unlisted"
  fi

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
    item_vault=$(busiest_vault "$writes")
    echo "  creating service account $name (no expiry), grants: ${wanted//,/, } (no suffix = read + write)"
    echo "  it reaches EVERY item of the granted vaults, not only the refs the cache holds"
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

  if [[ -n "$nones" ]]; then
    keys=$(mini_cache_keys) || die "cannot read the keys of the mini's cache — run again, and do not revoke the old account"
    missing=$(listed_refs | refs_of_vaults "$nones" | grep -vxF -f <(printf '%s\n' "$keys")) || (( $? == 1 )) || die "cannot compare the refs"
    [[ -z "$missing" ]] || die "these listed refs of a 'none' vault are not in the mini's cache, and the new account cannot read them — fix the item or the list, run again, and do not revoke the old account:
$missing"
  fi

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
  check) shift; cmd_check "$@" ;;
  needed) cmd_needed ;;
  *) echo "usage: op-service-account.sh create|check [--cut]|needed" >&2; exit 2 ;;
esac
