#!/bin/bash
# Hermetic suite for architecture-check.sh: fake launchctl, fake map, fake plist
# dirs. Proves both directions — live-but-unmapped and mapped-but-absent — on both
# machine backends.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/architecture-check.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/agents" "$TMP/daemons" "$TMP/docs"
cat > "$TMP/launchctl" <<'EOS'
#!/bin/sh
printf 'PID\tStatus\tLabel\n'
printf -- '-\t0\tcom.jkrumm.alpha\n'
printf -- '-\t0\tcom.apple.ignored\n'
EOS
chmod +x "$TMP/launchctl"
: > "$TMP/agents/com.jkrumm.alpha.plist"
: > "$TMP/daemons/sh.brew.caddy.plist"

write_map() { # $1 = extra mini row, $2 = extra MacBook row
  cat > "$TMP/docs/architecture.md" <<EOS
# map
## LaunchAgents — mini (gui/501 unless noted)

| Label | What |
|-|-|
| \`com.jkrumm.alpha\` | live, loaded |
| \`homebrew.mxcl.caddy\` | root daemon, other brew generation, on disk only |
$1

\`com.radiosilenceapp.agent\` and \`sh.brew.<name>\` are prose, not rows.

## LaunchAgents — MacBook

\`com.jkrumm.laptop-only\` $2

## Doors
EOS
}

run() { # $1 = backend, $2 = optional flag (--soft)
  echo "$1" > "$TMP/backend"
  DOTFILES_DIR="$TMP" BACKEND_FILE="$TMP/backend" LAUNCHCTL_BIN="${FAKE_LAUNCHCTL:-$TMP/launchctl}" \
    ARCH_OWN_ROOT="$TMP/own" LAUNCHD_AGENT_DIRS="$TMP/agents $TMP/daemons" bash "$CHECK" ${2:-} 2>&1
}

fails=0
expect() { # name, want-rc, want-substring, got-rc, out
  if [[ "$4" != "$2" ]] || ! grep -qF -- "$3" <<<"$5"; then
    echo "✗ $1 (rc=$4, want $2, want '$3')"; echo "$5"; fails=$((fails + 1))
  else
    echo "✓ $1"
  fi
}

write_map "" ""
out=$(run cache); expect "clean mini map passes" 0 "mapped mini labels exist" $? "$out"

write_map '| `com.jkrumm.gone` | stale row |' ""
out=$(run cache); expect "stale mini row fails" 1 "mapped-but-absent (mini): com.jkrumm.gone" $? "$out"

write_map "" ""
out=$(run cache); expect "MacBook-only label is not asserted on the mini" 0 "mini label" $? "$out"

out=$(run op); expect "MacBook label absent here fails on the MacBook backend" 1 "mapped-but-absent (MacBook): com.jkrumm.laptop-only" $? "$out"

: > "$TMP/agents/com.jkrumm.beta.plist"
write_map "" ""
out=$(run cache); expect "fresh unmapped on-disk label is a WARN, still listed" 0 "com.jkrumm.beta (new, <24h)" $? "$out"
touch -t 202001010000 "$TMP/agents/com.jkrumm.beta.plist"
out=$(run cache); expect "old on-disk label missing from the map fails" 1 "on-disk-but-unmapped: com.jkrumm.beta" $? "$out"
rm "$TMP/agents/com.jkrumm.beta.plist"

# The herdr-core world (com.jkrumm.herdr-core, hc-*) is mapped and live: pass; an unmapped core label still fails.
cat > "$TMP/launchctl-core" <<'EOS'
#!/bin/sh
printf 'PID\tStatus\tLabel\n'
printf -- '-\t0\tcom.jkrumm.alpha\n'
printf -- '-\t0\tcom.jkrumm.herdr-core\n'
printf -- '-\t0\tcom.jkrumm.hc-resume\n'
EOS
chmod +x "$TMP/launchctl-core"
: > "$TMP/agents/com.jkrumm.herdr-core.plist"; : > "$TMP/agents/com.jkrumm.hc-resume.plist"
write_map '| `com.jkrumm.herdr-core` | core |
| `com.jkrumm.hc-resume` | resume |' ""
out=$(FAKE_LAUNCHCTL="$TMP/launchctl-core" run cache); expect "core and hc-resume mapped and live pass" 0 "mapped mini labels exist" $? "$out"
write_map '| `com.jkrumm.hc-resume` | resume |' ""
touch -t 202001010000 "$TMP/agents/com.jkrumm.herdr-core.plist"
out=$(FAKE_LAUNCHCTL="$TMP/launchctl-core" run cache); expect "an old unmapped core label still fails" 1 "com.jkrumm.herdr-core" $? "$out"
touch "$TMP/agents/com.jkrumm.herdr-core.plist"
out=$(FAKE_LAUNCHCTL="$TMP/launchctl-core" run cache); expect "a fresh unmapped loaded label only warns" 0 "loaded-but-unmapped: com.jkrumm.herdr-core (new" $? "$out"
rm "$TMP/agents/com.jkrumm.herdr-core.plist" "$TMP/agents/com.jkrumm.hc-resume.plist"
write_map "" ""

# A label present only in prose, or only as the prefix of another label's row, is NOT mapped.
: > "$TMP/agents/com.jkrumm.prose.plist"; touch -t 202001010000 "$TMP/agents/com.jkrumm.prose.plist"
write_map "" ""
printf 'Prose mentions com.jkrumm.prose without a row.\n' >> "$TMP/docs/architecture.md"
out=$(run cache); rc=$?; expect "a label only in prose is unmapped" 1 "on-disk-but-unmapped: com.jkrumm.prose" "$rc" "$out"
write_map '| `com.jkrumm.prose-liveness` | sibling row only |' ""
out=$(run cache); rc=$?; expect "a label that is only the prefix of another row is unmapped" 1 "on-disk-but-unmapped: com.jkrumm.prose" "$rc" "$out"
: > "$TMP/agents/com.jkrumm.prose-liveness.plist"
write_map '| `com.jkrumm.prose` | real row |
| `com.jkrumm.prose-liveness` | sibling |' ""
out=$(run cache); rc=$?; expect "both rows present pass" 0 "mapped mini labels exist" "$rc" "$out"
rm "$TMP/agents/com.jkrumm.prose.plist" "$TMP/agents/com.jkrumm.prose-liveness.plist"
write_map "" ""

# Fail closed: a renamed section heading must not read as a green pass.
sed -i '' 's/^## LaunchAgents — mini/## Agents — mini/' "$TMP/docs/architecture.md"
out=$(run cache); rc=$?; expect "renamed heading fails closed" 1 "heading renamed?" "$rc" "$out"

# A plist whose filename differs from its Label key counts by its Label.
write_map '| `com.jkrumm.renamed` | label differs from filename |' ""
/usr/libexec/PlistBuddy -c 'Add :Label string com.jkrumm.renamed' "$TMP/agents/other-name.plist" >/dev/null
out=$(run cache); rc=$?; expect "plist matched by Label key, not filename" 0 "mapped mini labels exist" "$rc" "$out"
rm "$TMP/agents/other-name.plist"

# Unknown backend skips the map-to-machine assertion rather than guessing mini.
write_map '| `com.jkrumm.gone` | stale |' ""
out=$(run weird); rc=$?; expect "unknown backend skips the reverse check" 0 "skipping the map-to-machine" "$rc" "$out"

# --soft (make verify): only a label whose plist points into this checkout fails; another owner's
# unmapped label and a stale row are WARN; a renamed heading still fails.
write_map "" ""
: > "$TMP/agents/com.jkrumm.theirs.plist"; touch -t 202001010000 "$TMP/agents/com.jkrumm.theirs.plist"
out=$(run cache); rc=$?; expect "strict: an old unmapped label fails" 1 "on-disk-but-unmapped: com.jkrumm.theirs" "$rc" "$out"
out=$(run cache --soft); rc=$?; expect "soft: another owner's old unmapped label warns" 0 "com.jkrumm.theirs (another owner" "$rc" "$out"
printf '<plist>%s/scripts/x.sh</plist>\n' "$TMP/own" > "$TMP/agents/com.jkrumm.mine.plist"; touch -t 202001010000 "$TMP/agents/com.jkrumm.mine.plist"
out=$(run cache --soft); rc=$?; expect "soft: an unmapped label pointing into this checkout fails" 1 "on-disk-but-unmapped: com.jkrumm.mine" "$rc" "$out"
rm "$TMP/agents/com.jkrumm.mine.plist" "$TMP/agents/com.jkrumm.theirs.plist"
write_map '| `com.jkrumm.gone` | stale row |' ""
out=$(run cache --soft); rc=$?; expect "soft: a stale row warns" 0 "mapped-but-absent (mini): com.jkrumm.gone" "$rc" "$out"
write_map "" ""
sed -i '' 's/^## LaunchAgents — mini/## Agents — mini/' "$TMP/docs/architecture.md"
out=$(run cache --soft); rc=$?; expect "soft: a renamed heading still fails closed" 1 "heading renamed?" "$rc" "$out"

# Hermes's per-run gateway jobs are exempt: each run registers a new hash and Hermes removes the finished ones.
write_map "" ""
cat > "$TMP/launchctl-hermes" <<'EOS'
#!/bin/sh
printf 'PID\tStatus\tLabel\n'
printf -- '-\t0\tcom.jkrumm.alpha\n'
printf -- '-\t0\tcom.nousresearch.hermes.runtime.8902c3a86c2e\n'
EOS
chmod +x "$TMP/launchctl-hermes"
out=$(FAKE_LAUNCHCTL="$TMP/launchctl-hermes" run cache); expect "hermes per-run runtime label is exempt" 0 "mapped mini labels exist" $? "$out"
sed -i '' 's/hermes.runtime.8902c3a86c2e/hermes.gateway/' "$TMP/launchctl-hermes"
out=$(FAKE_LAUNCHCTL="$TMP/launchctl-hermes" run cache); expect "other com.nousresearch labels still fail" 1 "loaded-but-unmapped: com.nousresearch.hermes.gateway" $? "$out"

# launchctl with no output (no GUI session) fails closed.
printf '#!/bin/sh\nexit 1\n' > "$TMP/launchctl"
out=$(run cache); rc=$?; expect "empty launchctl fails closed" 1 "no GUI session" "$rc" "$out"

[[ $fails -eq 0 ]] && echo "architecture-check: all passed" || { echo "architecture-check: $fails failed"; exit 1; }
