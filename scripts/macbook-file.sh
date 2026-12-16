#!/usr/bin/env bash
# macbook-file — list, fetch and drop files on the MacBook from the mini, with no dialog, over the gate's file verbs
# (scripts/iumac-gate.sh). Any MacBook path. Paths travel on stdin, so spaces, umlauts and quotes need no escaping beyond
# your own shell's.
#
# Test seam: MACBOOK_FILE_SSH replaces the `ssh` binary.
set -euo pipefail

HOST="${MACBOOK_FILE_HOST:-iumac}"
work=""
trap '[[ -z "$work" ]] || rm -rf "$work"' EXIT

usage() {
  cat <<'EOF'
macbook-file — files between the mini and the MacBook, no dialog

  macbook-file ls [<path>] [--depth <1-5>] [--newer <minutes>]
        no path: the home folder. Lines: modified, bytes, path (a folder ends in /, a link in @).
        --newer lists only files changed in the last <minutes>.
  macbook-file get <path> [<local-dir>]
        copy one file or folder into <local-dir> (default: here). An existing name there is refused.
  macbook-file put <local-path>... [--into <folder>]
        copy into the MacBook's ~/Inbox/mini, or into <folder>: a bare name is below the inbox, ~/... or /... is that
        folder. Folders merge; an existing file refuses the whole put.

A MacBook path is written from its home (Documents/Offenbach, ~/Downloads/scan.pdf) or absolute (/Volumes/...).
Exit: 0 done, 2 usage, 69 MacBook unreachable, 99 its Herdr core is down, 126 refused (the reason is printed), 1 failed.
EOF
}

die() { printf 'macbook-file: %s\n' "$*" >&2; exit 1; }
unknown_verb() { printf 'macbook-file: unknown verb %s (ls|get|put; macbook-file help)\n' "${1//[$'\n\r']/ }" >&2; exit 2; }
bad_usage() { printf 'macbook-file: %s\n\n' "$*" >&2; usage >&2; exit 2; }

# A path as the MacBook reads it. An unquoted ~ was already expanded here, to this machine's home.
remote_path() {
  local p="$1"
  case "$p" in
    "$HOME") p='~' ;;
    "$HOME"/*) p="${p#"$HOME"/}" ;;
  esac
  case "$p" in *$'\n'*) die "a path cannot hold a newline" ;; esac
  printf '%s' "$p"
}

# gate <verb> <stdout file>, request on stdin. Exits with the gate's meaning when it did not succeed.
gate() {
  local verb="$1" out="$2" err="$work/err" rc=0
  "${MACBOOK_FILE_SSH:-ssh}" -o BatchMode=yes -o ConnectTimeout=8 "$HOST" "$verb" >"$out" 2>"$err" || rc=$?
  cat "$err" >&2
  [[ "$rc" -ne 0 ]] || return 0
  if [[ "$rc" -eq 255 ]]; then
    echo "macbook-file: the MacBook is unreachable (asleep or off the tailnet): try again later" >&2
    exit 69
  fi
  if [[ "$rc" -eq 126 ]] && ! grep -q '^reason: ' "$err"; then
    echo "macbook-file: the MacBook's checkout may be old: ssh $HOST dotfiles-sync" >&2
  fi
  exit "$rc"
}

cmd_ls() {
  local path="" depth=1 newer="" have_path=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --depth) [[ "${2:-}" =~ ^[1-5]$ ]] || bad_usage "--depth takes 1 to 5"; depth="$2"; shift 2 ;;
      --newer) [[ "${2:-}" =~ ^[0-9]{1,7}$ ]] || bad_usage "--newer takes minutes"; newer="$2"; shift 2 ;;
      --help | -h) usage; return 0 ;;
      -*) bad_usage "unknown flag $1" ;;
      *) [[ "$have_path" -eq 0 ]] || bad_usage "ls takes one path"; path="$(remote_path "$1")"; have_path=1; shift ;;
    esac
  done
  work="$(mktemp -d "${TMPDIR:-/tmp}/macbook-file.XXXXXX")"
  { printf '%s\ndepth=%s\n' "$path" "$depth"; [[ -z "$newer" ]] || printf 'newer=%s\n' "$newer"; } | gate file-ls "$work/out"
  cat "$work/out"
}

cmd_get() {
  case "${1:-}" in --help | -h) usage; return 0 ;; esac
  [[ $# -ge 1 && $# -le 2 ]] || bad_usage "get takes a MacBook path and, optionally, a local folder"
  local path dest="${2:-.}" entry name
  path="$(remote_path "$1")"
  mkdir -p "$dest"
  # Unpacked beside the destination first, so a broken transfer leaves nothing half-written under the final name.
  work="$(mktemp -d "$dest/.macbook-file.XXXXXX")"
  mkdir "$work/in"
  printf '%s\n' "$path" | gate file-get "$work/tar"
  # Python, not tar: macOS tar rewrites an umlaut name to its decomposed form. Files and folders below the target only.
  python3 -I -c '
import sys, tarfile
with tarfile.open(sys.argv[1]) as tar:
    members = tar.getmembers()
    for m in members:
        if m.name.startswith("/") or ".." in m.name.split("/") or not (m.isreg() or m.isdir()):
            sys.exit(1)
    tar.extractall(sys.argv[2], members=members)
' "$work/tar" "$work/in" || die "the transfer is not a complete archive"
  entry="$(find "$work/in" -mindepth 1 -maxdepth 1)"
  [[ -n "$entry" && "$(grep -c . <<<"$entry")" -eq 1 ]] || die "the MacBook sent no single file or folder"
  name="${entry##*/}"
  [[ ! -e "$dest/$name" && ! -L "$dest/$name" ]] || die "$dest/$name exists already: name another folder"
  mv -n "$entry" "$dest/$name"
  printf '%s\n' "${dest%/}/$name"
}

cmd_put() {
  local into="" src name
  local items=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --into) [[ -n "${2:-}" ]] || bad_usage "--into takes a folder: below the inbox, ~/... or /..."; into="$2"; shift 2 ;;
      --help | -h) usage; return 0 ;;
      -*) bad_usage "unknown flag $1 (a file starting with - is written ./-name)" ;;
      *) items+=("$1"); shift ;;
    esac
  done
  [[ ${#items[@]} -gt 0 ]] || bad_usage "put takes at least one file or folder"
  # An unquoted --into ~/x was expanded to this machine's home: keep it the MacBook's home, not a folder below the inbox.
  # shellcheck disable=SC2088 # the literal ~ is the MacBook's to expand
  case "$into" in
    "$HOME") into='~' ;;
    "$HOME"/*) into="~/${into#"$HOME"/}" ;;
  esac
  case "$into" in *$'\n'*) die "a folder name cannot hold a newline" ;; esac
  for src in "${items[@]}"; do
    [[ -e "$src" ]] || die "no such file or folder: $src"
    name="$(basename "$src")"
    case "$name" in . | .. | /) die "name the file or folder itself, not $src" ;; esac
  done
  work="$(mktemp -d "${TMPDIR:-/tmp}/macbook-file.XXXXXX")"
  # dereference: a symbolic or hard link is sent as the file it stands for (the MacBook accepts files and folders only,
  # and tar would send the second name of a hard-linked file as a link).
  python3 -I -c '
import os, sys, tarfile
with tarfile.open(sys.argv[1], "w", dereference=True) as tar:
    for src in sys.argv[2:]:
        tar.add(src, arcname=os.path.basename(os.path.abspath(src)),
                filter=lambda m: None if os.path.basename(m.name) == ".DS_Store" else m)
' "$work/tar" "${items[@]}" || die "could not pack the files"
  { printf '%s\n' "$into"; cat "$work/tar"; } | gate file-put "$work/out"
  cat "$work/out"
}

case "${1:-}" in
  ls) shift; cmd_ls "$@" ;;
  get) shift; cmd_get "$@" ;;
  put) shift; cmd_put "$@" ;;
  help | --help | -h | "") usage ;;
  *) unknown_verb "$1" ;;
esac
