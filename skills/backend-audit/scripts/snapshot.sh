#!/bin/bash
# Live telemetry snapshot for a backend audit: read-only ClickStack queries through agw, one raw file each.
# usage: snapshot.sh <outdir> [env]   (env: prod, the default, or local)
set -u
out=${1:?outdir}; env=${2:-prod}; mkdir -p "$out"
NOW=$(date -u +%FT%TZ)
D7=$(date -u -v-7d +%FT%TZ 2>/dev/null || date -u -d '7 days ago' +%FT%TZ)
D1=$(date -u -v-1d +%FT%TZ 2>/dev/null || date -u -d '1 day ago' +%FT%TZ)
q() { # name tool json
  agw hdx query "$2" "$3" --env "$env" --format plain --max-chars 200000 > "$out/$1.json" 2> "$out/$1.err"
  echo "$1 rc=$? $(wc -c < "$out/$1.json") bytes"
  printf -- '- %s.json: %s %s\n' "$1" "$2" "$3" >> "$out/README.md"
}
printf 'Live telemetry snapshot, %s ClickStack, taken %s (UTC). Window: 7 days unless the name says 24h. Durations are milliseconds.\n\n' "$env" "$NOW" > "$out/README.md"
q sources clickstack_list_sources '{}'
TR=$(jq -r '.sources[] | select(.kind=="trace") | .id' "$out/sources.json" | head -1)
LG=$(jq -r '.sources[] | select(.kind=="log") | .id' "$out/sources.json" | head -1)
MT=$(jq -r '.sources[] | select(.kind=="metric") | .id' "$out/sources.json" | head -1)
[ -n "$TR" ] && [ -n "$LG" ] || { echo "no trace or log source: is agw hdx set up for $env?" >&2; exit 1; }
q server-by-service-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","where":"SpanKind = '\''Server'\''","whereLanguage":"sql","groupBy":"ServiceName","select":[{"aggFn":"count","alias":"requests"},{"aggFn":"sum","valueExpression":"if(StatusCode = '\''Error'\'', 1, 0)","alias":"errors"},{"aggFn":"quantile","level":"0.5","valueExpression":"Duration / 1e6","alias":"p50_ms"},{"aggFn":"quantile","level":"0.95","valueExpression":"Duration / 1e6","alias":"p95_ms"},{"aggFn":"quantile","level":"0.99","valueExpression":"Duration / 1e6","alias":"p99_ms"}]}'
q span-volume-by-service-kind-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","groupBy":"ServiceName, SpanKind","select":[{"aggFn":"count","alias":"spans"}]}'
q top-server-ops-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","where":"SpanKind = '\''Server'\'' AND ServiceName != '\''traefik'\''","whereLanguage":"sql","groupBy":"ServiceName, SpanName","orderBy":"total_ms DESC","limit":120,"select":[{"aggFn":"sum","valueExpression":"Duration / 1e6","alias":"total_ms"},{"aggFn":"count","alias":"calls"},{"aggFn":"quantile","level":"0.95","valueExpression":"Duration / 1e6","alias":"p95_ms"},{"aggFn":"sum","valueExpression":"if(StatusCode = '\''Error'\'', 1, 0)","alias":"errors"}]}'
q top-nonserver-ops-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","where":"SpanKind != '\''Server'\'' AND ServiceName != '\''traefik'\''","whereLanguage":"sql","groupBy":"ServiceName, SpanKind, SpanName","orderBy":"total_ms DESC","limit":150,"select":[{"aggFn":"sum","valueExpression":"Duration / 1e6","alias":"total_ms"},{"aggFn":"count","alias":"calls"},{"aggFn":"quantile","level":"0.95","valueExpression":"Duration / 1e6","alias":"p95_ms"},{"aggFn":"sum","valueExpression":"if(StatusCode = '\''Error'\'', 1, 0)","alias":"errors"}]}'
q resource-attrs-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","groupBy":"ServiceName, ResourceAttributes['\''service.version'\''], ResourceAttributes['\''deployment.environment.name'\''], ResourceAttributes['\''deployment.environment'\''], ResourceAttributes['\''telemetry.sdk.name'\''], ResourceAttributes['\''telemetry.sdk.version'\'']","orderBy":"spans DESC","limit":200,"select":[{"aggFn":"count","alias":"spans"}]}'
q error-spans-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","where":"StatusCode = '\''Error'\'' AND ServiceName != '\''traefik'\''","whereLanguage":"sql","groupBy":"ServiceName, SpanKind, SpanName, substring(StatusMessage, 1, 120), SpanAttributes['\''error.type'\'']","orderBy":"errors DESC","limit":120,"select":[{"aggFn":"count","alias":"errors"}]}'
q logs-by-service-severity-7d clickstack_table '{"startTime":"'"$D7"'","endTime":"'"$NOW"'","sourceId":"'"$LG"'","groupBy":"ServiceName, SeverityText","orderBy":"logs DESC","limit":200,"select":[{"aggFn":"count","alias":"logs"},{"aggFn":"sum","valueExpression":"if(TraceId != '\'''\'', 1, 0)","alias":"with_trace"},{"aggFn":"sum","valueExpression":"if(Body = '\'''\'', 1, 0)","alias":"empty_body"}]}'
q service-health-24h-vs-last-week clickstack_service_health '{"startTime":"'"$D1"'","endTime":"'"$NOW"'","sourceId":"'"$TR"'","comparison":"last_week","topN":50,"topErrorsPerService":5}'
q metrics-catalog clickstack_list_metrics '{"sourceId":"'"$MT"'"}'
q alerts clickstack_get_alert '{}'
q dashboards clickstack_get_dashboard '{}'
q saved-searches clickstack_get_saved_search '{}'
