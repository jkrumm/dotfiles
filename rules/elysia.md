---
description: Elysia (Bun) server standard — layout, auth hooks, route tests, SSE, WebSocket
paths: ["**/api/**/*.ts", "**/server/**/*.ts"]
---

# Elysia

- A server with its own API uses Elysia; `elysia` and `@elysia/*` are pinned exactly, on one release.
- `index.ts` only listens; `app.ts` exports `createApp(deps)`.
- One factory per resource under `src/http`; Elysia is imported only there.
- Auth runs in `onRequest` or `onTransform`, never `derive`.
- Route tests call `createApp(fakes).handle(new Request(...))`.
- SSE is a generator route; WebSocket runs on `Bun.serve`.

Docs: `https://elysiajs.com/llms.txt` (v2: `https://next.elysiajs.com/llms.txt`).
