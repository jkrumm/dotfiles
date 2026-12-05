---
name: repo-standards
description: "How a repo under ~/SourceRoot is set up to ship: its class (config, host, service, product), the Makefile contract (check, check-fast, deploy, verify, version, doctor), the project.yaml choices the schema leaves open, push or pull request, the CI workflow shape, deploy on every merge, and versioned releases whose notes are written with each change (changie fragments). Use when creating a repo, writing or changing project.yaml, a CI workflow, a deploy or release script, a changelog or release notes, or when asked to align a repo with the standards."
---

# Repo standards

One way to ship across the repos, so a lead or a session meets the same targets, the same gates and the same release files
everywhere. `factory project schema` is the authority on every `project.yaml` key, and a repo's `AGENTS.md` on its own recipe;
this page holds the choices between them. A line that does not fit a repo is a finding, not an order: "When it does not fit".

## The class decides

| Class | What leaves the repo | `deploy.mode` | Release |
|-|-|-|-|
| Config or data (brain, dotfiles-private) | nothing | `none` | none |
| Host (dotfiles, homelab, vps, home) | files applied to a machine | `make` | none |
| Service (argo, modelpick, email-gateway) | one running instance | `make` | none: the live sha is the version |
| Product (basalt-ui, rollhook, ntfy-mac, the Mac apps of iris and shutterflow) | versioned artifacts someone installs | that of its instance, else `none` | versioned, with notes |

A repo can be two: free-planning-poker and iris run an instance and publish an artifact. Each part follows its own row.

## Where a deploy goes

- A frontend (a web app served to browsers) deploys to Cloudflare Workers through Alchemy. The standard is the cloudflare
  skill's `deploy-alchemy.md`. Its `make deploy` still releases `origin/master`, and `make version` still reads the live sha.
- A server (an API or a long-running process) deploys through Rollhook or runs on the mini (`mini-service`).

## Makefile contract

Every repo with a `project.yaml` answers these targets with these meanings, so nobody reads a recipe to ship:

- `make check`: the whole gate and the command CI runs. Its exit code is the verdict.
- `make check-fast`: only with `checks:` tiers. Static checks and the tests the branch touches, a median under 90 seconds.
- `make deploy`: releases `origin/master`, never the working tree, whatever checkout it is called from, and returns when
  the new version serves. Where a push deploys (GitHub Actions and RollHook) it waits for that rollout.
- `make verify`: a read-only probe of the live system that exits 0 only when it serves.
- `make version`: prints the commit sha that is live, so the Watch can prove what runs.
- `make doctor`: only when the host can lack something (a toolchain, a simulator, a volume). Read-only, seconds.
- `make release` and `make release-dry`: products only. A product whose cut is its Release workflow (ntfy-mac) has `make release-dry` as its preview and no `make release`.

A `deploy` target that only prints instructions breaks the contract: the mode is then `none` and a merge never goes live by
itself. Make the target do the deploy and add `make version`.

## project.yaml: the open choices

- **`deploy.mode`**: `make` whenever `make version` can read the live sha, also where a push deploys, because proof of the
  deployed sha is worth more than `auto`'s timed probe. `auto` only where nothing can read the version. `none` only for a
  repo with no instance.
- **`hold`**: `0m` when `make deploy` returns after the rollout; a pipeline's length only where it cannot wait for it.
- **`ship`**: `pr` exactly for the repos in dotfiles `config/pr-required-repos.json`, and the two files agree. A repo
  belongs there when a red default branch reaches someone else (a published package, an image others pull) or its merges
  must be proven on the exact head. Every other repo ships by push. One rule in the list is enough.
- **`checks`**: tiers only when `make check` is too heavy for every lead to run (minutes, a browser, xcodebuild).
  `ci: true` gates a merge only together with `ship: pr`. With push, CI runs after the push and a red head files its own
  fix, so the comment beside it says "CI after the push", never "CI gates".
- **`leads`, lane caps, `slots`, `budgets`**: the owner's settings. A lead adds, raises or removes one only with a measured
  figure in the comment beside it; the schema page's "Choosing the values" lists the reasons that do not count.
- **Comments**: every value that differs from the default has its reason on its line. A comment that cites a document
  names one that exists (`factory project check` warns otherwise).

Run `factory project check` in the repo before pushing a change to the file; it must print no warning.

## Git

- The default branch is `master`. Commits are conventional (`rules/commit-conventions.md`).
- A push repo: rebase onto `origin/master`, run the gate, push. No branch outlives its change.
- A pull request repo: one pull request per Issue, merged by the lead once CI is green on its head. The pull request is
  how the change is proven, not a wait for a person.
- Every merge to master goes live: a service or host by `make deploy` or its push pipeline, in the same piece of work.
  Production never waits for a release; a release is only how a product's version reaches the people who install it.

## CI

Before writing or changing a workflow, a check tier or a test step, read `ci.md` beside this file: triggers, runners,
concurrency, timeouts, shards, caches, JUnit, and how to read which repo's CI costs the most.

## Releases and release notes

Before touching a release script, a changelog, an appcast or an update manifest, or when a product repo gets its first
release, read `release.md` beside this file. The rule that changes daily work in a product repo: a change a user can
notice adds one changie fragment in the same commit, and no release text is derived from commit subjects.

## When it does not fit

These standards are read off the repos where they work, so a misfit changes the standard. Do what fits the repo, say so in
the ship note, and report it once:
`factory signal file --from agent:<repo> --repo dotfiles --title "repo-standards: <the line> does not fit <repo>" --text "<what you did instead and why>"`.
Never bend a repo to a line that costs it something, and never leave a deviation silent.
