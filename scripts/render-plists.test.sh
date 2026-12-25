#!/usr/bin/env bash
# Hermetic suite for render-plists.sh: launchctl and plutil are stubs, LAUNCHAGENTS and the state dir temp.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/agents" "$T/state" "$T/tpl" "$T/loaded"

cat >"$T/bin/launchctl" <<'STUB'
#!/bin/sh
echo "$*" >>"$T/calls"
case "$1" in
print) [ -f "$T/loaded/${2##*/}" ] ;;
print-disabled) cat "$T/disabled" 2>/dev/null || true ;;
load) n=${2##*/}; [ -f "$T/noload" ] || : >"$T/loaded/${n%.plist}" ;;
unload) n=${2##*/}; [ -f "$T/stuck" ] || rm -f "$T/loaded/${n%.plist}" ;;
bootout) [ -f "$T/stuck" ] || rm -f "$T/loaded/${2##*/}" ;;
esac
STUB
printf '#!/bin/sh\n! grep -q BROKEN "$2"\n' >"$T/bin/plutil"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/sleep"
chmod +x "$T/bin/"*
export T PATH="$T/bin:$PATH"
export LAUNCHAGENTS="$T/agents" JOBRUN_STATE_DIR="$T/state" PLIST_DIR="$T/tpl" DOTFILES_DIR=/dot

rc=0 n=0 out='' code=0
run() { : >"$T/calls"; out="$(bash "$here/render-plists.sh" "$@" 2>&1)"; code=$?; }
ok() { n=$((n + 1)); if ! eval "$2"; then echo "  ✗ $1 (exit $code): $out"; rc=1; fi; }
reset() { rm -f "$T/loaded/"* "$T/agents/"* "$T/state/"* "$T/disabled" "$T/noload" "$T/stuck"; echo 'x __DOTFILES_DIR__' >"$T/tpl/a.b.plist.template"; }
no_load='! grep -qE "^(load|unload|bootout) " "$T/calls"'

reset; run a.b
ok "installs and loads" '[ $code -eq 0 ] && [ "$(cat "$T/agents/a.b.plist")" = "x /dot" ] && [ -f "$T/loaded/a.b" ]'
run a.b
ok "up to date needs no load" "[ \$code -eq 0 ] && $no_load"
rm "$T/loaded/a.b"; run a.b
ok "an unloaded identical plist loads again" '[ $code -eq 0 ] && [ -f "$T/loaded/a.b" ]'

reset; echo keep >"$T/agents/a.b.plist"; rm "$T/tpl/a.b.plist.template"; run a.b
ok "a missing template leaves the plist" '[ $code -ne 0 ] && [ "$(cat "$T/agents/a.b.plist")" = keep ]'
reset; echo keep >"$T/agents/a.b.plist"; echo BROKEN >"$T/tpl/a.b.plist.template"; run a.b
ok "an invalid plist leaves the plist" '[ $code -ne 0 ] && [ "$(cat "$T/agents/a.b.plist")" = keep ]'
reset; LAUNCHAGENTS="$T/none" run a.b
ok "a failed move fails" '[ $code -ne 0 ]'
reset; : >"$T/noload"; run a.b
ok "a label missing after the load fails" '[ $code -ne 0 ]'
reset; echo keep >"$T/agents/a.b.plist"; : >"$T/loaded/a.b"; : >"$T/stuck"; run a.b
ok "a job that does not unload keeps its plist" '[ $code -ne 0 ] && [ "$(cat "$T/agents/a.b.plist")" = keep ]'

for v in disabled true; do
	reset; printf '\t"a.b" => %s\n' "$v" >"$T/disabled"; run a.b
	ok "$v in print-disabled is skipped by name" "[ \$code -eq 0 ] && $no_load && [[ \$out == *'a.b (disabled'* ]]"
done
run --off a.b; ok "--off: disabled" '[ $code -eq 0 ]'
reset; printf '\t"a.b" => enabled\n\t"aXb" => disabled\n' >"$T/disabled"; run a.b
ok "enabled and a look-alike label load" '[ $code -eq 0 ] && [ -f "$T/loaded/a.b" ]'

reset; echo 'x /dot' >"$T/agents/a.b.plist"; : >"$T/state/a.b.retired"; run a.b
ok "retired with its plist is left off" "[ \$code -eq 0 ] && $no_load && [[ \$out == *'a.b (retired'* ]]"
run --off a.b; ok "--off: retired" '[ $code -eq 0 ]'
echo old >"$T/agents/a.b.plist"; run a.b
ok "retired with a changed plist loads" '[ $code -eq 0 ] && [ -f "$T/loaded/a.b" ]'
run --off a.b; ok "--off: a loaded retired label is on" '[ $code -ne 0 ]'

[ $rc -eq 0 ] && echo "  ✓ render-plists: $n checks"
exit $rc
