# Frontends on Cloudflare Workers through Alchemy

The standard for every frontend: a web app served to browsers. It deploys to Cloudflare Workers through Alchemy.
Servers do not come here: they deploy through Rollhook or run on the mini (`repo-standards`).

The first frontend on this standard is jkrumm.com. Its `docs/alchemy.md` (in the jkrumm.com repo) holds the pilot's full
findings, the surprise-and-fix table and the domain cutover script. Read it before a new frontend; this file is the rule.

## Shape

- Stack file: `infra/alchemy.run.ts`. `infra/` is its own bun workspace package, so Alchemy's Effect version never meets the app's.
- Static assets on a Worker. Headers and cache rules live in `public/_headers`.
- Pin Alchemy exactly: no `^` or range. The pilot pins `2.0.0-beta.87` and `effect` 4.1.7. Pin the newest release that
  is past the package manager's release-age cooldown; never bypass the cooldown.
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

## Previews and caching in one place

Worker-served assets ignore Zone Cache Rules, and there is nothing to purge. Cache headers live in `public/_headers`.
A zone redirect rule needs ruleset permission on every deploy, so a www redirect is a second five-line Worker (pilot finding).

## Domain cutover

A Custom Domain cannot take a hostname that still has a DNS record. Deploy to workers.dev first and verify. Then, per
hostname: record the existing DNS record exactly, delete it, attach the Custom Domain
(`PUT /accounts/{account_id}/workers/domains`), verify. Only the delete needs a DNS-capable token, once, by hand. The
pilot's script re-creates the record when the attach fails; its rollback is the same record. Details: the pilot's `docs/alchemy.md`.
