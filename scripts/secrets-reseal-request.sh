#!/usr/bin/env bash
set +x
set -euo pipefail

# secrets-reseal-request — the ONE way an agent on the mini asks the owner for a
# secrets reseal. Replaces hand-written `ask-human.sh ask 'reseal the secrets cache'
# --cmd 'make secrets-seed'`, which raised a full biometric reseal every time anyone
# noticed a missing ref (105 requests in the human-queue history, 5 Errands on
# 2026-11-13 alone).
#
# What it does differently:
#   - it looks first. The missing-ref set is the refs in dotfiles-private's
#     headless.refs / headless.iu.refs that the sealed cache has no key for. Keys are
#     plaintext in SOPS-JSON (only values are encrypted), so this needs no decrypt, no
#     age key and no 1Password — it is safe to call from any agent on the mini.
#   - empty set → nothing is raised (and an open request for an earlier set is cleared).
#   - one request per set: the key is a hash of the sorted missing refs, so asking again
#     for the same set while it is open is a no-op, and a changed set replaces the old
#     request instead of stacking beside it.
#   - the request names the exact refs and the account(s) that must be signed in, and
#     runs the INCREMENTAL path (`make secrets-seed-new`): one new ref = one `op` read,
#     one biometric pass, every other value kept.
#   - its Errand carries a `--check` (`needed`) that stays true only while a ref is
#     still missing, so the request closes itself once the cache has the ref — however
#     that happened.
#   - a missing ref that the pushed copy (@{u}) of its list lacks is refused before the ask:
#     the MacBook seals from its own checkout and cannot see it. With no pushed copy to read
#     it says so and asks; the MacBook command still asserts each ref.
#   - "requested" means raised: ask-human exit 0, 69, 75 or 76, or else the key is in
#     `ask-human list`. Otherwise (not raised, denied or failed) it exits 1 and keeps no key.
#   - a personal (tkrumm) ref needs nobody: `request` reads it with `secrets-run read`,
#     which fetches a ref its cache lacks through the mini's service account and keeps it.
#     Only what that could not fetch (the work account, a vault not served, the rate
#     limit) is asked for. `status` and `needed` stay offline.
#
# Usage:
#   scripts/secrets-reseal-request.sh [request]   raise the request if refs are missing
#   scripts/secrets-reseal-request.sh status      list the missing refs (exit 0 = none, 1 = some)
#   scripts/secrets-reseal-request.sh needed      the Errand check: exit 0 while refs are missing
#
# Refs are not secret (they name vault/item/field), so printing them is fine; values
# are never read here.

SECRETS_PRIVATE_REPO="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
CACHE_FILE="$SECRETS_PRIVATE_REPO/cache/secrets.enc.json"
REFS_FILE="$SECRETS_PRIVATE_REPO/headless.refs"
IU_REFS_FILE="$SECRETS_PRIVATE_REPO/headless.iu.refs"
IU_ACCOUNT="careerpartner"   # keys namespaced `careerpartner|<ref>`; tkrumm keys are bare (secrets-seed.sh cache_key)
STATE_DIR="${SECRETS_RESEAL_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/secrets-reseal}"
LAST_KEY_FILE="$STATE_DIR/last-key"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASK_HUMAN="${SECRETS_RESEAL_ASK_HUMAN:-$HERE/ask-human.sh}"
SECRETS_RUN="${SECRETS_RESEAL_SECRETS_RUN:-$HERE/secrets-run}"
BACKEND_MARKER="${SECRETS_RESEAL_BACKEND_MARKER:-$HOME/.config/secrets/backend}"
# The check runs later on the mini from the factory, not from this checkout (a worktree
# may be gone by then): name the canonical copy.
CHECK_SCRIPT="${SECRETS_RESEAL_CHECK_SCRIPT:-\$HOME/SourceRoot/dotfiles/scripts/secrets-reseal-request.sh}"

# The factory runs `needed` as the Errand's check with whatever PATH it has; exit codes 1..125
# there mean "no longer needed" and CLOSE the request. So in that mode a setup problem (no jq,
# no refs file, any unexpected failure) must read as "still needed" (exit 0): the only
# answer this script may give in `needed` mode is a deliberate 0 or 1.
case ":$PATH:" in *":/opt/homebrew/bin:"*) : ;; *) PATH="/opt/homebrew/bin:$PATH" ;; esac
export PATH
if [[ "${1:-}" == needed ]]; then set -E; trap 'exit 0' ERR; fi

if ! command -v jq >/dev/null 2>&1; then
  echo "✗ jq not installed" >&2
  [[ "${1:-}" == needed ]] && exit 0
  exit 2
fi
if [[ ! -f "$REFS_FILE" ]]; then
  echo "✗ no headless.refs at $REFS_FILE" >&2
  [[ "${1:-}" == needed ]] && exit 0
  exit 2
fi

# --- the missing set ---------------------------------------------------------
# MISSING[i] / MISSING_ACCT[i] stay index-aligned.
MISSING=()
MISSING_ACCT=()

collect() {  # $1=file  $2=account  $3=key prefix ("" or "acct|") — expected keys onto EXPECTED
  local file="$1" prefix="$3" line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* || "$line" != op://* ]] && continue
    EXPECTED+="${prefix}${line}"$'\n'
  done < "$file"
}

CACHE_KEYS=""
if [[ -f "$CACHE_FILE" ]]; then
  CACHE_KEYS="$(jq -r 'keys[]' "$CACHE_FILE" 2>/dev/null || true)"
fi
EXPECTED=""
collect "$REFS_FILE" tkrumm ""
[[ -f "$IU_REFS_FILE" ]] && collect "$IU_REFS_FILE" "$IU_ACCOUNT" "$IU_ACCOUNT|"
# One grep, not one per ref: the lists are a few hundred refs long.
while IFS= read -r key; do
  [[ -n "$key" ]] || continue
  if [[ "$key" == "$IU_ACCOUNT|"* ]]; then
    MISSING+=("${key#"$IU_ACCOUNT|"}"); MISSING_ACCT+=("$IU_ACCOUNT")
  else
    MISSING+=("$key"); MISSING_ACCT+=(tkrumm)
  fi
done < <(printf '%s' "$EXPECTED" | awk '!seen[$0]++' | grep -vxF -f <(printf '%s\n' "$CACHE_KEYS") || true)

missing_set_id() {  # stable id of the SORTED missing set (account + ref)
  local i
  for ((i = 0; i < ${#MISSING[@]}; i++)); do printf '%s %s\n' "${MISSING_ACCT[$i]}" "${MISSING[$i]}"; done \
    | LC_ALL=C sort | shasum -a 256 | cut -c1-10
}

print_missing() {
  local i
  for ((i = 0; i < ${#MISSING[@]}; i++)); do
    printf '  %s  (account %s)\n' "${MISSING[$i]}" "${MISSING_ACCT[$i]}"
  done
}

# Reads each missing personal ref through secrets-run (the service account, cache backend
# only: on the MacBook a read would raise the biometric prompt) and drops what it kept from
# the set. Values go to /dev/null; secrets-run's own message names why a ref was not read.
fetch_personal() {
  local i err keep=() keep_acct=()
  [[ "$(tr -d '[:space:]' < "$BACKEND_MARKER" 2>/dev/null || true)" == cache ]] || return 0
  for ((i = 0; i < ${#MISSING[@]}; i++)); do
    if [[ "${MISSING_ACCT[$i]}" == tkrumm ]]; then
      if err=$(OP_ACCOUNT=tkrumm SECRETS_RUN_SA_MISS_TTL=0 "$SECRETS_RUN" read "${MISSING[$i]}" 2>&1 >/dev/null); then
        echo "  ✓ ${MISSING[$i]}: read through the mini's service account and kept"
        continue
      fi
      echo "  ! ${MISSING[$i]}: not read through the service account — $(grep -m 1 . < <(printf '%s' "$err") || true)"
    fi
    keep+=("${MISSING[$i]}"); keep_acct+=("${MISSING_ACCT[$i]}")
  done
  MISSING=(${keep[@]+"${keep[@]}"})
  MISSING_ACCT=(${keep_acct[@]+"${keep_acct[@]}"})
}

# Prints the missing refs that the pushed copy of their list lacks. An unreadable pushed
# copy (no upstream) is its own state: said on stderr, nothing refused.
unpushed_refs() {
  local i listfile pushed
  if ! git -C "$SECRETS_PRIVATE_REPO" rev-parse --verify -q '@{u}' >/dev/null; then
    echo "! could not read the pushed copy of $SECRETS_PRIVATE_REPO (no upstream) — unpushed refs not checked" >&2
    return 0
  fi
  for ((i = 0; i < ${#MISSING[@]}; i++)); do
    listfile=headless.refs
    [[ "${MISSING_ACCT[$i]}" == "$IU_ACCOUNT" ]] && listfile=headless.iu.refs
    # A list the pushed copy does not have at all lacks every ref in it.
    pushed="$(git -C "$SECRETS_PRIVATE_REPO" show "@{u}:$listfile" 2>/dev/null)" || pushed=""
    grep -qxF -- "${MISSING[$i]}" < <(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' <<<"$pushed") \
      || printf '  %s  (%s)\n' "${MISSING[$i]}" "$listfile"
  done
}

# --- subcommands -------------------------------------------------------------
cmd_status() {
  if ((${#MISSING[@]} == 0)); then
    echo "the cache holds every ref in the lists"
    return 0
  fi
  echo "${#MISSING[@]} ref(s) missing from the cache:"
  print_missing
  return 1
}

cmd_needed() {
  if ((${#MISSING[@]} > 0)); then exit 0; fi
  exit 1
}

cmd_request() {
  fetch_personal
  mkdir -p "$STATE_DIR"
  local last=""
  [[ -f "$LAST_KEY_FILE" ]] && last="$(cat "$LAST_KEY_FILE")"

  if ((${#MISSING[@]} == 0)); then
    # Whatever we asked for is in the cache now: close the request, once.
    if [[ -n "$last" ]]; then
      "$ASK_HUMAN" clear "$last" --note "the cache holds every ref in the lists" >/dev/null 2>&1 || true
      rm -f "$LAST_KEY_FILE"
    fi
    echo "nothing to request — the cache holds every ref in the lists"
    return 0
  fi

  local unpushed
  unpushed="$(unpushed_refs)"
  if [[ -n "$unpushed" ]]; then
    echo "✗ not raised: the pushed copy of the list lacks these, so the MacBook cannot seal them. Commit and push $SECRETS_PRIVATE_REPO, then run this again:" >&2
    printf '%s\n' "$unpushed" >&2
    return 1
  fi

  local key
  key="secrets-reseal-$(missing_set_id)"

  # One request per set: still open under this key → say so and stop.
  if grep -q "\"key\":\"$key\"" < <("$ASK_HUMAN" list --json 2>/dev/null); then
    echo "already requested (key $key): ${#MISSING[@]} missing ref(s)"
    print_missing
    return 0
  fi
  # A different set replaces the old request rather than sitting beside it.
  if [[ -n "$last" && "$last" != "$key" ]]; then
    "$ASK_HUMAN" clear "$last" --as superseded --note "the missing-ref set changed" >/dev/null 2>&1 || true
  fi

  local n="${#MISSING[@]}" what text i accts="" a
  if ((n == 1)); then what="1 new ref"; else what="$n new refs"; fi
  for a in tkrumm "$IU_ACCOUNT"; do
    for ((i = 0; i < n; i++)); do
      [[ "${MISSING_ACCT[$i]}" == "$a" ]] && { accts+="${accts:+, }$a"; break; }
    done
  done
  text="Secrets cache: $what missing from the mini's cache. Runs the incremental seal — it reads ONLY these refs (one biometric pass) and keeps every other value."
  text+=$'\n'"Missing:"
  for ((i = 0; i < n; i++)); do text+=$'\n'"  ${MISSING[$i]}  (account ${MISSING_ACCT[$i]})"; done
  text+=$'\n'"1Password must be signed in on the MacBook for: $accts. If an account is unreachable the seal still delivers the reachable ones and names the one to sign in."

  # What runs on the MacBook. The seal reads the refs from the MacBook's OWN checkout of
  # dotfiles-private, so it is pulled first — over the 1Password ssh agent (a non-login
  # context has none of its own: the first live request died on "Permission denied
  # (publickey)", 2026-11-13). A failed pull is not fatal by itself; what is fatal is a
  # checkout that still lacks a missing ref, because the seal would then read nothing and
  # report success (the 2026-09-07 failure). Each missing ref is asserted before sealing.
  local cmd guard="" listfile qref
  # shellcheck disable=SC2016  # $HOME must expand on the MacBook, not here
  cmd='export SSH_AUTH_SOCK="$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"; '
  cmd+="git -C ~/SourceRoot/dotfiles-private pull --ff-only || echo '! pull failed — sealing from the checkout as it is'; "
  for ((i = 0; i < n; i++)); do
    listfile=headless.refs
    [[ "${MISSING_ACCT[$i]}" == "$IU_ACCOUNT" ]] && listfile=headless.iu.refs
    printf -v qref '%q' "${MISSING[$i]}"
    guard+="sed 's/^[[:space:]]*//;s/[[:space:]]*\$//' ~/SourceRoot/dotfiles-private/$listfile | grep -qxF -- $qref || { echo \"✗ \"$qref\" is not in this Mac's dotfiles-private checkout (pull failed?) — nothing sealed\"; exit 1; }; "
  done
  cmd+="$guard"
  cmd+="cd ~/SourceRoot/dotfiles && hc run --timeout 900 'make secrets-seed-new'"
  local rc=0 open
  "$ASK_HUMAN" ask "$text" --cmd "$cmd" --key "$key" --check "bash \"$CHECK_SCRIPT\" needed" || rc=$?
  case "$rc" in
    0 | 69 | 75 | 76) ;;   # done, unreachable, unanswered or still running: the request exists
    *)
      if ! open="$("$ASK_HUMAN" list --json)"; then
        rm -f "$LAST_KEY_FILE"
        echo "✗ ask-human ask exited $rc and could not read ask-human list: not known to be raised (key $key) — run this again" >&2
        return 1
      fi
      if ! grep -q "\"key\":\"$key\"" <<<"$open"; then
        rm -f "$LAST_KEY_FILE"
        # A Deny or a failed command also ends here: ask-human answers the request and hands
        # that code back, so this cannot say which. Its own output above does.
        echo "✗ no open request with key $key (ask-human ask exited $rc): not raised, or already denied or failed — read its output above before asking again" >&2
        return 1
      fi
      ;;
  esac
  printf '%s\n' "$key" > "$LAST_KEY_FILE"
  echo "requested $what (key $key)"
}

case "${1:-request}" in
  request) cmd_request ;;
  status) cmd_status ;;
  needed) cmd_needed ;;
  -h|--help|help) awk '/^#!/ { next } /^#/ { seen = 1; sub(/^# ?/, ""); print; next } seen { exit }' "${BASH_SOURCE[0]}" ;;
  *) echo "usage: secrets-reseal-request.sh [request|status|needed]" >&2; exit 2 ;;
esac
