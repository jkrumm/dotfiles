#!/bin/bash
# basalt-lab-install.test.sh: hermetic test for scripts/basalt-lab-install.sh.
# A temp HOME and inbox. codesign is a stub (its signature and Team ID come from files in $STUBS); ditto, unzip, zip,
# shasum and defaults are the real ones. Nothing outside the temp dir is touched.
#
# Usage: scripts/basalt-lab-install.test.sh   (exit 0 = all pass)
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALL="$HERE/basalt-lab-install.sh"

pass=0
fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() {
  printf '  FAIL %s\n' "$1"
  tail -n 5 "$TMP/run.log" 2>/dev/null | sed 's/^/         /'
  fail=$((fail + 1))
}
check() { # check <name> <command...>
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/basalt-lab-install-test.XXXXXX")" || exit 2
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
mkdir -p "$HOME"
export BASALT_LAB_INBOX="$TMP/inbox" BASALT_LAB_SETTLE_S=0
export STUBS="$TMP/stubs"
mkdir -p "$STUBS" "$BASALT_LAB_INBOX" "$TMP/stubbin" "$TMP/src"
echo TEAMAAAA01 >"$STUBS/team"
cat >"$TMP/stubbin/codesign" <<'STUB'
#!/bin/bash
# --verify fails while $STUBS/badsign exists; -dv prints the Team ID held in $STUBS/team.
case " $* " in
  *" --verify "*) [ -e "$STUBS/badsign" ] && exit 1; exit 0 ;;
  *) echo "TeamIdentifier=$(cat "$STUBS/team")" >&2 ;;
esac
STUB
chmod +x "$TMP/stubbin/codesign"
cat >"$TMP/stubbin/ditto" <<'STUB'
#!/bin/bash
# Passes through to the real ditto. $STUBS/lock-on-unpack makes a run take the lock while the zip unpacks.
if [ -e "$STUBS/lock-on-unpack" ] && [ "$1" = "-x" ]; then : >"$HOME/BasaltLab/run.lock"; fi
exec /usr/bin/ditto "$@"
STUB
chmod +x "$TMP/stubbin/ditto"
export PATH="$TMP/stubbin:$PATH"

INBOX="$BASALT_LAB_INBOX"
LAB="$HOME/BasaltLab"
APPS="$HOME/Applications/Basalt Lab"

run() { /bin/bash "$INSTALL" >"$TMP/run.log" 2>&1; }
vers() { defaults read "$APPS/$1.app/Contents/Info" CFBundleShortVersionString 2>/dev/null; }
sidecar() { printf '%s  %s\n' "$(shasum -a 256 "$1" | cut -d' ' -f1)" "${1##*/}" >"$1.sha256"; }
make_app() { # make_app <name> <version>: a bundle with its Info.plist (codesign is a stub)
  local dir="$TMP/src/$1.app/Contents"
  mkdir -p "$dir"
  cat >"$dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.jkrumm.basaltlab.mac</string>
<key>CFBundleShortVersionString</key><string>$2</string>
<key>CFBundleVersion</key><string>${2//./}</string>
<key>LabSha</key><string>0123456789abcdef</string>
</dict></plist>
PLIST
}
publish_app() { # publish_app <zip name> <app name> <app version>
  make_app "$2" "$3"
  ditto -c -k --keepParent "$TMP/src/$2.app" "$INBOX/$1"
  sidecar "$INBOX/$1"
}

# 1. a signed app installs; its zip and sidecar go to done/
publish_app app-mac-0.0.1.zip BasaltMac 0.0.1
run
check "app 0.0.1 installed" [ "$(vers BasaltMac)" = 0.0.1 ]
check "zip and sidecar moved to done/" test -f "$INBOX/done/app-mac-0.0.1.zip" -a -f "$INBOX/done/app-mac-0.0.1.zip.sha256"
check "Team ID pinned" [ "$(cat "$LAB/team-id")" = TEAMAAAA01 ]
check "installed.json lists the app" grep -q '"version":"0.0.1"' "$APPS/installed.json"
check "installed.json is one apps list" grep -q '^{"apps":\[{' "$APPS/installed.json"
check "quarantine recorded, not stripped" grep -q '"quarantine":"absent"' "$APPS/installed.json"

# 2. a newer app swaps in; the old copy is kept as .previous
publish_app app-mac-0.0.2.zip BasaltMac 0.0.2
run
check "swap to 0.0.2" [ "$(vers BasaltMac)" = 0.0.2 ]
check "old copy kept as .previous" [ "$(defaults read "$APPS/BasaltMac.app.previous/Contents/Info" CFBundleShortVersionString)" = 0.0.1 ]

# 3. a wrong sha256 sidecar: refused, nothing changes
publish_app app-mac-0.0.3.zip BasaltMac 0.0.3
printf '%064d  app-mac-0.0.3.zip\n' 0 >"$INBOX/app-mac-0.0.3.zip.sha256"
run
check "sha mismatch rejected" test -f "$INBOX/rejected/app-mac-0.0.3.zip"
check "sha mismatch has a why file" grep -q 'sha256 mismatch' "$INBOX/rejected/app-mac-0.0.3.zip.why"
check "still 0.0.2 after the refusal" [ "$(vers BasaltMac)" = 0.0.2 ]

# 4. no sidecar yet: the zip waits in the inbox
publish_app app-mac-0.0.4.zip BasaltMac 0.0.4
rm -f "$INBOX/app-mac-0.0.4.zip.sha256"
run
check "no sidecar: zip left in the inbox" test -f "$INBOX/app-mac-0.0.4.zip"
check "no sidecar: nothing installed" [ "$(vers BasaltMac)" = 0.0.2 ]
rm -f "$INBOX/app-mac-0.0.4.zip"

# 5. run.lock defers the swap; it installs once the lock is gone
publish_app app-mac-0.0.5.zip BasaltMac 0.0.5
mkdir -p "$LAB"
: >"$LAB/run.lock"
run
check "lock: zip deferred in the inbox" test -f "$INBOX/app-mac-0.0.5.zip"
check "lock: app untouched" [ "$(vers BasaltMac)" = 0.0.2 ]
rm -f "$LAB/run.lock"
run
check "lock released: 0.0.5 installs" [ "$(vers BasaltMac)" = 0.0.5 ]

# 6. another Team ID than the pinned one: refused
echo OTHERTEAM01 >"$STUBS/team"
publish_app app-mac-0.0.6.zip BasaltMac 0.0.6
run
check "other Team ID rejected" grep -q 'pinned TEAMAAAA01' "$INBOX/rejected/app-mac-0.0.6.zip.why"
check "still 0.0.5 after the Team ID refusal" [ "$(vers BasaltMac)" = 0.0.5 ]
echo TEAMAAAA01 >"$STUBS/team"

# 7. a signature that does not verify: refused
touch "$STUBS/badsign"
publish_app app-mac-0.0.7.zip BasaltMac 0.0.7
run
rm -f "$STUBS/badsign"
check "bad signature rejected" grep -q 'signature does not verify' "$INBOX/rejected/app-mac-0.0.7.zip.why"

# 8. the version in the name must be the bundle's version
publish_app app-mac-0.0.8.zip BasaltMac 0.0.9
run
check "version mismatch rejected" grep -q 'says version 0.0.9' "$INBOX/rejected/app-mac-0.0.8.zip.why"

# 9. a name that is none of the three kinds: refused
printf 'x' >"$INBOX/stray.zip"
sidecar "$INBOX/stray.zip"
run
check "unknown name rejected" grep -q 'name is not app-' "$INBOX/rejected/stray.zip.why"

# 10. a tool installs under bin/, current moves to it, and the dataset is fetched once per manifest
mkdir -p "$TMP/tool/dataset"
cat >"$TMP/tool/lab" <<'LAB'
#!/bin/bash
echo "$BASALT_LAB_HOME $*" >>"$STUBS/lab.calls"
LAB
chmod +x "$TMP/tool/lab"
echo '{"images":[]}' >"$TMP/tool/dataset/manifest.json"
(cd "$TMP/tool" && zip -qr "$INBOX/tool-lab-0.1.zip" .)
sidecar "$INBOX/tool-lab-0.1.zip"
run
check "tool installed at bin/lab/0.1" test -x "$LAB/bin/lab/0.1/lab"
check "current points at 0.1" [ "$(readlink "$LAB/bin/lab/current")" = 0.1 ]
check "dataset fetched" grep -q "$LAB dataset fetch" "$STUBS/lab.calls"
check "dataset verified" grep -q "$LAB dataset verify" "$STUBS/lab.calls"
check "fetch marker written" test -n "$(ls "$LAB"/dataset/.fetched-* 2>/dev/null)"
: >"$STUBS/lab.calls"
run
check "second run does not fetch again" test ! -s "$STUBS/lab.calls"

# 12. a held lock defers a rating set too (tools and sets take the same gate as apps)
mkdir -p "$TMP/rating2"
echo b >"$TMP/rating2/b.txt"
(cd "$TMP/rating2" && zip -qr "$INBOX/rating-campaign2.zip" .)
sidecar "$INBOX/rating-campaign2.zip"
: >"$LAB/run.lock"
run
check "lock: rating set deferred in the inbox" test -f "$INBOX/rating-campaign2.zip"
check "lock: rating set not installed" test ! -e "$LAB/rating/campaign2"
rm -f "$LAB/run.lock"
run
check "lock released: rating set installs" test -f "$LAB/rating/campaign2/b.txt"

# 13. a run takes the lock while the zip unpacks: the swap is refused by the re-check, nothing moves
mkdir -p "$TMP/rating3"
echo c >"$TMP/rating3/c.txt"
(cd "$TMP/rating3" && zip -qr "$INBOX/rating-campaign3.zip" .)
sidecar "$INBOX/rating-campaign3.zip"
touch "$STUBS/lock-on-unpack"
run
rm -f "$STUBS/lock-on-unpack" "$LAB/run.lock"
check "lock during unpack: zip deferred in the inbox" test -f "$INBOX/rating-campaign3.zip"
check "lock during unpack: nothing installed" test ! -e "$LAB/rating/campaign3"

# 11. a rating set installs under rating/<campaign>/
mkdir -p "$TMP/rating"
echo img >"$TMP/rating/a.txt"
(cd "$TMP/rating" && zip -qr "$INBOX/rating-campaign1.zip" .)
sidecar "$INBOX/rating-campaign1.zip"
run
check "rating set installed" test -f "$LAB/rating/campaign1/a.txt"

echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
