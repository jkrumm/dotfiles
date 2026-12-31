---
name: repo-standards
description: "How a repo under ~/SourceRoot is set up to ship: its class (config, host, service, product), the Makefile contract (check, check-fast, deploy, verify, version, doctor), the project.yaml choices the schema leaves open, push or pull request, the CI workflow, its steps and their hosts, deploy on every merge, and versioned releases whose notes are written with each change (changie fragments). Use when creating a repo, changing project.yaml, a CI workflow or step, a Bun pin or bun check/lint/fmt, a deploy or release script, a changelog, or when asked to align a repo with the standards."
---

# Repo standards

One way to ship across the repos: the same targets, gates and release files everywhere. `factory project schema` is the authority on `project.yaml` keys and a repo's `AGENTS.md` on its own recipe; this page holds the choices between them. A line that does not fit a repo is a finding: "When it does not fit".

## The class decides

| Class | What leaves the repo | `deploy.mode` | Release |
|-|-|-|-|
| Config or data (brain, dotfiles-private) | nothing | `none` | none |
| Host (dotfiles, homelab, vps, home) | files applied to a machine | `make` | none |
| Service (argo, modelpick, email-gateway) | one running instance | `make` | none: the live sha is the version |
| Product (basalt-ui, rollhook, ntfy-mac, the Mac apps of iris and shutterflow) | versioned artifacts someone installs | that of its instance, else `none` | versioned, with notes |

A repo can be two (free-planning-poker, iris: an instance and an artifact); each part follows its row.

## Where a deploy goes

- A frontend deploys to Cloudflare Workers through Alchemy. The standard is the cloudflare
  skill's `deploy-alchemy.md`. Its `make deploy` still releases `origin/master`, and `make version` still reads the live sha.
- A server deploys through Rollhook or runs on the mini (`mini-service`).

## Makefile contract

Every repo with a `project.yaml` answers these targets with these meanings, so nobody reads a recipe to ship:

- `make check`: the whole gate and the command CI runs. Its exit code is the verdict.
- `make check-fast`: only with `checks:` tiers. Static checks and the tests the branch touches, a median under 90 seconds.
- `make deploy`: releases `origin/master`, never the working tree, whatever checkout it is called from, and returns when
  the new version serves. Where a push deploys (GitHub Actions and RollHook) it waits for that rollout.
- `make verify`: a read-only probe of the live system that exits 0 only when it serves.
- `make version`: prints the commit sha that is live, so the Watch can prove what runs.
- `make doctor`: only when the host can lack something (a toolchain, a simulator, a volume). Read-only, seconds.
- `make release` and `make release-dry`: products only; ntfy-mac, cut by its Release workflow, has `make release-dry` and no `make release`.

A `deploy` target that only prints instructions breaks the contract (mode `none`, no live merge): make it deploy and add `make version`.

## project.yaml: the open choices

- **`deploy.mode`**: `make` whenever `make version` can read the live sha, also where a push deploys, because proof of the
  deployed sha is worth more than `auto`'s timed probe. `auto` only where nothing can read the version. `none` only for a
  repo with no instance.
- **`steps`**: before shipping a new repo or a changed `project.yaml`, check that every step is named, that each
  `where: mini` has its `why`, and that one step is proven on a step host
  (`FACTORY_SLOT_HOST=<host> factory slot run --name "<repo> <step>" -- make <target>`). `ci.md` rule 11.
- **`hold`**: `0m` when `make deploy` returns after the rollout; a pipeline's length only where it cannot wait for it.
- **`ship`**: `pr` exactly for the repos in dotfiles `config/pr-required-repos.json`, and the two files agree. A repo
  belongs there when a red default branch reaches someone else (a published package, an image others pull) or its merges
  must be proven on the exact head. Every other repo ships by push. One rule in the list is enough.
- **`checks`**: tiers only when `make check` is too heavy for every lead to run (minutes, a browser, xcodebuild).
  `ci: true` gates a merge only together with `ship: pr`. With push, CI runs after the push and a red head files its own
  fix, so the comment beside it says "CI after the push", never "CI gates".
- **`leads`, lane caps, `slots`, `budgets`**: the owner's settings; a change needs a measured figure in the comment beside it (schema page, "Choosing the values").
- **Comments**: a value that differs from the default has its reason on its line; a document it cites must exist.

Run `factory project check` before pushing a change to the file; it must print no warning.

## Git

- The default branch is `master`. Commits are conventional (`/commit`).
- A push repo: rebase onto `origin/master`, run the gate, push. No branch outlives its change.
- A pull request repo: one pull request per Issue, merged by the lead once CI is green on its head; the pull request proves the change, it does not wait for a person.
- Every merge to master goes live: a service or host by `make deploy` or its push pipeline, in the same piece of work. Production never waits for a release; a release is only how a product's version reaches the people who install it.

## Toolchain: one Bun

One Bun, 1.5.0 (checked 2026-12-19).

- **Pin.** `"packageManager": "bun@1.5.0"`; `@types/bun` (or `bun-types`) exact at the same version. CI reads it: `oven-sh/setup-bun` with `bun-version-file: package.json`, as basalt-server's check does (`.bun-version` only without a package.json). Never `latest`, `1` or `1.4`. A Dockerfile base `oven/bun:<pin>` only where CI builds and runs that image: a rollback-only Dockerfile proves nothing, so the ship note says so.
- **Fresh release.** Bun's release-age hold refuses a young release. `@types/bun` and `bun-types` are third-party: exempt them on the one command, never in bunfig.toml: `bun add -d -E @types/bun@<pin> --minimum-release-age-excludes=@types/bun,bun-types`; the lockfile then installs without the flag. bunfig.toml's `[install] minimumReleaseAgeExcludes` lists only our own `basalt-*`, every one the repo uses: the key replaces the global list.
- **Static checks** take `--no-script`; without it Bun runs the package script of that name, and a `lint` script calling `bun lint` never ends before 1.5. `bun check --no-script` (tsconfig.json), `bun lint --no-script --type-aware --deny-warnings` (native oxlint; .oxlintrc.json), `bun fmt --no-script --check` (replaces oxfmt; oxfmt.config.ts). The configs stay.
- **Order.** Installs and static checks run first, outside `factory slot run`; the slot holds tests, builds and browsers. `make check` installs first: a bare `bun check` without node_modules fails TS2688 and TS6053.

| Tool | Stays for | Goes when |
|-|-|-|
| typescript, astro check, tsc 6 declarations | editor, Astro, basalt-ui | a Bun language server, an Astro TS 7.1 mapper |
| oxlint, oxlint-tsgolint, @effect/tsgo | Effect lint (argo, free-planning-poker, agent-workflows, basalt-server): Bun stops on `effecttsgo` | `bun lint` runs it |
| .oxlintrc*.json, oxfmt configs | Bun reads them | bunfig `[lint]` extends a package |
| Vitest | basalt-ui browser tier, rollhook e2e | browser mode, globalSetup in `bun test` |
| ESLint | torrent-app, raycast, basalt-ui RuleTester | none planned |
| bun compile, build --dts | experimental | the owner's call |
| croner | startJob has no tz | a tz option |

## CI

Before writing or changing a workflow, a check tier, a test step, a gate script, a poll or a CLI's startup, read `ci.md` beside this file (triggers, runners, timeouts, shards, caches, JUnit, what keeps a step cheap).

## Releases and release notes

Before touching a release script, changelog, appcast or update manifest, or on a product's first release, read `release.md` beside this file. The rule that changes daily work: a change a user can notice adds one changie fragment in the same commit; no release text is derived from commit subjects.

## When it does not fit

These standards are read off the repos where they work, so a misfit changes the standard. Do what fits the repo, say so in
the ship note, and report it once:
`factory signal file --from agent:<repo> --repo dotfiles --title "repo-standards: <the line> does not fit <repo>" --text "<what you did instead and why>"`.
Never bend a repo to a line that costs it something, and never leave a deviation silent.
