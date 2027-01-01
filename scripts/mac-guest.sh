#!/bin/bash
# mac-guest: a throwaway macOS guest (Tart) for GUI checks of native apps, on the mini and the MacBook (docs/mac-guest.md).
# run: clone the golden image, boot it headless, copy files in, run a command in the guest's desktop session, copy the
# frames back, stop and delete the clone. The delete also runs on a failed command, a timeout or a signal; a clone whose
# owner died without cleaning up (kill -9, reboot) is removed by the next run.
# The golden image starts only in `image build` and `image update`.
# Everything goes through the guest agent (`tart exec`): no ssh, no password, no network path from the host.
# A guest takes 4 GB and four cores, so a run starts only with room for it: on the mini inside an ordinary factory test
# slot (not the Apple one: the guest has its own Xcode, keychain and screen), on the MacBook only when the call names it
# and the owner is away, on both one guest at a time and enough free memory.
set -u

golden="${MAC_GUEST_GOLDEN:-mac-golden}"
base="${MAC_GUEST_BASE:-ghcr.io/cirruslabs/macos-tahoe-base:latest}"
state="${MAC_GUEST_STATE:-${TMPDIR:-/tmp}/mac-guest}"
# One lock per user, outside $TMPDIR: that differs between a desktop, an ssh and a slot session.
lock="${MAC_GUEST_LOCK:-$HOME/.cache/mac-guest.lock}"
free_min_gib=6 # the guest's 4 GB plus room
away_s=600     # MacBook: this long without input, else the owner is there
wait_s="${MAC_GUEST_WAIT:-2700}" # mini: how long a second guest waits for the first
# The backend marker is how scripts/lib/claude-login.sh tells the two Macs apart; unreadable reads as the MacBook, the careful one.
machine=macbook
[ "$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" 2>/dev/null)" != cache ] || machine=mini

usage() {
  cat <<'EOF'
mac-guest — run a GUI check in a throwaway macOS guest

  mac-guest run [--macbook] [--copy <path>]... [--out <dir>] [--grant <bundle-id|/path>]... [--share <name:dir[:ro]>]...
                [--timeout <seconds>] <tag> [--] <command...>
        clone the golden image, boot it, copy each <path> into the guest's ~/work, run <command> there with
        GUEST_OUT set, copy what it left in $GUEST_OUT into <dir>, delete the clone. Default timeout: 1800.
        osascript can click and type through System Events; scripting another app directly raises a prompt.
        --grant gives an app in this clone Accessibility and Screen Recording (the guest's shell and osascript
        already have them). --share mounts a host folder at "/Volumes/My Shared Files/<name>".
        --macbook is required on the MacBook, which runs a guest only on mains power and after 10 minutes without
        input, and ends it when the owner comes back.
  mac-guest image build
        make the golden image on this Mac from the base image (about 25 GB to pull), then prune the pulled base.
  mac-guest image update
        boot the golden image, apply the settings again, shut it down.

Use it only for what needs a desktop of its own: focus, keys, drag and first-start prompts. Never from make check, CI
or a timer, and never for a timing.

A run needs a factory test slot (the mini), no other guest, 6 GiB of free memory and normal memory pressure. On the
mini it waits for another guest to end (MAC_GUEST_WAIT seconds, default 2700), on the MacBook it does not.
Exit: run exits with the command's status, 124 timeout, 125 the guest could not be made, filled or removed, or its
display could not be captured before the command, 2 usage,
75 not now (no slot, another guest, too little memory, the MacBook not free): nothing was left behind, try later.
EOF
}

say() { echo "mac-guest: $*" >&2; }
die() { say "$*"; exit 125; }
bad() { say "$*"; echo >&2; usage >&2; exit 2; }
later() { say "$*"; exit 75; }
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

# The kernel drops the lock with the process, also after kill -9. Background jobs and the boot probe close fd 9: a child
# that outlives the run would keep the lock.
# `one_guest <seconds>` waits that long for the other guest, polling so a signal ends the wait at once: a run on the mini
# waits, a run on the MacBook and the image verbs do not.
one_guest() {
  local end=$((SECONDS + $1)) rc said=0
  mkdir -p "$(dirname "$lock")" && exec 9>>"$lock" || die "cannot open the lock $lock"
  while :; do
    rc=0; lockf -s -t 0 9 || rc=$?
    [ $rc != 0 ] || return 0
    [ $rc = 75 ] || die "cannot take the lock $lock (lockf exit $rc)" # 75: someone else holds it
    [ $SECONDS -lt $end ] || later "another guest is running on this Mac: one at a time"
    [ $said = 1 ] || { say "another guest is running: waiting up to $((end - SECONDS))s for it"; said=1; }
    sleep 1 & wait $!
  done
}

# Free, speculative, purgeable and file-backed pages are what macOS can hand a guest without swapping.
room() {
  local stat level gib
  stat="$(vm_stat)" || later "cannot read vm_stat: the free memory is unknown"
  gib="$(awk -F: '
    /page size of/ { split($0, a, "page size of "); size = a[2] + 0 }
    $1 == "Pages free" || $1 == "Pages speculative" || $1 == "Pages purgeable" || $1 == "File-backed pages" { pages += $2; n++ }
    END { if (size && n == 4) printf "%.1f", pages * size / 1073741824 }' <<<"$stat")"
  [ -n "$gib" ] || later "cannot parse vm_stat: the free memory is unknown"
  level="$(sysctl -n kern.memorystatus_vm_pressure_level)" || later "cannot read the memory pressure"
  awk -v g="$gib" -v m="$free_min_gib" -v l="$level" 'BEGIN { exit !(g >= m && l == 1) }' ||
    later "no room for a guest: ${gib} GiB free of ${free_min_gib} needed, memory pressure level $level (1 is normal)"
}

# MacBook: prints why the owner's Mac is not free for a guest; empty when it is. An unreadable status is a reason.
owner_busy() {
  local status
  status="$(perl -e 'alarm shift; exec @ARGV' 60 "$(command -v runner-mode || echo "$HOME/.local/bin/runner-mode")" status --json)" &&
    jq -re --argjson away "$away_s" 'if (.power | type) != "string" or (.idleSeconds | type) != "number" then empty
      elif .power != "ac" then "on \(.power) power, not mains"
      elif .idleSeconds < $away then "input \(.idleSeconds) s ago, \($away) s needed"
      else "" end' <<<"$status" 2>/dev/null ||
    echo "runner-mode status --json is unreadable"
}

# capture <vm>: one try with its own limit, for a capture can block. The braces keep the shell's "Alarm clock" line about
# a try ended by that limit out of the caller's output.
capture() {
  { perl -e 'alarm shift; exec @ARGV' "${MAC_GUEST_PROBE_LIMIT:-30}" tart exec "$1" bash -c 'screencapture -x /tmp/ready.png && rm -f /tmp/ready.png' 9>&-; } >/dev/null 2>&1
}

# display_lost <when>: a desktop that could be captured at boot has stopped being so, now and then, for a reason not yet
# known (issue 13920). Say it, with what the guest knows, before the clone is gone.
display_lost() {
  say "the guest's display cannot be captured $1; what the guest says:"
  { perl -e 'alarm shift; exec @ARGV' "${MAC_GUEST_PROBE_LIMIT:-30}" tart exec "$vm" bash -c 'pmset -g assertions | head -12
    pmset -g log | grep "Display is" | tail -3
    log show --last 2m --style compact --predicate "process == \"screencapture\" OR process == \"replayd\"" | tail -15' 2>&1 9>&-; } >&2 2>/dev/null ||
    say "the guest's state could not be read in full"
}

# The copies and grants lie between the boot's capture and the command, so look again before handing over. Nothing has run
# yet, so waiting a while is safe here; after the command it is not, and the loss is only reported.
ready() {
  capture "$vm" && return
  say "the guest's display cannot be captured before the command: trying for ${MAC_GUEST_READY_LIMIT:-60}s"
  local end=$((SECONDS + ${MAC_GUEST_READY_LIMIT:-60}))
  until capture "$vm"; do
    [ $SECONDS -lt $end ] || { display_lost "before the command, which did not run"; return 1; }
    sleep 2 & wait $!
  done
  say "the guest's display can be captured again"
}

# boot <vm> [tart run flags...]: start it and wait until its desktop can be captured. The guest agent answers before
# that, and a command started too early fails its first screenshot.
boot() {
  local vm="$1" log="$state/$1.log" end; shift
  tart run "$vm" --no-graphics --no-audio --no-clipboard "$@" >"$log" 2>&1 9>&- &
  run_pid=$!
  end=$((SECONDS + ${MAC_GUEST_BOOT_LIMIT:-600}))
  until capture "$vm"; do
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

# copy_in <path>: into the guest's ~/work as one compressed stream. tart exec can drop a stream on a loaded host
# ("Transport became inactive"), so a failed copy is sent once more; extracting over a partial one replaces it.
copy_in() {
  local src="$1" err="$state/$name.copy" try why
  for try in 1 2; do
    if { COPYFILE_DISABLE=1 tar -C "$(dirname "$src")" -czf - "$(basename "$src")" |
      tart exec -i "$vm" bash -c 'tar -C "$HOME/work" -xzf -'; } 2>"$err"; then
      cat "$err" >&2
      return
    fi
    why="$(tail -n 3 "$err" | tr '\n' ' ')"
    [ $try = 2 ] || { say "copying $src failed, once more: $why"; sleep "${MAC_GUEST_RETRY_WAIT:-5}"; }
  done
  say "could not copy $src into the guest (2 tries): $why"
  return 1
}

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

# Apple Events are a grant per target app, kept in the user's TCC database. The guest agent is the responsible process of
# everything a run starts, and the base image grants System Events to osascript only: every keystroke would wait on a
# prompt. Other apps still prompt when scripted directly.
system_events() {
  gexec bash -c 'set -e
    agent="$(realpath /opt/homebrew/bin/tart-guest-agent)"
    sudo sqlite3 -cmd ".timeout 30000" "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
      "insert or replace into access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier_type,indirect_object_identifier,flags) values ('\''kTCCServiceAppleEvents'\'','\''$agent'\'',1,2,4,1,0,'\''com.apple.systemevents'\'',0)"' ||
    die "could not let the guest agent control System Events"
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
  one_guest 0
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
  if [ -e "$state/$name.owner" ]; then
    say "the guest was ended: $(cat "$state/$name.owner")"
    rm -f "$state/$name.owner"
    [ $rc = 125 ] || rc=75
  fi
  rm -f "$state/$name.log" "$state/$name.copy"
  exit $rc
}

run_guest() {
  local out="" limit=1800 tag p named=0 busy
  local -a argv=("$@")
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
      --macbook) named=1; shift ;;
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
  [ $named = 0 ] || [ $machine = macbook ] || bad "--macbook: this is not the MacBook"
  [ $named = 1 ] || [ $machine = mini ] || later "this is the owner's MacBook: run it on the mini, or name it with --macbook"
  # On the mini a run is a factory test step: run again inside an ordinary slot, --mac so it stays on this host. A caller
  # that already holds a slot, the Apple one included, asks for no second one. Another guest is waited for before the
  # slot is asked for, so a waiting run holds no place; the lock is taken inside (one_guest), which waits again if a third
  # run was faster. The slot's limits leave room for that wait, this run's timeout and the delete.
  if [ $machine = mini ] && [ -z "${MAC_GUEST_SLOT:-}${BASALT_APPLE_SLOT:-}${FACTORY_SLOT_ACTIVE:-}" ] &&
    command -v factory >/dev/null 2>&1; then
    (one_guest "$wait_s") || exit $? # a subshell: the lock is dropped again at once
    exec env -u FACTORY_SLOT_OPEN MAC_GUEST_SLOT=1 \
      FACTORY_SLOT_RUN_MS=$(((wait_s + limit + 900) * 1000)) FACTORY_SLOT_KILL_GRACE_MS=60000 \
      factory slot run --again --mac --name mac-guest -- /bin/bash "$0" run "${argv[@]}"
  fi
  [ -z "$out" ] || mkdir -p "$out" || die "cannot make $out"

  mkdir -p "$state"
  name="guestrun-$$-$tag"
  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP

  [ $machine = mini ] || wait_s=0
  one_guest "$wait_s"
  sweep
  if [ $machine = macbook ]; then
    busy="$(owner_busy)"
    [ -z "$busy" ] || later "the MacBook is not free: $busy"
  fi
  room
  has_vm "$golden" || die "no $golden here: mac-guest image build"
  ! running "$golden" || die "$golden is running (an image update?): try again when it is off"

  set -m # each background job gets its own process group, so it can be ended with all it started
  # It watches its owner too: after a kill -9 it must not signal a process id that something else may have by then.
  (
    end=$((SECONDS + limit)) look=$SECONDS
    while [ $SECONDS -lt $end ]; do
      kill -0 $$ || exit
      if [ $machine = macbook ] && [ $SECONDS -ge $look ]; then
        busy="$(owner_busy)"
        [ -z "$busy" ] || { echo "$busy" >"$state/$name.owner"; kill -TERM $$; exit; }
        look=$((SECONDS + ${MAC_GUEST_OWNER_POLL:-10}))
      fi
      sleep 1
    done
    touch "$state/$name.timeout"; kill -TERM $$
  ) >/dev/null 2>&1 9>&- &
  dog=$!
  # A MacBook that goes to sleep mid-run would hold the clone and the timeout.
  ! command -v caffeinate >/dev/null 2>&1 || { caffeinate -i -w $$ >/dev/null 2>&1 9>&- & }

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
    system_events
    for p in ${copies[@]+"${copies[@]}"}; do
      p="$(cd "$(dirname "$p")" && pwd)/$(basename "$p")"
      copy_in "$p" || exit 125
      case "$p" in *.app | *.app/) preanswer "work/$(basename "$p")" ;; esac
    done
    for p in ${grants[@]+"${grants[@]}"}; do grant "$p"; [[ "$p" != /* ]] || preanswer "$p"; done
    ready || exit 125
    rc=0
    gexec bash -c 'cd "$HOME/work" || exit 125; export GUEST_OUT="$HOME/work/out"; exec "$@"' mac-guest "$@" || rc=$?
    # Twice: a single try can hang by itself.
    capture "$vm" || capture "$vm" || display_lost "after the command, so its captures may have failed"
    # The frames come back also from a failed check: they show why.
    if [ -n "$out" ]; then
      gexec bash -c 'tar -C "$HOME/work/out" -cf - .' | tar -C "$out" -xf - || { say "could not copy the frames back"; [ $rc != 0 ] || rc=125; }
    fi
    exit $rc
  ) <&0 9>&- &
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
