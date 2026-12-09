---
description: Elysia (Bun) server standard — a server here is built on basalt-server; its AGENTS.md owns guards, telemetry, signals, test launchers and lint
paths: ["**/api/**/*.ts", "**/server/**/*.ts"]
---

# Elysia

A server here is built on `basalt-server`. Before you write a guard, a telemetry call, a signal handler, a test launcher or a lint rule, read `node_modules/basalt-server/AGENTS.md`, the installed version's: the package already owns each. Only a new server, with no install yet, reads the checkout's `~/SourceRoot/basalt-server/packages/server/AGENTS.md`, which may be ahead of any release. A new server, adopting the package or moving to Elysia 2: skill `backend-standard`.

- `elysia` and `@elysia/*` are exact pins from `basalt-server/versions.json`.
- The edge does routes, `t` schemas, auth and error mapping, and nothing else. Handlers call the runtime (`rules/effect.md`) and hold no I/O. Check: doctor `effect-layout`; `/review`.
- Auth runs in `onRequest`, never `derive`, and refuses with a `Response` or `status()`. A returned `Error` or `HTTPError` there answers 500 on Elysia 2 rc.5. Check: `/review`; basalt-server's `docs/spikes/s1.md` records the break.
- Errors leave through one `onError`, `createErrorProblem` from `basalt-server/effect`, as problem documents. Check: `/review`.
- Elysia 2 docs: `https://next.elysiajs.com/llms.txt`, read through `agw web read`.
