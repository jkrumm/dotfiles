---
description: Elysia (Bun) server standard — a server here is built on basalt-server; its AGENTS.md owns guards, telemetry, signals, test launchers and lint
paths: ["**/api/**/*.ts", "**/server/**/*.ts"]
---

# Elysia

A server here is built on `basalt-server`. Before you write a guard, a telemetry call, a signal handler, a test launcher or a lint rule, read `node_modules/basalt-server/AGENTS.md` (in a checkout: `~/SourceRoot/basalt-server/packages/server/AGENTS.md`): the package already owns each. A new server, adopting the package or moving to Elysia 2: skill `backend-standard`.

- `elysia` and `@elysia/*` are exact pins from `basalt-server/versions.json`.
- Auth runs in `onRequest`, never `derive`.
- Elysia 2 docs: `https://next.elysiajs.com/llms.txt`.
