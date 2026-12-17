---
name: rollhook
allowed-tools: Bash(rollhook *)
description: Ask RollHook, the deploy service of the VPS, what runs and whether a deploy worked, through the rollhook CLI. Use when asked what version or commit is live in production, whether a deploy finished or why it failed, for a job's log, to check a deploy before it runs (dry run, validate), or to roll a production service back. Replaces ssh and docker calls to the VPS. A deploy itself is a push to master.
---

# rollhook: what runs on the VPS, and why a deploy failed

`rollhook` is the RollHook client (repo `~/SourceRoot/rollhook`, a release binary installed by `make setup`). The launcher adds the server and a token through `secrets-run`: the read token for every verb, the operate token for `deploy` and `rollback` only. **Never ssh to the VPS to learn what runs.** Data goes to stdout (json when piped), errors are one line on stderr that ends with the next command.

Verbs, live from the CLI (if you see the command and not its output, run it):

!`rollhook --help 2>&1 || echo "rollhook is not on this machine"`

(`serve` and `token` belong to the server: the launcher refuses them. A token is minted in the container, never by an agent.)

## Which verb for which question

| Question | Command |
|-|-|
| What runs in production? | `rollhook status` (one service: `rollhook status email-gateway`) |
| Is commit X live and healthy? | `rollhook verify <service> --sha <sha>`: 0 yes, 10 a deploy of it is still running, 1 no (names what runs) |
| Did my deploy finish? | `rollhook jobs --app <service> --limit 3`, then `rollhook logs <job-id>` |
| Why did it fail? | `rollhook jobs --status failed --limit 1 --format json`: the job's `failure` has `kind`, `message` and a `hint` that names the fix |
| What did the new container print? | `rollhook logs <job-id> --container` (unhealthy, health_timeout, exited) |
| Would this deploy work? | `rollhook deploy <image> --dry-run`; a compose file alone: `rollhook validate compose.yml` (no server, no secret) |

Wait for a deploy with `rollhook verify` (a push to master deploys, then `verify` exits 0), not with sleep: exit 10 means look again after the job's log moves.

## Failure kinds

| Kind | What to do |
|-|-|
| compose_invalid | Fix the compose file as the message says: healthcheck, no ports, no container_name, image uses IMAGE_TAG. `rollhook validate` finds all at once |
| unhealthy, health_timeout, exited | The new container's own output: `rollhook logs <job-id> --container`. Fix the app or its healthcheck; the old version kept running |
| image_missing, pull_failed | The image never reached the host: re-run the push from CI |
| service_not_found, service_ambiguous | The service has no running container yet, or its image is in several Compose services: name `--project` and `--service` |
| docker_unreachable, internal | A fault of RollHook or the host, not the app: report it with the job log, do not retry in a loop |
| interrupted | RollHook restarted mid-deploy: the push again |

Exit codes: 3 not authorised (a read token on a deploy or rollback), 4 not found, 5 conflict (an operate deploy of an image not on the host), 7 server unreachable, 10 pending.

## Deploy and rollback

A deploy goes through a **push to master** (CI builds, pushes the image, RollHook rolls it). `rollhook deploy` is for re-deploying an image already on the host, not a way around CI.

Rollback is right when production is broken **now** and the fix is not a minute away: `rollhook rollback <service> --wait` rolls to the newest earlier version still on the host as a normal, health-checked deploy (`--to <tag>` picks one; a 409 lists what is there). Then revert or fix the commit on master, or the next push deploys the break again. Not for a failed deploy: that one already kept the old version running.

## If the launcher refuses

A launcher error that it cannot read a rollhook ref means the token is not in this machine's cache: `make -C ~/SourceRoot/dotfiles secrets-reseal-request`, wait. Never put a token in a file or paste one in a command. A `ROLLHOOK_TOKEN` or `ROLLHOOK_URL` already in the environment wins over the launcher's.
