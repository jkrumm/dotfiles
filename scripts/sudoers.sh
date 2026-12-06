#!/usr/bin/env bash
# sudoers — the mini's list of root commands that need no password (scripts/sudoers.d/factory-host).
#
#   sudoers.sh lint [file]      refuse a list with a wildcard, a bare command, or a rule without its comment
#   sudoers.sh render [user]    lint, then print the list with __USER__ filled in
#   sudoers.sh check            read-only: every line is listed, the root-owned copies match, nothing extra; exit 1 else
#   sudoers.sh install          the dev host only, needs the password once (the owner's step): SUDO="sudo -S" reads it from stdin
#   sudoers.sh root-install <user> <home>   what `install` runs under sudo; never by hand
#
# bash 3.2 (macOS /bin/bash). Test seams, ignored by a real root run: FH_LIST FH_LIBEXEC FH_SUDOERS_DIR FH_DAEMON_DIR FH_FULL_CHECK VISUDO_BIN SUDO_BIN.
set -euo pipefail

# Under sudo the caller's PATH and the seams are not trusted: fixed values, whatever the environment says.
if [ "$EUID" -eq 0 ]; then
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  export PATH
  unset FH_LIST FH_LIBEXEC FH_SUDOERS_DIR FH_DAEMON_DIR FH_FULL_CHECK VISUDO_BIN SUDO_BIN
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"
# shellcheck source=lib/sudo-listed.sh
source "$HERE/lib/sudo-listed.sh"

LIST="${FH_LIST:-$HERE/sudoers.d/factory-host}"
LIBEXEC="${FH_LIBEXEC:-/usr/local/libexec/factory-host}"
SUDOERS_DIR="${FH_SUDOERS_DIR:-/etc/sudoers.d}"
VISUDO="${VISUDO_BIN:-/usr/sbin/visudo}"
# The list lets the login user reload this daemon, which runs as root: the plist on disk must be the tracked one.
SOCKET_DAEMON="${FH_DAEMON_DIR:-/Library/LaunchDaemons}/com.colima.docker-socket.plist"
SOCKET_TEMPLATE="$HERE/../colima/com.colima.docker-socket.plist.template"

# What the share wrapper needs, as root-owned copies: <source in the repo>:<path under LIBEXEC>:<mode>.
COPIES="scripts/sudoers.d/factory-host-share:share:0755
scripts/external-volume-share.sh:scripts/external-volume-share.sh:0755
scripts/lib/volume-gate.sh:scripts/lib/volume-gate.sh:0755
config/external-volume.json:config/external-volume.json:0644"

die() { echo "sudoers: $*" >&2; exit 1; }

# An allowlist of characters, not a list of bad ones: no * ? [ ] ^ , \ " and no bare command can pass.
RULE_RE='^__USER__ ALL=\(root\) NOPASSWD: (/[A-Za-z0-9._-]+)+( [A-Za-z0-9._/+=-]+)+$'

lint() {
  local file="$1" line n=0 rules=0 commented=0 bad=0
  [ -r "$file" ] || die "cannot read $file"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case "$line" in
      *\\*) echo "sudoers: line $n: a backslash" >&2; bad=1 ;;
      '') commented=0 ;;
      # Only "# text" is a comment here: sudoers reads #include as a directive and #501 as a user id.
      '#' | '# '*) commented=1 ;;
      *)
        if ! [[ "$line" =~ $RULE_RE ]]; then
          echo "sudoers: line $n is not one exact command (no wildcard, at least one argument): $line" >&2; bad=1
        elif [ "$commented" -ne 1 ]; then
          echo "sudoers: line $n has no comment directly above it: $line" >&2; bad=1
        fi
        rules=$((rules + 1)); commented=0 ;;
    esac
  done < "$file"
  [ "$rules" -gt 0 ] || { echo "sudoers: no rule in $file" >&2; bad=1; }
  [ "$bad" -eq 0 ]
}

render() {
  local user="$1"
  [[ "$user" =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "not a user name: $user"
  [ "$user" != root ] || die "the list is for the login user, not root"
  lint "$LIST" || die "$LIST does not pass the lint"
  sed "s/__USER__/$user/" "$LIST"
}

socket_daemon() {
  [[ "$1" =~ ^(/[A-Za-z0-9._-]+)+$ ]] || die "not a home directory: $1"
  sed "s|__HOME__|$1|g" "$SOCKET_TEMPLATE"
}

commands() { sed -n 's/^__USER__ ALL=(root) NOPASSWD: //p' "$LIST"; }

# The commands sudo lists from the file this list installs, one per line.
installed_commands() {
  "${SUDO_BIN:-/usr/bin/sudo}" -n -ll 2>/dev/null | awk '
    /^Sudoers entry:/ { ours = ($0 ~ /\/sudoers\.d\/factory-host$/); cmds = 0; next }
    /^ *Commands:/ { cmds = 1; next }
    /^$/ { cmds = 0; next }
    ours && cmds && /^\t/ { sub(/^\t/, ""); print }'
}

check() {
  local cmd copy src dst problems=0
  lint "$LIST" || die "$LIST does not pass the lint"
  while IFS= read -r cmd; do
    # shellcheck disable=SC2086  # the list's lines are plain words (the lint), split into command and arguments
    if sudo_listed $cmd; then echo "  ✓ listed: $cmd"; else echo "  ✗ missing: $cmd"; problems=1; fi
  done < <(commands)
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    grep -qxF -- "$cmd" < <(commands) || { echo "  ✗ installed but no longer on the list: $cmd"; problems=1; }
  done < <(installed_commands)
  for copy in $COPIES; do
    src="${copy%%:*}"; dst="${copy#*:}"; dst="${dst%:*}"
    cmp -s "$HERE/../$src" "$LIBEXEC/$dst" || { echo "  ✗ root-owned copy missing or stale: $LIBEXEC/$dst ($src)"; problems=1; }
  done
  if [ -f "$SOCKET_DAEMON" ] && ! socket_daemon "$HOME" | cmp -s - "$SOCKET_DAEMON"; then
    echo "  ✗ the installed daemon differs from its template: $SOCKET_DAEMON"; problems=1
  fi
  if [ -e "$SUDOERS_DIR/fseventsd-restart" ]; then
    echo "  ✗ the old rule file is still installed: $SUDOERS_DIR/fseventsd-restart"; problems=1
  fi
  if [ "$problems" -ne 0 ]; then
    echo "sudoers: not what scripts/sudoers.d/factory-host says. The owner installs it: make sudoers-install"
    return 1
  fi
  echo "sudoers: every command on the list runs without a password"
}

# Root only. Everything below LIBEXEC's parent and SUDOERS_DIR must be writable by root alone, or the grant is the user's to edit.
root_owned_dir() {
  local who
  who=$(stat -f '%Su %Sp' "$1") || die "cannot stat $1"
  case "$who" in
    # owner rwx, then r-x for group and others at most: the two "-" are the write bits (a trailing @ or + is fine)
    "root d"????-??-?*) ;;
    *) die "$1 is not root-owned and closed to group and others ($who): nothing installed" ;;
  esac
}

# visudo -c over the whole configuration. It also fails on a file of ours that is not ours to fix: /etc/sudoers.d/colima is
# mode 0444 (colima's own text, installed by colima/vmnet-install.sh), which visudo -c reports as "bad permissions". Those
# lines about OTHER files are named and let through; a syntax error, or any complaint about our own file, is a failure.
# Prints visudo's output when it fails, so the owner's dialog says why.
whole_config_ok() {
  local out line bad=0 other=0
  out=$("$VISUDO" -c 2>&1) && return 0
  while IFS= read -r line; do
    case "$line" in
      *": parsed OK") ;;
      *"$SUDOERS_DIR/factory-host: "*) bad=1 ;;
      *": bad permissions, should be mode "* | *": wrong owner (uid, gid) should be "*)
        echo "  ! left alone, not ours: $line"; other=1 ;;
      *) bad=1 ;;
    esac
  done <<< "$out"
  [ "$bad" -eq 0 ] && [ "$other" -eq 1 ] && return 0
  printf '%s\n' "$out" >&2
  return 1
}

root_install() {
  local user="$1" home="$2" tmp daemon prev copy src dst mode owner=() had=0
  if [ "$EUID" -eq 0 ]; then
    owner=(-o root -g wheel)
    root_owned_dir /usr/local
    [ ! -e /usr/local/libexec ] || root_owned_dir /usr/local/libexec
  elif [ -z "${FH_LIBEXEC:-}" ] || [ -z "${FH_SUDOERS_DIR:-}" ] || [ -z "${FH_DAEMON_DIR:-}" ]; then
    die "root-install runs under sudo (make sudoers-install)"
  fi
  tmp=$(mktemp)
  daemon=$(mktemp)
  prev=$(mktemp)
  # shellcheck disable=SC2064  # the paths are fixed now
  trap "rm -f '$tmp' '$daemon' '$prev'" EXIT
  render "$user" > "$tmp"
  "$VISUDO" -cf "$tmp" > /dev/null || die "visudo refuses the rendered list: nothing installed"

  # What the rules run first: a rule never points at a wrapper that is not there or at an older daemon plist.
  if [ -f "$SOCKET_DAEMON" ]; then
    socket_daemon "$home" > "$daemon"
    plutil -lint "$daemon" > /dev/null || die "the rendered docker-socket plist is malformed: nothing installed"
    install -m 0644 ${owner[@]+"${owner[@]}"} "$daemon" "$SOCKET_DAEMON"
  fi
  [ -d "${LIBEXEC%/*}" ] || install -d -m 0755 ${owner[@]+"${owner[@]}"} "${LIBEXEC%/*}"
  install -d -m 0755 ${owner[@]+"${owner[@]}"} "$LIBEXEC" "$LIBEXEC/scripts" "$LIBEXEC/scripts/lib" "$LIBEXEC/config"
  for copy in $COPIES; do
    src="${copy%%:*}"; dst="${copy#*:}"; mode="${dst##*:}"; dst="${dst%:*}"
    install -m "$mode" ${owner[@]+"${owner[@]}"} "$HERE/../$src" "$LIBEXEC/$dst"
  done
  # The grants in force until this run replaces them: a failed check puts them back, it never leaves the host with none.
  if [ -f "$SUDOERS_DIR/factory-host" ]; then cp -p "$SUDOERS_DIR/factory-host" "$prev"; had=1; fi
  install -m 0440 ${owner[@]+"${owner[@]}"} "$tmp" "$SUDOERS_DIR/factory-host"
  if { [ "$EUID" -eq 0 ] || [ -n "${FH_FULL_CHECK:-}" ]; } && ! whole_config_ok; then
    if [ "$had" -eq 1 ]; then
      install -m 0440 ${owner[@]+"${owner[@]}"} "$prev" "$SUDOERS_DIR/factory-host"
      die "visudo refuses the whole configuration with the new file: the previous list is back"
    fi
    rm -f "$SUDOERS_DIR/factory-host"
    die "visudo refuses the whole configuration with the new file: removed it again"
  fi
  # Its one rule is now a line of the list.
  rm -f "$SUDOERS_DIR/fseventsd-restart"
  echo "  ✓ installed $SUDOERS_DIR/factory-host and the root-owned copies in $LIBEXEC"
}

install_list() {
  local backend
  backend=$(tr -d '[:space:]' < "${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" 2>/dev/null || true)
  [ "$backend" = cache ] || die "this list is the dev host's (backend=${backend:-unset}): nothing installed"
  render "$(id -un)" > /dev/null
  # One root invocation, so SUDO="sudo -S" needs the password once.
  # shellcheck disable=SC2086  # SUDO is "sudo" or "sudo -S"
  ${SUDO:-sudo} /bin/bash -p "$SELF" root-install "$(id -un)" "$HOME" || die "the root step failed"
  check
}

case "${1:-}" in
  lint) lint "${2:-$LIST}" ;;
  render) render "${2:-$(id -un)}" ;;
  check) check ;;
  install) install_list ;;
  root-install) root_install "${2:?user}" "${3:?home}" ;;
  *) die "usage: sudoers.sh lint [file] | render [user] | check | install" ;;
esac
