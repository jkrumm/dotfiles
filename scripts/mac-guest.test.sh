#!/bin/bash
# mac-guest.test.sh: mac-guest.sh against a fake tart. A guest is a file in $T/vms (non-empty while it runs); `tart exec`
# runs the command on this machine with HOME in the temp tree, so copy in, run and copy back are real.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; export T
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/vms" "$T/guest" "$T/src/app.bundle"
touch "$T/vms/mac-golden"
cat >"$T/bin/tart" <<'EOF'
#!/bin/bash
case "$1" in
  list)
    if [ "$3" = oci ]; then cat "$T/oci" 2>/dev/null; else ls "$T/vms"; fi ;;
  get) [ -s "$T/vms/$2" ] && echo '{ "Running" : true }' || echo '{ "Running" : false }' ;;
  clone) echo "$3" >>"$T/clones"; [ ! -e "$T/noclone" ] || exit 1; touch "$T/vms/$3" ;;
  set) ;;
  run) echo "$$" >"$T/vms/$2"; while [ -s "$T/vms/$2" ]; do sleep 0.2; done ;;
  exec)
    shift; stdin=0; [ "$1" != -i ] || { stdin=1; shift; }
    vm="$1"; shift
    [ -s "$T/vms/$vm" ] || exit 1
    case "$*" in *"shutdown -h"*) : >"$T/vms/$vm"; exit 0 ;; esac
    [ $stdin = 1 ] || exec </dev/null
    drops="$(cat "$T/drops" 2>/dev/null || echo 0)"
    if [ $stdin = 1 ] && [ "$drops" -gt 0 ]; then
      echo $((drops - 1)) >"$T/drops"
      echo "Error: unavailable (14): Transport became inactive" >&2
      exit 1
    fi
    HOME="$T/guest" exec "$@" ;;
  stop) [ ! -e "$T/vms/$2" ] || : >"$T/vms/$2" ;;
  delete)
    [ ! -e "$T/nodelete" ] || exit 1
    if [ -e "$T/vms/$2" ]; then rm "$T/vms/$2"; exit 0; fi
    grep -qxF -- "$2" "$T/oci" || exit 1
    # like tart: deleting a tag takes its digest entry with it
    case "$2" in *:latest) repo="${2%:latest}"; grep -v "^$repo[:@]" "$T/oci" >"$T/oci.new" ;; *) grep -vxF -- "$2" "$T/oci" >"$T/oci.new" ;; esac
    mv "$T/oci.new" "$T/oci" ;;
esac
EOF
printf '#!/bin/bash\necho "$*" >>"$T/sudo"\n' >"$T/bin/sudo"
printf '#!/bin/bash\necho /cellar/tart-guest-agent\n' >"$T/bin/realpath"
printf '#!/bin/bash\n' >"$T/bin/launchctl"
printf '#!/bin/bash\necho "$*" >>"$T/defaults"\n' >"$T/bin/defaults"
printf '#!/bin/bash\n[ ! -e "$T/blindapp" ] || touch "$T/nodisplay"\n' >"$T/bin/killall" # the guest's last step before the command
printf '#!/bin/bash\n[ ! -e "$T/hangstate" ] || exec sleep 8\necho assertions\n' >"$T/bin/pmset"
printf '#!/bin/bash\necho replayd-line\n' >"$T/bin/log"
printf '#!/bin/bash\n[ ! -e "$T/hang" ] || exec sleep 60\n[ ! -e "$T/nodisplay" ]\n' >"$T/bin/screencapture"
printf '#!/bin/bash\necho "file://${@: -1}"\n' >"$T/bin/osascript"
printf '#!/bin/bash\n[ ! -e "$T/notar" ] || case "$*" in *"-cf - ."*) exit 1 ;; esac\nexec /usr/bin/tar "$@"\n' >"$T/bin/tar"
# The host's figures: free memory in GiB (4 KiB pages), the pressure level, the factory slot and the MacBook's status.
cat >"$T/bin/vm_stat" <<'EOF'
#!/bin/bash
echo "Mach Virtual Memory Statistics: (page size of 4096 bytes)"
quarter=$(($(cat "$T/free_gib" 2>/dev/null || echo 20) * 262144 / 4))
printf 'Pages free: %s.\nPages speculative: %s.\nPages purgeable: %s.\nFile-backed pages: %s.\n' $quarter $quarter $quarter $quarter
EOF
printf '#!/bin/bash\ncat "$T/pressure" 2>/dev/null || echo 1\n' >"$T/bin/sysctl"
cat >"$T/bin/factory" <<'EOF'
#!/bin/bash
echo "$*" >>"$T/slots"
[ ! -e "$T/slotfull" ] || { echo "factory: no slot in time" >&2; exit 75; }
while [ "$1" != -- ]; do shift; done; shift
exec "$@"
EOF
printf '#!/bin/bash\n[ -e "$T/status" ] || exit 1\ncat "$T/status"\n' >"$T/bin/runner-mode"
chmod +x "$T/bin/"*
mkdir -p "$T/config/secrets"
echo cache >"$T/config/secrets/backend" # the mini
export PATH="$T/bin:$PATH" MAC_GUEST_STATE="$T/state" MAC_GUEST_LOCK="$T/lock" XDG_CONFIG_HOME="$T/config"
unset BASALT_APPLE_SLOT FACTORY_SLOT_ACTIVE MAC_GUEST_SLOT MAC_GUEST_WAIT
cp "$here/mac-guest.sh" "$T/mac-guest"
g="$T/mac-guest"
fail() { echo "mac-guest.test: $1" >&2; [ ! -e "$T/err" ] || cat "$T/err" >&2; exit 1; }
only_golden() { [ "$(ls "$T/vms")" = mac-golden ]; }

echo payload >"$T/src/app.bundle/file"
rc=0; "$g" run --copy "$T/src/app.bundle" --out "$T/frames" ok -- sh -c 'cat app.bundle/file >"$GUEST_OUT/frame"; echo "$1"' sh 'two words' >"$T/out" 2>"$T/err" || rc=$?
[ $rc = 0 ] && only_golden || fail "a good run leaves the golden image alone ($rc)"
[ "$(cat "$T/frames/frame")" = payload ] || fail "the app goes in and the frame comes back"
[ "$(cat "$T/out")" = "two words" ] || fail "the command's arguments and output pass through"
grep -q clone_s= "$T/err" && grep -q boot_s= "$T/err" && grep -q delete_s= "$T/err" || fail "three times are reported"

rm -rf "$T/guest/work"
echo 1 >"$T/drops"; rc=0; MAC_GUEST_RETRY_WAIT=0 "$g" run --copy "$T/src/app.bundle" drop cat app.bundle/file >"$T/out" 2>"$T/err" || rc=$?
[ $rc = 0 ] && [ "$(cat "$T/out")" = payload ] && only_golden || fail "a copy that drops once is sent again ($rc)"
echo 2 >"$T/drops"; rc=0; MAC_GUEST_RETRY_WAIT=0 "$g" run --copy "$T/src/app.bundle" gone echo ran >"$T/out" 2>"$T/err" || rc=$?; rm "$T/drops"
[ $rc = 125 ] && [ ! -s "$T/out" ] && only_golden || fail "a copy that drops twice runs nothing ($rc)"
grep -q 'could not copy .*app.bundle into the guest (2 tries): .*Transport became inactive' "$T/err" || fail "the reason is said in one line"

rm -rf "$T/guest/work" "$T/frames"
rc=0; "$g" run --out "$T/frames" bad sh -c 'echo why >"$GUEST_OUT/frame"; exit 7' 2>"$T/err" || rc=$?
[ $rc = 7 ] && only_golden || fail "a failed command keeps its exit and leaves no clone ($rc)"
[ -e "$T/frames/frame" ] || fail "a failed command's frames still come back"

touch "$T/notar"; rc=0; "$g" run --out "$T/frames" lost true 2>"$T/err" || rc=$?; rm "$T/notar"
[ $rc = 125 ] && only_golden || fail "frames that did not come back are a failure ($rc)"

grep -q "'kTCCServiceAppleEvents','/cellar/tart-guest-agent',1,2,4,1,0,'com.apple.systemevents',0" "$T/sudo" ||
  fail "every run lets the guest agent control System Events"

: >"$T/sudo"; : >"$T/defaults"
"$g" run --grant com.example.app --grant /Applications/Driver grant true 2>"$T/err" || fail "a granted run works"
grep -q "kTCCServiceAccessibility','com.example.app',0," "$T/sudo" || fail "a bundle id is granted by id"
grep -q 'ScreenCaptureApprovals.plist file:///Applications/Driver -dict' "$T/defaults" || fail "a granted path's capture alert is pre-answered"
mkdir -p "$T/src/My.app"; : >"$T/defaults"
"$g" run --copy "$T/src/My.app" app true 2>"$T/err" || fail "a run with an app works"
grep -q "ScreenCaptureApprovals.plist file://$T/guest/work/My.app -dict" "$T/defaults" || fail "a copied app's capture alert is pre-answered by its full path"
grep -q "kTCCServiceScreenCapture','/Applications/Driver',1," "$T/sudo" || fail "a path is granted by path"
rc=0; "$g" run --grant "x'; drop table access; --" inj true 2>"$T/err" || rc=$?
[ $rc != 0 ] && only_golden || fail "a grant that is no bundle id is refused ($rc)"

rc=0; "$g" run --timeout 3 slow sleep 30 2>"$T/err" || rc=$?
[ $rc = 124 ] && only_golden || fail "a timeout exits 124 and leaves no clone ($rc)"

"$g" run term sleep 30 2>"$T/err" & p=$!; sleep 3; kill -TERM $p; rc=0; wait $p || rc=$?
[ $rc = 143 ] && only_golden || fail "a terminated run leaves no clone ($rc)"

"$g" run dead sleep 30 2>"$T/err" & p=$!; sleep 3; kill -9 $p; wait $p 2>/dev/null
only_golden && fail "kill -9 must leave the clone for the next run to find"
sleep 2
"$g" run next true 2>"$T/err"; grep -q 'removing leftover guestrun-' "$T/err" && only_golden || fail "the next run removes a leftover"

: >"$T/slots"
"$g" run one sleep 6 2>/dev/null & p=$!; sleep 3
rc=0; MAC_GUEST_WAIT=1 "$g" run late true 2>"$T/err" || rc=$?
[ $rc = 75 ] && ! grep -q 'clone_s=' "$T/err" || fail "a wait that runs out is for another time ($rc)"
rc=0; "$g" image update 2>"$T/err" || rc=$?
[ $rc = 75 ] && ! grep -q 'waiting' "$T/err" || fail "the image verbs do not wait for a guest ($rc)"
"$g" run two true 2>"$T/err" & q=$!; sleep 1
[ "$(wc -l <"$T/slots")" -eq 1 ] || fail "a run that waits for a guest holds no slot"
rc=0; wait $q || rc=$?
[ $rc = 0 ] && grep -q 'another guest is running: waiting' "$T/err" && grep -q 'clone_s=' "$T/err" || fail "a second guest waits and then runs ($rc)"
grep -q 'removing leftover' "$T/err" && fail "a live run's clone is not a leftover"
rc=0; wait $p || rc=$?; [ $rc = 0 ] && only_golden || fail "the first run is not disturbed ($rc)"

# the same wait inside a held slot, where no slot is asked for
"$g" run one sleep 5 2>/dev/null & p=$!; sleep 2
rc=0; BASALT_APPLE_SLOT=1 "$g" run held2 true 2>"$T/err" || rc=$?
[ $rc = 0 ] && grep -q 'another guest is running: waiting' "$T/err" || fail "a caller that holds a slot waits too ($rc)"
wait $p; only_golden || fail "both guests are gone"

touch "$T/nodisplay"; rc=0; MAC_GUEST_BOOT_LIMIT=3 "$g" run blind true 2>"$T/err" || rc=$?; rm "$T/nodisplay"
[ $rc = 125 ] && only_golden || fail "a guest without a capturable desktop runs nothing ($rc)"

touch "$T/hang"; rc=0; start=$SECONDS; MAC_GUEST_BOOT_LIMIT=3 MAC_GUEST_PROBE_LIMIT=1 "$g" run hung true 2>"$T/err" || rc=$?; rm "$T/hang"
[ $rc = 125 ] && [ $((SECONDS - start)) -lt 30 ] && only_golden || fail "a capture that blocks does not hold the boot ($rc)"
grep -q 'Alarm clock' "$T/err" && fail "a probe ended by its limit prints no shell job line"

touch "$T/blindapp"; rc=0; MAC_GUEST_READY_LIMIT=2 "$g" run --copy "$T/src/My.app" blind2 touch "$T/ran" 2>"$T/err" || rc=$?; rm "$T/blindapp" "$T/nodisplay"
[ $rc = 125 ] && [ ! -e "$T/ran" ] && grep -q 'before the command, which did not run' "$T/err" && grep -q replayd-line "$T/err" && only_golden ||
  fail "a display lost before the command is named and the command does not run ($rc)"

rc=0; "$g" run lostafter sh -c 'touch "$T/nodisplay"; exit 7' 2>"$T/err" || rc=$?; rm "$T/nodisplay"
[ $rc = 7 ] && grep -q 'cannot be captured after the command' "$T/err" && only_golden ||
  fail "a display lost during the command is named, the command's exit kept ($rc)"

touch "$T/hangstate"; rc=0; MAC_GUEST_PROBE_LIMIT=2 "$g" run stuck sh -c 'touch "$T/nodisplay"' 2>"$T/err" || rc=$?; rm "$T/hangstate" "$T/nodisplay"
[ $rc = 0 ] && grep -q 'could not be read in full' "$T/err" && ! grep -q 'Alarm clock' "$T/err" && only_golden ||
  fail "a guest that does not answer for its state is named, with no shell job line ($rc)"

touch "$T/noclone"; rc=0; "$g" run nc true 2>"$T/err" || rc=$?; rm "$T/noclone"
[ $rc = 125 ] && only_golden || fail "a failed clone exits 125 ($rc)"

touch "$T/nodelete"; rc=0; "$g" run nd true 2>"$T/err" || rc=$?; rm "$T/nodelete"
[ $rc = 125 ] || fail "a clone that stays is not reported as success ($rc)"
rm "$T/vms/"guestrun-*

echo busy >"$T/vms/mac-golden"; rc=0; "$g" run busy true 2>"$T/err" || rc=$?; : >"$T/vms/mac-golden"
[ $rc = 125 ] && only_golden || fail "no clone of a golden image that is running ($rc)"

printf 'ghcr.io/cirruslabs/macos-tahoe-base:latest\nghcr.io/cirruslabs/macos-tahoe-base@sha256:ab\nghcr.io/other/image:latest\n' >"$T/oci"
rm "$T/vms/mac-golden"
"$g" image build 2>"$T/err" || fail "image build works"
only_golden || fail "image build leaves the golden image"
[ ! -s "$T/vms/mac-golden" ] || fail "the golden image is off after a build"
[ "$(cat "$T/oci")" = ghcr.io/other/image:latest ] || fail "the pulled base is pruned, nothing else"
grep -q 'launchctl disable system/com.openssh.sshd' "$T/sudo" || fail "ssh is off in the golden image"
"$g" image update 2>"$T/err" || fail "image update works"
rc=0; "$g" image build 2>"$T/err" || rc=$?
[ $rc = 125 ] && only_golden || fail "build does not overwrite a golden image ($rc)"

# refused <what> <message pattern> [run flags...]: exit 75, the message, nothing cloned
refused() {
  local what="$1" why="$2" rc=0; shift 2
  : >"$T/clones"
  "$g" run "$@" no true 2>"$T/err" || rc=$?
  [ $rc = 75 ] && grep -q "$why" "$T/err" && [ ! -s "$T/clones" ] && only_golden || fail "$what ($rc)"
}
touch "$T/vms/mac-golden"

echo 5 >"$T/free_gib"; refused "5 GiB free is no room" '5.0 GiB free'; rm "$T/free_gib"
echo 2 >"$T/pressure"; refused "memory pressure is no room" 'pressure level 2'; rm "$T/pressure"
touch "$T/slotfull"; refused "no factory slot starts nothing" 'no slot in time'; rm "$T/slotfull"
: >"$T/slots"
"$g" run slot -- true 2>"$T/err" && BASALT_APPLE_SLOT=1 "$g" run held true 2>"$T/err" &&
  FACTORY_SLOT_ACTIVE=1 "$g" run held3 true 2>"$T/err" || fail "runs with and without a slot work"
[ "$(wc -l <"$T/slots")" -eq 1 ] && grep -q '^slot run --again --mac --name mac-guest -- ' "$T/slots" ||
  fail "the mini takes one ordinary slot, and a held slot asks for no second one"

echo op >"$T/config/secrets/backend" # the MacBook
free='{"power":"ac","idleSeconds":900,"vm":{"running":true}}'
echo "$free" >"$T/status"
refused "the MacBook only when named" 'name it with --macbook'
: >"$T/slots"; "$g" run --macbook mb true 2>"$T/err" || fail "a free MacBook runs, beside the steps VM"
only_golden && [ ! -s "$T/slots" ] || fail "the MacBook takes no slot and leaves no clone"
echo '{"power":"battery","idleSeconds":900}' >"$T/status"; refused "no guest on battery" 'battery power' --macbook
echo '{"power":"ac","idleSeconds":30}' >"$T/status"; refused "no guest beside the owner" 'input 30 s ago' --macbook
echo '{"power":"ac"}' >"$T/status"; refused "a status without the idle time counts as no" 'unreadable' --macbook
echo junk >"$T/status"; refused "a status that is no JSON counts as no" 'unreadable' --macbook
rm "$T/status"; refused "a status that fails counts as no" 'unreadable' --macbook
echo "$free" >"$T/status"
(sleep 3; echo '{"power":"ac","idleSeconds":1}' >"$T/status") &
rc=0; start=$SECONDS; MAC_GUEST_OWNER_POLL=1 "$g" run --macbook back sleep 30 2>"$T/err" || rc=$?; wait
[ $rc = 75 ] && [ $((SECONDS - start)) -lt 20 ] && grep -q 'input 1 s ago' "$T/err" && only_golden ||
  fail "the owner coming back ends the guest ($rc)"
echo cache >"$T/config/secrets/backend"

rc=0; "$g" nonsense >/dev/null 2>&1 || rc=$?; [ $rc = 2 ] || fail "an unknown verb exits 2 ($rc)"
echo "mac-guest.test: ok"
