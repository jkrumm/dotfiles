# CI workflows

Read before writing or changing a workflow, a check tier or a test step. Each rule names the repo where it is proven; read
that file instead of inventing a variant.

## Measure first

`factory read throughput --format json`, `.project[]`: per repo the CI p50 and p90, red runs, the merge window's wait and the
split of a lead's time into turn, step, slot wait, merge lock and CI. Work on the largest share. A workflow that looks slow
is often not what the Issues wait for: in most repos the merge window or the host's memory binds first.

`factory read machine-use --format json` splits the hours by machine. Before adding a step, a shard or a runner, read it and `~/SourceRoot/software-factory/docs/ci-patterns.md` (the measured figures).

Hosted runners are one pool for all the owner's public repos, capped per plan (`docs.github.com/en/actions/reference/limits`),
and that read does not show the wait for a runner. Read it with `gh run view <id> --json jobs`: a job without `needs` that
starts minutes after its run was queued. Under the cap, runner-minutes per change decide how long every repo waits: a
shard added to one suite shortens that run and lengthens all the others.

**CI cost.** Before adding a job, a shard or a suite, read runner minutes per shipped change
(`factory read ci --repo <name> --format plain`, `min each`) and say in the pull request (a push repo: the commit message)
what it adds. A repeated proof (a master push that carries the tree of a green pull request head) and a job the change
cannot reach go first, then shard.

## Rules

1. **One gate, one command.** The check workflow runs `make check` or its shards. A step CI runs that `make check` lacks is
   a gate a lead cannot reproduce on its branch.
2. **Triggers.** `pull_request` and `push: branches: [master]`. A repo that ships by push needs the push trigger: with
   `pull_request` alone the gate never sees what ships.
3. **Runner.** A public repo runs hosted; a macOS job pins its image (`macos-26`), because `macos-latest` moves to a new
   Xcode without a commit. A private repo runs on `runs-on: [self-hosted, vps]`, because hosted minutes run out. Never the
   self-hosted runner for a public repo: a fork's pull request would run on it.
4. **Concurrency.** A check workflow: one group per ref and `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`,
   so a new push to a pull request cancels its stale run and every master commit keeps its verdict. A deploy or release
   workflow: one group and `cancel-in-progress: false`, since a cancelled rollout leaves the host between two versions.
5. **`timeout-minutes` on every job**, about twice its p90. Without one a hung job holds its runner, and the merge window
   behind it, for GitHub's six hours.
6. **Actions pinned** to a commit sha with the version in a comment; a comment that dates the pin moves with the sha. The Bun
   pin is `oven-sh/setup-bun@0c5077e51419868618aeaa5fe8019c62421857d6 # v2.2.0`, the sha basalt-server's check uses. The hygiene `ci`
   probe checks pins, the private-repo runner and that a `checks.ci: true` repo's workflow runs the named target.
7. **No `paths:` on a workflow whose check a merge waits for.** A workflow a path filter skips leaves that check pending.
   Decide inside the workflow which jobs a change needs (free-planning-poker `.github/workflows/ci.yml`). `paths:` is right
   on a deploy workflow and on a check nothing waits for.
8. **Shards prove their sum.** Split a suite over a matrix only with a last job that proves the shards together ran every
   test (basalt-ui `ci.yml`, job `ci`, and `scripts/check-layout-shards.ts`). Plan shards by measured seconds when files
   differ in length (software-factory `scripts/shard.ts`). That last job, named `ci`, `needs` every other job and is the
   one check a merge waits for.
9. **Caches.** Key a dependency or build cache on the lockfile. A pull request run reads master's cache and saves none; a
   master run saves (iris `.github/actions/apple`). An image build reads and writes the layer cache (rollhook `ci.yml`,
   `cache-from: type=gha`). Before adding a cache, sum the checkout, install and cache steps of a run: under a tenth of
   its runner-minutes, leave it, since restoring and saving a cache costs time too. Cache `~/.cache/ms-playwright` by
   Playwright version and install the browser only on a miss, without `--with-deps`: an apt step took 6 min 40 s on one
   free-planning-poker shard (commit `6b8d0c0`).
10. **Tiers: the local tier selects, CI proves.** When the gate takes minutes or needs a browser or Xcode, split it:
    `checks: { fast: make check-fast, full: make check, ci: true }`. The fast tier runs only what the branch's changes
    reach (agent-workflows `packages/testing/src/fast-tier.ts`, basalt-ui `scripts/matrix-select.ts` over the import graph,
    shutterflow `make check-changed`). CI stays the full gate, because it is the one run behind that selection; in CI skip
    whole areas a change cannot touch (rule 7), not single tests. A docs-only lane saves little: such changes were 5 to 15
    percent of merged pull requests where counted. For a Bun unit tier use `bun test --parallel=4 --timeout=30000`: each
    file has a fresh global and writes only to its own temporary directory. Four workers share the host with other leads;
    use the timeout flag because Bun 1.4.2 to 1.5.0 ignore the `[test] timeout` key in bunfig.toml (re-tested on 1.5.0,
    2026-12-19: a 600 ms test under a 100 ms key passed). Free-planning-poker fell from 53 s to 24 s (65 files, loaded mini); basalt-server from 105–119 s to 36–38 s (45 files, coverage on).
11. **Every step runs off the mini by default.** The mini is the host Issues queue for, and the factory admits every
    followed repo with a committed `project.yaml` to its step hosts; work repos stay on the mini. A step that passes in the
    step image (schema page, "steps"; green on `ubuntu-latest` is not that proof) says `steps.<name>.remote: true`. One
    that stays says `where: mini` with a `why` (`steps.defaults` for a whole repo), as for a step that needs a Mac, a secret
    or a mini service. A step that says neither is learned on trial (software-factory `docs/operations.md`, "Steps off the
    mini").
12. **JUnit.** Every test step writes JUnit files into `$FACTORY_JUNIT_DIR` when that variable is set (schema page, "Test
    results"; a script runner too: basalt-ui's `unit-fast` left no row). Without them the factory cannot measure a repo's flake rate or its failed-run minutes.
13. **A release commit carries `[skip ci]`**, or the release triggers the gate it just passed. The exception is a push that builds `CHANGELOG.md` onto a site (release.md, cutting a release, item 6).
14. **Apple.** Every xcodebuild, archive or simulator run goes through the shared Apple slot (skill `apple-signing`).

## Cheap steps

Figures: CPU seconds on the mini, prototypes of 2026-12-22. `/review` holds each line.

- **A test run migrates one database, empties and reuses it, never on the host's server.** For 30 resets: `DELETE` 0.25 s,
  `TRUNCATE` 1.5, a template copy 3.2, a migration 4.5. Copy a template only where the schema differs.
- **A CLI loads a command's module when it runs:** one CLI's start fell from 400 to 75 CPU ms, and its tests start it often.
- **A gate parses the tree once:** three generators parsing apart took 24 s, one process 12.
- **A test that installs packages runs locally only when its subject changed, in CI always:** always-on files of 3 to 21 s
  each ran on every commit of a suite that cost 33 CPU hours a week.
- **A poll never repeats work whose input did not change:** a stamp check took one sync pass from 2.7 s to 0.3.
- **A slot step is named `<project> <step>`** (`factory slot run --name`): the ledger and `steps:` are keyed by it (a naming rule, no figure).

## A new repo's check workflow

Copy the smallest proven one and change the commands: iris `.github/workflows/check.yml` for a Bun service,
walkingpad-mac `.github/workflows/ci.yml` for a Mac app, free-planning-poker `ci.yml` for a monorepo with lanes and shards.

Copy these Makefile macros, passing the step name as `$(1)`. They stay copies because `node_modules` cannot be included
before install:

```make
slot = $(if $(shell command -v factory 2>/dev/null),factory slot run --name "<repo> $(1)" --,)
JUNIT = $(if $(FACTORY_JUNIT_DIR),--reporter=junit --reporter-outfile=$(FACTORY_JUNIT_DIR)/$(1).xml)
```
