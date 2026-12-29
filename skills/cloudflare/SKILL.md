---
name: cloudflare
description: Cloudflare frontend deploys to Workers through Alchemy (static assets, previews, state, CI token; the standard is deploy-alchemy.md beside this file) and API operations across VPS and HomeLab — DNS records, tunnel ingress, multi-zone. Single skill for both servers; uses op://common/cloudflare for shared bits and per-server vaults for tunnel TOKEN/ID. Never exposes the API token to Claude Code directly.
---

# Cloudflare API Skill

Source of truth: `~/SourceRoot/dotfiles/skills/cloudflare/`. Symlinked into `~/.claude/skills/cloudflare/` by `dotfiles/Makefile` so it's globally available.

Handles DNS + tunnel operations for **both** the VPS and the HomeLab from a single skill. Pick a target — `vps` or `homelab` — based on the user's request or the current repo (`cwd` under `~/SourceRoot/vps/` → vps; under `~/SourceRoot/homelab/` → homelab).

**HomeLab refs:** `homelab/.env.tpl` holds the tunnel ID but not the API token, account ID or zone ID, so every call here names those `op://common/cloudflare` refs on the `op run` line itself (`op run` resolves references already in the environment).

**Paths:** `--env-file=$HOME/<target>/.env.tpl`, never `~/…` — `~` is not expanded after `=`, and `op run` fails with `open ~/vps/.env.tpl: no such file`.

**Execution model:** Every API call runs *on the target server* via `ssh <target> '… op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'…'"'"''`. The API token (`CLOUDFLARE_MANAGE_TOKEN`) stays in 1Password — never passed as a CLI argument, never visible to Claude Code, never logged.

---

## Frontend deploy: Workers through Alchemy

Frontends deploy to Cloudflare Workers through Alchemy; the split between frontends and servers is in `repo-standards`.
Before you write or change a frontend's stack, Read `deploy-alchemy.md` beside this file: the standard, the pilot's
findings and the domain cutover.

CI token: one account-level deploy token (**cf-deploy**), this account and all zones. Its value is the GitHub secret `CLOUDFLARE_API_TOKEN` (with
`CLOUDFLARE_ACCOUNT_ID`); read the 1Password item through `/secrets`, never write the value into a file or a log.

| Permission | For |
|-|-|
| Workers Scripts: edit | the Worker |
| Secrets Store: edit | Alchemy's state |
| Workers KV Storage, Workers R2 Storage, D1, Cloudflare Pages: edit | wrangler deploys |
| Workers Routes: edit | routes |
| Zone: read | zone lookup |
| Account Settings: read | account lookup |

No DNS permission. A domain cutover's DNS delete and its rollback re-create use a DNS-capable token, by hand.

## 1Password Layout

Shared values live in **`common`** (used by both servers). Per-server bits live in their respective vault. The VPS and HomeLab run **separate Cloudflare Tunnels** — each has its own `TUNNEL_ID` and tunnel `TOKEN`, but they share API token + account + zone IDs. The mini's guest tunnel is a third one, see below the table.

| Env var | 1Password ref | Notes |
|-|-|-|
| `CLOUDFLARE_MANAGE_TOKEN` | `op://common/cloudflare/MANAGE_API_TOKEN` | Dashboard name **cf-manage**. All zones: DNS:Edit, Cache Rules:Edit, Workers Routes:Edit, Bot Management:Edit, Zone Settings:Edit · all accounts: Cloudflare Tunnel:Edit, Account Rulesets:Edit, Account Filter Lists:Edit (the last two are required by the Cache Rules API), Workers Scripts:Edit (workers.dev subdomain, version URLs), Account Analytics:Read. **Every snippet in this skill uses it.** Permission edits take a few minutes to propagate — a `10000 Authentication error` right after an edit is usually just that. |
| `CLOUDFLARE_API_TOKEN` | `op://common/cloudflare/DNS_API_TOKEN` | Dashboard name **dns-acme**. Zone.DNS only — Traefik (as `CF_DNS_API_TOKEN`) / Caddy ACME DNS-01. Not for this skill: it cannot read tunnels or rulesets. |
| — | `op://common/cloudflare/DEPLOY_API_TOKEN` | Dashboard name **cf-deploy**. The one CI deploy token for every repo's Cloudflare deploys; permissions: *Frontend deploy* above. No DNS (cf-manage owns DNS). CI only — GitHub secret `CLOUDFLARE_API_TOKEN`, seeded like the purge token below, beside `CLOUDFLARE_ACCOUNT_ID` from `ACCOUNT_ID`. |
| — | `op://common/cloudflare/CACHE_PURGE_TOKEN` | Dashboard name **CACHE_PURGE_TOKEN**. Zone.Zone:Read + Zone.Cache Purge, all zones. CI only — GitHub secret `CLOUDFLARE_PURGE_TOKEN`. |
| `CLOUDFLARE_ACCOUNT_ID` | `op://common/cloudflare/ACCOUNT_ID` | Account ID — same across all zones/tunnels. |
| `CLOUDFLARE_ZONE_ID` | `op://common/cloudflare/ZONE_ID_JKRUMM_COM` | Zone ID for `jkrumm.com`. Other zones (`basalt-ui.com`, `rollhook.com`, `shutterflow.app`) are looked up on demand. |
| `CLOUDFLARE_TUNNEL_ID` | `op://vps/cloudflare-tunnel/TUNNEL_ID` *(VPS)*<br>`op://homelab/config/CLOUDFLARE_TUNNEL_ID` *(HomeLab)* | Per-server tunnel UUID. |
| `CLOUDFLARE_TUNNEL_TOKEN` | `op://vps/cloudflare-tunnel/TOKEN` *(VPS)*<br>`op://homelab/cloudflare-tunnel/TOKEN` *(HomeLab)*<br>`op://mini/cloudflare-tunnel/TOKEN` *(mini, guests)* | Per-tunnel cloudflared auth token. The mini's is read by its LaunchAgent through `secrets-run`. |

**Mini tunnel (`mini`, guests).** One hostname, `johome.jkrumm.com` → `http://127.0.0.1:7747`, then `http_status:404`. Its LaunchAgent and routes belong to the home repo (`make tunnel-setup`, `tunnel-teardown`, `tunnel-status`): do not change its ingress or DNS from this skill.

---

## Per-Target Architecture

| | **VPS** | **HomeLab** |
|-|-|-|
| Repo | `~/SourceRoot/vps/` | `~/SourceRoot/homelab/` |
| SSH | `ssh vps` | `ssh homelab` |
| `.env.tpl` location | `~/vps/.env.tpl` | `~/homelab/.env.tpl` |
| Tunnel ingress model | `*.jkrumm.com → https://traefik:443` plus **one explicit entry per apex/other-zone host** (`jkrumm.com`, `basalt-ui.com`, `www.basalt-ui.com`, `rollhook.com`, …) — a wildcard never matches its own apex. Subdomain of jkrumm.com = CNAME only. Apex or another zone = CNAME **and** an ingress entry (GET → insert before the catch-all → PUT). | Per-subdomain entries with a `http_status:404` catch-all. Adding a public subdomain = (1) Caddyfile site block, (2) DNS CNAME, (3) tunnel ingress entry **before** the catch-all. |
| Reverse proxy | Traefik v3 (Docker labels) | Caddy (manual `Caddyfile`) |

**Both** tunnels evaluate independently — adding a hostname to one does not affect the other. Each VPS/HomeLab subdomain has a CNAME pointing to **its** tunnel via `${CLOUDFLARE_TUNNEL_ID}.cfargotunnel.com`.

---

## Authentication Pattern

Use single-quote wrapping so `${VAR}` references are expanded by the **remote** shell (after 1Password injects them), not by the local shell:

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'
  curl -s "https://api.cloudflare.com/client/v4/zones" \
    -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" \
    | python3 -m json.tool
'"'"''
```

**Why:** Double-quoting the SSH command lets the local shell expand `${CLOUDFLARE_MANAGE_TOKEN}` to an empty string before it ever reaches the remote shell, producing an auth error. The `'…' '"'"' …'"'"' '…'` pattern passes the inner string literally to the remote, where `op run` has injected the secret.

---

## Common Operations

Substitute `<target>` with `vps` or `homelab` in each command.

### List all zones

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s "https://api.cloudflare.com/client/v4/zones" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" | python3 -c "import json,sys; r=json.load(sys.stdin); [print(z[\"name\"],z[\"id\"]) for z in r[\"result\"]] if r[\"success\"] else print(\"ERR:\",r[\"errors\"])"'"'"''
```

### List DNS records for a zone

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records?per_page=100" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" | python3 -c "import json,sys; r=json.load(sys.stdin); [print(rec[\"type\"],rec[\"name\"],\"->\",rec[\"content\"]) for rec in r[\"result\"]] if r[\"success\"] else print(\"ERR:\",r[\"errors\"])"'"'"''
```

### Add a DNS CNAME record (subdomain → tunnel, proxied)

For HTTP services routed through the target's Cloudflare Tunnel.

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" -H "Content-Type: application/json" --data "{\"type\":\"CNAME\",\"name\":\"SUBDOMAIN\",\"content\":\"${CLOUDFLARE_TUNNEL_ID}.cfargotunnel.com\",\"proxied\":true}" | python3 -c "import json,sys; r=json.load(sys.stdin); print(\"OK:\",r[\"result\"][\"name\"]) if r[\"success\"] else print(\"ERR:\",r[\"errors\"])"'"'"''
```

Replace `SUBDOMAIN` with the bare subdomain label (e.g. `myapp`).

### Add a DNS A record (grey cloud — `proxied:false`)

For services that bypass Cloudflare:
- **Raw TCP** that Cloudflare doesn't proxy on non-Enterprise plans (e.g. MySQL/MariaDB on `fpp-db.jkrumm.com`)
- **Tailscale-only** services (point at the Tailscale IP — public internet can't reach CGNAT)

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" -H "Content-Type: application/json" --data "{\"type\":\"A\",\"name\":\"SUBDOMAIN\",\"content\":\"PUBLIC_OR_TAILSCALE_IP\",\"proxied\":false}" | python3 -c "import json,sys; r=json.load(sys.stdin); print(\"OK:\",r[\"result\"][\"name\"],\"->\",r[\"result\"][\"content\"]) if r[\"success\"] else print(\"ERR:\",r[\"errors\"])"'"'"''
```

Replace `SUBDOMAIN` and `PUBLIC_OR_TAILSCALE_IP`.

### Delete a DNS record

List first, find the record's ID, then:

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records/RECORD_ID" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" | python3 -c "import json,sys; r=json.load(sys.stdin); print(\"OK\" if r[\"success\"] else r[\"errors\"])"'"'"''
```

### Look up Zone ID for a secondary domain

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s "https://api.cloudflare.com/client/v4/zones?name=other-domain.com" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" | python3 -c "import json,sys; r=json.load(sys.stdin)[\"result\"]; print(r[0][\"id\"],r[0][\"name\"]) if r else print(\"not found\")"'"'"''
```

### Inspect current tunnel ingress config

```bash
ssh <target> 'CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM op run --env-file=$HOME/<target>/.env.tpl -- bash -c '"'"'curl -s "https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/cfd_tunnel/${CLOUDFLARE_TUNNEL_ID}/configurations" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" | python3 -c "import json,sys; r=json.load(sys.stdin); [print(i.get(\"hostname\",\"catch-all\"),\"->\",i[\"service\"]) for i in r[\"result\"][\"config\"][\"ingress\"]] if r[\"success\"] else print(\"ERR:\",r[\"errors\"])"'"'"''
```

### Insert one ingress entry (either server)

PUT replaces the **entire** ingress list, so never write a PUT by hand. `tunnel-ingress.py` (beside this file) GETs the
list, inserts one host before the catch-all and PUTs it back. It PUTs nothing when the GET fails, the list has no
catch-all or the host is already listed. An `https` service gets `originRequest.noTLSVerify` (Traefik has an internal
certificate).

```bash
SERVER=vps HOST=HOSTNAME SERVICE=https://traefik:443   # HomeLab: SERVER=homelab SERVICE=http://caddy:80
ssh "$SERVER" "CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID op run --env-file=\$HOME/$SERVER/.env.tpl -- python3 - insert '$HOST' '$SERVICE'" < ~/SourceRoot/dotfiles/skills/cloudflare/tunnel-ingress.py
```

### Remove one ingress entry (either server)

`remove` drops the one entry of a host and keeps every other. It PUTs nothing when the GET fails, the list has no
catch-all, or the host is listed more than once or not at all. It does not touch DNS: delete the CNAME with *Delete a
DNS record* above.

```bash
SERVER=vps HOST=HOSTNAME   # HomeLab: SERVER=homelab
ssh "$SERVER" "CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID op run --env-file=\$HOME/$SERVER/.env.tpl -- python3 - remove '$HOST'" < ~/SourceRoot/dotfiles/skills/cloudflare/tunnel-ingress.py
```

### First-time setup of an empty tunnel

Only for a new tunnel (fresh provisioning): `init` GETs first and writes `HOST` plus the `http_status:404` catch-all only
when the answer is successful and holds no hostname entry. VPS: the wildcard `*.<DOMAIN>`.

```bash
SERVER=vps HOST='*.example.com' SERVICE=https://traefik:443
ssh "$SERVER" "CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID op run --env-file=\$HOME/$SERVER/.env.tpl -- python3 - init '$HOST' '$SERVICE'" < ~/SourceRoot/dotfiles/skills/cloudflare/tunnel-ingress.py
```

---

## Workflow: Add a new public app on **VPS**

1. Deploy the app's compose (it joins the `proxy` network, has `traefik.http.routers.<name>.rule=Host(\`<sub>.<DOMAIN>\`)` labels)
2. Add DNS CNAME record (subdomain → VPS tunnel)
3. Verify: `curl -I https://<sub>.<DOMAIN>/health`

No tunnel ingress change for a `*.jkrumm.com` subdomain. An **apex** (`jkrumm.com`, `example.com`) or a host in another zone needs an ingress entry too — without it cloudflared answers `404` with `cf-cache-status: DYNAMIC` and an empty body. Insert it with *Insert one ingress entry* above, so the other entries survive.

## Workflow: Add a new public app on **HomeLab**

1. Update `Caddyfile` with the new site block (HTTPS + HTTP variant)
2. Update `docker-compose.yml` — add the service, attach to `cloudflared` network
3. Add DNS CNAME record (subdomain → HomeLab tunnel)
4. Add the tunnel ingress entry: *Insert one ingress entry* above, `SERVER=homelab SERVICE=http://caddy:80`
5. Push + redeploy:
   ```bash
   git push && ssh homelab "cd ~/homelab && git pull && op run --env-file=.env.tpl -- docker compose up -d --force-recreate caddy <newapp>"
   ```
6. Verify: `curl -I https://<sub>.jkrumm.com`
7. Add to `uptime-kuma/monitors.yaml` and run the sync (see homelab README).

## Workflow: Add a Tailscale-only or raw-TCP service

1. Add an A record with `proxied:false` (grey cloud) → Tailscale IP or VPS public IP
2. No tunnel ingress change — traffic doesn't flow through Cloudflare at all
3. For raw TCP exposure (e.g. MariaDB), open the host port at the firewall level and rely on app-level TLS + auth — see `vps/AGENTS.md` Security Invariants for the documented exception pattern.

---

## Edge cache for static sites (Cache Rule + purge on deploy)

Full pattern and rationale: `vps/docs/edge-cache.md`. Origin nginx sets the headers (HTML: `Cache-Control: public, max-age=0, must-revalidate` + `Cloudflare-CDN-Cache-Control: max-age=31536000`; hashed assets `immutable`); Cloudflare only needs **one Cache Rule per hostname** making it eligible and deferring to origin. Purge happens in CI via `jkrumm/rollhook-action@v1` (≥ v1.10: `cloudflare_purge_hosts` — newline/comma list, validated before the build — + `cloudflare_api_token`; per-host result table in the job summary) — never here, never `purge_everything` (the jkrumm.com zone also fronts the image CDN).

**Token split:** rules are set with `CLOUDFLARE_MANAGE_TOKEN` (1Password + servers only); the purge runs in CI with `CACHE_PURGE_TOKEN`, which sits in public repos' GitHub secrets and so stays Zone:Read + Cache Purge only. Seed it without printing it — the VPS service account reads `common/`:

```bash
ssh vps "op read 'op://common/cloudflare/CACHE_PURGE_TOKEN'" | { IFS= read -r t && [ -n "$t" ] && printf %s "$t" | gh secret set CLOUDFLARE_PURGE_TOKEN --repo jkrumm/<repo>; }
# a bare `op read | gh secret set` stores an empty secret and exits 0 when the field is missing
```

### Provision / verify a site — use the vps make targets, not snippets

Run on the VPS (`ssh vps 'cd ~/vps && make … ENV=prod'`). `scripts/edge-cache.py`, stdlib Python, idempotent:

```bash
make edge-cache-apply  HOST=example.com DRY_RUN=1   # preview
make edge-cache-apply  HOST=example.com             # proxied CNAMEs (apex + www) → VPS tunnel, ingress entries, Cache Rule upsert; then status
make edge-cache-status HOST=example.com             # ✓/✗ checklist with fix hints + live MISS→HIT probe; exit 1 on any ✗
```

`apply` never overwrites a DNS record pointing elsewhere, preserves every other ingress entry / Cache Rule, and round-trips the whole tunnel config. Order for a new site: deploy the new nginx headers **first**, then `apply` — a Cache Rule over an origin without `Cache-Control` falls back to Cloudflare's default TTL and caches unpurged HTML.

### Manual purge of one hostname (CI normally does this)

```bash
ssh vps 'op run --env-file=$HOME/vps/.env.tpl -- bash -c '"'"'curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/purge_cache" -H "Authorization: Bearer ${CLOUDFLARE_MANAGE_TOKEN}" -H "Content-Type: application/json" --data "{\"hosts\":[\"HOST\"]}" | python3 -c "import json,sys; r=json.load(sys.stdin); print(\"OK\" if r[\"success\"] else r[\"errors\"])"'"'"''
```

`cf-manage` has no Cache Purge — swap in `$(op read op://common/cloudflare/CACHE_PURGE_TOKEN)` for the bearer.

### Verify

`make edge-cache-status HOST=…` (above). By hand: `curl -sI https://HOST/ | grep -i cf-cache-status` twice → `MISS` then `HIT`; after a deploy → `MISS` again.

---

## Useful Reference

CF API base: `https://api.cloudflare.com/client/v4`

| Endpoint | Method | Purpose |
|-|-|-|
| `/zones` | GET | List zones (filter: `?name=domain.com`) |
| `/zones/{zone_id}/dns_records` | GET / POST | List / create DNS records |
| `/zones/{zone_id}/dns_records/{id}` | PUT / DELETE | Update / delete DNS record |
| `/accounts/{account_id}/cfd_tunnel` | GET | List tunnels |
| `/accounts/{account_id}/cfd_tunnel/{tunnel_id}/configurations` | GET / PUT | Get / replace tunnel ingress config |
| `/zones/{zone_id}/rulesets/phases/http_request_cache_settings/entrypoint` | GET / PUT | Get / replace Cache Rules |
| `/zones/{zone_id}/purge_cache` | POST | Purge (`{"hosts":[…]}` — all plans) |

All responses: `{"success": bool, "result": …, "errors": [...]}`.
