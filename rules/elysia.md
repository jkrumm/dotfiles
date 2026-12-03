---
description: Elysia (Bun) server standard — a server here is built on basalt-server; its AGENTS.md owns guards, telemetry, signals, test launchers and lint
paths: ["**/api/**/*.ts", "**/server/**/*.ts"]
---

# Elysia

A server here is built on `basalt-server`. Before you write a guard, a telemetry call, a signal handler, a test launcher or a lint rule, read `node_modules/basalt-server/AGENTS.md`, the installed version's: the package already owns each. Only a new server, with no install yet, reads the checkout's `~/SourceRoot/basalt-server/packages/server/AGENTS.md`, which may be ahead of any release. A new server, adopting the package or moving to Elysia 2: skill `backend-standard`.

- `elysia` and `@elysia/*` are exact pins from `basalt-server/versions.json`.
- Auth runs in `onRequest`, never `derive`.
- Elysia 2 docs: `https://next.elysiajs.com/llms.txt`.
