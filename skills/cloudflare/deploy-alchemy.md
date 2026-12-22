# Frontends on Cloudflare Workers through Alchemy

The standard for every frontend: a web app served to browsers. It deploys to Cloudflare Workers through Alchemy.
Servers do not come here (see `repo-standards`).

The first frontend on this standard is jkrumm.com. Its `docs/alchemy.md` (in the jkrumm.com repo) holds the pilot's full
findings, the surprise-and-fix table and the domain cutover script. Read it before a new frontend; this file is the rule.

## Shape

- Stack file: `infra/alchemy.run.ts`. `infra/` is its own Bun workspace package, but its dependencies still share the workspace install.
- Static assets on a Worker. Headers and cache rules live in `public/_headers`.
- Pin Alchemy exactly: no `^` or range. The pilot pins `2.0.0-beta.87` and `effect` 4.1.7. Pin the newest release that
  is past the package manager's release-age cooldown; never bypass the cooldown.
- Match infra's `effect`, `@effect/platform-bun` and `@effect/platform-node` pins to the Effect version already pinned by
  another workspace member. With two Effect versions, Bun 1.4.4 can panic with an index-out-of-bounds error on a fresh
  `bun install --frozen-lockfile`; an install over existing `node_modules` can hide it.
- Pin `@effect/sql-d1` in the root `package.json` `overrides` to a release compatible with that Effect version. Otherwise
  it can resolve to a newer release that requires a newer Effect.
- Stage `prod` on push to master. Stage `pr-<n>` per pull request (see Previews).

## Commands

From the repo root, with `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` set:

```bash
bun run alchemy plan   infra/alchemy.run.ts --stage prod
bun run alchemy deploy infra/alchemy.run.ts --stage prod --force
```

CI deploys with `--force`. An unchanged tree is otherwise skipped, so a scheduled rebuild for build-time data does nothing.

## State

- `Cloudflare.state()` keeps its state in the account's Secrets Store.
- Bootstrap once per account: `bun run alchemy state bootstrap --config infra/alchemy.run.ts`. With `CI=true` a missing
  store fails the run instead of creating one.
- The CI token needs Secrets Store edit, or the deploy cannot read its state. Permissions: `cloudflare/SKILL.md`.

## Previews

- Stage `pr-<n>` on pull request; the workers.dev URL is posted as a comment.
- On close, destroy `pr-<n>`. The workflow refuses any stage not named `pr-<n>`.
- Previews are indexable: `_headers` sets `X-Robots-Tag: noindex` on workers.dev.
- `prod` resources carry `RemovalPolicy.retain`, so a stray `destroy --stage prod` deletes nothing.

## Framework settings

- **Already-built assets:** use `Cloudflare.Worker` with `assets.directory` pointing to the pipeline's output and no
  `main`. `adopt(true)` takes over an existing Worker and routes created by Wrangler; apply it to each resource.
- **Astro (pilot, verified there):** `astro: { output: 'static' }` (Alchemy falls back to `server` otherwise),
  `prerenderEnvironment: 'node'`, and `htmlHandling: 'drop-trailing-slash'` for a site with `trailingSlash: 'never'`.
- **Vite SPA and TanStack Start:** the Alchemy resource name is not verified here. Confirm it in Alchemy's docs before
  you write the stack. Never add `@cloudflare/vite-plugin` next to Alchemy.
- **SPA routing:** Workers assets `not_found_handling = "single-page-application"` serves `/index.html` with 200 for any
  path without a file (Cloudflare docs). The pilot's `notFoundHandling: '404-page'` instead needs `public/404.html`; pick one per site.
- **API on the same site:** `run_worker_first = ["/api/*"]`. An array of route patterns runs the Worker first only for
  matching paths (Cloudflare docs). Navigation to `/api/...` serves HTML unless the compatibility flag
  `assets_navigation_has_no_effect` is set.
- **One registrable domain:** the API sits on the frontend's domain, by an edge route split or a same-origin proxy,
  never on a second domain.

## Route split

For a route that bypasses the Worker, use `Cloudflare.Workers.WorkerRoute` without a `script`. Make the catch-all `/*`
route's `script` depend on all bypass route IDs, so it is not created before them. For example, with `site` and `routes`
already defined:

```ts
script: Output.all(site.workerName, ...routes.map((route) => route.routeId)).pipe(
  Output.map(([workerName]) => workerName),
)
```

Import `Output` from `alchemy/Output`. The complete working example is free-planning-poker's `infra/alchemy.run.ts`.

## Previews and caching in one place

Worker-served assets ignore Zone Cache Rules, and there is nothing to purge. Cache headers live in `public/_headers`. Never put `immutable` on the hashed files: the rule also covers the 404 (or the SPA's HTML) an edge answers for a new file during a rollout, and the browser keeps it. Use `public, max-age=60, stale-while-revalidate=31536000`.
A zone redirect rule needs ruleset permission on every deploy, so a www redirect is a second five-line Worker (pilot finding).

## Domain cutover

A Custom Domain cannot take a hostname that still has a DNS record. Deploy to workers.dev first and verify. Then, per
hostname: record the existing DNS record exactly, delete it, attach the Custom Domain
(`PUT /accounts/{account_id}/workers/domains`), verify. The delete and any re-create (the pilot's script re-creates the record when the attach fails, and the
rollback is the same re-create) need a DNS-capable token, used by hand. The CI token has neither. Details: the pilot's `docs/alchemy.md`.
