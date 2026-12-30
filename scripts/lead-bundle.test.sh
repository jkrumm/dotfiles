#!/bin/bash
# Hermetic suite for lead-bundle.sh: a fixture checkout holding the real Makefile and settings template, and a fake
# software-factory checkout.
set -u

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/lead-bundle-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { # <name> <command...>
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "    ✓ $name"; else echo "    ✗ $name"; fails=$((fails + 1)); fi
}
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }

src="$tmp/repo" factory="$tmp/factory" out="$tmp/out"
mkdir -p "$src/scripts" "$src/config/output-styles" "$src/hooks" "$src/skills/demo" "$src/agents" "$src/rules" \
  "$factory/integrations/claude-code"
cp "$repo/Makefile" "$src/"
cp "$repo/scripts/lead-bundle.sh" "$repo/scripts/lead-link-account.sh" "$src/scripts/"
cp "$repo/config/settings.template.json" "$src/config/"
for f in config/global.CLAUDE.md config/output-styles/Direct.md skills/demo/SKILL.md skills/AGENTS.md agents/a.md \
  rules/attribution.md hooks/bash-guard.ts hooks/bash-guard.test.ts hooks/machine-role.ts hooks/hc-session-label.ts \
  hooks/hermes-notify.ts; do
  echo "$f" >"$src/$f"
done
chmod 700 "$src/hooks/bash-guard.ts"
chmod 600 "$src/rules/attribution.md"
git -C "$src" init -q && git -C "$src" add -A
echo untracked >"$src/skills/demo/untracked.md"
cat >"$factory/integrations/claude-code/hooks.json" <<'JSON'
{ "hooks": { "Stop": [ { "hooks": [ { "type": "command", "command": "factory hook stop", "timeout": 5 } ] } ] } }
JSON

bundle="$out/claude"
ok "bundle builds" bash "$src/scripts/lead-bundle.sh" "$out" --factory "$factory"
ok "an untracked skill file is left out" absent "$bundle/skills/demo/untracked.md"
ok "a hook test is left out" absent "$bundle/hooks/bash-guard.test.ts"
for h in machine-role hc-session-label hermes-notify; do ok "the $h hook is left out" absent "$bundle/hooks/$h.ts"; done
for f in CLAUDE.md rules/attribution.md output-styles/Direct.md skills/demo/SKILL.md agents/a.md; do
  ok "holds $f" test -f "$bundle/$f"
done
ok "a hook stays executable" test -x "$bundle/hooks/bash-guard.ts"
ok "a private file is readable by others" test -n "$(find "$bundle/rules/attribution.md" -perm -004)"
settings="$bundle/settings.json"
ok "settings.json parses" jq -e . "$settings"
ok "settings.json names bash-guard.ts" jq -e 'any(.. | strings; contains("bash-guard.ts"))' "$settings"
ok "settings.json holds factory hook stop" jq -e 'any(.. | strings; contains("factory hook stop"))' "$settings"
ok "no dropped name in any string" jq -e '[.. | strings, (objects | keys[])
  | select(test("hermes-notify|machine-role|hc-session-label|claude-appearance|statusline"; "i"))] == []' "$settings"

account="$tmp/account"
ok "link-account into an empty dir" "$bundle/link-account" "$account"
for f in settings.json hooks/bash-guard.ts skills/demo/SKILL.md CLAUDE.md rules/attribution.md; do
  ok "the account resolves $f" test -f "$account/$f"
done
ok "link-account runs again" "$bundle/link-account" "$account"
ok "a second run adds no link inside the bundle" absent "$bundle/hooks/hooks"
mkdir -p "$tmp/used/skills"
ok "link-account refuses a real directory" bash -c '! "$1" "$2"' _ "$bundle/link-account" "$tmp/used"

echo stale >"$bundle/stale"
ok "a second build succeeds" bash "$src/scripts/lead-bundle.sh" "$out" --factory "$factory"
ok "a second build starts from nothing" absent "$bundle/stale"

ok "a missing factory checkout fails" bash -c '! bash "$1" "$2" --factory "$3"' _ "$src/scripts/lead-bundle.sh" "$tmp/none" "$tmp/nowhere"
ok "and writes nothing" absent "$tmp/none"
rm "$src/rules/attribution.md"
ok "a missing input fails" bash -c '! bash "$1" "$2" --factory "$3"' _ "$src/scripts/lead-bundle.sh" "$tmp/none" "$factory"
ok "and writes nothing either" absent "$tmp/none"

[ "$fails" -eq 0 ] || { echo "  ✗ lead-bundle-test: $fails failed"; exit 1; }
echo "  ✓ lead-bundle-test"
