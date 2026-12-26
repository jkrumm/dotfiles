# config/postgres

One server, the bare Homebrew `postgresql@18`, as code: `config/postgres/cluster.yaml` declares
settings, client auth, roles (passwords as `op://` refs via `secrets-run`), databases, grants,
schemas, extensions. `make pg-plan` / `make pg-apply` converge it (idempotent, never drops);
`make pg-fresh-build` (`scripts/pg-cutover.sh`) proves a fresh cluster from it plus a restore equals the live one;
`make pg-top-statements` prints the slowest statements per database;
A restart stops every client, the factory's database included: `docs/postgres.md` §Restarting the server. The mini's server is never Docker and never on the external SSD. `docs/postgres.md`.
The tool also converges a container Postgres on another host from that server's own file (`--config`, `server.managed: container`, an ssh forward): `docs/postgres.md` §A second server.
It runs at launchd's Interactive ProcessType (priority 31, not the throttled 20); brew drops the key on every restart/upgrade, so `make pg-process-type` re-pins the file (`make setup` runs it) and the reload is a host-lane step: `docs/postgres.md` §Process type.
