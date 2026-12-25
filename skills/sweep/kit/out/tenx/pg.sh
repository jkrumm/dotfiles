#!/bin/bash
# pg.sh <database> '<one SELECT or EXPLAIN statement>': one reader at a time, read-only, 10 s, at most 200 rows shown
db=$1; q=$2; L=/tmp/tenx-pg.lock
[ -n "$db" ] && [ -n "$q" ] || { echo "usage: pg.sh <database> '<select or explain>'"; exit 2; }
u=$(printf '%s' "$q" | tr '[:lower:]\n' '[:upper:] ')
case "$u" in *ANALYZE*|*"SET "*|*";"*[A-Z]*|*PG_TERMINATE*|*PG_CANCEL*|*PG_SLEEP*|*PG_READ_*|*DBLINK*|*"COPY "*|*RESET*) echo "refused: one plain SELECT or EXPLAIN (no ANALYZE, SET, COPY, second statement)"; exit 2;; esac
case "$u" in SELECT*|WITH*|EXPLAIN*) ;; *) echo "refused: start with SELECT, WITH or EXPLAIN"; exit 2;; esac
role=pg_read_all_data; case "$u" in *PG_STAT*) role=none;; esac
n=0; until mkdir $L 2>/dev/null; do n=$((n+1)); [ $n -gt 240 ] && { echo "busy: the reader lock is held for 2 min, try later"; exit 3; }; sleep 0.5; done
trap 'rmdir $L' EXIT
PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=10000 -c lock_timeout=1000 -c max_parallel_workers_per_gather=0' \
 psql -X -h /tmp -d "$db" -v ON_ERROR_STOP=1 -P pager=off -A -F ' | ' -q -c "SET ROLE $role" -c "$q" 2>&1 | head -n 200 | cut -c1-1500
