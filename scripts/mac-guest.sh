#!/bin/bash
# mac-guest: a throwaway macOS guest (Tart) for GUI checks of native apps, on the mini and the MacBook (docs/mac-guest.md).
# run: clone the golden image, boot it headless, copy files in, run a command in the guest's desktop session, copy the
# frames back, stop and delete the clone. The delete also runs on a failed command, a timeout or a signal; a clone whose
# owner died without cleaning up (kill -9, reboot) is removed by the next run.
# The golden image starts only in `image build` and `image update`.
# Everything goes through the guest agent (`tart exec`): no ssh, no password, no network path from the host.
set -u

golden="${MAC_GUEST_GOLDEN:-mac-golden}"
base="${MAC_GUEST_BASE:-ghcr.io/cirruslabs/macos-tahoe-base:latest}"
state="${MAC_GUEST_STATE:-${TMPDIR:-/tmp}/mac-guest}"

usage() {
  cat <<'EOF'
mac-guest — run a GUI check in a throwaway macOS guest

  mac-guest run [--copy <path>]... [--out <dir>] [--grant <bundle-id|/path>]... [--share <name:dir[:ro]>]...
                [--timeout <seconds>] <tag> [--] <command...>
        clone the golden image, boot it, copy each <path> into the guest's ~/work, run <command> there with
        GUEST_OUT set, copy what it left in $GUEST_OUT into <dir>, delete the clone. Default timeout: 1800.
        --grant gives an app in this clone Accessibility and Screen Recording (the guest's shell and osascript
        already have them). --share mounts a host folder at "/Volumes/My Shared Files/<name>".
  mac-guest image build
        make the golden image on this Mac from the base image (about 25 GB to pull), then prune the pulled base.
  mac-guest image update
        boot the golden image, apply the settings again, shut it down.

Exit: run exits with the command's status, 124 timeout, 125 the guest could not be made, filled or removed, 2 usage.
EOF
}

say() { echo "mac-guest: $*" >&2; }
die() { say "$*"; exit 125; }
bad() { say "$*"; echo >&2; usage >&2; exit 2; }
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
since() { perl -e "printf '%.2f', $(now) - $1"; }

local_vms() { tart list --source local --quiet; }
has_vm() { local all; all="$(local_vms)" || die "cannot list guests"; grep -qx -- "$1" <<<"$all"; }
running() {
  local info; info="$(tart get "$1" --format json)" || die "cannot read the state of $1"
  grep -q '"Running" *: *true' <<<"$info"
}

# drop <name>: stop, delete, and prove it is gone
drop() {
  local out left
  tart stop "$1" >/dev/null 2>&1 # fails for a guest that is not running; the delete and the list decide
  out="$(tart delete "$1" 2>&1)"
  left="$(local_vms)" || { say "cannot list guests, $1 may be left"; return 1; }
  if grep -qx -- "$1" <<<"$left"; then say "$1 is still there: $out"; return 1; fi
}

# Clones are named guestrun-<owner pid>-<tag>: one whose owner is gone is a leftover.
sweep() {
  local all vm pid
  all="$(local_vms)" || die "cannot list guests"
  for vm in $all; do
    [[ "$vm" =~ ^guestrun-([0-9]+)- ]] || continue
    pid="${BASH_REMATCH[1]}"
    if grep -q 'mac-guest' <<<"$(ps -o command= -p "$pid")"; then continue; fi # its owner lives
    say "removing leftover $vm"
    drop "$vm" || exit 125
  done
}

# boot <vm> [tart run flags...]: start it and wait until its desktop can be captured. The guest agent answers before
# that, and a command started too early fails its first screenshot.
boot() {
  local vm="$1" log="$state/$1.log" end; shift
  tart run "$vm" --no-graphics --no-audio --no-clipboard "$@" >"$log" 2>&1 &
  run_pid=$!
  end=$((SECONDS + ${MAC_GUEST_BOOT_LIMIT:-600}))
  # Each try has its own limit: a capture that blocks would otherwise hold the boot past its deadline.
  until perl -e 'alarm shift; exec @ARGV' "${MAC_GUEST_PROBE_LIMIT:-30}" tart exec "$vm" bash -c 'screencapture -x /tmp/ready.png && rm -f /tmp/ready.png' >/dev/null 2>&1; do
    if ! kill -0 "$run_pid" 2>/dev/null; then
      if grep -qE 'SecKeyCreateRandomKey|Interaction is not allowed|HostKey' "$log"; then
        say "Virtualization needs an unlocked login keychain: run this from a desktop session, or: security unlock-keychain login.keychain"
      fi
      die "the guest did not start: $(tail -1 "$log")"
    fi
    [ $SECONDS -lt $end ] || die "the guest's desktop could not be captured"
    sleep 2 & wait $!
  done
}

gexec() { tart exec "$vm" "$@"; }

# The grant goes into the clone's TCC database (the base image has System Integrity Protection off), so it dies with it.
grant() {
  local client="$1" type=0 service
  [[ "$client" =~ ^[A-Za-z0-9._/\ -]+$ ]] || bad "--grant takes a bundle id or an absolute path: $client"
  [[ "$client" != /* ]] || type=1
  for service in kTCCServiceAccessibility kTCCServiceScreenCapture kTCCServicePostEvent; do
    gexec sudo sqlite3 -cmd ".timeout 30000" "/Library/Application Support/com.apple.TCC/TCC.db" \
      "insert or replace into access (service,client,client_type,auth_value,auth_reason,auth_version,flags) values ('$service','$client',$type,2,4,1,0)" \
      || die "could not grant $service to $client"
  done
}

# The first capture without the system picker raises a "bypass the private window picker" alert although Screen
# Recording is granted. replayd keys the answer by the app's file URL (a bundle id is not honoured).
preanswer() {
  gexec bash -c 'set -e
    case "$1" in /*) ;; *) set -- "$HOME/$1" ;; esac
    url="$(osascript -l JavaScript -e "ObjC.import(\"Foundation\"); function run(a) { return ObjC.unwrap(\$.NSURL.fileURLWithPath(a[0]).absoluteString) }" "$1")"
    plist="$HOME/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
    mkdir -p "$(dirname "$plist")"
    far="2100-01-01 00:00:00 +0000"
    defaults write "$plist" "$url" -dict kScreenCaptureApprovalLastAlerted -date "$far" \
      kScreenCaptureApprovalLastUsed -date "$far" kScreenCapturePrivacyHintDate -date "$far"
    killall replayd 2>/dev/null || true' preanswer "$1" || die "could not pre-answer the capture alert for $1"
}

# The host's own settings are never touched: all of this runs inside the golden image.
# Notification banners cover screenshots, and ssh and screen sharing would leave the base image's default password
# reachable; the guest agent is the only way in.
provision() {
  gexec bash -c '
    set -e
    uid=$(id -u)
    launchctl disable "gui/$uid/com.apple.notificationcenterui.agent"
    launchctl bootout "gui/$uid/com.apple.notificationcenterui.agent" 2>/dev/null || true
    sudo launchctl disable system/com.openssh.sshd
    sudo launchctl disable system/com.apple.screensharing
    defaults -currentHost write com.apple.screensaver idleTime -int 0
    # a window open at shutdown would come back over the app in every clone
    defaults write com.apple.loginwindow TALLogoutSavesState -bool false
    defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false
    pkill -x Terminal || true
    rm -rf "$HOME/Library/Saved Application State/com.apple.Terminal.savedState"
    sudo pmset -a sleep 0 displaysleep 0 >/dev/null
  ' || die "could not apply the settings in $vm"
}

shut_down() {
  gexec sudo shutdown -h now >/dev/null 2>&1
  local end=$((SECONDS + 180))
  while kill -0 "$run_pid" 2>/dev/null; do
    [ $SECONDS -lt $end ] || { tart stop "$vm" >/dev/null 2>&1; break; }
    sleep 2 & wait $!
  done
  wait "$run_pid" 2>/dev/null
  run_pid=""
}

# A build that did not finish leaves no half-made golden image; an update only stops it.
image_cleanup() {
  local rc=$?
  trap - EXIT
  [ -z "$run_pid" ] || tart stop "$golden" >/dev/null 2>&1
  [ "$made" = 0 ] || drop "$golden" || rc=125
  exit $rc
}

image() {
  local sub="${1:-}"
  case "$sub" in build | update) ;; -h | --help | help) usage; exit 0 ;; *) bad "image takes build or update" ;; esac
  [ $# = 1 ] || bad "image $sub takes no argument"
  mkdir -p "$state"
  vm="$golden"; run_pid="" made=0
  trap image_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
  if [ "$sub" = build ]; then
    has_vm "$golden" && die "$golden exists: use image update, or tart delete $golden first"
    made=1
    tart clone "$base" "$golden" || die "could not pull $base"
    tart set "$golden" --cpu 4 --memory 4096 --display 1920x1080 || die "could not size $golden"
  else
    has_vm "$golden" || die "no $golden here: mac-guest image build"
    running "$golden" && die "$golden is already running"
  fi
  boot "$golden"
  provision
  shut_down
  made=0
  # Only the golden image is kept: the clone shares nothing it needs with the pulled cache entry.
  # Deleting a tag takes its digest entry with it, so the list after the deletes is the proof, not their exit codes.
  local ref refs
  refs="$(tart list --source oci --quiet)" || die "cannot list the pulled images: $golden is ready, the base is not pruned"
  for ref in $refs; do
    [[ "$ref" != "${base%:*}"[:@]* ]] || tart delete "$ref" >/dev/null 2>&1
  done
  refs="$(tart list --source oci --quiet)" || die "cannot list the pulled images: $golden is ready, check the prune"
  for ref in $refs; do
    [[ "$ref" != "${base%:*}"[:@]* ]] || die "could not prune $ref"
  done
  say "$golden is ready"
}

child="" dog="" made=0 name=""
cleanup() {
  local rc=$?
  trap '' INT TERM HUP
  trap - EXIT
  [ -z "$dog" ] || { kill -- "-$dog" 2>/dev/null; wait "$dog" 2>/dev/null; }
  [ -z "$child" ] || { kill -- "-$child" 2>/dev/null; wait "$child" 2>/dev/null; }
  if [ "$made" = 1 ]; then
    local t; t=$(now)
    if drop "$name"; then say "delete_s=$(since "$t")"; else rc=125; fi
  fi
  [ ! -e "$state/$name.timeout" ] || { rm -f "$state/$name.timeout"; rc=124; say "timed out after ${limit}s"; }
  rm -f "$state/$name.log"
  exit $rc
}

run_guest() {
  local out="" limit=1800 tag p
  local -a copies=() grants=() shares=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --copy | --out | --grant | --share | --timeout)
        [ $# -ge 2 ] || bad "$1 takes a value"
        case "$1" in
          --copy) [ -e "$2" ] || bad "--copy: no such path: $2"; copies+=("$2") ;;
          --out) out="$2" ;;
          --grant) grants+=("$2") ;;
          --share) shares+=("--dir=$2") ;;
          --timeout) [[ "$2" =~ ^[0-9]+$ ]] || bad "--timeout takes seconds"; limit="$2" ;;
        esac
        shift 2 ;;
      -h | --help) usage; exit 0 ;;
      -*) bad "unknown flag $1" ;;
      *) break ;;
    esac
  done
  [ $# -ge 2 ] || bad "run takes a tag and a command"
  tag="$1"; shift
  [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || bad "a tag is letters, digits, . _ -"
  [ "$1" != -- ] || shift
  [ $# -ge 1 ] || bad "run takes a command"
  [ -z "$out" ] || mkdir -p "$out" || die "cannot make $out"

  mkdir -p "$state"
  name="guestrun-$$-$tag"
  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP

  sweep
  has_vm "$golden" || die "no $golden here: mac-guest image build"
  ! running "$golden" || die "$golden is running (an image update?): try again when it is off"

  set -m # each background job gets its own process group, so it can be ended with all it started
  # It watches its owner too: after a kill -9 it must not signal a process id that something else may have by then.
  ( end=$((SECONDS + limit)); while [ $SECONDS -lt $end ]; do kill -0 $$ || exit; sleep 1; done; touch "$state/$name.timeout"; kill -TERM $$ ) >/dev/null 2>&1 &
  dog=$!
  # A MacBook that goes to sleep mid-run would hold the clone and the timeout.
  ! command -v caffeinate >/dev/null 2>&1 || { caffeinate -i -w $$ >/dev/null 2>&1 & }

  local t; t=$(now)
  made=1
  tart clone "$golden" "$name" && tart set "$name" --random-mac || die "clone failed"
  say "clone_s=$(since "$t")"

  # The work runs in a background job: a signal then reaches the trap at once instead of after the foreground command.
  vm="$name"
  t=$(now)
  boot "$name" ${shares[@]+"${shares[@]}"}
  say "boot_s=$(since "$t")"

  (
    set -o pipefail
    # $HOME in the single quotes is the guest's
    gexec bash -c 'mkdir -p "$HOME/work/out"' || exit 125
    for p in ${copies[@]+"${copies[@]}"}; do
      p="$(cd "$(dirname "$p")" && pwd)/$(basename "$p")"
      COPYFILE_DISABLE=1 tar -C "$(dirname "$p")" -cf - "$(basename "$p")" | tart exec -i "$name" bash -c 'tar -C "$HOME/work" -xf -' \
        || { say "could not copy $p into the guest"; exit 125; }
      case "$p" in *.app | *.app/) preanswer "work/$(basename "$p")" ;; esac
    done
    for p in ${grants[@]+"${grants[@]}"}; do grant "$p"; [[ "$p" != /* ]] || preanswer "$p"; done
    rc=0
    gexec bash -c 'cd "$HOME/work" || exit 125; export GUEST_OUT="$HOME/work/out"; exec "$@"' mac-guest "$@" || rc=$?
    # The frames come back also from a failed check: they show why.
    if [ -n "$out" ]; then
      gexec bash -c 'tar -C "$HOME/work/out" -cf - .' | tar -C "$out" -xf - || { say "could not copy the frames back"; [ $rc != 0 ] || rc=125; }
    fi
    exit $rc
  ) <&0 &
  child=$!
  wait $child
  local rc=$?
  child=""
  exit $rc
}

case "${1:-}" in
  run) shift; run_guest "$@" ;;
  image) shift; image "$@" ;;
  -h | --help | help) usage ;;
  "") usage >&2; exit 2 ;;
  *) echo "mac-guest: unknown verb ${1//[$'\n\r']/ } (run|image; mac-guest help)" >&2; exit 2 ;;
esac
