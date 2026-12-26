#!/usr/bin/env bash
# Proves config/postgres/cluster.yaml against the mini's one Postgres (docs/postgres.md §Proving the
# declaration). Logs to ~/.local/state/pg-cutover/<run>/run.log and keeps its dumps and reports there.
#
#   pg-cutover.sh fresh-build     a scratch cluster (port 5499) built from config/postgres/cluster.yaml,
#                                 every declared database restored into it from the live server,
#                                 each copy proven (pg-cluster copy), then a full apply must change
#                                 nothing. The live server is only read. The scratch cluster is removed.
set -Eeuo pipefail

if [ "${1:-}" != fresh-build ]; then
  echo "usage: pg-cutover.sh fresh-build" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PGC=(bun "$HERE/pg-cluster.ts")
PGBIN=/opt/homebrew/opt/postgresql@18/bin
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
STATE_ROOT="${PG_CUTOVER_STATE:-$HOME/.local/state/pg-cutover}"
LIVE_PORT=5432

RUN="$STATE_ROOT/$(date +%Y%m%dT%H%M%S)-fresh-build"
mkdir -p "$RUN"
chmod 700 "$STATE_ROOT" "$RUN"
exec > >(tee -a "$RUN/run.log") 2>&1
log() { echo "[$(date +%H:%M:%S)] $*"; }
die() { log "FAIL: $*"; exit 1; }

SCRATCH="$RUN/fresh"
PORT=5499
mkdir -p "$SCRATCH"
cleanup() {
  "$PGBIN/pg_ctl" -D "$SCRATCH/data" -m fast stop >/dev/null 2>&1 || true
  rm -rf "$SCRATCH/data"
}
trap cleanup EXIT
log "initdb a scratch cluster in $SCRATCH (port $PORT)"
"$PGBIN/initdb" -D "$SCRATCH/data" -U "$(id -un)" -E UTF8 --locale=en_US.UTF-8 -A trust >/dev/null
"$PGBIN/pg_ctl" -D "$SCRATCH/data" -l "$SCRATCH/server.log" -w \
  -o "-p $PORT -k $SCRATCH -c listen_addresses='' -c shared_buffers=256MB -c max_locks_per_transaction=1024" start >/dev/null
SC=(--port "$PORT" --socket-dir "$SCRATCH" --data-dir "$SCRATCH/data")
CP=("${PGC[@]}" copy --live "${SC[@]}")
log "apply --no-schemas (roles, databases, privileges)"
"${PGC[@]}" apply "${SC[@]}" --no-schemas
DECLARED=$(bun -e 'console.log(Object.keys(Bun.YAML.parse(await Bun.file(process.argv[1]).text()).databases).join(" "))' "$HERE/../config/postgres/cluster.yaml")
for db in $DECLARED; do
  log "copy $db from the live server"
  "${CP[@]}" --db "$db" --from-host /tmp --from-port "$LIVE_PORT" --from-user "$(id -un)" --keep-dir "$RUN/dumps" | tee "$RUN/copy-$db.json"
done
log "full apply after the restores: the declaration must already hold"
"${PGC[@]}" plan "${SC[@]}" | tee "$RUN/plan-after-restore.txt"
grep -q '^plan: in sync' "$RUN/plan-after-restore.txt" || die "the restored cluster differs from the declaration (above)"
log "fresh-build PASSED: every copy proven, the declaration holds after the restore. Reports: $RUN"
