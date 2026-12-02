#!/usr/bin/env bash
# colima/vmnet-install.sh — the root half of Colima bridged networking (the owner's one privileged step, once per colima upgrade).
#
#   vmnet-install.sh stage            as the login user: fetch colima's own socket_vmnet bundle and sudoers text for the pinned tag
#   sudo bash vmnet-install.sh install <stage-dir>   root: install /opt/colima/bin, /opt/colima/run and /etc/sudoers.d/colima
#   vmnet-install.sh check            read-only: the installed files are the pinned ones
#
# Why this exists. `colima start` in bridged mode runs socket_vmnet as root through `sudo`, and refuses to start unless
# /opt/colima/bin/socket_vmnet(_client) exist and /etc/sudoers.d/colima contains colima's own sudoers text byte for byte
# (embedded.SudoersInstalled). Colima installs both itself on an interactive start; the supervised launchd start has no
# terminal, so the install happens here instead, from the same upstream files, pinned by hash. The sudoers text has a
# wildcard (colima's, not ours): it lets the login user run socket_vmnet as root with other arguments. That is the price
# of bridged mode; scripts/sudoers.sh keeps its own list wildcard-free and does not own this file.
#
# bash 3.2 (macOS /bin/bash).
set -euo pipefail

TAG=v0.10.3
RAW="repos/abiosoft/colima/contents/embedded/network"
SUDOERS_SHA=9056354e21d60e666d244b078b87e35c3b3f2acb0f3d2325f6d8a2d449233aeb
TARBALL_SHA=5be7c7e4125062581c4a12e46e8cc4d1ec008d445f77d6ee6660bac5715368cb
BIN_SHA=fb1f792a1e1e14642d35ac821823236a768412031b784f76e4f4867fe6ee3ac6
CLIENT_SHA=bb16543cb2c3b8af599dce667003c1a22ae60144b48f14a448e1fc6b72aeb17b
OPT=/opt/colima
SUDOERS=/etc/sudoers.d/colima

die() { echo "vmnet-install: $*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
want() { [ "$(sha "$1")" = "$2" ] || die "$1 does not match the pinned hash $2"; }

stage() {
  [ "$EUID" -ne 0 ] || die "stage runs as the login user"
  local dir="${XDG_DATA_HOME:-$HOME/.local/share}/colima-vmnet"
  mkdir -p "$dir"
  gh api "$RAW/sudo.txt?ref=$TAG" -H 'Accept: application/vnd.github.raw' > "$dir/sudo.txt"
  gh api "$RAW/vmnet_arm64.tar.gz?ref=$TAG" -H 'Accept: application/vnd.github.raw' > "$dir/vmnet_arm64.tar.gz"
  want "$dir/sudo.txt" "$SUDOERS_SHA"
  want "$dir/vmnet_arm64.tar.gz" "$TARBALL_SHA"
  echo "$dir"
}

install_all() {
  [ "$EUID" -eq 0 ] || die "install runs under sudo"
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  local stage="${1:?stage dir}" tmp
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064  # the path is fixed now
  trap "rm -rf '$tmp'" EXIT
  # Copy first, hash the copy: the stage dir belongs to the login user and could change between check and use.
  cp "$stage/sudo.txt" "$stage/vmnet_arm64.tar.gz" "$tmp/"
  want "$tmp/sudo.txt" "$SUDOERS_SHA"
  want "$tmp/vmnet_arm64.tar.gz" "$TARBALL_SHA"
  mkdir "$tmp/x"
  tar xzf "$tmp/vmnet_arm64.tar.gz" -C "$tmp/x" --no-same-owner
  want "$tmp/x/bin/socket_vmnet" "$BIN_SHA"
  want "$tmp/x/bin/socket_vmnet_client" "$CLIENT_SHA"
  /usr/sbin/visudo -cf "$tmp/sudo.txt" > /dev/null || die "visudo refuses colima's sudoers text: nothing installed"

  install -d -o root -g wheel -m 0755 "$OPT" "$OPT/bin" "$OPT/run"
  install -o root -g wheel -m 0755 "$tmp/x/bin/socket_vmnet" "$OPT/bin/socket_vmnet"
  install -o root -g wheel -m 0755 "$tmp/x/bin/socket_vmnet_client" "$OPT/bin/socket_vmnet_client"
  # 0444, not 0440: colima reads the file as the login user to decide whether to install it again, and a read error means "not installed".
  install -o root -g wheel -m 0444 "$tmp/sudo.txt" "$SUDOERS"
  # visudo -c insists on exactly 0440 and would fail on the 0444 above; sudo itself only refuses a file others can write.
  if ! /usr/bin/sudo -n -l -U "${SUDO_USER:?run under sudo}" > /dev/null 2>&1; then
    rm -f "$SUDOERS"
    die "sudo cannot parse the configuration with $SUDOERS: removed it again"
  fi
  echo "  ✓ installed $OPT/bin/socket_vmnet, socket_vmnet_client, $OPT/run and $SUDOERS"
}

check() {
  local problems=0
  [ -f "$OPT/bin/socket_vmnet" ] && [ "$(sha "$OPT/bin/socket_vmnet")" = "$BIN_SHA" ] || { echo "  ✗ $OPT/bin/socket_vmnet missing or not the pinned build"; problems=1; }
  [ -f "$OPT/bin/socket_vmnet_client" ] && [ "$(sha "$OPT/bin/socket_vmnet_client")" = "$CLIENT_SHA" ] || { echo "  ✗ $OPT/bin/socket_vmnet_client missing or not the pinned build"; problems=1; }
  [ -d "$OPT/run" ] || { echo "  ✗ $OPT/run missing"; problems=1; }
  [ -r "$SUDOERS" ] && [ "$(sha "$SUDOERS")" = "$SUDOERS_SHA" ] || { echo "  ✗ $SUDOERS missing, unreadable by the login user, or not colima's text"; problems=1; }
  [ "$problems" -eq 0 ] && echo "vmnet-install: bridged networking prerequisites are in place"
  return "$problems"
}

case "${1:-}" in
  stage) stage ;;
  install) install_all "${2:-}" ;;
  check) check ;;
  *) die "usage: vmnet-install.sh stage | install <stage-dir> | check" ;;
esac
