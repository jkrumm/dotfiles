---
name: secrets
allowed-tools: Bash(secrets-run --help *)
description: 1Password secrets management — vault structure, op:// references, .env.tpl patterns, adding/rotating secrets, cron setup, troubleshooting; on the headless mini, reading and injecting secrets through the secrets-run shim (read, run, export, put)
---

# Secrets — 1Password

Verbs of secrets-run, live from the CLI (if you see the command and not its output, run it):

!`secrets-run --help 2>&1 || echo "secrets-run is not on this machine"`

## Which machine uses what

| Machine | Use |
|-|-|
| Mac mini (headless, `cache` backend) | `secrets-run read`, `run`, `export`, `put`. Never `op`: `op read` and `op run` hang on a biometric prompt. |
| MacBook (`op` backend, a human present) | `op` with `--account`, or the shell helper `op_run`, which resolves the account from the cwd (`~/.zsh/conf.d/secrets.zsh`). |
| Servers (homelab, VPS) | `op` with a service account token. Recipes: `server.md`. |

The shim has no list verb, so on the mini there is no listing of items or vaults. Discovery (`op vault list --account <acct>`, `op item list --vault <vault> --account <acct>`) runs on the MacBook.

Accounts: `tkrumm` for `~/SourceRoot/` (personal), `careerpartner` for `~/IuRoot/` (work). The mini's shim defaults to `tkrumm`; an IU caller passes `OP_ACCOUNT=careerpartner` at the call site.

## Mini: read, inject, put

```bash
secrets-run read op://vault/item/field
secrets-run run --env-file=.env.tpl -- bun test
printf '%s\n' "$value" | secrets-run put op://vault/item/field                 # new item or field
printf '%s\n' "$value" | secrets-run put op://vault/item/field --replace        # rotate
secrets-run put op://vault/item/field --generate --length 32                    # random, never printed
```

- The value comes from stdin or `--generate`, never argv. A field that already holds a value is left alone: `put` exits 3 unless `--replace`.
- A rotation reaches the mini only through its cache. `put --replace` that exits 1 with "serves the old one", and any replace made on the MacBook, need the owner's `make secrets-seed` on the MacBook: `secrets-seed-new` and `secrets-reseal-request` read only refs the cache lacks.
- `put` refuses the work account, a vault outside `headless.refs` or cut to `read` or `none` in `service-account.grants`, and the built-in vaults (Private, Personal, Employee, Shared). The message names the case and that it is an Errand for the owner. There is no delete verb.
- A personal ref the cache lacks, in a `headless.refs` vault (not granted `none`), is fetched once through the service account and kept: nothing to do.
- A work-account ref, or one the service account cannot read: add it to `headless.iu.refs` (work) or `headless.refs` in `dotfiles-private`, commit and push, then `make secrets-reseal-request`. It is the only route for a missing ref: do not hand-write an `ask-human` for a reseal. `make secrets-reseal-status` lists the open set.
- Exit codes: 0 ok (`run`: the command's own rc), 1 error, 2 unknown verb, 3 `put` left an existing value.

## Templates

- `.env.tpl` is git-tracked and holds only `KEY=op://vault/item/field` lines and plain config; one per project root. `run` without `--env-file` reads `.env.tpl` from the git root or cwd, and fails when it is missing.
- Single-line values only. Interpolation (`${VAR}`, `$VAR`), backslashes and escaped quotes are refused unless the value is single-quoted.
- Refs: vault lowercase, item the service name, field short (`PASSWORD`, `TOKEN`).

## MacBook: add and rotate

```bash
op item create --vault <vault> --account <acct> --category "API Credential" --title <service> 'FIELD[password]=<value>'
op item edit <item> --vault <vault> --account <acct> 'FIELD[password]=<new-value>'
op item edit <item> --vault <vault> --account <acct> 'username[delete]' 'credential[delete]' 'type[delete]' 'filename[delete]' 'valid from[delete]' 'expires[delete]' 'hostname[delete]'
```

- `API Credential` adds template junk fields: delete them on create (the third line).
- Then add the ref to `.env.tpl` and commit it. A rotated value needs no file change, but the mini serves the old value until a full `make secrets-seed` on the MacBook with the owner there (`make secrets-reseal-request` does nothing here); on the mini `put --replace` updates both for a personal ref. Restart what holds the old value.

## Vaults

- Per-server vault: that server's secrets (DB passwords, tunnel tokens). `common`: cross-server secrets (shared API tokens, notification credentials).
- A `config` item holds non-secret but sensitive values (Tailscale IPs, internal URLs, push URLs with a token in the path).
- Only actual secrets go in vaults. Public config (emails, flags) is a plain value in `.env.tpl`.

## Troubleshooting

| Symptom | Fix |
|-|-|
| `could not resolve secret reference` | Wrong vault, item or field in the tpl. Check with `op item get <item> --vault <vault> --account <acct>` on the MacBook. |
| `secrets-run` exit 1, rate limit | 1,000 service-account reads an hour per token; retry later. |
| `secrets-run` exit 1, ref in neither cache nor reach | Work account or unserved vault: `make secrets-reseal-request`. No token: `make secrets-service-account` on the MacBook. |
| `authorization timeout` (MacBook) | Touch ID prompt unanswered: retry. |
| `More than one vault matches` | Use the vault ID, not the name. |
| Compose "variable not set" on `down` | Harmless. |

## Security

- Never create a `.env` with real values, commit a secret value to git, or log or echo one.
- Tailscale IPs and internal URLs go in a 1Password `config` item, never plain in `.env.tpl`.
- Editing `scripts/secrets-run` carries a guardrail (tests, lint, docs, adversarial `/review`): dotfiles `AGENTS.md` §Secrets.

## Elsewhere

- Servers (homelab, VPS): service account, SSH, cron, sudo: `server.md`.
- Cloudflare tokens and tunnels: skill `cloudflare`.
- The seed (`make secrets-seed`, interactive, needs a present human) and the data half (`headless.refs`, the cache): dotfiles `AGENTS.md` §Secrets, `scripts/AGENTS.md` §Secrets. After a reseed: `make secrets-freshness-check`.
