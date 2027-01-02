#!/usr/bin/env bash
# Bound the things that regrow on disk. Daily, via com.jkrumm.disk-sweep
# (see scripts/com.jkrumm.disk-sweep.plist.template). Usage: disk-sweep.sh [step...]
# — no arguments runs every step, in order; the test suite names only the hermetic ones.
#
# WHY THIS EXISTS. The mini ran short of disk (2026-10-20) and every large consumer turned out
# to be an unbounded cache or leak that nothing swept: Docker build cache and dangling images,
# the Colima data disk (a sparse file that never shrinks on its own),
# $TMPDIR (300k+ entries — test suites leaked tmp dirs) and the
# package-manager caches. Each step is one bounded rule; none touches anything that holds state.
#
# THE DOCKER STEP NEVER TOUCHES DATA. Build cache is capped (LRU, with --all: without it only
# dangling records are eligible and the cap is not honoured — 24 GB survived a 15 GB cap), dangling
# images go, and so do tagged images no container uses that were built over 48 h ago (the VPS cron's
# rule, owner-ruled 2026-11-21 after 20 GB sat there; an image a container references, running or
# stopped, is never eligible). Stopped containers: only auto-named ones (adjective_surname, what a bare `docker run` leaves) idle
# for CONTAINER_MAX_AGE_DAYS, removed by id and without -v: they pin their images, so a playwright run held 7 GB for weeks
# (2026-12-21). A container with a restart policy or an anonymous volume stays (its volume would turn dangling and the volume
# step would delete it); compose containers stay. Volumes: only anonymous ones (a 64-hex name), removed by name; a named
# volume holds data (a database) and is only listed with its size. Never `volume prune` or `container prune`.
#
# WHY colima-trim FOLLOWS docker. Pruned space stays inside the VM's data disk until fstrim
# tells the host the blocks are free (measured 2026-10-20: 83 GiB trimmed, +37 GiB host free).
#
# CONTRACT. Every step prints one line, `<step>: <what was removed>, free space +<N> MB`, measured
# with df on the volume it frees. A step whose tool is missing or unreachable prints one
# "skipped: <reason>" line and counts as success (this runs on both machines). One step failing
# never stops the others, but the script exits non-zero at the end so jobs-grade grades the
# run. A step also reports FAILED when it removes less than it set out to, or when it cannot tell
# what is safe to remove (tmpdir with no lsof answer removes nothing). Every external tool runs
# under with_timeout. Overrides (also what the test suite uses): DISK_SWEEP_TMPDIR,
# DISK_SWEEP_LSOF, DISK_SWEEP_PGREP, DISK_SWEEP_DERIVED_DATA, DISK_SWEEP_BUILDCACHE_MAX, DISK_SWEEP_NPM_MAX_GB, DISK_SWEEP_GO_MAX_MB, DISK_SWEEP_GOMODCACHE,
# DISK_SWEEP_BUN_GRACE_MIN, DISK_SWEEP_FALLOW_TIMEOUT, DISK_SWEEP_UV_LOCK_TIMEOUT, DISK_SWEEP_BUN_CACHE, DISK_SWEEP_FACTORY, DISK_SWEEP_SCCACHE_MAX_GB, DISK_SWEEP_SCCACHE_DIR, DISK_SWEEP_SHARED_TMP, DISK_SWEEP_IMAGE_MAX_AGE, DISK_SWEEP_SEED_BIN, DISK_SWEEP_CLAUDE_DIR, DISK_SWEEP_CONTAINER. `make disk-sweep-run` runs every step once, docker included.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

BUILDCACHE_MAX="${DISK_SWEEP_BUILDCACHE_MAX:-5GB}"
STOPPED_VM_MAX_GB="${DISK_SWEEP_STOPPED_VM_MAX_GB:-15}"
IMAGE_MAX_AGE="${DISK_SWEEP_IMAGE_MAX_AGE:-48h}"
CONTAINER_MAX_AGE_DAYS="${DISK_SWEEP_CONTAINER_MAX_AGE_DAYS:-7}"
# _cacache only: the ~/.npm row (3 GiB) also holds a week of _npx installs, ~1 GiB.
NPM_MAX_GB="${DISK_SWEEP_NPM_MAX_GB:-2}"
GO_MAX_MB="${DISK_SWEEP_GO_MAX_MB:-512}"
# The sccache cap in GiB, above the server's own (SCCACHE_CACHE_SIZE 15G, com.jkrumm.sccache.plist.template): a full cache
# measures a little over the server's cap (5,319,792 KiB at 5G, 2026-12-25), and a cap under that threw the whole cache away, so every Rust build started cold.
SCCACHE_MAX_GB="${DISK_SWEEP_SCCACHE_MAX_GB:-17}"
NODE_CACHE_MAX_KB="${DISK_SWEEP_NODE_CACHE_MAX_KB:-6291456}" # 6 GiB
LSOF="${DISK_SWEEP_LSOF:-/usr/sbin/lsof}"
PGREP="${DISK_SWEEP_PGREP:-pgrep}"
TOOL_TIMEOUT=600
# fallow's prune sizes every cache entry by walking it: a normal night took 2.5 min, a loaded one (2026-12-30) ran past 10.
FALLOW_TIMEOUT="${DISK_SWEEP_FALLOW_TIMEOUT:-1200}"
UV_LOCK_WAIT="${DISK_SWEEP_UV_LOCK_TIMEOUT:-20}"

# Cheap independent steps first, so a wedged Docker daemon cannot starve them of the job timeout.
STEPS=(tmpdir git-lock bun-tmp ktrace node-cache fallow-cache bun-transpiler-cache claude-spills pkg-caches node-versions rust-toolchains lima-cache sim-runtimes simulators derived-data worktrees idle-worktrees incremental seeds scratch apple-container docker colima-trim)

# Free KB on the volume holding $1; 0 when df cannot say, so the arithmetic below never breaks.
free_kb() {
  local kb
  kb=$(df -k "$1" 2>/dev/null | awk 'NR==2 {print $4}') || kb=""
  echo "${kb:-0}"
}

# "free space +N MB" for a before/after pair of free_kb readings.
delta() { echo "free space +$(( ($2 - $1) / 1024 )) MB"; }

skip() { echo "$1: skipped: $2"; }

# Bound a command that can hang (an unreachable daemon). Plain run when no timeout binary exists.
with_timeout() {
  local secs=$1; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"
  else "$@"; fi
}

# The last "Total..." line docker prints, reduced to its figure: "Total reclaimed space: 1.2GB" -> 1.2GB.
docker_total() { awk '/^Total/ {sub(/^[^:]*:[[:space:]]*/, ""); last=$0} END {print last}' <<<"$1"; }

# A list written while the disk was full can end in an entry cut short, with no NUL after it. rm must never get that
# fragment (a cut path can name another entry), so it is dropped here, before the list is counted or handed to rm.
drop_unterminated() {
  [ -s "$1" ] || return 0
  [ "$(tail -c 1 "$1" | od -An -c | tr -d ' ')" = '\0' ] && return 0
  perl -e 'my $f = shift; open(my $h, "+<", $f) or die "$f: $!"; local $/; my $s = <$h>; my $i = rindex($s, "\0"); $s = $i < 0 ? "" : substr($s, 0, $i + 1); seek($h, 0, 0); truncate($h, 0); print $h $s; close($h) or die "$f: $!"' "$1"
}

# Over a NUL-separated path list ($1): how many entries it holds, and how many no longer exist.
count_listed() { tr -cd '\0' < "$1" | wc -c | tr -d ' '; }
count_gone() {
  local p n=0
  while IFS= read -r -d '' p; do
    [ -e "$p" ] || [ -L "$p" ] || n=$((n + 1))
  done < "$1"
  echo "$n"
}

# Over a NUL-separated path list ($1): how many entries are still on disk and still older than the cut (3 days unless $2 says). An entry
# node rewrote after the listing is fresh, so it was regenerated, not left behind by a failed removal. $2: the cut in minutes.
count_stale_left() {
  local p m n=0 cutoff
  cutoff=$(( $(date +%s) - ${2:-4320} * 60 ))
  while IFS= read -r -d '' p; do
    [ -e "$p" ] || continue
    # An entry that vanishes between the test and the stat is gone, not stale; a stat that fails on a present entry is counted.
    m=$(stat -f %m -- "$p" 2>/dev/null) || { [ -e "$p" ] && n=$((n + 1)); continue; }
    if [ "$m" -le "$cutoff" ]; then n=$((n + 1)); fi
  done < "$1"
  echo "$n"
}

# Over a NUL-separated path list ($1): how many entries are still on disk without having been written again since the marker file $2,
# made before the removal. A directory's mtime is no proof: rm moves it by unlinking a child. Written again means born since
# the marker, or holding a file written since; an entry that cannot be read counts as left.
count_stuck() {
  local p n=0
  while IFS= read -r -d '' p; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    [ -z "$(find "$p" -maxdepth 0 -newerBm "$2" -print 2>/dev/null)" ] || continue
    [ -z "$(find "$p" ! -type d -newer "$2" -print -quit 2>/dev/null)" ] || continue
    n=$((n + 1))
  done < "$1"
  echo "$n"
}

# Stopped containers nobody named: the auto-generated adjective_surname of a bare `docker run`, exited (or never started) for
# CONTAINER_MAX_AGE_DAYS. Removed by id, without -v. The name test cannot tell a `--name a_b` container from a generated one, so
# two more gates keep a deliberate one: a restart policy, or any anonymous (64-hex) volume, leaves the container alone. A compose
# container has a dash in its name. What is lost is a writable layer only. Sets CTR_SUMMARY; non-zero when a removal failed.
docker_containers() {
  local rows id name times finished created restart mounts stamp cutoff m anon removed=0 failed=0
  CTR_SUMMARY=""
  rows=$(with_timeout 60 docker ps -a --filter status=exited --filter status=created --format '{{.ID}} {{.Names}}' 2>&1) \
    || { CTR_SUMMARY="container list FAILED: $(tail -n 1 <<<"$rows")"; return 1; }
  cutoff=$(date -u -v-"${CONTAINER_MAX_AGE_DAYS}"d +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -d "${CONTAINER_MAX_AGE_DAYS} days ago" +%Y-%m-%dT%H:%M:%S)
  while read -r id name; do
    [[ $name =~ ^[a-z]+_[a-z]+$ ]] || continue
    times=$(with_timeout 30 docker inspect -f '{{.State.FinishedAt}} {{.Created}} {{or .HostConfig.RestartPolicy.Name "no"}} {{range .Mounts}}{{.Name}} {{end}}' "$id" 2>/dev/null) || continue
    read -r finished created restart mounts <<<"$times"
    [ "$restart" = "no" ] || continue
    anon=0
    for m in $mounts; do [[ $m =~ ^[0-9a-f]{64}$ ]] && anon=1; done
    [ "$anon" -eq 0 ] || continue
    # A container that never ran has FinishedAt 0001-01-01: its creation time is its age.
    stamp=$finished; [[ $stamp == 0001-* ]] && stamp=$created
    [ -n "$stamp" ] && [[ "${stamp%%.*}" < "$cutoff" ]] || continue
    if with_timeout 60 docker rm "$id" >/dev/null 2>&1; then removed=$((removed + 1)); else failed=$((failed + 1)); fi
  done <<<"$rows"
  CTR_SUMMARY="$removed stopped auto-named container(s) idle over ${CONTAINER_MAX_AGE_DAYS} days removed"
  if [ "$failed" -gt 0 ]; then CTR_SUMMARY="$CTR_SUMMARY, $failed could not be removed"; return 1; fi
  return 0
}

# Unused volumes. Only ANONYMOUS ones (a 64-hex name, what `docker run -v /path` leaves behind) are removed, one by one and by
# name: `volume prune --all` and a name-blind `volume prune` are never run, because a named volume holds data (a database).
# Unused named volumes are only listed, with their size, so the owner can see what a down stack left. "Unused" is docker's own
# dangling filter: no container, running or stopped, references the volume. Sets VOL_SUMMARY; non-zero when a removal failed.
docker_volumes() {
  local names sizes name size removed=0 failed=0 kept=0
  VOL_SUMMARY=""
  names=$(with_timeout 60 docker volume ls -q -f dangling=true 2>&1) \
    || { VOL_SUMMARY="volume list FAILED: $(tail -n 1 <<<"$names")"; return 1; }
  # df -v takes ~10 s on the mini: read it whole first, so jq's own timeout does not run while it waits for docker.
  sizes=$(with_timeout 120 docker system df -v --format json 2>/dev/null) || sizes=""
  sizes=$(with_timeout 10 jq -r '.Volumes[]? | "\(.Name) \(.Size)"' <<<"$sizes" 2>/dev/null) || sizes=""
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [[ $name =~ ^[0-9a-f]{64}$ ]]; then
      if with_timeout 60 docker volume rm "$name" >/dev/null 2>&1; then removed=$((removed + 1)); else failed=$((failed + 1)); fi
      continue
    fi
    size=$(awk -v n="$name" '$1 == n {print $2}' <<<"$sizes")
    echo "docker: unused named volume kept: $name (${size:-size unknown})"
    kept=$((kept + 1))
  done <<<"$names"
  VOL_SUMMARY="$removed unused anonymous volume(s) removed, $kept unused named volume(s) kept (listed above)"
  if [ "$failed" -gt 0 ]; then VOL_SUMMARY="$VOL_SUMMARY, $failed anonymous volume(s) could not be removed"; return 1; fi
  return 0
}

# A stopped VM keeps its disk, and no step can prune inside it: one line names it when ~/.colima holds more than STOPPED_VM_MAX_GB.
stopped_vm_line() {
  local kb
  if ! kb=$(dir_kb "$HOME/.colima"); then
    skip docker "daemon not reachable; ~/.colima cannot be measured"
    return 0
  fi
  if [ "$kb" -le $((STOPPED_VM_MAX_GB * 1024 * 1024)) ]; then
    skip docker "daemon not reachable"
    return 0
  fi
  echo "docker: skipped: docker info did not answer; ~/.colima holds $(awk -v k="$kb" 'BEGIN { printf "%.1f", k / 1048576 }') GiB (over $STOPPED_VM_MAX_GB GiB). A stopped VM is pruned with make colima-start from the main checkout, then make colima-stop (colima/AGENTS.md)"
}

step_docker() {
  command -v docker >/dev/null 2>&1 || { skip docker "docker not installed"; return 0; }
  # the mini's VM is stopped unless started by hand: the call is then refused at once and the step skips
  with_timeout 60 docker info >/dev/null 2>&1 || { stopped_vm_line; return 0; }
  local before after cache dangling images
  before=$(free_kb "$HOME")
  cache=$(with_timeout "$TOOL_TIMEOUT" docker builder prune -f --all --max-used-space "$BUILDCACHE_MAX" 2>&1) \
    || { echo "docker: builder prune failed: $(tail -n 1 <<<"$cache")"; return 1; }
  dangling=$(with_timeout "$TOOL_TIMEOUT" docker image prune -f 2>&1) \
    || { echo "docker: image prune failed: $(tail -n 1 <<<"$dangling")"; return 1; }
  # Stopped one-off containers go first: they are what keeps their images "in use" below.
  local crc=0
  docker_containers || crc=$?
  # Tagged images no container uses and that were built more than IMAGE_MAX_AGE ago (the VPS cron's rule). An image any container
  # references, running or stopped, is never eligible; neither is a tagged image younger than the age.
  images=$(with_timeout "$TOOL_TIMEOUT" docker image prune -a -f --filter "until=$IMAGE_MAX_AGE" 2>&1) \
    || { echo "docker: unused image prune failed: $(tail -n 1 <<<"$images")"; return 1; }
  local vrc=0
  docker_volumes || vrc=$?
  [ "$vrc" -eq 0 ] && vrc=$crc
  after=$(free_kb "$HOME")
  # The VM keeps the blocks until colima-trim, so the host figure is expected to read ~0 here.
  echo "docker: build cache capped at $BUILDCACHE_MAX (reclaimed $(docker_total "$cache")), dangling images removed (reclaimed $(docker_total "$dangling")), $CTR_SUMMARY, unused images older than $IMAGE_MAX_AGE removed (reclaimed $(docker_total "$images")), $VOL_SUMMARY, $(delta "$before" "$after")"
  return "$vrc"
}

# Apple's `container` (the VPN's VM and the nightly data build). A rebuilt tag leaves the image it replaced behind, and nothing else
# removes it (2026-12-31: one manual prune freed 15 GB). `image prune` without --all takes what no tag names and the blobs nothing
# references, so tagged images stay; volumes are data and are never touched. A stopped builder goes with its build cache, and the next
# build creates it again; a running one is a build in flight. A service that is not running is said as such: nothing was looked at.
step_apple-container() {
  local ctl=${DISK_SWEEP_CONTAINER:-container}
  command -v "$ctl" >/dev/null 2>&1 || { skip apple-container "container not installed"; return 0; }
  local out src=0
  out=$(with_timeout 60 "$ctl" system status 2>&1) || src=$?
  if [ "$src" -ne 0 ]; then
    if grep -q 'apiserver is not running' <<<"$out"; then
      skip apple-container "could not look, the container service is not running"
      return 0
    fi
    echo "apple-container: FAILED: could not look, container system status exit $src: $(tail -n 1 <<<"$out")"
    return 1
  fi
  local before after list state builder rc=0
  before=$(free_kb "$HOME")
  if ! command -v jq >/dev/null 2>&1; then
    builder="builder not checked (jq not installed)"
  elif ! list=$(with_timeout 60 "$ctl" list --all --format json 2>&1) \
    || ! state=$(jq -r '[.[] | select(.configuration.id == "buildkit") | .status.state] | first // "absent"' <<<"$list" 2>&1); then
    builder="builder check FAILED: $(tail -n 1 <<<"${state:-$list}")"; rc=1
  elif [ "$state" != stopped ]; then
    builder="builder $state, left alone"
  elif out=$(with_timeout "$TOOL_TIMEOUT" "$ctl" builder delete 2>&1); then
    builder="stopped builder deleted"
  else
    builder="builder delete FAILED: $(tail -n 1 <<<"$out")"; rc=1
  fi
  out=$(with_timeout "$TOOL_TIMEOUT" "$ctl" image prune 2>&1) \
    || { echo "apple-container: FAILED: image prune: $(tail -n 1 <<<"$out"), $builder"; return 1; }
  # An image that cannot be deleted is only logged, with exit 0.
  local failed reclaimed
  failed=$(grep -c 'failed to prune image' <<<"$out" || true)
  [ "$failed" -eq 0 ] || rc=1
  reclaimed=$(sed -n 's/.*Reclaimed \(.*\) in disk space.*/\1/p' <<<"$out" | tail -n 1)
  after=$(free_kb "$HOME")
  local head="apple-container:"
  [ "$rc" -eq 0 ] || head="apple-container: FAILED:"
  [ "$failed" -eq 0 ] || builder="$builder, $failed image(s) could not be pruned"
  echo "$head untagged images pruned (reclaimed ${reclaimed:-an unreported amount}), $builder, $(delta "$before" "$after")"
  return "$rc"
}

step_colima-trim() {
  command -v colima >/dev/null 2>&1 || { skip colima-trim "colima not installed"; return 0; }
  with_timeout 30 colima status >/dev/null 2>&1 || { skip colima-trim "colima not running"; return 0; }
  local before after out summary
  before=$(free_kb "$HOME")
  out=$(with_timeout "$TOOL_TIMEOUT" colima ssh -- sudo fstrim -a -v 2>&1) \
    || { echo "colima-trim: fstrim failed: $(tail -n 1 <<<"$out")"; return 1; }
  after=$(free_kb "$HOME")
  # The data disk is the mount the VM names lima-colima; fall back to every line if the name moves.
  summary=$(grep 'lima-colima' <<<"$out" || printf '%s' "$out")
  echo "colima-trim: $(tr '\n' ';' <<<"$summary" | sed 's/;$//'), $(delta "$before" "$after")"
}

# The tmp roots the tmpdir step sweeps. Both are this user's to clear: $TMPDIR under /var/folders, and
# /private/tmp, where the same processes leave entries too (2026-11-21: 2646 stale top-level entries there, ~12 GB,
# that no step reached). DISK_SWEEP_SHARED_TMP overrides the second root; the test suite points it at a fixture, empty disables it.
# Top-level entries only, older than 3 days, owned by this user, with nothing recent beneath them, not currently open.
# The open set comes from ONE lsof call for the whole machine: `lsof +D` per entry over 300k
# entries would never finish. That set is what keeps live work safe, so without a trustworthy one
# nothing is removed. Entries carrying the sunlnk flag are macOS daemon state (SIP-protected, rm
# fails on them): never touched. An entry holding a locked file or another user's filled directory is left and named
# on a "tmpdir: skipped:" line of its own.

# The machine's open files as lsof field output, one call. Non-zero when the set cannot be trusted: any non-zero
# lsof exit means it may be incomplete (exit 1 = some files could not be listed), and an incomplete set would let
# rm -rf take an open entry. On the mini lsof exits 0.
open_files() {
  local raw rc=0
  raw=$(with_timeout 300 "$LSOF" -Fn 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] && grep -q '^n/' <<<"$raw" || return 1
  printf '%s\n' "$raw"
}

# The top-level names under the resolved root $1 that something holds open, from open_files output $2.
open_names() {
  awk -v p="$1/" 'index($0, "n" p) == 1 {s = substr($0, length(p) + 2); sub(/\/.*/, "", s); if (s != "") print s}' <<<"$2" | sort -u
}

# One tmp root against the lsof output in $2. Counts into TMP_TOTAL and TMP_REMOVED; a failure is appended to
# TMP_REASONS. Always returns 0, so one root's failure never stops the other.
tmp_sweep_root() {
  local root raw=$2 open cand_list list find_err errs marker entry name total removed stale owner_args="" uid held skipped=""
  uid=$(id -u)
  # "owned" (the shared /private/tmp) limits the sweep to this user's entries: it also holds root's. $TMPDIR keeps its reach.
  if [ "${3:-}" = owned ]; then owner_args="-user $uid"; fi
  root=$(cd "$1" 2>/dev/null && pwd -P) || { TMP_REASONS+="${TMP_REASONS:+; }cannot resolve $1"; return 0; }
  # lsof reports resolved paths (/private/var/...), so match against the resolved root.
  open=$(open_names "$root" "$raw") \
    || { TMP_REASONS+="${TMP_REASONS:+; }could not reduce the open-file set for $root — nothing removed"; return 0; }
  cand_list=$(mktemp) || { TMP_REASONS+="${TMP_REASONS:+; }mktemp"; return 0; }
  list=$(mktemp) || { rm -f "$cand_list"; TMP_REASONS+="${TMP_REASONS:+; }mktemp"; return 0; }
  find_err=$(mktemp) || { rm -f "$cand_list" "$list"; TMP_REASONS+="${TMP_REASONS:+; }mktemp"; return 0; }
  # find exits 1 when an entry vanishes between readdir and stat — routine in a tmp dir that live
  # processes churn (2026-11-21: a `.package` dotfile). A vanished entry needs no removing, so
  # "No such file or directory" alone is not a failure; any other error still is.
  # Sockets are never candidates: a bound socket can be older than 3 days and still live (a server's /tmp socket).
  if ! find "$root" -mindepth 1 -maxdepth 1 $owner_args -mmin +4320 ! -type s ! -flags +sunlnk -print0 > "$cand_list" 2> "$find_err" \
    && grep -qv ': No such file or directory$' "$find_err"; then
    rm -f "$cand_list" "$list" "$find_err"; TMP_REASONS+="${TMP_REASONS:+; }find over $root — nothing removed"; return 0
  fi
  rm -f "$find_err"
  while IFS= read -r -d '' entry; do
    name=${entry##*/}
    # Apple-owned entries (launchd and dirhelper state) and lock files (state a flock holder reuses, not stock) are not ours to remove.
    case "$name" in com.apple.*|*.lock) continue ;; esac
    case $'\n'"$open"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    # A directory's own mtime only moves when a direct child does: stale means nothing beneath it is recent.
    # A socket beneath it (a daemon's, live whatever its age) is recent too, and so is a tree find cannot read in
    # full: its error text is the output, so the test is non-empty and the entry is kept.
    if [ -d "$entry" ] && [ ! -L "$entry" ] && [ -n "$(find "$entry" \( -mmin -4320 -o -type s \) -print -quit 2>&1)" ]; then continue; fi
    # What this user can never remove is left out before the count and named: a locked file (uchg, schg) or a filled
    # directory of another user. A root-owned installer package kept the step red for 56 nights (2026-12-25), which
    # hides the next real failure. Never judged by a file's owner alone: in this user's directory it can be removed.
    held=$(find "$entry" \( -flags +uchg,schg -o -type d ! -user "$uid" ! -empty \) -print -quit)
    if [ -n "$held" ]; then
      skipped+="tmpdir: skipped: $entry ($(du -sh "$entry" | awk '{print $1}')): locked file or another user's filled directory"$'\n'
      continue
    fi
    printf '%s\0' "$entry"
  done < "$cand_list" > "$list"
  printf '%s' "$skipped"
  drop_unterminated "$list" || { TMP_REASONS+="${TMP_REASONS:+; }could not trim the list — nothing removed"; rm -f "$cand_list" "$list"; return 0; }
  total=$(count_listed "$list")
  # A read-only tree (a Go module cache writes its directories 0555) cannot be emptied as it is: make the entries writable first.
  xargs -0 chmod -R u+w -- < "$list" 2>/dev/null || true
  marker=$(mktemp) || { rm -f "$cand_list" "$list"; TMP_REASONS+="${TMP_REASONS:+; }mktemp"; return 0; }
  errs=$(xargs -0 rm -rf -- < "$list" 2>&1) || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  stale=0
  if [ "$removed" -lt "$total" ]; then
    # An entry written again while rm was still working through the list is in use, not left behind (25 of 16913
    # failed a night this way, 2026-12-29). One left as it was fails the step, with what rm said.
    stale=$(count_stuck "$list" "$marker")
    [ "$((total - removed - stale))" -eq 0 ] || echo "tmpdir: skipped: $((total - removed - stale)) entr(ies) of $root written again while sweeping"
    [ "$stale" -eq 0 ] || head -n 10 <<<"$errs" | sed 's/^/tmpdir: rm: /'
  fi
  rm -f "$cand_list" "$list" "$marker"
  TMP_TOTAL=$((TMP_TOTAL + total)); TMP_REMOVED=$((TMP_REMOVED + removed))
  if [ "$stale" -gt 0 ]; then
    TMP_REASONS+="${TMP_REASONS:+; }$removed of $total stale entries removed from $root ($stale could not be)"
  fi
  return 0
}

step_tmpdir() {
  [ -x "$LSOF" ] || { skip tmpdir "$LSOF missing — cannot tell which entries are open"; return 0; }
  local root=${DISK_SWEEP_TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
  root=${root%/}
  [ -n "$root" ] && [ -d "$root" ] || { skip tmpdir "no tmp dir${root:+ at $root}"; return 0; }
  local shared=${DISK_SWEEP_SHARED_TMP-/private/tmp}
  shared=${shared%/}
  local before after raw
  raw=$(open_files) || { echo "tmpdir: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  before=$(free_kb "$HOME")
  TMP_TOTAL=0; TMP_REMOVED=0; TMP_REASONS=""
  tmp_sweep_root "$root" "$raw" any
  if [ -n "$shared" ] && [ "$shared" != "$root" ] && [ -d "$shared" ]; then tmp_sweep_root "$shared" "$raw" owned; fi
  after=$(free_kb "$HOME")
  if [ -n "$TMP_REASONS" ]; then
    echo "tmpdir: FAILED: $TMP_REASONS, $(delta "$before" "$after")"
    return 1
  fi
  echo "tmpdir: $TMP_REMOVED entries older than 3 days removed from $root${shared:+ and $shared}, $(delta "$before" "$after")"
}

# `fallow audit` keeps a checked-out base snapshot (~60 MiB) for every root it audits in $TMPDIR, and its own GC waits
# 30 days: 20 GiB of them on 2026-12-29, most younger than the tmpdir step's 3 days. A snapshot is rebuilt on the next audit,
# so one unused for a day goes. Its own prune does it: it holds the caches' locks and keeps other live projects' entries.
step_fallow-cache() {
  command -v fallow >/dev/null 2>&1 || { skip fallow-cache "fallow not installed"; return 0; }
  local root=${DISK_SWEEP_TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
  local before after out rc=0 why
  before=$(free_kb "$HOME")
  out=$(with_timeout "$FALLOW_TIMEOUT" fallow audit-cache prune --max-age-days 1 --root "${root:-/tmp}" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    why=$(tail -n 1 <<<"$out")
    [ "$rc" -ne 124 ] || why="timed out after ${FALLOW_TIMEOUT} s${why:+: $why}"
    echo "fallow-cache: FAILED: ${why:-exit $rc, no output}, $(delta "$before" "$(free_kb "$HOME")")"
    return 1
  fi
  after=$(free_kb "$HOME")
  echo "fallow-cache: $(awk '/reclaim/ {sub(/^[[:space:]]+/, ""); line=$0} END {print line ? line : "pruned"}' <<<"$out"), $(delta "$before" "$after")"
}

# Bun extracts a package into $TMPDIR/.<hex>-<hex>.<name> and moves it into its cache. When the cache already
# holds the package (every warm install of a local tarball, bun 1.4.2) the extraction stays behind for good
# (2026-12-01: ~3000 of them, ~67 GiB in 29 h from one package's pack test), far inside the tmpdir step's 3 days.
# An install is done with its extraction within seconds, so one untouched for an hour and held open by nothing is
# abandoned. Runs daily and every 4 h (com.jkrumm.disk-sweep-fstrim).
step_bun-tmp() {
  [ -x "$LSOF" ] || { skip bun-tmp "$LSOF missing — cannot tell which entries are open"; return 0; }
  local root=${DISK_SWEEP_TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
  root=${root%/}
  [ -n "$root" ] && [ -d "$root" ] || { skip bun-tmp "no tmp dir${root:+ at $root}"; return 0; }
  root=$(cd "$root" && pwd -P) || { echo "bun-tmp: FAILED: cannot resolve the tmp dir"; return 1; }
  local before after raw open list entry name total removed
  local shape='^\.[0-9a-f]{12,16}-[0-9A-F]+\..+$'
  raw=$(open_files) || { echo "bun-tmp: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  open=$(open_names "$root" "$raw") || { echo "bun-tmp: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "bun-tmp: FAILED: mktemp"; return 1; }
  while IFS= read -r -d '' entry; do
    name=${entry##*/}
    [[ $name =~ $shape ]] || continue
    case $'\n'"$open"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    printf '%s\0' "$entry"
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -name '.*-*.*' -mmin +60 -print0 2>/dev/null) > "$list"
  drop_unterminated "$list" || { echo "bun-tmp: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  after=$(free_kb "$HOME")
  if [ "$removed" -lt "$total" ]; then
    echo "bun-tmp: FAILED: $removed of $total abandoned bun extraction(s) removed from $root ($((total - removed)) could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "bun-tmp: $removed abandoned bun extraction(s) over an hour old removed from $root, $(delta "$before" "$after")"
}

# Instruments writes its traces at the top of $TMPDIR (instruments*.ktrace, and *.trace bundles): 197 GiB from one
# basalt-native-lab session (2026-12-21), inside the tmpdir step's 3-day rule. A trace is read within minutes, so one over an
# hour old that nothing holds open is abandoned. A bundle is recent when anything inside it changed in the last hour.
# Runs daily and every 4 h (com.jkrumm.disk-sweep-fstrim).
step_ktrace() {
  [ -x "$LSOF" ] || { skip ktrace "$LSOF missing — cannot tell which traces are open"; return 0; }
  local root=${DISK_SWEEP_TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
  root=${root%/}
  [ -n "$root" ] && [ -d "$root" ] || { skip ktrace "no tmp dir${root:+ at $root}"; return 0; }
  root=$(cd "$root" && pwd -P) || { echo "ktrace: FAILED: cannot resolve the tmp dir"; return 1; }
  local before after raw open cand list find_err entry name total removed
  raw=$(open_files) || { echo "ktrace: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  open=$(open_names "$root" "$raw") || { echo "ktrace: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  before=$(free_kb "$HOME")
  cand=$(mktemp) || { echo "ktrace: FAILED: mktemp"; return 1; }
  find_err=$(mktemp) || { rm -f "$cand"; echo "ktrace: FAILED: mktemp"; return 1; }
  list=$(mktemp) || { rm -f "$cand" "$find_err"; echo "ktrace: FAILED: mktemp"; return 1; }
  find "$root" -mindepth 1 -maxdepth 1 \( -name 'instruments*.ktrace' -o -name '*.trace' \) -mmin +60 -print0 > "$cand" 2> "$find_err" || true
  if grep -qv ': No such file or directory$' "$find_err"; then
    rm -f "$cand" "$find_err" "$list"; echo "ktrace: FAILED: find over $root — nothing removed"; return 1
  fi
  while IFS= read -r -d '' entry; do
    name=${entry##*/}
    case $'\n'"$open"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    if [ -d "$entry" ] && [ ! -L "$entry" ] && recent_in "$entry" 60; then continue; fi
    printf '%s\0' "$entry"
  done < "$cand" > "$list"
  drop_unterminated "$list" || { echo "ktrace: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$cand" "$find_err" "$list"
  after=$(free_kb "$HOME")
  if [ "$removed" -lt "$total" ]; then
    echo "ktrace: FAILED: $removed of $total trace(s) over an hour old removed from $root ($((total - removed)) could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "ktrace: $removed trace(s) over an hour old removed from $root, $(delta "$before" "$after")"
}

# Node's compile cache (NODE_COMPILE_CACHE, under $TMPDIR) is rewritten all day, so the tmpdir step's directory rule never
# reaches it (2026-11-21: 7.8 GB, touched every minute). Its key holds the source path, so every worktree and temp install adds
# entries, and age does not bound it (2026-12-23: 32 GiB in 1.6M files, all under 3 days). An entry is regenerable: a node process
# that misses one compiles it again. So the cap bounds it alone: past NODE_CACHE_MAX_KB the oldest written go. The age pass that
# stood here removed nothing in ten logged runs (2026-12-25) while the cap removed thousands, so it is gone.
# Daily and every 4 h (com.jkrumm.disk-sweep-fstrim).
step_node-cache() {
  local root=${DISK_SWEEP_TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
  root=${root%/}
  local dir="$root/node-compile-cache" before after list find_err over_list over failed=""
  [ -n "$root" ] && [ -d "$dir" ] || { skip node-cache "no node compile cache at $dir"; return 0; }
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "node-cache: FAILED: mktemp"; return 1; }
  find_err=$(mktemp) || { rm -f "$list"; echo "node-cache: FAILED: mktemp"; return 1; }
  over_list=$(mktemp) || { rm -f "$list" "$find_err"; echo "node-cache: FAILED: mktemp"; return 1; }
  # A find that cannot read part of the directory would give a partial sizing: judged before anything is removed.
  find "$dir" -type f -print0 > "$list" 2> "$find_err" || true
  if grep -qv ': No such file or directory$' "$find_err"; then
    rm -f "$list" "$find_err" "$over_list"; echo "node-cache: FAILED: find over $dir — nothing removed"; return 1
  fi
  rm -f "$find_err"
  # Newest first, blocks of 512 bytes summed; everything past the cap is listed. A file gone since the listing has no stat, so no size.
  { xargs -0 stat -f '%m %b %N' < "$list" 2>/dev/null || true; } | sort -rn |
    awk -v cap=$((NODE_CACHE_MAX_KB * 2)) '{ sum += $2 } sum > cap { sub(/^[0-9]+ [0-9]+ /, ""); print }' |
    tr '\n' '\0' > "$over_list" || failed=1
  rm -f "$list"
  drop_unterminated "$over_list" || { rm -f "$over_list"; echo "node-cache: FAILED: could not trim the list — nothing removed"; return 1; }
  over=$(count_listed "$over_list")
  xargs -0 rm -f -- < "$over_list" || failed=1
  rm -f "$over_list"
  after=$(free_kb "$HOME")
  [ -z "$failed" ] || { echo "node-cache: FAILED: could not cap $dir ($over file(s) listed), $(delta "$before" "$after")"; return 1; }
  echo "node-cache: $over file(s) over the cap removed from $dir, $(delta "$before" "$after")"
}

# Bun's transpiler cache (~/Library/Caches/bun, .pile files): 262k entries, 16.5 GiB on 2026-12-21, with no step until now.
# bun rebuilds an entry it lacks on the next transpile, so a file not written for a day goes. 3 days (node-cache's rule)
# held 7.6 GiB and put ~/Library over its disk cap (2026-12-23); 3.1 GiB of it was over a day old.
step_bun-transpiler-cache() {
  local dir=${DISK_SWEEP_BUN_CACHE:-$HOME/Library/Caches/bun}
  [ -d "$dir" ] || { skip bun-transpiler-cache "no bun cache at $dir"; return 0; }
  local before after list find_err total removed left cut=1440 # minutes
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "bun-transpiler-cache: FAILED: mktemp"; return 1; }
  find_err=$(mktemp) || { rm -f "$list"; echo "bun-transpiler-cache: FAILED: mktemp"; return 1; }
  find "$dir" -type f -name '*.pile' -mmin +"$cut" -print0 > "$list" 2> "$find_err" || true
  if grep -qv ': No such file or directory$' "$find_err"; then
    rm -f "$list" "$find_err"; echo "bun-transpiler-cache: FAILED: find over $dir — nothing removed"; return 1
  fi
  rm -f "$find_err"
  drop_unterminated "$list" || { echo "bun-transpiler-cache: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -f -- < "$list" || true # judged by the re-test below, not by rm's exit
  left=$(count_stale_left "$list" "$cut")
  rm -f "$list"
  after=$(free_kb "$HOME")
  removed=$((total - left))
  if [ "$removed" -lt "$total" ]; then
    echo "bun-transpiler-cache: FAILED: $removed of $total .pile file(s) not written for a day removed from $dir ($((total - removed)) could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "bun-transpiler-cache: $removed .pile file(s) not written for a day removed from $dir, $(delta "$before" "$after")"
}

# Claude Code spills a tool result over its size cap to <project>/<session>/tool-results/ (up to 64 MiB a file, kept for
# cleanupPeriodDays = 7 days). One runaway command produced 6.9 GiB of them in a day (2026-12-17), 60 % of ~/.claude. The
# spill is the only full copy of that output (the transcript keeps a preview). A deliberate trade: a re-read of a spill
# more than a day after it was written (a resumed session, or one still open) gets ENOENT. Removed here, the
# transcripts and everything else under projects/ stay for Claude Code's own 7-day sweep. DISK_SWEEP_CLAUDE_DIR overrides ~/.claude.
step_claude-spills() {
  local root=${DISK_SWEEP_CLAUDE_DIR:-$HOME/.claude}/projects
  local before after list find_err total removed
  [ -d "$root" ] || { skip claude-spills "no projects dir at $root"; return 0; }
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "claude-spills: FAILED: mktemp"; return 1; }
  find_err=$(mktemp) || { rm -f "$list"; echo "claude-spills: FAILED: mktemp"; return 1; }
  # Exactly <project>/<session>/tool-results/<file>; a partial find is judged before anything is removed.
  find "$root" -mindepth 4 -maxdepth 4 -type f -path '*/tool-results/*' -mmin +1440 -print0 > "$list" 2> "$find_err" || true
  if grep -qv ': No such file or directory$' "$find_err"; then
    rm -f "$list" "$find_err"; echo "claude-spills: FAILED: find over $root — nothing removed"; return 1
  fi
  rm -f "$find_err"
  drop_unterminated "$list" || { echo "claude-spills: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -f -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  after=$(free_kb "$HOME")
  if [ "$removed" -lt "$total" ]; then
    echo "claude-spills: FAILED: $removed of $total tool-result spills over a day old removed from $root ($((total - removed)) could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "claude-spills: $removed tool-result spill(s) over a day old removed from $root, $(delta "$before" "$after")"
}

# A maintenance.lock a killed `git maintenance` or gc leaves stops git's automatic maintenance for good: git skips its automatic run
# while the empty file exists (2026-12-25: basalt-ui held 372,719 loose objects beside 68 packs; dotfiles and vps each held one from
# November). Per main checkout under ~/SourceRoot and ~/IuRoot the lock goes when it is over a day old and no git maintenance, gc or
# repack runs on the machine. One pgrep decides for all, with a pattern limited to those subcommands: the file watchers of Claude Code
# are git processes that carry gc.auto=0 and maintenance.auto=false for days. A pgrep that gives no answer removes nothing and fails
# the step. The step starts no gc: git's own automatic maintenance packs the repository at its next commit or fetch.
step_git-lock() {
  local pgrep_re='^([^ ]*/)?git( .*)? (maintenance run|gc|repack)( |$)'
  local before after lock repo rc=0 total=0 removed=0 failed=0 names="" failed_names=""
  local stale=()
  before=$(free_kb "$HOME")
  for lock in "$HOME"/SourceRoot/*/.git/objects/maintenance.lock "$HOME"/IuRoot/*/.git/objects/maintenance.lock; do
    [ -f "$lock" ] || continue
    total=$((total + 1))
    [ -n "$(find "$lock" -maxdepth 0 -mmin +1440 -print)" ] || continue
    stale+=("$lock")
  done
  if [ "${#stale[@]}" -eq 0 ]; then
    echo "git-lock: no stale maintenance.lock ($total present), $(delta "$before" "$(free_kb "$HOME")")"
    return 0
  fi
  with_timeout 30 "$PGREP" -f "$pgrep_re" >/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "git-lock: skipped: a git maintenance, gc or repack is running, ${#stale[@]} stale lock(s) kept for the next run, $(delta "$before" "$(free_kb "$HOME")")"
    return 0
  fi
  if [ "$rc" -ne 1 ]; then
    echo "git-lock: FAILED: pgrep gave no answer (exit $rc), nothing removed, ${#stale[@]} stale lock(s) left"
    return 1
  fi
  for lock in "${stale[@]}"; do
    repo=${lock%/.git/objects/maintenance.lock}
    repo=${repo#"$HOME"/}
    if rm -f -- "$lock" && [ ! -e "$lock" ]; then
      removed=$((removed + 1)); names+="${names:+, }$repo"
    else
      failed=$((failed + 1)); failed_names+="${failed_names:+, }$repo"
    fi
  done
  after=$(free_kb "$HOME")
  if [ "$failed" -gt 0 ]; then
    echo "git-lock: FAILED: $removed stale maintenance.lock(s) removed${names:+ ($names)}, $failed could not be ($failed_names), $(delta "$before" "$after")"
    return 1
  fi
  echo "git-lock: $removed stale maintenance.lock(s) over a day old removed${names:+ ($names)}, $(delta "$before" "$after")"
}

# Size in KB, or non-zero when du could not measure all of it — a cap check must not read that as 0.
dir_kb() {
  local kb
  kb=$(du -sk "$1" 2>/dev/null | awk '{print $1}') || return 1
  [ -n "$kb" ] || return 1
  echo "$kb"
}

step_pkg-caches() {
  local before after parts="" rc=0 kb
  before=$(free_kb "$HOME")

  if command -v uv >/dev/null 2>&1; then
    local uvout uvrc=0 lockfile holder
    # A held cache lock is held for a uv process's life, and a `uv run` can outlive every sweep
    # (2026-11-21: pid 69270, six days): the plain prune then never ran. Probe with a short wait; on a
    # lock timeout prune with --force, which ignores the lock. The cache is regenerable (a process that
    # loses an entry re-fetches it). Any other uv error still fails the step.
    uvout=$(with_timeout "$TOOL_TIMEOUT" env UV_LOCK_TIMEOUT="$UV_LOCK_WAIT" uv cache prune 2>&1) || uvrc=$?
    if [ "$uvrc" -eq 0 ]; then
      parts+="uv pruned, "
    elif grep -q 'when waiting for lock' <<<"$uvout"; then
      lockfile="$(with_timeout 10 uv cache dir 2>/dev/null || true)/.lock"
      holder=$(with_timeout 10 "$LSOF" -t -- "$lockfile" 2>/dev/null | head -n 1 || true)
      if uvout=$(with_timeout "$TOOL_TIMEOUT" uv cache prune --force 2>&1); then
        parts+="uv pruned past the lock held by pid ${holder:-unknown}, "
      else
        parts+="uv prune FAILED: $(tail -n 1 <<<"$uvout"), "; rc=1
      fi
    else
      parts+="uv prune FAILED: $(tail -n 1 <<<"$uvout"), "; rc=1
    fi
  fi

  if command -v brew >/dev/null 2>&1; then
    # --prune=3: -s alone keeps the latest download of every installed formula (3.2 GiB, 2027-01-02); a bottle downloads again.
    # Best effort: brew exits 1 on any file it cannot remove, and the old caddy kegs hold root-owned
    # binaries from `make caddy-dns-build`, so a non-zero exit is reported, not graded. A timeout still fails.
    local brc=0
    with_timeout "$TOOL_TIMEOUT" env HOMEBREW_NO_AUTO_UPDATE=1 brew cleanup -s --prune=3 >/dev/null 2>&1 || brc=$?
    case "$brc" in
      0) parts+="brew cleaned, " ;;
      124) parts+="brew cleanup FAILED (timeout), "; rc=1 ;;
      *) parts+="brew cleaned (partial, rc=$brc), " ;;
    esac
  fi

  local npm_dir="${npm_config_cache:-$HOME/.npm}/_cacache"
  if [ -d "$npm_dir" ]; then
    if ! kb=$(dir_kb "$npm_dir"); then
      parts+="npm cache FAILED: cannot measure $npm_dir, "; rc=1
    elif [ "$kb" -le $((NPM_MAX_GB * 1024 * 1024)) ]; then
      parts+="npm cache $((kb / 1024)) MB under cap, "
    elif command -v npm >/dev/null 2>&1; then
      if with_timeout "$TOOL_TIMEOUT" npm cache clean --force >/dev/null 2>&1; then parts+="npm cache cleared ($((kb / 1024)) MB), "; else parts+="npm cache clean FAILED, "; rc=1; fi
    else
      # launchd's PATH has no fnm-managed node; the cache is a plain directory, which is all `npm cache clean` empties.
      if rm -rf -- "$npm_dir"; then parts+="npm cache removed ($((kb / 1024)) MB, npm not on PATH), "; else parts+="npm cache removal FAILED, "; rc=1; fi
    fi
  fi

  # npx keeps one install per package set and installs a missing one again on its next run: an install more than a week old goes (its directory's mtime is the install time).
  local npx_dir="${npm_config_cache:-$HOME/.npm}/_npx"
  if [ -d "$npx_dir" ]; then
    local npx_before npx_after
    npx_before=$(dir_kb "$npx_dir" || echo 0)
    if with_timeout "$TOOL_TIMEOUT" find "$npx_dir" -mindepth 1 -maxdepth 1 -mtime +7 -exec rm -rf -- {} +; then
      npx_after=$(dir_kb "$npx_dir" || echo 0)
      parts+="npx installs trimmed ($(( (npx_before - npx_after) / 1024 )) MB), "
    else
      parts+="npx trim FAILED, "; rc=1
    fi
  fi

  # Go's module cache (xcaddy's `make caddy-dns-build` fills it) is download-only and regenerable. Its files and dirs are
  # read-only, so rm needs the write bit first; no `go` on launchd's PATH is needed.
  local go_dir="${DISK_SWEEP_GOMODCACHE:-${GOPATH:-$HOME/go}/pkg/mod}"
  if [ -d "$go_dir" ]; then
    if ! kb=$(dir_kb "$go_dir"); then
      parts+="go modcache FAILED: cannot measure $go_dir, "; rc=1
    elif [ "$kb" -le $((GO_MAX_MB * 1024)) ]; then
      parts+="go modcache $((kb / 1024)) MB under cap, "
    elif chmod -R u+w "$go_dir" && rm -rf -- "$go_dir"; then
      parts+="go modcache removed ($((kb / 1024)) MB), "
    else
      parts+="go modcache removal FAILED, "; rc=1
    fi
  fi

  # Never removed whole: a tree installed afterwards would clone from a second copy of every package (docs/disk.md §The bun cache).
  local bun_dir="$HOME/.bun/install/cache"
  if [ -d "$bun_dir" ] && command -v bun >/dev/null 2>&1; then
    local bunout bunrc=0
    bunout=$(with_timeout "$TOOL_TIMEOUT" bun "$SCRIPT_DIR/bun-cache-prune.ts" "$bun_dir" 2>&1) || bunrc=$?
    # The pruner's last line is its summary, also when single entries failed.
    if [ "$bunrc" -eq 0 ]; then parts+="$(tail -n 1 <<<"$bunout"), "; else parts+="bun cache prune FAILED: $(head -n 1 <<<"$bunout"), "; rc=1; fi
  fi

  # gh keeps the log archive of every CI run an agent reads (~/.cache/gh/run-log-*.zip) and nothing else removes it: a run log
  # last changed over two days ago goes. Only the top level of gh's cache is listed, so nothing else in it is a candidate.
  local gh_dir="$HOME/.cache/gh" gh_old gh_rc=0 gh_n
  if [ -d "$gh_dir" ]; then
    gh_old=$(with_timeout "$TOOL_TIMEOUT" find "$gh_dir" -maxdepth 1 -type f -name 'run-log-*.zip' -mmin +2880 -print -delete 2>&1) || gh_rc=$?
    if [ "$gh_rc" -eq 0 ]; then
      gh_n=$(printf '%s' "$gh_old" | awk 'NF {n++} END {print n + 0}')
      parts+="gh run logs over 2 days removed ($gh_n), "
    else
      parts+="gh run-log removal FAILED: $(tail -n 1 <<<"$gh_old"), "; rc=1
    fi
  fi

  after=$(free_kb "$HOME")
  [ -n "$parts" ] || { skip pkg-caches "no package manager found"; return 0; }
  echo "pkg-caches: ${parts}$(delta "$before" "$after")"
  return "$rc"
}

# fnm keeps every Node version it ever installed, ~200 MB each, and one arrives with each .nvmrc bump (25 of them, 5 GiB, on
# 2027-01-01). A version stays when any of these holds: a fnm alias points at it; it is the newest installed of its major; a
# .nvmrc or .node-version under ~/SourceRoot or ~/IuRoot (worktrees too) resolves to it; it carries a global package besides
# npm and corepack (a reinstall would not bring that back); it was installed in the last 14 days; a process holds a file in it;
# a LaunchAgent or LaunchDaemon plist names it. The rest go: `fnm install` brings one back. An unreadable input removes nothing.
step_node-versions() {
  local root="${FNM_DIR:-$HOME/.local/share/fnm}" agents="$HOME/Library/LaunchAgents"
  [ -d "$root/node-versions" ] || { skip node-versions "no fnm versions"; return 0; }
  [ -x "$LSOF" ] || { skip node-versions "$LSOF missing — cannot tell which versions are in use"; return 0; }
  local versions raw held named pins file pin line alias aliases target keep="" recent dir v major seen="" extra doomed=() removed=0 left=0 before after
  root=$(cd "$root/node-versions" && pwd -P) || { echo "node-versions: FAILED: cannot resolve $root"; return 1; }
  versions=$(cd "$root" && printf '%s\n' v* | sort -rV) || { echo "node-versions: FAILED: cannot list $root"; return 1; }
  raw=$(open_files) || { echo "node-versions: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  held=$(open_names "$root" "$raw") || { echo "node-versions: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  # find does the listing and the reading, so a directory it cannot list or search fails here instead of matching nothing.
  named=""
  for dir in "$agents" /Library/LaunchDaemons; do
    [ -d "$dir" ] || continue
    line=$(find "$dir" -maxdepth 1 -name '*.plist' -exec cat {} +) || { echo "node-versions: FAILED: cannot read the plists in $dir — nothing removed"; return 1; }
    named+="$line"$'\n'
  done

  aliases=""
  if [ -d "$root/../aliases" ]; then
    aliases=$(find "$root/../aliases" -mindepth 1 -maxdepth 1 -type l) || { echo "node-versions: FAILED: cannot list the fnm aliases — nothing removed"; return 1; }
  fi
  while IFS= read -r alias; do
    [ -n "$alias" ] || continue
    target=$(readlink "$alias") || { echo "node-versions: FAILED: cannot read alias ${alias##*/} — nothing removed"; return 1; }
    target=${target%/installation}
    keep+="${target##*/}"$'\n'
  done <<<"$aliases"

  local roots=()
  for dir in "$HOME/SourceRoot" "$HOME/IuRoot"; do [ -d "$dir" ] && roots+=("$dir"); done
  pins=""
  if [ "${#roots[@]}" -gt 0 ]; then
    pins=$(with_timeout "$TOOL_TIMEOUT" find "${roots[@]}" -maxdepth 6 \( -name node_modules -o -name .git -o -name target -o -name .build \) -prune -o -type f \( -name .nvmrc -o -name .node-version \) -print) \
      || { echo "node-versions: FAILED: could not search for version pins — nothing removed"; return 1; }
  fi
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    line=$(cat "$file") || { echo "node-versions: FAILED: cannot read $file — nothing removed"; return 1; }
    read -r pin <<<"$line" || true
    pin=${pin#v}
    # Only a number resolves here; "lts/*" and "node" are the aliases' and the newest-of-a-major rule's.
    [[ $pin =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || continue
    while IFS= read -r v; do
      case "${v#v}." in "$pin".*) keep+="$v"$'\n'; break ;; esac
    done <<<"$versions"
  done <<<"$pins"

  before=$(free_kb "$HOME")
  while IFS= read -r v; do
    dir="$root/$v"
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    major=${v%%.*}
    case " $seen " in *" $major "*) ;; *) seen+=" $major"; continue ;; esac # newest first
    case $'\n'"$keep"$'\n'"$held"$'\n' in *$'\n'"$v"$'\n'*) continue ;; esac
    if grep -qE -- "node-versions/${v//./\\.}([^0-9A-Za-z.-]|\$)" <<<"$named"; then continue; fi
    recent=$(find "$dir" -maxdepth 0 -mtime -14) && [ -z "$recent" ] || continue
    extra=$(ls "$dir/installation/lib/node_modules") || continue
    if grep -qvxE 'npm|corepack' <<<"$extra"; then continue; fi
    doomed+=("$v")
  done <<<"$versions"

  for v in ${doomed[@]+"${doomed[@]}"}; do
    rm -rf -- "${root:?}/$v" || true # judged by the re-test below, not by rm's exit
    if [ -e "$root/$v" ]; then left=$((left + 1)); else removed=$((removed + 1)); fi
  done
  after=$(free_kb "$HOME")
  if [ "$left" -gt 0 ]; then
    echo "node-versions: FAILED: $removed version(s) removed, $left could not be, $(delta "$before" "$after")"
    return 1
  fi
  echo "node-versions: $removed unused Node version(s) removed (${doomed[*]-}), $(delta "$before" "$after")"
}

# rustup keeps every release a rust-toolchain file ever asked for, ~0.5-1 GiB each, and one arrives with each pin bump. Only a
# numbered release goes (stable, nightly and linked toolchains stay), and only when none of these holds it: settings.toml names
# it (the default, a directory override); a rust-toolchain(.toml) under ~/SourceRoot or ~/IuRoot (worktrees too) pins it; a
# process holds a file in it; a LaunchAgent or LaunchDaemon plist names it; it changed in the last 14 days. rustup installs a
# pinned one again on its next use. An unreadable input removes nothing.
step_rust-toolchains() {
  local home="${RUSTUP_HOME:-$HOME/.rustup}" rustup="${DISK_SWEEP_RUSTUP:-$HOME/.cargo/bin/rustup}" agents="$HOME/Library/LaunchAgents"
  [ -d "$home/toolchains" ] || { skip rust-toolchains "no rustup toolchains"; return 0; }
  [ -x "$rustup" ] || { skip rust-toolchains "$rustup missing"; return 0; }
  [ -x "$LSOF" ] || { skip rust-toolchains "$LSOF missing — cannot tell which toolchains are in use"; return 0; }
  local root names raw held settings="" named="" line dir t files file pins="" pin recent doomed=() removed=0 left=0 before after
  root=$(cd "$home/toolchains" && pwd -P) || { echo "rust-toolchains: FAILED: cannot resolve $home/toolchains"; return 1; }
  names=$(cd "$root" && ls) || { echo "rust-toolchains: FAILED: cannot list $root"; return 1; }
  raw=$(open_files) || { echo "rust-toolchains: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  held=$(open_names "$root" "$raw") || { echo "rust-toolchains: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  if [ -e "$home/settings.toml" ]; then
    settings=$(cat "$home/settings.toml") || { echo "rust-toolchains: FAILED: cannot read settings.toml — nothing removed"; return 1; }
  fi
  for dir in "$agents" /Library/LaunchDaemons; do
    [ -d "$dir" ] || continue
    line=$(find "$dir" -maxdepth 1 -name '*.plist' -exec cat {} +) || { echo "rust-toolchains: FAILED: cannot read the plists in $dir — nothing removed"; return 1; }
    named+="$line"$'\n'
  done

  local roots=()
  for dir in "$HOME/SourceRoot" "$HOME/IuRoot"; do [ -d "$dir" ] && roots+=("$dir"); done
  files=""
  if [ "${#roots[@]}" -gt 0 ]; then
    files=$(with_timeout "$TOOL_TIMEOUT" find "${roots[@]}" -maxdepth 6 \( -name node_modules -o -name .git -o -name target -o -name .build \) -prune -o -type f \( -name rust-toolchain -o -name rust-toolchain.toml \) -print) \
      || { echo "rust-toolchains: FAILED: could not search for toolchain pins — nothing removed"; return 1; }
  fi
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    line=$(cat "$file") || { echo "rust-toolchains: FAILED: cannot read $file — nothing removed"; return 1; }
    pin=$(sed -n "s/^[[:space:]]*channel[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" <<<"$line")
    # The legacy rust-toolchain file is the bare name.
    [ -n "$pin" ] || read -r pin <<<"$line" || true
    pins+="$pin"$'\n'
  done <<<"$files"

  before=$(free_kb "$HOME")
  while IFS= read -r t; do
    [[ $t =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?- ]] || continue
    dir="$root/$t"
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    case $'\n'"$held"$'\n' in *$'\n'"$t"$'\n'*) continue ;; esac
    if grep -qF -e "\"$t\"" <<<"$settings"; then continue; fi
    if grep -qF -e "toolchains/$t/" -e "<string>${t%%-*}</string>" -e "<string>$t</string>" <<<"$named"; then continue; fi
    while IFS= read -r pin; do
      [ -n "$pin" ] || continue
      case "$t" in "$pin" | "$pin"-*) continue 2 ;; esac
    done <<<"$pins"
    recent=$(find "$dir" -maxdepth 0 -mtime -14) && [ -z "$recent" ] || continue
    doomed+=("$t")
  done <<<"$names"

  for t in ${doomed[@]+"${doomed[@]}"}; do
    RUSTUP_HOME="$home" with_timeout "$TOOL_TIMEOUT" "$rustup" toolchain uninstall "$t" >/dev/null 2>&1 || true # judged by the re-test below
    if [ -e "$root/$t" ]; then left=$((left + 1)); else removed=$((removed + 1)); fi
  done
  after=$(free_kb "$HOME")
  if [ "$left" -gt 0 ]; then
    echo "rust-toolchains: FAILED: $removed toolchain(s) removed, $left could not be, $(delta "$before" "$after")"
    return 1
  fi
  echo "rust-toolchains: $removed unused Rust toolchain(s) removed (${doomed[*]-}), $(delta "$before" "$after")"
}

# Lima's download cache holds every macOS IPSW a `limactl create` fetched, 16-20 GB each, and keeps it
# after the VM exists (2026-11-14: two IPSWs, 36 GB, beside two 28 GB VM disks took the mini from 86% to
# 95% and past the 90% page). A VM already created never needs its image again; re-creating one
# re-downloads it. Entries untouched for a day go, and none while a limactl create/start runs.
step_lima-cache() {
  local dir="$HOME/Library/Caches/lima/download/by-url-sha256"
  [ -d "$dir" ] || { skip lima-cache "no lima download cache"; return 0; }
  if "$PGREP" -qf 'limactl (create|start|clone)'; then skip lima-cache "limactl create/start running"; return 0; fi
  local before after n=0 left=0 entry
  before=$(free_kb "$HOME")
  while IFS= read -r -d '' entry; do
    [ -z "$(find "$entry" -mmin -1440 -print -quit 2>/dev/null)" ] || continue
    if rm -rf -- "$entry"; then n=$((n + 1)); else left=$((left + 1)); fi
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
  after=$(free_kb "$HOME")
  if [ "$left" -gt 0 ]; then
    echo "lima-cache: FAILED: $n image(s) removed, $left could not be, $(delta "$before" "$after")"
    return 1
  fi
  echo "lima-cache: $n image(s) older than 1 day removed, $(delta "$before" "$after")"
}

# Simulator runtimes are 7-8 GB each and Xcode leaves the old one beside the new (2026-11-21: iOS 27.0 beside 27.1). Per platform the
# newest version stays and every other deletable runtime goes. Runs before `simulators`, which then drops the devices a removed
# runtime orphaned.
step_sim-runtimes() {
  command -v xcrun >/dev/null 2>&1 && with_timeout 20 xcrun --find simctl >/dev/null 2>&1 \
    || { skip sim-runtimes "xcrun simctl not available"; return 0; }
  command -v jq >/dev/null 2>&1 || { skip sim-runtimes "jq not installed"; return 0; }
  local before after json devices doomed id kept removed=0 left=0
  before=$(free_kb "$HOME")
  # A repo pins a simulator as a device on one runtime (iris: iPhone 17 on iOS 27.0), so a runtime with a device stays.
  devices=$(with_timeout 60 xcrun simctl list devices -j 2>/dev/null | jq -ce '.devices | map_values(length)' 2>/dev/null) \
    || { echo "sim-runtimes: FAILED: cannot read the simulator devices, no runtime removed"; return 1; }
  json=$(with_timeout 60 xcrun simctl runtime list -j 2>&1) \
    || { echo "sim-runtimes: FAILED: simctl runtime list: $(tail -n 1 <<<"$json")"; return 1; }
  # Per platform: sort by numeric version parts, drop the last (newest), take what simctl calls deletable and no device uses.
  doomed=$(jq -r --argjson devices "$devices" '[.[]] | group_by(.platformIdentifier)[] | sort_by(.version | split(".") | map(tonumber? // 0))[0:-1][] | select(.deletable == true and ($devices[.runtimeIdentifier // ""] // 0) == 0) | "\(.identifier) \(.platformIdentifier | split(".") | last) \(.version)"' <<<"$json" 2>&1) \
    || { echo "sim-runtimes: FAILED: cannot read the runtime list: $(tail -n 1 <<<"$doomed")"; return 1; }
  kept=$(jq -r '[.[]] | group_by(.platformIdentifier)[] | sort_by(.version | split(".") | map(tonumber? // 0))[-1] | "\(.platformIdentifier | split(".") | last) \(.version)"' <<<"$json" 2>/dev/null | tr '\n' ',' | sed 's/,$//; s/,/, /g')
  local removed_names=""
  while read -r id platform version; do
    [ -n "$id" ] || continue
    if with_timeout "$TOOL_TIMEOUT" xcrun simctl runtime delete "$id" >/dev/null 2>&1; then
      removed=$((removed + 1)); removed_names+="${removed_names:+, }$platform $version"
    else
      left=$((left + 1))
    fi
  done <<<"$doomed"
  after=$(free_kb "$HOME")
  if [ "$left" -gt 0 ]; then
    echo "sim-runtimes: FAILED: $removed removed, $left could not be, newest kept: ${kept:-none}, $(delta "$before" "$after")"
    return 1
  fi
  echo "sim-runtimes: $removed older runtime(s) removed${removed_names:+ ($removed_names)}, newest per platform and any with a device kept (${kept:-none}), $(delta "$before" "$after")"
}

step_simulators() {
  command -v xcrun >/dev/null 2>&1 && with_timeout 20 xcrun --find simctl >/dev/null 2>&1 \
    || { skip simulators "xcrun simctl not available"; return 0; }
  local before after out
  before=$(free_kb "$HOME")
  out=$(with_timeout "$TOOL_TIMEOUT" xcrun simctl delete unavailable 2>&1) \
    || { echo "simulators: simctl delete unavailable failed: $(tail -n 1 <<<"$out")"; return 1; }
  after=$(free_kb "$HOME")
  echo "simulators: unavailable simulators deleted, $(delta "$before" "$after")"
}

# Xcode writes a DerivedData entry per workspace path, so every worktree that builds leaves one (730 entries, 3.5 GiB on
# 2027-01-02) and Xcode removes none. An entry nothing changed in for 2 days and nothing holds open goes; the next build
# of that workspace writes it again. DISK_SWEEP_DERIVED_DATA overrides the root.
step_derived-data() {
  local root=${DISK_SWEEP_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData}
  [ -d "$root" ] || { skip derived-data "no DerivedData at $root"; return 0; }
  [ -x "$LSOF" ] || { skip derived-data "$LSOF missing — cannot tell which entries are open"; return 0; }
  root=$(cd "$root" && pwd -P) || { echo "derived-data: FAILED: cannot resolve $root"; return 1; }
  local before after raw open list entry name total removed
  raw=$(open_files) || { echo "derived-data: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  open=$(open_names "$root" "$raw") || { echo "derived-data: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "derived-data: FAILED: mktemp"; return 1; }
  for entry in "$root"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    name=${entry##*/}
    [ "$name" != SourcePackages ] || continue # shared package checkouts, no workspace's own
    case $'\n'"$open"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    recent_in "$entry" 2880 && continue
    printf '%s\0' "$entry"
  done > "$list"
  drop_unterminated "$list" || { rm -f "$list"; echo "derived-data: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 chmod -R u+w -- < "$list" 2>/dev/null || true # package checkouts are read-only
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  after=$(free_kb "$HOME")
  if [ "$removed" -lt "$total" ]; then
    echo "derived-data: FAILED: $removed of $total entries idle over 2 days removed ($((total - removed)) could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "derived-data: $removed entries idle over 2 days removed, $(delta "$before" "$after")"
}

# A factory worktree outlives its Issue (the factory reaps processes, not directories), and its build dirs
# are regenerable: target/ (Rust, 15-60 GB per live lead), node_modules/ (~1.3 GB each), .venv/ (Python, ~280 MB each) and .build/ (SwiftPM, ~1.5 GB each). 2026-11-21: 38 GiB
# across closed worktrees (Issue 2756). Only a worktree whose Issue the factory reports as closed is touched,
# and only its build dirs go: the source, the git checkout, a target/ with no sibling Cargo.toml and a .build/ with no
# sibling Package.swift stay.
# An Issue the factory cannot show is kept, and so is one closed under an hour ago: the factory removes that worktree
# itself at the close, and the two removers race (2026-12-28: a FAILED run over an Issue that closed during the step).
step_worktrees() {
  local factory=${DISK_SWEEP_FACTORY:-factory}
  command -v "$factory" >/dev/null 2>&1 || { skip worktrees "$factory not on PATH"; return 0; }
  command -v jq >/dev/null 2>&1 || { skip worktrees "jq not installed"; return 0; }
  local before after wt base dir issue state list total removed left names closed=0
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "worktrees: FAILED: mktemp"; return 1; }
  for wt in "$HOME"/SourceRoot/*/.claude/worktrees/factory-* "$HOME"/IuRoot/*/.claude/worktrees/factory-*; do
    [ -d "$wt" ] || continue
    base=${wt##*/}
    [[ $base =~ ^factory-([0-9]+)-[0-9]+$ ]] || continue
    issue=${BASH_REMATCH[1]}
    state=$(with_timeout 30 "$factory" issue show "issue_$issue" 2>/dev/null | with_timeout 10 jq -r 'if .state == "closed" and (.closedAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) < now - 3600 then "reap" else empty end' 2>/dev/null) || state=""
    [ "$state" = reap ] || continue
    closed=$((closed + 1))
    while IFS= read -r -d '' dir; do
      if [ "${dir##*/}" = target ] && [ ! -f "$(dirname "$dir")/Cargo.toml" ]; then continue; fi
      if [ "${dir##*/}" = .build ] && [ ! -f "$(dirname "$dir")/Package.swift" ]; then continue; fi
      printf '%s\0' "$dir" >> "$list"
    done < <(find "$wt" -type d \( -name node_modules -o -name target -o -name .venv -o -name .build \) -prune -print0 2>/dev/null)
  done
  drop_unterminated "$list" || { echo "worktrees: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  names=""
  while IFS= read -r -d '' dir; do
    [ ! -e "$dir" ] && [ ! -L "$dir" ] || names+="${names:+, }${dir#"$HOME"/}"
  done < "$list"
  rm -f "$list"
  after=$(free_kb "$HOME")
  left=$((total - removed))
  if [ "$left" -gt 0 ]; then
    echo "worktrees: FAILED: $removed of $total build dirs of $closed closed Issue(s) removed ($left could not be: $names), $(delta "$before" "$after")"
    return 1
  fi
  echo "worktrees: $total target/node_modules/.venv/.build dir(s) of $closed closed Issue(s) removed, $(delta "$before" "$after")"
}

# A hand-made work worktree under ~/IuRoot/worktrees belongs to no Issue, so the worktrees step never reaches it, and each one
# keeps its own node_modules/ (~300-900 MB). 2026-12-16: 12 GiB of them put ~/IuRoot over its disk-budget cap (Issue 7522).
# Only those dirs and .venv/ go, both regenerable by an install, and only from a worktree that nothing changed in 14 days
# (the dep dirs' own mtime counts: a fresh install is a change), no process holds (lsof) and no LaunchAgent or LaunchDaemon plist names: a runtime
# worktree runs for weeks without a write. Without a trustworthy open-file set nothing is removed.
step_idle-worktrees() {
  local root="$HOME/IuRoot/worktrees" agents="$HOME/Library/LaunchAgents"
  [ -d "$root" ] || { skip idle-worktrees "no $root"; return 0; }
  [ -x "$LSOF" ] || { skip idle-worktrees "$LSOF missing — cannot tell which worktrees are in use"; return 0; }
  root=$(cd "$root" && pwd -P) || { echo "idle-worktrees: FAILED: cannot resolve $root"; return 1; }
  local before after raw open list named wt name dir line total removed left idle=0
  # find does the listing and the reading, so a plist or a directory it cannot read fails here instead of naming nothing.
  named=""
  for dir in "$agents" /Library/LaunchDaemons; do
    [ -d "$dir" ] || continue
    line=$(find "$dir" -maxdepth 1 -name '*.plist' -exec cat {} +) || { echo "idle-worktrees: FAILED: cannot read the plists in $dir — nothing removed"; return 1; }
    named+="$line"$'\n'
  done
  raw=$(open_files) || { echo "idle-worktrees: FAILED: lsof gave no open-file set — nothing removed"; return 1; }
  open=$(open_names "$root" "$raw") || { echo "idle-worktrees: FAILED: could not reduce the open-file set — nothing removed"; return 1; }
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "idle-worktrees: FAILED: mktemp"; return 1; }
  for wt in "$root"/*; do
    [ -d "$wt" ] && [ ! -L "$wt" ] || continue
    name=${wt##*/}
    case $'\n'"$open"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    # A literal substring, under either spelling of the home path: a name that is a prefix of a named one is kept too.
    if grep -qF -- "IuRoot/worktrees/$name" <<<"$named"; then continue; fi
    # Anything changed in 14 days, inside the dep dirs too (a tool's cache under node_modules/). An unreadable tree prints an
    # error, so it is kept. .git is not looked at: any `git status` rewrites its index.
    [ -z "$(find "$wt" -name .git -prune -o -mmin -20160 -print -quit 2>&1)" ] || continue
    local found=0
    while IFS= read -r -d '' dir; do
      printf '%s\0' "$dir" >> "$list"
      found=1
    done < <(find "$wt" -type d \( -name node_modules -o -name .venv \) -prune -print0 2>/dev/null)
    idle=$((idle + found))
  done
  drop_unterminated "$list" || { echo "idle-worktrees: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  after=$(free_kb "$HOME")
  left=$((total - removed))
  if [ "$left" -gt 0 ]; then
    echo "idle-worktrees: FAILED: $removed of $total dep dirs of $idle idle worktree(s) removed ($left could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "idle-worktrees: $total node_modules/.venv dir(s) of $idle IuRoot worktree(s) untouched 14 days removed, $(delta "$before" "$after")"
}

# A target/ regrows past its repo's disk-budget cap (2026-11-28: shutterflow's, 10 GiB of incremental cache beside 18 GiB of
# deps) and no other step reaches it: worktrees touches only closed Issues' worktrees, and reap-targets refuses the main checkout. So
# both the main checkout and the worktrees under .claude/worktrees lose their idle incremental cache, a live lead's too (2026-12-31:
# three of them held shutterflow over its cap). Only cargo's incremental cache goes: it is regenerable, and cargo rebuilds it on the
# next build. A cache with anything changed in the last 2 hours is a build in flight: kept. deps/, cross-target check output and the
# rest stay, so the next build starts from its artifacts.
step_incremental() {
  local before after target dir total=0 removed=0 left=0 kept=0 checkouts=0 list
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "incremental: FAILED: mktemp"; return 1; }
  for target in "$HOME"/SourceRoot/*/target "$HOME"/SourceRoot/*/.claude/worktrees/*/target; do
    [ -d "$target" ] && [ -f "${target%/target}/Cargo.toml" ] || continue
    checkouts=$((checkouts + 1))
    while IFS= read -r -d '' dir; do
      if recent_in "$dir" 120; then kept=$((kept + 1)); continue; fi
      printf '%s\0' "$dir" >> "$list"
    done < <(find "$target" -maxdepth 3 -type d -name incremental -prune -print0 2>/dev/null)
  done
  if [ "$checkouts" -eq 0 ]; then
    rm -f "$list"
    skip incremental "no target/ beside a Cargo.toml in a ~/SourceRoot checkout or its worktrees"
    return 0
  fi
  drop_unterminated "$list" || { echo "incremental: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  after=$(free_kb "$HOME")
  left=$((total - removed))
  if [ "$left" -gt 0 ]; then
    echo "incremental: FAILED: $removed of $total incremental cache dir(s) removed ($left could not be), $(delta "$before" "$after")"
    return 1
  fi
  echo "incremental: $total cargo incremental cache dir(s) of $checkouts checkout(s) removed ($kept in use kept), $(delta "$before" "$after")"
}

# The cargo seeds (cargo-target-seed) outlive their keys: the tool prunes only at the end of one of its own builds, so a repo nobody
# builds again keeps every seed it ever made (2026-11-21: ~/cache/weatherorb/seed held four, none of the current key, one for a
# retired toolchain). Per ~/cache/<repo>/seed this keeps (1) the seed whose key `cargo-target-seed key` prints for the repo's main
# checkout, the default branch's key, and (2) the newest seed, which is what a clone falls back to; every other seed goes once it is
# a day old (a clone in flight reads its seed). The key's options (--workspace, --key-path) are the ones the tool recorded in
# <seeds>/.args on its last clone or build, and the main checkout is the one it recorded in <seeds>/.repo (a seed root need not be
# named after its repo), else ~/SourceRoot/<name> or ~/IuRoot/<name>. Where the options are missing, the main checkout is absent or the key cannot be computed, the
# repo's seeds stay untouched and the line names it: a seed that might match the current key is never removed.
step_seeds() {
  local seedbin=${DISK_SWEEP_SEED_BIN:-$(command -v cargo-target-seed 2>/dev/null || echo "$HOME/.local/bin/cargo-target-seed")}
  local before after dir name repo cand live entry first n=0 left=0 repos=0 unkeyed="" removed_names="" line
  local args=()
  before=$(free_kb "$HOME")
  for dir in "$HOME"/cache/*/seed; do
    [ -d "$dir" ] || continue
    name=${dir%/seed}; name=${name##*/}
    repos=$((repos + 1))
    repo=""
    cand=""
    if [ -f "$dir/.repo" ]; then IFS= read -r cand < "$dir/.repo" || true; fi
    for cand in "$cand" "$HOME/SourceRoot/$name" "$HOME/IuRoot/$name"; do
      if [ -n "$cand" ] && [ -d "$cand/.git" ]; then repo=$cand; break; fi
    done
    live=""
    if [ -n "$repo" ] && [ -f "$dir/.args" ] && [ -x "$seedbin" ]; then
      args=()
      while IFS= read -r line; do args+=("$line"); done < "$dir/.args"
      # launchd's PATH has neither rustc (~/.cargo/bin) nor the tool's own links (~/.local/bin).
      live=$(cd "$repo" && with_timeout 60 env PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH" "$seedbin" ${args[@]+"${args[@]}"} key 2>/dev/null) || live=""
    fi
    if [ -z "$live" ]; then unkeyed+="${unkeyed:+, }$name"; continue; fi
    first=1
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      if [ "$first" = 1 ]; then first=0; continue; fi # the newest
      if [ "${entry##*/}" = "$live" ]; then continue; fi
      # Not a day old yet: a clone may be reading it.
      if [ -n "$(find "$entry" -maxdepth 0 -mmin -1440 -print 2>/dev/null)" ]; then continue; fi
      chmod -R u+w -- "$entry" 2>/dev/null || true
      rm -rf -- "$entry" || true # judged by the re-test below, not by rm's exit
      if [ -e "$entry" ]; then left=$((left + 1)); else n=$((n + 1)); removed_names+="${removed_names:+, }$name/${entry##*/}"; fi
    done < <(for entry in "$dir"/*; do [ -d "$entry" ] && echo "$(stat -f %m "$entry") $entry"; done | sort -rn | cut -d' ' -f2-)
  done
  after=$(free_kb "$HOME")
  local note=""
  [ -z "$unkeyed" ] || note="; key unknown, left alone: $unkeyed"
  if [ "$left" -gt 0 ]; then
    echo "seeds: FAILED: $n stale seed(s) removed, $left could not be$note, $(delta "$before" "$after")"
    return 1
  fi
  [ "$repos" -gt 0 ] || { skip seeds "no ~/cache/<repo>/seed"; return 0; }
  echo "seeds: $n stale seed(s) removed from $repos repo(s)${removed_names:+ ($removed_names)}, the current key's and the newest kept$note, $(delta "$before" "$after")"
}

# The Issue ids a cache entry's name carries: every run of 3 to 6 digits (a longer run is a date, a shorter one an epic or a
# counter), leading zeros dropped. `e028-rerun` names 28, `weatherorb-2171` 2171, `e162-2176` 2176. What only looks like one is
# blanked first: a dotted version (`nextest-0.9.152`), an ISO date or month (`audit-2026-11-21`) and a hash width (`sha256`).
name_issue_ids() {
  sed -E 's/[0-9]+(\.[0-9]+)+/ /g; s/(19|20)[0-9]{2}-(0[1-9]|1[0-2])(-[0-3][0-9])?/ /g; s/(sha|md|blake)[0-9]+/ /g' <<<"$1" \
    | grep -oE '[0-9]+' | awk 'length($0) >= 3 && length($0) <= 6' | sed -E 's/^0+//' | awk 'NF' || true
}

# Success when the name carries at least one Issue id and the factory reports EVERY one closed. An id the factory cannot show
# (an epic number, a date, an Issue of another instance) counts as open, so a name that is only partly an Issue is kept.
names_closed_issues() {
  local factory=${DISK_SWEEP_FACTORY:-factory} id state any=0
  while read -r id; do
    [ -n "$id" ] || continue
    state=$(with_timeout 30 "$factory" issue show "issue_$id" 2>/dev/null | with_timeout 10 jq -r '.state // empty' 2>/dev/null) || state=""
    [ "$state" = closed ] || return 1
    any=1
  done < <(name_issue_ids "$1")
  [ "$any" = 1 ]
}

# True when anything under $1 changed within $2 minutes, or when find cannot tell (an unreadable tree, a socket beneath it): kept.
recent_in() { [ -n "$(find "$1" \( -mmin -"$2" -o -type s \) -print -quit 2>&1)" ]; }

# Scratch that outlives its use.
#  - ~/cache/<repo>/<issue-id> (a bare number) where `factory issue show` reports that Issue closed: reaped as the worktrees
#    step reaps a closed Issue's build dirs.
#  - Any other directory in ~/cache/<repo>/ or ~/cache (`scratch2802`, `e028-rerun`, `weatherorb-2171`) whose name carries Issue ids
#    that are ALL closed, once nothing beneath it is under 2 days old. The name rule is a guess, so it asks the factory about every id
#    and waits two days; a name with an id the factory cannot show stays.
#  - Anything else directly in ~/cache/<repo>/ (a repo that exists under ~/SourceRoot or ~/IuRoot) untouched for 14 days, a file
#    included. `seed` is cargo-target-seed's and the `seeds` step's.
#  - A ~/.cache/cloud-wave clone (a directory) untouched for 14 days: a wave clone is regenerable.
#  - sccache's disk cache when it is over DISK_SWEEP_SCCACHE_MAX_GB.
# Kept: an Issue the factory cannot show, and loose files in cloud-wave. Top-level files in ~/cache are never touched.
step_scratch() {
  local factory=${DISK_SWEEP_FACTORY:-factory} issues=yes missing="" closed_note=""
  command -v "$factory" >/dev/null 2>&1 || { issues=no; missing=$factory; }
  command -v jq >/dev/null 2>&1 || { issues=no; missing="${missing:+$missing, }jq"; }
  [ "$issues" = yes ] || closed_note=" (closed-Issue dirs skipped: no $missing)"
  local before after dir top name entry base state list total removed left kb closed=0 idle=0 clones=0 rc=0
  local sc=${DISK_SWEEP_SCCACHE_DIR:-$HOME/Library/Caches/Mozilla.sccache} sc_note="sccache not cached"
  before=$(free_kb "$HOME")
  list=$(mktemp) || { echo "scratch: FAILED: mktemp"; return 1; }
  if [ "$issues" = yes ]; then
    for dir in "$HOME"/cache/*/[0-9]*; do
      [ -d "$dir" ] || continue
      base=${dir##*/}
      [[ $base =~ ^[0-9]+$ ]] || continue
      state=$(with_timeout 30 "$factory" issue show "issue_$base" 2>/dev/null | with_timeout 10 jq -r '.state // empty' 2>/dev/null) || state=""
      [ "$state" = closed ] || continue
      closed=$((closed + 1))
      printf '%s\0' "$dir" >> "$list"
    done
  fi
  for top in "$HOME"/cache/*/; do
    [ -d "$top" ] || continue
    top=${top%/}
    name=${top##*/}
    # A top-level dir that names closed Issues (a loose `<repo>-<id>` scratch dir). A repo's own dir is never judged by its name.
    if [ ! -d "$HOME/SourceRoot/$name" ] && [ ! -d "$HOME/IuRoot/$name" ]; then
      if [ "$issues" = yes ] && [ -n "$(name_issue_ids "$name")" ] && ! recent_in "$top" 2880 && names_closed_issues "$name"; then
        closed=$((closed + 1)); printf '%s\0' "$top" >> "$list"
      fi
      continue
    fi
    while IFS= read -r -d '' entry; do
      base=${entry##*/}
      [ "$base" != seed ] || continue
      if [ -d "$entry" ] && [[ $base =~ ^[0-9]+$ ]]; then continue; fi # the bare-id rule above
      if [ "$issues" = yes ] && [ -d "$entry" ] && [ ! -L "$entry" ] && [ -n "$(name_issue_ids "$base")" ] \
        && ! recent_in "$entry" 2880 && names_closed_issues "$base"; then
        closed=$((closed + 1)); printf '%s\0' "$entry" >> "$list"
      elif ! recent_in "$entry" 20160; then
        idle=$((idle + 1)); printf '%s\0' "$entry" >> "$list"
      fi
    done < <(find "$top" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
  done
  if [ -d "$HOME/.cache/cloud-wave" ]; then
    while IFS= read -r -d '' dir; do
      [ -z "$(find "$dir" -mmin -20160 -print -quit 2>/dev/null)" ] || continue
      clones=$((clones + 1))
      printf '%s\0' "$dir" >> "$list"
    done < <(find "$HOME/.cache/cloud-wave" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
  fi
  drop_unterminated "$list" || { echo "scratch: FAILED: could not trim the list — nothing removed"; return 1; }
  total=$(count_listed "$list")
  # A cargo target or a Go module cache can hold read-only entries.
  xargs -0 chmod -R u+w -- < "$list" 2>/dev/null || true
  xargs -0 rm -rf -- < "$list" || true # judged by the re-test below, not by rm's exit
  removed=$(count_gone "$list")
  rm -f "$list"
  if [ -d "$sc" ]; then
    if ! kb=$(dir_kb "$sc"); then
      sc_note="sccache FAILED: cannot measure $sc"; rc=1
    elif [ "$kb" -le $((SCCACHE_MAX_GB * 1024 * 1024)) ]; then
      sc_note="sccache $((kb / 1024)) MB under cap"
    else
      with_timeout 20 sccache --stop-server >/dev/null 2>&1 || true
      if rm -rf -- "$sc" && [ ! -e "$sc" ]; then
        sc_note="sccache $((kb / 1024)) MB over the $SCCACHE_MAX_GB GB cap, removed"
      else
        sc_note="sccache removal FAILED"; rc=1
      fi
    fi
  fi
  after=$(free_kb "$HOME")
  left=$((total - removed))
  if [ "$left" -gt 0 ]; then
    echo "scratch: FAILED: $removed of $total entries removed ($left could not be), $sc_note, $(delta "$before" "$after")"
    return 1
  fi
  echo "scratch: $closed cache dir(s) of closed Issues$closed_note, $idle ~/cache entr(ies) and $clones wave clone(s) untouched 14 days removed, $sc_note, $(delta "$before" "$after")"
  return "$rc"
}

if [ "$#" -gt 0 ]; then SELECTED=("$@"); else SELECTED=("${STEPS[@]}"); fi

for name in "${SELECTED[@]}"; do
  case " ${STEPS[*]} " in *" $name "*) ;; *) echo "disk-sweep: unknown step '$name' (known: ${STEPS[*]})" >&2; exit 2 ;; esac
done

start=$(free_kb "$HOME")
failed=0
for name in "${SELECTED[@]}"; do
  if ! "step_$name"; then
    echo "$name: FAILED" >&2
    failed=$((failed + 1))
  fi
done
end=$(free_kb "$HOME")

echo "$(date '+%Y-%m-%d %H:%M:%S') disk-sweep: ${#SELECTED[@]} steps, $failed failed, $(delta "$start" "$end")"
[ "$failed" -eq 0 ]
