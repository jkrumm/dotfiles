---
description: Effect 4 standard for server service code. Effect owns every I/O, Elysia is the edge. Layout, HttpClient, error channel, Clock, Schedule, agent runs, and the check behind each line
paths: ["**/src/http/**/*.ts", "**/src/services/**/*.ts", "**/src/core/**/*.ts", "**/src/index.ts", "**/src/main.ts", "**/api/**/*.ts", "**/server/**/*.ts"]
---

# Effect

A server here is built on `basalt-server`. Effect owns every I/O of a server (database, HTTP calls, time, jobs); Elysia is the edge (`rules/elysia.md`). Before you write a service, a layer, a runner or an `HttpClient`, read `node_modules/basalt-server/src/effect/EFFECT.md` (the installed version's) and Effect 4's own guidance: `https://raw.githubusercontent.com/Effect-TS/effect-smol/main/LLMS.md`, through `agw web read`. The API moved from Effect 3; never write it from memory. Check: the Effect lint and doctor rules below.

## Layout

- `src/http` is Elysia, `src/services` is Effect, `src/core` is neither. Only the entry file reads `process.env`: `src/index.ts` in the preset, `src/main.ts` in an `init` copy. Check: doctor `effect-layout`; the preset bans `effect` and `elysia` imports in `src/core` (`no-restricted-imports`).
- Handlers call the runtime through `runner(runtime)` and do no I/O of their own. Check: `/review`; no lint names a handler that calls `fetch`, but `effecttsgo/global-fetch` bans it in `src/services`.

## Rules

- `HttpClient` only, never `fetch`: a call to another service goes through `HttpClientLive({ key })` and `ResilientHttpClient` (retries, rate limit, breaker). Check: `effecttsgo/global-fetch`, `effecttsgo/global-fetch-in-effect`.
- Expected failures are tagged errors in the error channel (`Schema.TaggedErrorClass`). A defect is not caught and re-logged: `createErrorProblem`'s `report` is its one sink. Check: `basalt-server-effect/no-try-statement`, `effecttsgo/try-catch-in-effect-gen`, `effecttsgo/extends-native-error`.
- Clock, not `Date`: current time comes from the Clock, dates from `DateTime`. Check: `effecttsgo/global-date`, `effecttsgo/global-date-in-effect`.
- Schedule, not loops: a retry or a poll is `Effect.retry` or `Effect.repeat` with a `Schedule`; a hand loop around `Effect.sleep` is a finding. Check: `/review`; `effecttsgo/global-timers` bans the raw timers such a loop would use.
- Pins are exact, from `basalt-server/versions.json`, with every `@effect/*` package at the version of `effect`. An unstable module is allowed by name in `tsconfig.json` (`allowedUnstableApis`), never by loosening the lint. Check: doctor `pin`; `effecttsgo/unstable-api-usage`.
- A new server is Effect-first. A server with hand-written I/O moves by MIGRATING step 11 (skill `backend-standard`, procedure E), never by a `fetch` or a pool kept for later. Check: `/review`; doctor `effect-preset` on a server that declares `effect`.

## Time limits

- An agent, LLM or Hermes run never gets `Effect.timeout`. It runs as long as the work takes; only an idle watchdog (no output for N minutes) stops it. Check: `/review`. A call to a service with a known bound may take `Effect.timeout`.

## Tests

- A fake is a layer of the same service, written beside it. No module mocks. Check: `/review`.
- Tests use `testRuntime`, `memoryTransactions` and `onCommit` from `basalt-server/test/effect`, not a local runtime or fake transaction. A schedule test advances the TestClock and never sleeps. Check: `/review`.

## The lint

- `make check` runs the Effect lint beside the plain one: `effect-tsgo oxlint --type-aware --deny-warnings -c <config> src`, with a config that extends `@effect/tsgo/oxlint-presets/recommended.json` and `basalt-server/oxlint-effect.json`. Check: the server's `make check`; doctor `effect-preset` and `effect-tools` (one set of `effect-tools.json`).
