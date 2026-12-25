# Servers: service account, SSH, cron

Read this when a job or script on homelab or the VPS needs a secret, when a cron entry reads one, or when you run a remote command over SSH. The mini does not use this: it runs `secrets-run` (skill `secrets`).

## Service account

- Each server has a dedicated service account with least-privilege vault access. Its token sits in `<vault>/service-account/TOKEN` and is exported as `OP_SERVICE_ACCOUNT_TOKEN` in `~/.bashrc` and `~/.profile`.
- `op vault list` shows which vaults the account reaches. Use it to verify.

## Non-interactive SSH

Tailscale SSH (`ssh homelab`, `ssh vps`) is keyless. It ignores `~/.ssh/environment` and `PermitUserEnvironment`. The 1Password SSH agent hangs: never rely on it.

The token goes at the top of `~/.bashrc`, above the interactive guard. Ubuntu's default `.bashrc` returns early for non-interactive shells, so anything below the guard is invisible to `ssh server "cmd"`:

```bash
export OP_SERVICE_ACCOUNT_TOKEN="<token>"   # top of ~/.bashrc, above the guard
case $- in
    *i*) ;;
      *) return;;
esac
```

Then `ssh server "cd ~/repo && make up"` works.

Sudo (homelab asks for a password): the root passwords sit in the `Private` vault, local only, not reachable by server accounts. Run it from the MacBook (`op read` hangs on the mini), pipe the password on stdin, never in argv, and never SSH as root:

```bash
op read "op://Private/homelab-server/password" --account tkrumm | ssh homelab 'sudo -S <command>'
```

## Cron

Cron does not source `.bashrc` or `.profile`. Pick one pattern:

```cron
# A. user crontab, source the profile first (preferred)
*/2 * * * * . /home/<user>/.profile; op run --env-file=/path/.env.tpl -- /path/script.sh
# B. /etc/cron.d/ file, inline the token (a crontab may strip env lines)
OP_SERVICE_ACCOUNT_TOKEN=<token>
0 3 * * * <user> cd /path && op run --env-file=.env.tpl -- ./script.sh
```

C. A script that needs one value: `TOKEN=$(op read "op://vault/item/field")`. The calling environment must hold `OP_SERVICE_ACCOUNT_TOKEN`.

## Troubleshooting

| Symptom | Fix |
|-|-|
| `No accounts configured` | Token not in the environment: export it or source `.profile`. |
| Token empty in `ssh server "cmd"` | Export sits below the `.bashrc` guard: move it to the top. |
| `~/.ssh/environment` ignored | Tailscale SSH ignores it: use the top-of-`.bashrc` export. |
| Cron job not firing | Token missing from the cron environment: `. .profile;` prefix, or inline the token. |
| Caddy rejects a `cfut_` token | Old caddy-dns/cloudflare plugin: `docker compose build caddy`. |
