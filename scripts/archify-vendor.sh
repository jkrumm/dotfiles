#!/usr/bin/env bash
# Vendored archify: update from upstream, keep our changes as one patch.
#
#   archify-vendor.sh update [<tag>]   replace skills/archify and skills/archify-pr with upstream <tag> (default:
#                                      stable manifest), re-apply config/archify/basalt.patch, fail if it no longer applies
#   archify-vendor.sh apply            re-apply the patch to an unpatched tree (and rebuild the validators)
#   archify-vendor.sh save             rewrite the patch as (pristine upstream at .upstream-ref) -> (tree)
#   archify-vendor.sh check            exit 1 unless archify is upstream plus the patch and archify-pr is upstream (hermetic)
#   archify-vendor.sh test             check + render and export basalt diagrams, run archify-pr preflight on a scratch repo
#
# Docs: skills/AGENTS.md §archify.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL="$ROOT/skills/archify"
PR_SKILL="$ROOT/skills/archify-pr" # companion, vendored unpatched; its wrapper runs ../archify/bin/archify.mjs
PATCH="$ROOT/config/archify/basalt.patch"
REPO="https://github.com/tt-a1i/archify"
MANIFEST="https://tt-a1i.github.io/archify/skill-updates/archify/stable.json"
# Trimmed on purpose: pre-rendered example HTML (12 MB), the lockfile, OS litter. The CLI reads none of it.
EXCLUDES=(--exclude '/examples/*.html' --exclude '/package-lock.json' --exclude '.DS_Store' --exclude node_modules)

die() { echo "archify-vendor: $*" >&2; exit 1; }

fetch_upstream() { # <tag> <dest> — shallow clone of the tag, prints the commit
  git clone -q --depth 1 --branch "$1" "$REPO" "$2/src" 2>/dev/null || die "cannot clone $REPO at $1"
  git -C "$2/src" rev-parse HEAD
}

# The patch never carries the generated validators (a 2 MB line diff): they are rebuilt from the
# patched schemas with ajv, installed into a scratch copy so the repo gains no node_modules.
GENERATED=renderers/shared/generated-validators.mjs
EXCLUDES+=(--exclude "/$GENERATED")

regen_validators() {
  local tmp; tmp="$(mktemp -d)"
  rsync -a "$SKILL/" "$tmp/skill/"
  (cd "$tmp/skill" && npm install --no-save --no-audit --no-fund --silent ajv@8.17.1 \
    && node scripts/generate-validators.mjs >/dev/null) || { rm -rf "$tmp"; die "validator regeneration failed (needs npm and network)"; }
  cp "$tmp/skill/$GENERATED" "$SKILL/$GENERATED"
  rm -rf "$tmp"
}

# One digest of a tree as vendored: the files the patch can touch, without the generated validators
# and the ref file. `.upstream-ref` line 2 holds the digest of the pristine upstream tree, which is
# what lets `check` prove that (tree - patch) is exactly upstream, so no edit outside the patch hides.
tree_digest() { # <dir>
  local tmp; tmp="$(mktemp -d)"
  rsync -a "${EXCLUDES[@]}" --exclude /.upstream-ref "$1/" "$tmp/"
  (cd "$tmp" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 "$f"; done | shasum -a 256 | cut -d' ' -f1)
  rm -rf "$tmp"
}

write_ref() { # <sha> <pristine digest> [skill dir]
  printf '%s\n%s\n' "$1" "$2" > "${3:-$SKILL}/.upstream-ref"
}

# patch paths are relative to the skill dir (a/…, b/…), applied from the repo root with --directory
apply_patch() {
  [ -s "$PATCH" ] || die "missing $PATCH"
  local err
  err="$(git -C "$ROOT" apply --check --directory=skills/archify "$PATCH" 2>&1)" \
    || die "basalt.patch no longer applies to the vendored tree: re-do the change by hand in skills/archify, then 'make archify-patch-save'
$err"
  git -C "$ROOT" apply --directory=skills/archify "$PATCH"
  regen_validators
}

cmd="${1:-}"
case "$cmd" in
  update)
    tag="${2:-}"
    if [ -z "$tag" ]; then
      ver="$(curl -fsS --max-time 20 "$MANIFEST" | jq -r '.version')" || die "cannot read $MANIFEST"
      tag="v$ver"
    fi
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    sha="$(fetch_upstream "$tag" "$tmp")"
    rsync -a --delete "${EXCLUDES[@]}" "$tmp/src/archify/" "$SKILL/"
    write_ref "$sha" "$(tree_digest "$SKILL")"
    rsync -a --delete "${EXCLUDES[@]}" "$tmp/src/archify-pr/" "$PR_SKILL/"
    write_ref "$sha" "$(tree_digest "$PR_SKILL")" "$PR_SKILL"
    echo "vendored archify and archify-pr $tag ($sha)"
    apply_patch
    echo "basalt.patch applied"
    ;;
  apply)
    apply_patch
    ;;
  save)
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    sha="$(head -n1 "$SKILL/.upstream-ref" | tr -d '[:space:]')"
    git clone -q "$REPO" "$tmp/src" 2>/dev/null || die "cannot clone $REPO"
    git -C "$tmp/src" checkout -q "$sha" || die "ref $sha not found upstream"
    mkdir -p "$tmp/a" "$tmp/b"
    rsync -a "${EXCLUDES[@]}" "$tmp/src/archify/" "$tmp/a/"
    rsync -a "${EXCLUDES[@]}" --exclude /.upstream-ref "$SKILL/" "$tmp/b/"
    mkdir -p "$(dirname "$PATCH")"
    (cd "$tmp" && git diff --no-index --no-color a b || true) \
      | sed -e 's|^diff --git a/[ab]/|diff --git a/|; s| b/[ab]/| b/|; s|^--- a/a/|--- a/|; s|^+++ b/b/|+++ b/|' > "$PATCH"
    [ -s "$PATCH" ] || die "tree equals upstream: nothing to save"
    write_ref "$sha" "$(tree_digest "$tmp/a")"
    echo "saved $PATCH ($(wc -l < "$PATCH") lines)"
    ;;
  check)
    [ -s "$PATCH" ] || die "missing $PATCH"
    want="$(sed -n 2p "$SKILL/.upstream-ref")"
    [ -n "$want" ] || die "$SKILL/.upstream-ref has no upstream digest on line 2: run 'make archify-patch-save'"
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    rsync -a "${EXCLUDES[@]}" --exclude /.upstream-ref "$SKILL/" "$tmp/tree/"
    # tree minus patch must be exactly the pristine upstream tree
    err="$(cd "$tmp/tree" && git apply --reverse "$PATCH" 2>&1)" \
      || die "skills/archify does not carry basalt.patch: edit the skill, then 'make archify-patch-save' (or 'make archify-update' after an upstream bump)
$err"
    [ "$(tree_digest "$tmp/tree")" = "$want" ] \
      || die "skills/archify differs from upstream + basalt.patch (an edit outside the patch, or a stale patch): 'make archify-patch-save' records it, 'make archify-update' discards it"
    [ "$(sed -n 1p "$PR_SKILL/.upstream-ref")" = "$(sed -n 1p "$SKILL/.upstream-ref")" ] \
      || die "skills/archify-pr is not from the same upstream commit as skills/archify: 'make archify-update'"
    [ "$(tree_digest "$PR_SKILL")" = "$(sed -n 2p "$PR_SKILL/.upstream-ref")" ] \
      || die "skills/archify-pr differs from upstream (it carries no patch): 'make archify-update' discards the edit"
    echo "archify: the vendored tree is upstream plus basalt.patch, archify-pr is upstream, exactly"
    ;;
  test)
    "${BASH_SOURCE[0]}" check
    export ARCHIFY_UPDATE_CHECK_DISABLED=1 # deliver otherwise asks the network for a newer release
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    for type in architecture workflow; do
      spec="$(ls "$SKILL"/examples/*."$type".json | head -1)"
      jq '.meta.visual_preset = "basalt"' "$spec" > "$tmp/$type.json"
      node "$SKILL/bin/archify.mjs" deliver "$type" "$tmp/$type.json" "$tmp/$type.html" --quality showcase --json >/dev/null \
        || die "basalt $type does not validate and render"
      grep -q 'data-preset="basalt"' "$tmp/$type.html" || die "basalt $type: no data-preset=basalt in the output"
      grep -q 'id="basalt-tokens"' "$tmp/$type.html" || die "basalt $type: tokens not inlined"
      grep -q -- '--basalt-canvas' "$tmp/$type.html" || die "basalt $type: --basalt-* tokens missing"
    done
    # a static SVG has no page to supply the tokens: the bake resolves them per theme
    jq '.meta.visual_preset = "basalt"' "$(ls "$SKILL"/examples/*.architecture.json | head -1)" > "$tmp/s.json"
    node "$SKILL/bin/archify.mjs" export-svg architecture "$tmp/s.json" "$tmp/s.svg" --json >/dev/null || die "basalt export-svg failed"
    for pair in light:--basalt-canvas dark:--basalt-canvas; do
      theme="${pair%%:*}"
      canvas="$(sed -n "/data-theme=.$theme./,/}/s/.*${pair#*:}: *\(#[0-9a-fA-F]*\);.*/\1/p" "$SKILL/assets/basalt-tokens.css" | head -1)"
      [ -n "$canvas" ] || die "no $theme canvas in basalt-tokens.css"
      grep -q "class=\"archify-bake-background\"[^>]*fill=\"$canvas\"" "$tmp/s-$theme.svg" || die "basalt export-svg ($theme): background is not the basalt canvas"
    done
    # the story player carries its own palette per preset
    jq -n '{schema_version: 1, title: "basalt", views: [{id: "a", type: "architecture", input: "s.json"}],
      steps: [{view: "a", title: "t", body: "b", focus: ["request"]}]}' > "$tmp/story.json"
    jq -e '.components[] | select(.id == "request")' "$tmp/s.json" >/dev/null || die "story test: the example lost its 'request' component"
    node "$SKILL/bin/archify.mjs" story stage "$tmp/story.json" "$tmp/stage.html" >/dev/null || die "basalt story stage failed"
    grep -q 'html\[data-theme="dark"\]\[data-preset="basalt"\]{' "$tmp/stage.html" || die "basalt story stage: no stage palette"
    grep -q 'svg\[data-story-switchable\]\[data-theme="dark"\]\[data-preset="basalt"\]{' "$tmp/stage.html" || die "basalt story stage: no diagram palette"
    # compare builds its own page from the artifact's stylesheet; only its outer block counts, the
    # Before/After iframes carry the tokens either way
    jq '.meta.visual_preset = "basalt"' "$SKILL/examples/checkout-platform.base.architecture.json" > "$tmp/base.json"
    jq '.meta.visual_preset = "basalt"' "$SKILL/examples/checkout-platform.head.architecture.json" > "$tmp/head.json"
    node "$SKILL/bin/archify.mjs" compare architecture "$tmp/base.json" "$tmp/head.json" "$tmp/delta.html" --json >/dev/null \
      || die "basalt compare failed"
    sed -n '/^<style>$/,/^<\/style>/p' "$tmp/delta.html" > "$tmp/delta.css"
    grep -q -- '--basalt-canvas: *#' "$tmp/delta.css" || die "basalt compare: the Delta page does not define the --basalt-* tokens"
    # another preset must stay free of the tokens
    jq '.meta.visual_preset = "classic"' "$(ls "$SKILL"/examples/*.architecture.json | head -1)" > "$tmp/c.json"
    node "$SKILL/bin/archify.mjs" deliver architecture "$tmp/c.json" "$tmp/c.html" --json >/dev/null || die "classic render failed"
    ! grep -q 'id="basalt-tokens"' "$tmp/c.html" || die "classic output carries the basalt tokens"
    # archify-pr finds the core skill as its sibling: an empty HOME leaves no installed copy to fall back on
    git -C "$tmp" init -q -b main repo
    git -C "$tmp/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
    env -u ARCHIFY_BIN HOME="$tmp" node "$PR_SKILL/bin/archify-pr.mjs" pr preflight --repo-root "$tmp/repo" --base HEAD --json >/dev/null \
      || die "archify-pr preflight does not run through skills/archify"
    echo "archify: basalt preset renders (architecture, workflow, SVG export, story stage, compare); classic is untouched; archify-pr resolves the core"
    ;;
  *)
    sed -n '2,11p' "${BASH_SOURCE[0]}" >&2
    exit 2
    ;;
esac
