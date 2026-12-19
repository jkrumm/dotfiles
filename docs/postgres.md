# The mini's one Postgres

One Postgres server on the mini: the Homebrew `postgresql@18` (launchd `sh.brew.postgresql@18`),
bare, data directory on the internal disk (`/opt/homebrew/var/postgresql@18`). Not Docker: weatherorb
needs PostGIS, the software factory must not depend on a VM and its ssh port forward, and a bare
server costs no VM memory. Owner decision of 2026-11-14, issue 1119. An unplugged external SSD must
never stop it, so its data never moves there.

| | |
|-|-|
| Declaration | `config/postgres/cluster.yaml`: settings, client auth, roles and their password refs, databases, privileges, provisioned schemas, extensions, default privileges |
| Converge | `make pg-plan` (what would change, no secrets shown) · `make pg-apply` (idempotent) · `scripts/pg-cluster.ts` |
| Prove | `make pg-fresh-build`: a scratch cluster built from the declaration plus a restore of every database must equal the live ones |
| Move | `scripts/pg-cutover.sh` (`make pg-rollback-drill`, `make pg-cutover`), §Cutover |
| Backup | the nightly dump to the HomeLab (vps `scripts/backup-pg-dev.sh`, `com.jkrumm.vps-pg-backup`); restic on the HomeLab covers its target directory |

## Who connects, and how

| Database | Owner | Clients | Auth |
|-|-|-|-|
| `shared` | superuser | software-factory (`factory`), argo (`argo`), usage-tracker and agw's usage ledger (`usage`): one schema per writer. `argo_ro`, `factory_ro`, `usage_ro` read their one schema; nothing logs in as them yet | TCP 127.0.0.1:5432, scram |
| `agent_workflows` | `agent_workflows` | agent-workflows; argo reads as `argo_agw_ro` | TCP, scram |
| `postgres` | superuser | the vps prod mirror's schemas (`make restore-local`) | TCP, scram |
| `spike_s1` | superuser | none (agent-workflows' finished runtime spike, kept) | - |
| `athena` | `athena_owner` | none: Athena Teamchat (`athena_app`) was retired 2026-11-24, the data is kept until the owner drops it | peer over `~/.local/state/athena/pgsock` (0700) |
| `weatherorb`, `weatherorb_dbos` | `weatherorb_owner` (PostGIS and pg_trgm stay the superuser's) | weatherorb (`weatherorb_owner`, `weatherorb_spots_ro`) | peer over `/tmp` (0700) |
| `weatherorb_<suite>_test_<id>` | superuser | weatherorb's tests: scratch databases, undeclared (reported as drift), the app roles log in by peer | peer over `/tmp` |
| `argo_test_<12 hex>` | superuser | argo's tests (`scripts/test.sh`, `bun test:api`): created and dropped per run, undeclared (reported as drift) | unix socket in `/tmp`, as the OS user |
| `usage_test_<12 hex>` | superuser | usage-tracker's tests (`src/pg/testing.ts`): created and dropped per run, the harness refuses any other name (`assertScratchName`), undeclared (reported as drift) | unix socket in `/tmp`, as the OS user, no password |
| `weatherorb_accounts_test` | superuser | weatherorb's accounts test | moves to a test container (weatherorb issue 1131) |
| `fpp` | `fpp` | free-planning-poker v9's dev stack (`fpp-next.test`) | peer over `/tmp` (0700) |
| `mail` | `mail` | the mail core (launchd `com.jkrumm.mail-core`, door `mail.test`): schema `mail` holds its tables, the views agents and Argo read and the migration journal; real data, the nightly dump takes it; `mail_read` has CONNECT and USAGE only, the SELECT grant per view is the app's migration | peer over `/tmp` (0700) as `mail` (service) or `mail_read` (views); the client reads `PGHOST=/tmp` and `PGUSER=mail` from the plist, `DATABASE_URL=postgres:///mail` |
| `basalt_reference` | `basalt_reference` | basalt-server's reference app (launchd `com.jkrumm.basalt-reference`, door `basalt-reference.test`): schema `reference` holds its tables and migration journal; the data is disposable, the nightly dump takes it with the rest and no restore drill covers it | peer over `/tmp` (0700); the client reads `PGHOST=/tmp` and `PGUSER=basalt_reference` from the plist, `DATABASE_URL=postgres:///basalt_reference` |
| `finances` | `finances` | the finances service: schema `finances` holds its tables; real personal data. The nightly dump takes it like every non-template database, with its row counts and restore drill; the HomeLab keeps the newest 14 and restic covers that directory | peer over `/tmp` (0700) as `finances`; the client reads `PGHOST=/tmp` and `PGUSER=finances`, `DATABASE_URL=postgres:///finances` |
| `finances_test_<12 hex>` | superuser | the finances tests: scratch databases, created and dropped per run, undeclared (reported as drift) | unix socket in `/tmp`, as the OS user |

The superuser is the OS user that ran initdb. It logs in only over the unix sockets (trust; both
socket directories are 0700 sockets owned by that user), for admin, backups and this apply. TCP is
password-only. Peer maps the OS user to the app roles named in `ident`, so Athena and weatherorb
need no password at all; containers cannot reach a host socket.

Rules the loader enforces: every role in a grant is declared, a password is an `op://` ref or
`none`, no two roles share a ref, privileges are real privileges of their object type. Rules by
convention: one role per app, least privilege, no app logs in as the superuser.

## A second server (a container on another host)

The same tool converges another Postgres from that server's own declaration, kept in the repo that owns
its apps. This repo holds no second declaration.

```bash
make pg-plan PG_ARGS="--config /path/to/cluster.yaml"    # compare with the live server, change nothing
make pg-apply PG_ARGS="--config /path/to/cluster.yaml"   # converge
bun scripts/pg-cluster.ts snapshot --config /path/to/cluster.yaml
```

Give an absolute path: a relative one is read against the directory the command runs in.

```yaml
vars:                       # ${NAME} below, read through secrets-run: names a public file must not hold
  SUPERUSER: op://<vault>/<item>/<field>
server:
  managed: container
  superuser: ${SUPERUSER}
  password: op://<vault>/<item>/<field>   # the superuser's
  restart: <the make command that restarts the container>   # printed, never run
  tunnel:
    ssh: vps                # ssh alias of the container's host
    address: <command run there that prints the container's address and nothing else>
    port: "5432"            # optional
  settings: {}
roles: {}                   # as in config/postgres/cluster.yaml
databases: {}
```

**How it connects.** Two ssh sessions per run (both with `BatchMode`, no shared control socket):

```bash
ssh -- vps '<server.tunnel.address>'
ssh -o ExitOnForwardFailure=yes -L /tmp/pg-cluster-XXXXXX/.s.PGSQL.5432:<address>:5432 -- vps 'echo ready; exec cat'
```

The second forwards a unix socket in a new 0700 directory on the mini to the container's address on its
host's Docker network, so the host publishes no port. The remote `cat` ends with the tool's stdin, so
the forward does not outlive the run. Over that socket the tool logs in as the superuser with the
password from `server.password`; it is never in argv or output, and role passwords still travel as
SCRAM verifiers. The address is looked up each run because a recreated container gets a new one, and
the command lives with the declaration so that Docker is called only through that repo's make target.
Chosen over SQL piped into `docker exec -i … psql`: the forward keeps one query path, psql's text
output would need a second reader.

**What a container server leaves out.** No data directory, brew service, `address`, `hba`, `ident` or
`unix_socket_directories` (declaring one is a load error), and `--address`, `--data-dir` and `copy` are
refused. `plan` and `apply` converge roles, databases and their privileges and settings, role settings,
schemas, extensions, default privileges and `ALTER SYSTEM` settings. A restart-only setting is written
and reported as `restart pending for: … (restart the container: <server.restart>)`; `plan` keeps
reporting it until the restart. Without `server.tunnel` a container declaration needs `--socket-dir`
(a scratch cluster); it never falls back to the mini's own server.

**Before the first apply on a live server, read the whole `plan`.** A role declared `password: none` has
its password removed, so every role that logs in over the network needs its ref. Database privileges
and the grants on declared schemas converge exactly: an undeclared grant is revoked, and `PUBLIC` loses
`CONNECT` and `TEMPORARY` unless listed. Grants on existing tables and sequences are data and are not
touched.

Covered by `scripts/pg-cluster-container.test.ts` (a scratch cluster, stub `ssh` and `secrets-run`).

## Role timeouts

`statement_timeout` and `idle_in_transaction_session_timeout` sit in `role_settings`, so a client that
sets none is still bounded. They are defaults, not a limit the role cannot lift: a startup parameter, a
`SET` or `set_config` wins, and a long report uses one. They apply to sessions opened after the apply.
The superuser (backups, apply, copy) has none.

| Role | Statement / idle in transaction | Sized by |
|-|-|-|
| `argo` | 30 s / 60 s | the API starts every session with the same two (argo's `apps/api/src/db/index.ts`) and lifts the first only for the migration lock wait. Its `scripts/db-sync.sh` sets neither and holds a transaction open across its `pg_dump` (3 s on 124 MB) |
| `factory` | 30 s / 60 s | the pool starts with the same two; the migration runner sets `statement_timeout` to 0 inside its transaction |
| `usage` | 10 min / 5 min | usage-tracker sets neither: `reprice` is one statement over every record, its migrations rewrite them, and `repair --dry-run --full` reads transcripts inside one transaction. 10 min is the ingest job's deadline. agw's gateway and middleware set 20 s |
| `agent_workflows` | 2 min / 60 s | every agw pool sets its own statement limit, 2 min at most; its transactions run only SQL |
| `mail` | 30 s / 60 s | the default pair for a service pool; a bulk backfill sets its own limit inside its transaction. `mail_read` has 15 s / 30 s: it serves interactive reads |
| `finances` | 30 s / 60 s | the default pair for a service pool; a bulk job sets its own limit inside its transaction |
| `basalt_reference` | 30 s / 60 s | the serving pool starts with the same two (`apps/reference/src/db/client.ts`). Its two boot-migration connections set neither, so the 30 s applies to a migration statement and to the wait for the migration lock |

The roles of the `postgres` database and `argo_agw_ro` have none: their clients were not checked.

### Read-only roles

`<schema>_ro` has `CONNECT`, `USAGE` on the schema and, by default privileges, `SELECT` on what the
schema's owner creates. Default privileges do not reach tables that already exist: those grants are data,
given once as the superuser when the role was added, and a restore brings them back.

```sql
GRANT SELECT ON ALL TABLES IN SCHEMA <schema> TO <schema>_ro;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA <schema> TO <schema>_ro;
```

## Apply

`make pg-apply` reads the live server over the socket and runs only what differs:

- Roles: created `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE`, connection limit as declared. A
  password is resolved through `secrets-run read`; the tool computes the SCRAM verifier itself and
  sends that, so the plaintext never reaches the server, its log or argv. A stored verifier that
  already matches is left alone, so a second apply changes nothing.
- Databases: created from `template0` with the declared locale; an existing database is never
  recreated (a locale difference is reported as drift). Database privileges and the grants on
  declared schemas converge exactly: extras are revoked. Default privileges are granted; extras are
  reported, not revoked (an app may set its own).
- Settings: `ALTER SYSTEM`, compared against `postgresql.auto.conf`. A restart-only setting is
  reported as pending.
- Address (`port`, `listen_addresses`, the socket directories) and `pg_hba.conf` / `pg_ident.conf`
  change only with `--address`, which is the cutover's step: earlier, an unplanned restart would
  take a port another server still holds. The new files are checked by the server
  (`pg_hba_file_rules`); a rejected file is put back.
- Undeclared roles and databases are reported, never dropped.

Flags (`PG_ARGS="..." make pg-apply`): `--port N` (5433 before the cutover), `--no-schemas` (roles,
databases and their privileges only: the state a restore starts from), `--roles-only`,
`--socket-dir`/`--data-dir` (a scratch cluster).

### Adding an app

1. The 1Password field (MacBook), its ref in `dotfiles-private/headless.refs`, `make
   secrets-reseal-request`; check `secrets-run read op://…` on the mini.
2. A role under `roles:` with that ref and a connection limit; the database or schema under
   `databases:` with its owner and grants.
3. `make pg-plan`, then `make pg-apply`; commit the YAML.

An app that runs as the OS user on the mini and needs no password can use peer instead: a `none`
role, an `ident` line and an `hba` line, like Athena. Those two files are written only by `make pg-apply
PG_ARGS=--address`, so plan and apply with that flag.

## Proving a copy

`pg-cluster copy` moves one database and proves it. On the source it opens one `REPEATABLE READ`
transaction and exports its snapshot; `pg_dump --snapshot` dumps exactly that state while the same
transaction reads, per table, `count(*)` and a content hash (the sum of `hashtextextended` over
each row's text, with TimeZone, DateStyle, IntervalStyle, extra_float_digits and bytea_output
pinned so both servers print rows alike), every sequence's value, the number of large objects,
schema owners and grants, extensions, default privileges, and each relation's owner and ACL. The
dump is restored (`pg_restore --exit-on-error`, into a database with no tables), the same is read
from the copy, and any difference fails the copy and is named. The dump file is kept.

Sequences are not transactional: while the source is written, one can move between pg_dump's read
and the digest's. A rehearsal (`--live`) therefore accepts a copy's sequence at or below the
source's; the cutover copies a stopped source and compares them exactly. An extension's own
objects come from its install script and are left out of the relation comparison (a fresh PostGIS
install has a `simple_detail` type an upgraded one lacks).

## Cutover

`scripts/pg-cutover.sh` (every run logs and keeps its dumps under `~/.local/state/pg-cutover/<run>/`;
`--detach` runs it under nohup, because the software factory's own database is what it stops):

1. `fresh-build`: a scratch cluster on port 5499, `apply --no-schemas`, every declared database
   copied in from the live server (before the cutover: also the Docker container and Athena's
   cluster), each copy proven, then `plan` must say `in sync`. Reads the live server only.
2. `rollback-drill`: drain the queue (best effort: an agent token is refused `queue set`, and the
   window then runs unannounced), stop the database clients (`com.jkrumm.software-factory`,
   `com.jkrumm.argo`, the agent-workflows host, audio and gateway) and Athena's server, stop the
   Docker container, switch the bare server to 5432, then roll back for real: the saved
   `postgresql.auto.conf`, `pg_hba.conf` and `pg_ident.conf` back, the bare server on 5433, the
   container started unchanged, Athena's server started, the clients started and verified (factory
   health and CLI, `make -C agent-workflows verify`), the queue back to `run`.
3. `cutover`: the same, with the copies in the middle: the Docker databases made read-only
   (`default_transaction_read_only`, so a writer outside the stopped jobs, such as a lead's hook
   event, fails instead of writing after the copy's snapshot), the remaining client sessions on the
   container ended, `apply --no-schemas`, the four Docker databases and `athena` copied and proven
   (Athena's server started read-only for its copy), `plan` in sync, the container stopped, `apply
   --address`, the restart, both sockets answering, `plan` in sync on 5432, the clients started and
   verified, the queue back to `run`. Any failure runs the rollback above and drops the copies it
   made (their sources are untouched). It refuses while any client still holds a TCP connection
   to 5433.
4. `alias`: `/tmp/.s.PGSQL.5432` as a symlink to the 5433 socket, so a client moved to libpq's
   default socket (weatherorb) works before and after the switch. `/tmp` is cleared at boot, and a
   restart of the server on 5432 removes the link on shutdown: after a reboot or a manual restart
   before the cutover, run it again. The rollback restores it itself.

An apply converges database grants exactly, so a grant made by hand outside the declaration (an
app's own `make db-owner`) is revoked by the next apply, a drill's included. Put what an app needs
into `cluster.yaml`.

### Status (issue 1119, 2026-11-14)

Done: `fresh-build` passed (all 8 databases, zero differences, declaration in sync after the
restore); `rollback-drill` passed on the fourth run (switch to 5432 in 2 s, rollback with verified
clients in 55 s); the first three runs failed on real defects (smart shutdown under `kickstart -k`,
`unix_socket_directories` written as one element, Athena's smart shutdown holding its socket lock)
and each rolled back for real with the clients verified. 122 leaked weatherorb test databases are
dropped. The cutover ran at 13:28-13:31 on 2026-11-14 (fourth attempt; the first three rolled back
on a leftover schema shell, a sequence moved by a writer outside the stopped jobs, and a read-only
step that locked itself out): five databases copied with zero differences, the server on
127.0.0.1:5432 with both sockets, `make verify` of software-factory and agent-workflows green.
The default Colima VM then went to 4 GiB with the mounts of `colima/mounts.mini.txt`.

Open: vps still has to remove the stopped container from
`compose.dev.yml` (its `volumes:` still lists `postgres-dev-data`).

### Restore proof and removal of the old copies (issue 1163, 2026-11-21)

Owner's rule: the cutover's copies go only after 7 days AND one restore from the HomeLab copy of the
nightly dump is proven. Both held on 2026-11-21.

- **Proof.** Backup `20261121T021505Z` (the newest complete one, `homelab:/mnt/hdd/backups/vps-mini-postgres/`,
  1.6 GB, nine databases) was pulled, its `SHA256SUMS` verified, and every `<database>.dump` restored
  with `pg_restore --exit-on-error` into a scratch cluster (initdb on port 5498, `pg-apply
  --no-schemas` first, run with vps `scripts/restore-drill-pg-dev.sh` and `PG_DEV_PORT`/`PG_DEV_SOCKDIR`
  pointed at it). Compared with the backup's `counts.tsv` (exact `COUNT(*)` per table and relation-kind
  counts, taken inside the dump's own snapshot): `DRILL PASS`, zero differences in all nine databases
  (agent_workflows 44 tables / 96,196 rows, athena 71 / 216,105, postgres 50 / 1,407, shared 161 /
  4,125,469, spike_s1 36 / 2,380, weatherorb 51 / 38,668,117, weatherorb_dbos 13 / 383,989,
  weatherorb_accounts_test 15 / 4, one weatherorb test database 1 / 8,500). The scratch cluster is
  stopped and deleted.
- **Removed.** The Docker volume `vps_postgres-dev-data` (no container referenced it), Athena's old
  data directory `~/.local/state/athena/pg18` (its `com.iu.athena-postgres` plist was already gone;
  `pgsock/` stays, the bare server serves it), and the cutover dumps under
  `~/.local/state/pg-cutover/*/dumps`. Weatherorb's data and the `colima-athena-poc` disk
  (the owner's call) were not touched.
- **No rollback to the old copies any more.** The bare server is the only copy of what was written
  since the cutover; recovery is the nightly dump (`docs/recovery-drill.md`). `make pg-rollback-drill`
  and `make pg-cutover` need the old container and Athena's data directory and no longer run.

## Statement statistics

`pg_stat_statements` is preloaded (`shared_preload_libraries` in `cluster.yaml`, with `compute_query_id auto`), so every
statement of every database is counted and timed. The extension, which gives a database the view, is declared in the databases
that apps use: `postgres`, `shared`, `agent_workflows`, `weatherorb`, `weatherorb_dbos` and `fpp`. `athena` (retired),
`spike_s1` and `weatherorb_accounts_test` have none; their statements are still counted. The VPS server takes the same later.

| Setting | Value | Why |
|-|-|-|
| `pg_stat_statements.max` | 10000 | above the default 5000: agent_workflows has a schema per tenant, so one statement is many entries |
| `pg_stat_statements.track` | `top` | a statement inside a function or trigger is timed within its caller, so no time is missed |
| `pg_stat_statements.track_utility` | off | utility statements (`ALTER ROLE ... PASSWORD`) are stored with their literals; a slow DDL or `VACUUM` is therefore not counted |

**The restart that loaded it:** 2026-12-01 17:55 CET, one-minute load 23.8. The five clients of `CLIENT_LABELS` were
stopped, `pg_ctl -m fast stop`, the brew label kickstarted, the clients started: Postgres answered again after 1 s, and the
whole window with the clients and the factory's `/health` took 5 s. The deploy locks of software-factory, agent-workflows and
argo were held so that no deploy met a stopped database. The queue was not drained and stayed `run`: a lead's token may not
set it, and a stopped factory admits nothing.

The library loads at server start only: a change to `shared_preload_libraries` or `.max` is pending until a restart (the
sequence of *Revert signal* below).

**Reading it:** `make pg-top-statements` (`scripts/pg-top-statements.ts`, reads the server only and files no Issue) prints per declared database the three
statements with the most total execution time, one tab-separated line each: database, query id, calls, total ms, mean ms, the
normalized statement cut to 200 characters. Comments, and any literal the server did not replace, are removed before printing.
Exit 2 when the server cannot be read.

The view has no time axis, so each run keeps the day's first copy of the counters (no statement text) in
`~/.local/state/pg-statements/` and subtracts the newest copy at least 6.5 days old; older copies are deleted. Without one,
the counters count since they started (stderr says which window it printed). Nothing is reset, so other readers of the view
keep their data. The window is a week only when the finder ran about a week ago.

For one statement by hand, in any database with the extension:
`SELECT calls, total_exec_time, mean_exec_time, rows, query FROM pg_stat_statements WHERE queryid = <id>;`

## Settings

Sized for a 32 GiB host shared with every agent, about 60 clients: `max_connections` 100,
`shared_buffers` 512 MB (the rest is the OS page cache; see *Revert signal* below),
`effective_cache_size` 8 GB, `work_mem` 16 MB, `maintenance_work_mem` 128 MB (three autovacuum workers may each take it; 512 MB let a vacuum pass hold 1.5 GiB of the tenant class),
`max_locks_per_transaction` 1024 (the nightly dump holds one transaction over every table of a
database, and agent_workflows has one schema per tenant), `max_wal_size` 4 GB. The server's time
zone stays Europe/Berlin (weatherorb's and Athena's); the databases that came from the Docker
container keep the UTC they had there as a database setting.

### Revert signal for `shared_buffers`

512 MB holds what is left on the server: the databases `shared` (1.1 GB), `agent_workflows` (1.4 GB)
and `athena` (115 MB) with about 20 connections; the OS page cache carries the rest. It was 2 GB
(4 GB before that) for weatherorb's nearest-spot p95 (31–38 ms at 4 GB, 81–104 ms at the stock 128 MB),
and its nine launchd jobs are disabled while V2 is built. Two signals move it back:

- **weatherorb V2 serves again:** it states its own need (a measured p95 against buffers) in its own
  plan; do not assume 2 GB or 4 GB.
- **The factory API's latency rises** (`factory health get`, or the p95 of its routes in HyperDX):
  go back to **1 GB** first, not straight to 2 GB.

Either way: edit `shared_buffers` in `config/postgres/cluster.yaml`, `make pg-apply` (reports it
pending), then one detached restart on the pattern of `scripts/pg-cutover.sh`, run by the owner or the
orchestrator: they run `factory queue set drain`, stop the clients (`CLIENT_LABELS`), `pg_ctl -m fast stop`,
kickstart the brew label, start the clients, then `factory queue set run`. A lead does not run it: it raises
a Decision or defers until the orchestrator has drained the queue. Never `launchctl kickstart -k` (a smart shutdown).

## Process type

The server runs at launchd's **Interactive** process type, priority 31 (`ps -o pri=` of the postmaster and every backend),
the same band as every agent and test a terminal starts. Without the key launchd throttles the job's CPU and I/O (priority 20),
and the factory, agw and every native app, which all wait on this server, starve with it when the host is loaded: on
2026-11-14 at load 200 a factory capacity read timed out after 88 s, and after the key it took 1 s.

Brew writes `~/Library/LaunchAgents/sh.brew.postgresql@18.plist` from the formula's `service` block, which has no
`ProcessType`, on every `brew services start|restart` and every `brew upgrade postgresql@18`. So the file is converged, the
way `make _colima-supervise` does for colima:

| | |
|-|-|
| `make pg-process-type` | Writes `ProcessType Interactive` into the plist (idempotent; resolves `sh.brew.` or `homebrew.mxcl.`). **Never reloads.** Runs from `make setup`. Says whether the loaded job still runs the old definition (`launchctl print` shows `spawn type = interactive`). |
| `make brew-upgrade` | Asserts it after an upgrade (`scripts/brew-upgrade.sh`). |
| `make mini-ps` / `make doctor` / the heartbeat | The registry entry says `process_type: interactive`: FAIL when the running postmaster is below priority 31 or the plist file lost the key (`docs/mini-registry.md` §Process type). |

After a `brew services restart` (or an upgrade) that rewrote the file, run `make pg-process-type`, then reload the job: a
reload is the only way, `taskpolicy` on the running postmaster did not change its priority.

**The reload is a host-lane step** (it stops the server every client waits on): only when the one-minute load is under 24
(`uptime`), detached, on the pattern of `scripts/pg-cutover.sh` and of the `shared_buffers` restart in *Revert signal*,
run by the owner or the orchestrator: `factory queue set drain`; stop the clients (`CLIENT_LABELS` in `scripts/pg-cutover.sh`); `pg_ctl -m fast stop`;
`launchctl bootout gui/$(id -u)/sh.brew.postgresql@18` and wait until `launchctl print` no longer finds it;
`launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/sh.brew.postgresql@18.plist`; wait for `pg_isready`; start the clients;
`factory queue set run`. Never `launchctl kickstart -k` (a smart shutdown). The 2026-11-14 hand run took 77 s. A lead does not run this reload: it raises a Decision or
defers until the orchestrator has drained the queue.

Check: `ps -o pri= -p $(head -1 /opt/homebrew/var/postgresql@18/postmaster.pid)` and one backend
(`ps -axo pri=,command= | grep 'postgres: '`) print 31, like `ps -o pri= -p $$` in a terminal.

## Data placement

Internal disk: this server's data directory, Docker and the Colima VM disk, swap, everything the
factory and the boot path need. External SSD: bulk data only, first weatherorb's raw data (its
`data/` and `products/` directories and `~/orb`, about 184 GB), behind the volume contract of the
plan rows `ssd-prep` and `ssd-adopt` (`docs/plan.yaml`).
