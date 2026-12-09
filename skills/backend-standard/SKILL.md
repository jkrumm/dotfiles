---
name: backend-standard
description: Build a new Bun and Elysia server, bring an existing one onto basalt-server, move it to Elysia 2, or move a pattern into the package. Use when the owner says backend standard, basalt-server, basalt-config, new server, adopt the package, Elysia 2, Effect, doctor, or a server wrote something a second server needs.
---

# Backend standard

The standard is code: `~/SourceRoot/basalt-server` holds the packages (`packages/server`, `packages/basalt-config`) and the reference app (`apps/reference`). This page says when and in what order; the package's AGENTS.md says how to use each part. A server that has `basalt-server` installed reads `node_modules/basalt-server/AGENTS.md` (the installed version's) before the first step: the checkout's `packages/server/AGENTS.md` may be ahead of it. Only a new server, with no install yet, reads the checkout's file. `MIGRATING.md` at the checkout root gives the order a server adopts the package in (it is not in the npm package: read it in the checkout). Never restate either in a server's own docs.

## A. A new server

1. Run `bunx basalt-server init <dir> --name <name>` in a new or empty directory. It writes the smallest full server and refuses a directory that holds anything; it installs nothing. Then `bun install` and `make check` in the copy. The copy's `AGENTS.md` says what to replace first.
2. Read what the copy holds instead of writing it: the folder layout (the entry `src/main.ts`; `src/core`, `src/http`, `src/services`), with `apps/reference/README.md` for the test shapes. Do not reimplement what the package owns: the bearer guard, the request span, the event stream helper, signals, health and the test kit. Its services are Effect already: a new service follows `rules/effect.md`, never a hand-written `fetch` or pool to migrate later.
3. Check the copy's pins against `node_modules/basalt-server/versions.json`: exact versions for `basalt-server`, `basalt-config`, `elysia` and `@elysia/openapi`, with no range and no second Elysia copy (either is a doctor finding). Check the boot order in its entry file against `MIGRATING.md` step 3: lifecycle first, then telemetry. Only the entry file reads `process.env`; Zod stays for the environment and rows, routes take Elysia `t` schemas (one per status they answer) and answer errors as problem documents.
4. Lint: `.oxlintrc.json` extends `./node_modules/basalt-server/oxlint.json`; format and tsconfig extend `basalt-config` by path. An edge folder not named `http` needs the override in the package AGENTS.md, `## Lint`.
5. `project.yaml` and the CI check: skill `repo-standards` for the choices; the workflow is a call of `jkrumm/basalt-server/.github/workflows/check.yml@<40-character sha>` as in basalt-server's `README.md` (a commit on its master, never a branch). A private repo passes `runs-on`.
6. `make check` with `bunx --no-install basalt-server doctor .` in it, then run it once by hand: zero findings, or each exception in `package.json` under `basaltServer.doctor.allow` with its reason.

## B. Bring one server to the standard

One server per Issue, one commit for what doctor flags (bootstrap call, drain, `GIT_SHA`, process smoke, preset). The first two servers the plan names are email-gateway and linewatch. A server's own `AGENTS.md` gets one line saying it is on the package, no more.

1. Run doctor first. It exits 2 until `basalt-server` is in the server's `package.json`. For a read-only look in a checkout that lacks the package, copy the tree with `git archive HEAD`, add `"basalt-server": "<exact version>"` to the copy and run `bun ~/SourceRoot/basalt-server/packages/server/src/cli.ts doctor <dir>`. Never edit the real server for a dry run.
2. Read each finding against the table in `node_modules/basalt-server/AGENTS.md`, `## Doctor`, and fix in the order of `MIGRATING.md`: boot order, drain, Elysia parts, lint preset, test kit, doctor in `make check`, coverage floor, pin.
3. A second process in the repo (a collector, a worker) is not the server: doctor still flags its own signal handling as `local-signals`. Allow the rule with the folder named in the reason, and leave that process alone.
4. A server still on Elysia 1 gets a `pin` finding. The pin moves only through procedure C. Until then allow `pin` with the reason "Elysia 2 move pending"; never take the candidate inside the adoption commit.
5. If the change needs the package to change (a preset, a tool pin, an export, a missing part), run `make consumer-check REPO=<name>` in `~/SourceRoot/basalt-server` before relying on the change (`PKG=<dir>` for a workspace server). It builds a scratch worktree of the server's last fetched `origin/HEAD`: push or merge the server's change first, or it checks the old tree. It needs the PostgreSQL 16+ server binaries and is not part of CI.
6. Finish with the server's own `make check` green, then `make deploy` and `make verify` as its repo says.

## C. The Elysia 2 move

The checklist spike S4 (linewatch, the first production move) writes does not exist yet: until it does, a move is not started in a server other than linewatch. These rules hold today:

- The pin is exact and comes from `basalt-server/versions.json`, never a range and never a newer release you found. A candidate changes in basalt-server first, in one commit.
- The reference app runs every candidate for seven days before another server takes it, and one server moves at a time.
- A server with an event stream does not move before `apps/reference/test/stream.test.ts` passes on that candidate.
- Auth stays in `onRequest` (the package's `bearer` is that). Never refuse by returning an `Error` or `HTTPError` there: on 2.0.0-rc.5 it answers 500. Throw, or return a `Response` or `status()` (`docs/spikes/s1.md` has the table). `onTransform` is worse and must not be used.
- Read the Elysia 2 docs (`https://next.elysiajs.com/llms.txt`) through `agw web read`, not from memory: the API moves between candidates.

When the checklist exists, this section names its file and the rules above stay.

## D. Move a pattern into the package

Two servers need what one wrote. Do not copy it a third time and do not edit basalt-server from the server's session.

1. Find both paths: the file in the server that wrote it and the file or call in the second server that repeats it. A single server's need is not a pattern; leave it where it is.
2. File a signal: `factory signal file --from agent:<repo> --repo basalt-server --title "<part>" --text "<why / what / change / acceptance, with both paths>"`. `factory signal file --help` has the flags.
3. The package takes a part when two servers wrote it, the reference app uses it, and one named server adopts it in that release. Say in the signal which server adopts it. Until it ships, the part stays where it is, with a comment pointing at the signal.
4. The consumer lead that meets the gap files the signal and names its own repo as the adopter in the text. It records `Decided: ask signal <id>` in its Issue facts or report.
5. The planning session, not the lead, writes the adopt row in the consumer's plan after the package's row, with `after_needs: shipped`, so the bump opens by itself when the release ships.
6. A consumer has at most two open asks at once; a third waits until one ships or is dropped.
7. A weekly read of `factory signal list` is the ledger of these asks; no new file.

## E. Move a server's I/O to Effect

A server with hand-written I/O (its own `fetch` with retries, a pool, a transaction helper, a `ManagedRuntime` it builds and disposes itself) moves in step 11 of "Adopting 1.0" in the basalt-server checkout's `MIGRATING.md`, read there, not in the npm package. Step 11 sets the procedure: "One commit per part, `make check` green after each; `src/effect/EFFECT.md` of the package has the API." Its nine parts go in their order. A server with no Effect needs nothing (the "Effect services" section of the same file).
