---
description: Which frontend guidance applies where — basalt-ui 3.x and 2.x consumers, basalt-ui 1.x apps, standalone HTML reports and one-off visualizations, non-basalt React apps
paths: ["**/*.tsx", "**/*.jsx", "**/*.html", "**/*.css", "**/*.astro"]
---

# Frontend Routing

Pick the first row that matches the repo or artifact. Rows are mutually exclusive.

## basalt-ui 3.x or 2.x (package.json depends on `basalt-ui` ^3 or ^2)

- Authority: the repo's `AGENTS.md` basalt block and the files it names, in the order its Precedence
  line gives. A page that sells (a path under `marketing` in `.basalt/manifest.json`) takes the product's
  `DESIGN.md` and the owner's verdicts and his pending marks for the page (on a factory host: `factory mark list --repo <repo> --state open`) first. The block also governs restraint on app screens and
  dashboards. No skill is named here.
- These supersede `/dataviz`, `/frontend-design`, `visx-charts.md` and the memoization advice
  in `~/SourceRoot/dotfiles/reference/react-best-practices/`. Charts are TanStack Charts (`@tanstack/charts`).
- The React Compiler is on only where the repo's build config loads `babel-plugin-react-compiler`; there: no manual `useMemo`, `useCallback` or `memo` for performance.

## basalt-ui 1.x (today: image-gateway)

- basalt's 1.x shipped rules apply.
- Charts are visx per `visx-charts.md` until the repo migrates to 2.x.

## Standalone HTML report, artifact or one-off visualization

- Use the bundled `/dataviz` skill, but with basalt's look so every output reads as one system.
- Colours and type come from basalt's tokens, not `/dataviz`'s placeholder palette:
  - `bunx basalt-ui tokens:css` emits the CSS variables: `--basalt-*` on 3.x (latest), `--vx-*` on 2.x. Read the prefix off the installed version's output.
  - `bunx basalt-ui fonts:css` emits the font faces.
- Restraint is the posture of app screens, dashboards and reports: no decorative gradients, no "bold aesthetic". A page that sells takes the product's `DESIGN.md` and the owner's verdicts first and is not held to it.
- Every number carries a unit and context.
- Every micro-visual encodes a target or a limit.

## Non-basalt React app (e.g. modelpick)

- `visx-charts.md` applies as written to a repo that charts with visx; modelpick does not. So do these four, which no path loads: Read the ones
  that cover the code before writing it.
  - `~/SourceRoot/dotfiles/reference/react-best-practices/README.md`
  - `~/SourceRoot/dotfiles/reference/tanstack-query/README.md`
  - `~/SourceRoot/dotfiles/reference/tanstack-router/README.md`
  - `~/SourceRoot/dotfiles/reference/tanstack-start/README.md`
- `web-platform.md` applies as written; for a native capability it does not cover (popover, anchor
  positioning, scroll-driven animation, dates, sanitization) look it up with `npx -y modern-web-guidance@latest search "<query>"`, then `retrieve "<id>"` for a hit.

## Web-platform guidance in every row

- `web-platform.md` (IME-safe Enter, autofill, validation timing, top-layer motion, view transitions,
  reduced motion, colour scheme) is distilled from GoogleChrome/modern-web-guidance. It sits below
  basalt: in a basalt 2.x or 3.x app the shipped rules and Base UI primitives win, and that corpus
  is not looked up (its raw dialog and popover patterns would route around `basalt/import-boundary`).
- Standalone HTML reports take `web-platform.md` for the platform facts and basalt's tokens for the look.

## Official agent guidance per library (checked 2026-11-15)

Fetch on demand with `agw web read <url> --ask "<question>"`; an official index beats the vendored rules where they disagree.

- **Skills in the npm package** (version-locked, the authority for the installed version): TanStack Router and Start (`node_modules/@tanstack/react-router/skills`, `react-start/skills`), TanStack Table (`react-table/skills`). Read the `SKILL.md` there; no install step. `@tanstack/intent` writes into the consuming repo's AGENTS.md, so it is a per-repo decision, not a global one.
- **shadcn/ui**: first-party skill, per repo: `pnpm dlx skills add shadcn/ui` in a shadcn app (the skill runs `shadcn info --json`); MCP `npx shadcn@latest mcp`.
- **`llms.txt` only** (no skill): react.dev (incl. React Compiler), base-ui.com (also `llms-full.txt`), vite.dev, bun.sh, `tanstack.com/{query,virtual,form,table}/latest`, elysiajs.com (v2: next.elysiajs.com), orm.drizzle.team, ui.shadcn.com.
- **Drizzle**: skill and `drizzle-kit mcp` exist only on the `1.0.0-rc` line; our apps are on 0.45.x, so not applicable until the rc is adopted.
- **Tailwind 4**: nothing official (`tailwindcss.com/llms.txt` is 404); the docs and basalt's rules are the source.
