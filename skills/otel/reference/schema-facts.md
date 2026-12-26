# Schema facts (prod, verified 2026-08-27)

- Error predicate on request spans: `SpanKind='Server' AND StatusCode='Error'`
  — every service marks 5xx as Error and leaves 4xx `Unset`. Traefik **Client**
  spans mark 404/401 as Error and include socket-proxy `GET /_ping` — never use
  them for error rate.
- Edge view = Traefik Server spans. Host is `SpanAttributes['server.address']`
  (`http.request.header.host` is empty); `url.scheme` is `https`/`wss` — exclude
  `wss` from latency (long-lived upgrades) and `server.address='otel.<domain>'`
  (browser-SDK ingest, ~60 % of edge volume).
- Status-code attribute per service: argo-api, fpp-server, traefik →
  `http.response.status_code` (+ `http.route`, `http.request.method`); imgproxy,
  fpp-analytics → legacy `http.status_code` (+ `http.method`). agw and `agw-audio` (the
  agent-workflows services): attribute convention not verified — `SELECT` a few spans first.
- Browser SDKs (`free-planning-poker`, `argo-dashboard`) have no Server spans;
  `otelcol*` ships metrics only — `SpanKind='Server' AND ServiceName!='traefik'`
  is the clean app-service set.
- `SeverityNumber`: info 9, warn 13, error 17, fatal 21. `clickstack_search`
  ignores a custom `select`. Never alias a column `all` (`ORDER BY ALL` clash).
- Builder group-by on a Map key renders the header as `arrayElement(...)` with no
  alias — a table meant for row-click drilldown on a Map attribute is the one
  legitimate `clickstack_sql` tile.
- `clickstack_patch_dashboard` shape: `{dashboardId, tileId, tile:{name, config}}`.
  Rate tiles are counts per bucket (no window-normalised req/s in the builder).
  HyperDX opens dashboards at 15 min — hand out a link minted with `--last 24h`.
- argo-api (new semconv): Postgres client spans are `db.system='postgresql'` +
  SpanName `drizzle.*`; HTTP clients carry `server.address`. Elysia's internal
  `Request`/`Transform`/`Handle` spans are 1:1 with requests — never count them.
- Browser SDKs (old semconv): `http.status_code='0'` = aborted fetch (noise).
  `unhandledrejection`/`TypeError`/`eventListener.error` are `StatusCode='Error'`,
  `console.error` is `Unset`. Page loads: `documentLoad` spans + `location.href`.
- fpp-server: the `Root` server span is an unrouted 404 (scanners); real work is
  `GET /ws` + Internal `ws.*` spans (`room.id`, `user.id`, `action.type`).
- `seriesLimit` on line/stacked_bar ranks by the plotted value, not by volume —
  "p95 of the 8 busiest routes" needs a `clickstack_sql` tile.
- **Durations**: `numberFormat: {output: "duration", factor: 0.000000001}` on
  every `Duration` select (auto "341ms" / "5.7s"). `output: "number"` with a
  1e-6 factor is NOT scaled by the UI — tiles render raw nanoseconds while
  `query_tile` looks fine, so only a screenshot catches it. Drop "(ms)" from
  titles that use it.
- `bar`/`pie` builder tiles take exactly one select (one series); use a table
  or a `clickstack_sql` tile for p50+p95 side by side.
- Kiosk links carry a fixed `to=`; Live mode does not advance it, so a link
  minted before new spans landed shows them as missing. Regenerate the link
  right before every screenshot.
- **Search tiles are Lucene in the UI** regardless of `whereLanguage` — an SQL
  `where` validates and `query_tiles` returns rows, but the rendered tile says
  "No results found". Write `ServiceName:"x" AND SpanKind:Server`, and keep the
  `select` to plain columns (a `SpanAttributes['k']` column empties the tile).
  Only a screenshot catches this class of bug.
- `clickstack_query_tile(s)` take top-level `startTime`/`endTime` (ISO); a
  `timeRange` object is silently ignored and you get the 15-minute default.
