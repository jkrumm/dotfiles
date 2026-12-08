#!/bin/sh
# VPN_ASK_HUMAN hook of the mini's epos-tool-athena VPN supervisor (vpn/README.md): called as `<hook> ask "<text>"`.
# `make setup` links it to ~/.config/epos-vpn/ask-hook.sh on the mini (_setup-epos-vpn-ask-hook); the epos repo's
# .env.local names that path. The check keeps the Errand open while the supervisor still waits for the login, and
# closes it afterwards.
[ "$1" = ask ] && [ -n "$2" ] || exit 2
exec "$HOME/SourceRoot/dotfiles/scripts/ask-human.sh" ask "$2" --need hands --key epos-vpn-okta \
  --check '! jq -e ".login_needed_since == null" "$HOME/IuRoot/epos-tool-athena/vpn/state/supervisor.json"'
