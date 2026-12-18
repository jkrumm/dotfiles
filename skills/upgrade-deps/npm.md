# npm and bun project upgrades

Six phases, run from the project root. Never `cd` into a subfolder: the lockfile and workspace detection read the root.
Supply-chain reasoning for every step: `rules/dependency-hygiene.md`.

Keep git, `npm-check-updates` (ncu), the install and the talking to the owner in the main thread. Route the heavy work out:
major-version research goes to `/research`, validation to `agw check`, so only a structured result returns.

## Pre-flight

Run `git status --porcelain`. Any output means uncommitted changes: stop and tell the owner to commit or stash first, because
an upgrade diff mixed with other edits cannot be reviewed or reverted.

## Phase 1: detect

The lockfile in the root names the package manager: `bun.lock` or `bun.lockb` is bun, `package-lock.json` npm, `yarn.lock`
yarn, `pnpm-lock.yaml` pnpm. A `"workspaces"` key in `package.json` (`grep -q '"workspaces"' package.json`) makes it a
workspace, which takes `--deep` in every ncu call.

## Phase 2: check outdated

```bash
npx npm-check-updates [--deep] [--packageManager bun]
```

Report the counts as patch (safe), minor (generally safe) and major (research required), list each major as `name: old → new`,
and ask whether to research the majors.

## Phase 3: research majors

For each major, run `/research` with a question like `<package> <old> to <new> migration: breaking changes, required code
changes, peer dependency changes, migration guide`. Never research a major from memory. Report per package: risk (low, medium,
high), the breaking changes, the files affected, the peer dependencies to move. Then ask which scope to proceed with: patch and
minor only, those plus low-risk majors, or all with code changes.

## Phase 4: upgrade one package at a time

Never a tree-wide `--target minor -u`, `bun update` or `npm update`: the mass-update reflex is what supply-chain attacks count
on, and the release-age cooldown (`~/.bunfig.toml` → `minimumReleaseAge`) only protects an install that was chosen. Name each
package, keep the exact-version pin, and install after each one so a break is attributable:

```bash
# patch / minor, per package, in the order of the plan
npx npm-check-updates -u --target minor <package> [--packageManager bun] && [npm|bun] install

# major, only after research confirmed the migration
npx npm-check-updates -u <package> [--packageManager bun] && [npm|bun] install
```

## Phase 5: validate

Run `agw check --cwd <repo root> --format json` (format, lint, typecheck, build; exit 0 means the run finished, so read `output.passed`). Never run `dev`, `start`, `serve` or any command that starts a server: the owner
validates running apps. On a failure, report which step failed with its error, suggest a fix and do not commit.

## Phase 6: commit

```bash
git add package.json package-lock.json bun.lock 2>/dev/null
git add "**/package.json" 2>/dev/null   # workspaces
git commit -m "chore: upgrade <package1>, <package2>"      # always the package names
git commit -m "chore: upgrade <package> to v<version>"      # a major
```
