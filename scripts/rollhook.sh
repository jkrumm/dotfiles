#!/usr/bin/env bash
# rollhook — the RollHook CLI for agents (status, deploy, rollback, jobs, logs, verify), linked as ~/.local/bin/rollhook.
#
# The binary is the release scripts/rollhook-install.sh puts under ~/.local/libexec/rollhook. This launcher reads the server
# and a token through secrets-run and execs it with the arguments untouched, so the exit code is the CLI's:
#   read token     status, jobs, logs, verify, why, doctor, health, deploy --dry-run   op://vps/rollhook/READ_TOKEN
#   operate token  deploy, rollback   op://vps/rollhook/OPERATE_TOKEN
#   no secret      validate, version, --version, help, --help, an empty call, an unknown verb (the binary refuses it)
# `ship` builds the local tree and deploys it past CI: refused here (exit 2) unless the caller brings a push token of its own.
# `serve` and `token` are the server's verbs and are refused here (exit 2): a token is minted in the container, never by an agent.
# The server is https://rollhook.<DOMAIN> with DOMAIN from op://vps/config/DOMAIN, never written in a file. A value already in
# ROLLHOOK_URL or ROLLHOOK_TOKEN wins (a token of another scope, a test server); nothing is printed or written.
#
# Test seams (tests only): ROLLHOOK_BIN, ROLLHOOK_SECRETS_RUN.
set -euo pipefail

BIN="${ROLLHOOK_BIN:-$HOME/.local/libexec/rollhook/rollhook}"
SECRETS="${ROLLHOOK_SECRETS_RUN:-secrets-run}"

[ -x "$BIN" ] || { echo "rollhook: the binary is missing: run make -C ~/SourceRoot/dotfiles rollhook-install" >&2; exit 2; }

verb="${1:-}"
case "$verb" in
  serve | token)
    echo "rollhook: '$verb' runs on the server, inside the rollhook container, with ROLLHOOK_SECRET: this launcher never does" >&2
    exit 2 ;;
esac
for arg in "$@"; do
  case "$arg" in -h | --help) exec "$BIN" "$@" ;; esac
done
case "$verb" in
  "" | help | validate | version | --version) exec "$BIN" "$@" ;;
  ship)
    [ -n "${ROLLHOOK_TOKEN:-}" ] || { echo "rollhook: 'ship' deploys the local tree past CI and this launcher holds no push token for it: a deploy here is a push to master" >&2; exit 2; } ;;
  deploy)
    # A dry run is a read: POST /deploy/check needs no operate token.
    field=OPERATE_TOKEN
    for arg in "$@"; do if [ "$arg" = "--dry-run" ]; then field=READ_TOKEN; fi; done ;;
  rollback) field=OPERATE_TOKEN ;;
  status | jobs | logs | verify | why | doctor | health) field=READ_TOKEN ;;
  *) exec "$BIN" "$@" ;; # an unknown verb reads no secret: the binary refuses it with its usage
esac

read_ref() {
  "$SECRETS" read "$1" 2>/dev/null || { echo "rollhook: secrets-run cannot read $1: see the rollhook skill" >&2; exit 2; }
}

if [ -z "${ROLLHOOK_URL:-}" ]; then
  domain="$(read_ref op://vps/config/DOMAIN)"
  export ROLLHOOK_URL="https://rollhook.$domain"
fi
if [ -z "${ROLLHOOK_TOKEN:-}" ]; then
  ROLLHOOK_TOKEN="$(read_ref "op://vps/rollhook/$field")"
  export ROLLHOOK_TOKEN
fi
exec "$BIN" "$@"
