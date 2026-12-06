#!/bin/bash
# Hermetic suite for sudoers.sh, the share wrapper and sudo_listed: the real visudo -cf on temp files, a stub sudo, temp dirs
# for the install targets. Nothing is installed and nothing runs as root.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "  ok  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1 ${2:-}"; fail=$((fail + 1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "(expected [$2], got [$3])"; fi; }
has() { case "$out" in *"$2"*) ok "$1" ;; *) bad "$1" "(no [$2] in: $out)" ;; esac; }
run() { rc=0; out=$("$@" 2>&1) || rc=$?; }
SUDOERS() { bash "$HERE/sudoers.sh" "$@"; }
LIST="$HERE/sudoers.d/factory-host"

echo "render"
SUDOERS render tester > "$TMP/rendered"; eq "renders" 0 "$?"
eq "no placeholder left" 0 "$(grep -c __USER__ "$TMP/rendered" | tr -d ' ')"
run /usr/sbin/visudo -cf "$TMP/rendered"; eq "visudo -cf accepts it" 0 "$rc"
run SUDOERS render 'a b'; eq "a bad user name is refused" 1 "$rc"
run SUDOERS render root; eq "root is refused" 1 "$rc"

echo "lint"
run SUDOERS lint; eq "the tracked list passes" 0 "$rc"
lint_of() { printf '%s\n' "# who and why" "$1" > "$TMP/bad"; run SUDOERS lint "$TMP/bad"; eq "refused: $2" 1 "$rc"; }
P='__USER__ ALL=(root) NOPASSWD:'
lint_of "$P /bin/launchctl bootout system /Library/LaunchDaemons/*.plist" "a * in an argument"
lint_of "$P /usr/local/libexec/* add" "a * in the path"
lint_of "$P /usr/local/libexec/factory-host/share ad?" "a ? in an argument"
lint_of "$P /usr/local/libexec/factory-host/share [a-z]" "a character class"
lint_of "$P /usr/bin/killall ^fs.+$" "a regular expression"
lint_of "$P /usr/bin/killall" "a command with no argument"
lint_of "$P /usr/bin/ fseventsd" "a directory"
lint_of "$P ALL" "ALL"
lint_of "$P /usr/bin/true x, /bin/sh" "two commands on one line"
lint_of "__USER__ ALL=(ALL) NOPASSWD: /usr/bin/true x" "another run-as"
lint_of "#includedir /tmp" "an include directive"
printf '%s\n' "$P /usr/bin/true x" > "$TMP/bad"; run SUDOERS lint "$TMP/bad"; eq "refused: a rule with no comment" 1 "$rc"
printf '%s\n' "# nothing" > "$TMP/bad"; run SUDOERS lint "$TMP/bad"; eq "refused: no rule at all" 1 "$rc"
{ cat "$LIST"; printf '\n# x\n%s /bin/rm /tmp/*\n' "$P"; } > "$TMP/wild"
run env FH_LIST="$TMP/wild" bash "$HERE/sudoers.sh" render tester; eq "a wildcard line stops the render" 1 "$rc"

echo "install into temp dirs"
mkdir -p "$TMP/root/sudoers.d"
echo old > "$TMP/root/sudoers.d/fseventsd-restart"
mkdir -p "$TMP/root/daemons"
DAEMON="$TMP/root/daemons/com.colima.docker-socket.plist"
echo old > "$DAEMON"
# stub sudo for the parse: records its arguments, fails (with sudo's own words) when $TMP/sudo-refuses exists.
cat > "$TMP/sudo-parse" <<STUB
#!/bin/bash
echo "\$*" >> "$TMP/sudo-args"
[ "\$1 \$2 \$3" = "-n -l -U" ] || exit 2
[ ! -e "$TMP/sudo-refuses" ] || { echo "sudo: parse error in /etc/sudoers.d/colima near line 1" >&2; exit 1; }
STUB
chmod +x "$TMP/sudo-parse"
INSTALL_ENV="FH_LIBEXEC=$TMP/root/libexec/factory-host FH_SUDOERS_DIR=$TMP/root/sudoers.d FH_DAEMON_DIR=$TMP/root/daemons SUDO_BIN=$TMP/sudo-parse"
export HOME="$TMP/home"
# colima's file: root's, 0444 on purpose, not ours to change. A parse through visudo -c would fail on it.
echo "# colima" > "$TMP/root/sudoers.d/colima"; chmod 0444 "$TMP/root/sudoers.d/colima"
# shellcheck disable=SC2086
run env $INSTALL_ENV bash "$HERE/sudoers.sh" root-install tester "$HOME"
eq "root-install succeeds beside a foreign 0444 file" 0 "$rc"
eq "the installed daemon is the tracked one, with ln -h" 1 "$(grep -c '<string>-sfh</string>' "$DAEMON" | tr -d ' ')"
eq "the sudoers file is 0440" 440 "$(stat -f %Lp "$TMP/root/sudoers.d/factory-host")"
eq "the foreign file is untouched: mode" 444 "$(stat -f %Lp "$TMP/root/sudoers.d/colima")"
eq "the foreign file is untouched: content" "# colima" "$(cat "$TMP/root/sudoers.d/colima")"
eq "sudo parsed the configuration for the login user" "-n -l -U tester" "$(cat "$TMP/sudo-args")"
[ ! -e "$TMP/root/sudoers.d/fseventsd-restart" ] && ok "the old rule file is gone" || bad "the old rule file is gone"
[ -x "$TMP/root/libexec/factory-host/share" ] && ok "the wrapper is executable" || bad "the wrapper is executable"
run bash "$HERE/sudoers.sh" root-install tester "$HOME"; eq "root-install without sudo or temp dirs is refused" 1 "$rc"
mkdir -p "$TMP/cfg/secrets"; printf op > "$TMP/cfg/secrets/backend"
run env XDG_CONFIG_HOME="$TMP/cfg" SUDO=false bash "$HERE/sudoers.sh" install; has "install refuses off the dev host" "nothing installed"

echo "a configuration sudo refuses"
refused_install() { rm -rf "$TMP/f"; mkdir -p "$TMP/f/sudoers.d" "$TMP/f/daemons"; : > "$TMP/sudo-refuses"
  # shellcheck disable=SC2086
  run env FH_LIBEXEC="$TMP/f/libexec/factory-host" FH_SUDOERS_DIR="$TMP/f/sudoers.d" FH_DAEMON_DIR="$TMP/f/daemons" SUDO_BIN="$TMP/sudo-parse" bash "$HERE/sudoers.sh" root-install tester "$HOME"; rm -f "$TMP/sudo-refuses"; }
refused_install
eq "a refusal with no previous list: exit 1" 1 "$rc"
has "…naming why" "sudo cannot parse the configuration with the new file: removed it again"
has "…and sudo's own words" "parse error in /etc/sudoers.d/colima"
[ ! -e "$TMP/f/sudoers.d/factory-host" ] && ok "…and our file is removed" || bad "…and our file is removed"
rm -rf "$TMP/f"; mkdir -p "$TMP/f/sudoers.d" "$TMP/f/daemons"; echo "# previous list" > "$TMP/f/sudoers.d/factory-host"; : > "$TMP/sudo-refuses"
# shellcheck disable=SC2086
run env FH_LIBEXEC="$TMP/f/libexec/factory-host" FH_SUDOERS_DIR="$TMP/f/sudoers.d" FH_DAEMON_DIR="$TMP/f/daemons" SUDO_BIN="$TMP/sudo-parse" bash "$HERE/sudoers.sh" root-install tester "$HOME"; rm -f "$TMP/sudo-refuses"
eq "a refusal with a previous list: exit 1" 1 "$rc"
has "…naming why" "the previous list is back"
eq "…and the previous list is back, not deleted" "# previous list" "$(cat "$TMP/f/sudoers.d/factory-host")"

echo "root-owned parents"
eval "$(sed -n '/^root_owned_dir() {/,/^}/p' "$HERE/sudoers.sh")"
die() { return 1; }
parent() { STUB_STAT="$1"; stat() { echo "$STUB_STAT"; }; root_owned_dir /x; echo $?; }
eq "root 0755 is accepted" 0 "$(parent 'root drwxr-xr-x')"
eq "root 0755 with attributes is accepted" 0 "$(parent 'root drwxr-xr-x@')"
eq "group-writable is refused" 1 "$(parent 'root drwxrwxr-x')"
eq "world-writable is refused" 1 "$(parent 'root drwxr-xrwx')"
eq "a user's directory is refused" 1 "$(parent 'jkrumm drwxr-xr-x')"

echo "check"
# stub sudo: -n -ll <cmd> answers NOPASSWD for the commands in $TMP/granted, a password entry for anything else;
# -n -ll alone prints the entries of $TMP/granted as the installed file.
cat > "$TMP/sudo" <<STUB
#!/bin/bash
[ "\$1 \$2" = "-n -ll" ] || exit 1
shift 2
if [ "\$#" -eq 0 ]; then
  printf 'Sudoers entry: /private/etc/sudoers\n    Commands:\n\tALL\n\nSudoers entry: /private/etc/sudoers.d/factory-host\n    Options: !authenticate\n    Commands:\n'
  while IFS= read -r c; do printf '\t%s\n' "\$c"; done < "$TMP/granted"
elif grep -qxF -- "\$*" "$TMP/granted"; then
  printf 'Sudoers entry: x\n    Options: !authenticate\n'
else
  printf 'Sudoers entry: /private/etc/sudoers\n    Commands:\n\tALL\n'
fi
STUB
chmod +x "$TMP/sudo"
sed -n 's/^__USER__ ALL=(root) NOPASSWD: //p' "$LIST" > "$TMP/all"
# shellcheck disable=SC2086
check_run() { run env $INSTALL_ENV SUDO_BIN="$TMP/sudo" bash "$HERE/sudoers.sh" check; }
cp "$TMP/all" "$TMP/granted"; check_run
eq "everything installed: exit 0" 0 "$rc"
eq "every line is named" "$(grep -c . "$TMP/all")" "$(printf '%s\n' "$out" | grep -c '✓ listed: ')"
head -n 1 "$TMP/all" > "$TMP/granted"; check_run
eq "lines missing: exit 1" 1 "$rc"
has "a password entry is not listed" "missing: /sbin/shutdown -r +0"
{ cat "$TMP/all"; echo "/bin/rm -rf /x"; } > "$TMP/granted"; check_run
has "an extra installed line is named" "no longer on the list: /bin/rm -rf /x"
eq "…and fails" 1 "$rc"
cp "$TMP/all" "$TMP/granted"; echo "# changed" >> "$TMP/root/libexec/factory-host/scripts/lib/volume-gate.sh"; check_run
has "a stale root-owned copy is named" "stale: $TMP/root/libexec/factory-host/scripts/lib/volume-gate.sh"
echo old > "$DAEMON"; check_run
has "an older daemon plist is named" "differs from its template: $DAEMON"

echo "the disk-image restart"
# The two grants, exact arguments and nothing wider.
eq "the killall lines are these three" "/usr/bin/killall fseventsd
/usr/bin/killall hdiejectd diskimages-helper
/usr/bin/killall storagekitd" "$(grep killall "$TMP/all")"
# stub sudo: lists what is in $TMP/granted, records a run (never executes it), fails the commands in $TMP/broken.
cat > "$TMP/sudo-run" <<STUB
#!/bin/bash
if [ "\$1 \$2" = "-n -ll" ]; then exec "$TMP/sudo" "\$@"; fi
[ "\$1" = "-n" ] || exit 1
shift
echo "\$*" >> "$TMP/ran"
! grep -qxF -- "\$*" "$TMP/broken"
STUB
printf '#!/bin/sh\ngrep -qxF -- "$2" "%s"\n' "$TMP/procs" > "$TMP/pgrep"
chmod +x "$TMP/sudo-run" "$TMP/pgrep"
restart_run() { : > "$TMP/ran"; run env SUDO_BIN="$TMP/sudo-run" PGREP_BIN="$TMP/pgrep" bash "$HERE/disk-images-restart.sh"; }
cp "$TMP/all" "$TMP/granted"; : > "$TMP/broken"; printf 'diskimages-helper\nstoragekitd\n' > "$TMP/procs"; restart_run
eq "both restart: exit 0" 0 "$rc"
eq "exactly the listed commands run" "$(grep -e hdiejectd -e storagekitd "$TMP/all")" "$(cat "$TMP/ran")"
echo storagekitd > "$TMP/procs"; restart_run
eq "a daemon that is not running is no failure" 0 "$rc"
eq "…and only the other one runs" "/usr/bin/killall storagekitd" "$(cat "$TMP/ran")"
printf 'hdiejectd\nstoragekitd\n' > "$TMP/procs"
echo "/usr/bin/killall hdiejectd diskimages-helper" > "$TMP/broken"; restart_run
eq "a failed restart: exit 1" 1 "$rc"
eq "…and the second still runs" 2 "$(grep -c . "$TMP/ran")"
: > "$TMP/broken"; echo "/usr/bin/killall fseventsd" > "$TMP/granted"; restart_run
eq "no rule installed: exit 1" 1 "$rc"
eq "…and nothing runs" "" "$(cat "$TMP/ran")"
has "…and it names the install" "make sudoers-install"

echo "the share wrapper"
mkdir -p "$TMP/w/scripts"
cp "$HERE/sudoers.d/factory-host-share" "$TMP/w/share"
cat > "$TMP/w/scripts/external-volume-share.sh" <<'STUB'
echo "arg=$1 path=$PATH home=$HOME gate=${EXT_SHARE_GATE:-none} user=${SUDO_USER:-}"
STUB
run env EXT_SHARE_GATE=/tmp/evil SUDO_USER=someone "$TMP/w/share" add
eq "add runs the copy with a clean environment" "arg=add path=/usr/bin:/bin:/usr/sbin:/sbin home=/var/root gate=none user=someone" "$out"
run "$TMP/w/share" status; eq "another verb is refused" 2 "$rc"
run "$TMP/w/share" add extra; eq "a second argument is refused" 2 "$rc"
run "$TMP/w/share"; eq "no argument is refused" 2 "$rc"
# The installed tree resolves its own gate and config: status needs no root and reads nothing from the checkout.
printf '#!/bin/sh\necho "{}"\n' > "$TMP/sharing"; chmod +x "$TMP/sharing"
printf '{"attached":false,"name":"EXT"}\n' > "$TMP/root/libexec/factory-host/config/external-volume.json"
run env -i PATH=/usr/bin:/bin EXT_SHARE_SHARING="$TMP/sharing" /bin/bash "$TMP/root/libexec/factory-host/scripts/external-volume-share.sh" status
has "the installed copy finds the installed gate and config" "volume gate: unattached"

echo
if [ "$fail" -ne 0 ]; then echo "$fail failed, $pass passed"; exit 1; fi
echo "all $pass passed"
