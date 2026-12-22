#!/usr/bin/env bash
# `set +x` first, before anything reads a secret: this script holds the
# Cloudflare API token in a shell variable, and `bash -x scripts/caddy-tailnet.sh`
# — the obvious way to debug a generator — would trace it straight to stderr.
# Same guard, same reason, as scripts/devhost-health-check.sh.
set +x
set -euo pipefail

# caddy-tailnet — expose this machine's dev servers over the tailnet, via Caddy.
#
# Runs ON the dev host. Regenerates a machine-local Caddy include; the generated
# file is deliberately NOT tracked in dotfiles because it names this machine's
# MagicDNS hostname and Tailscale IP, which the security rule keeps out of git.
# Regenerate it per machine rather than copying it between them.
#
# ONE REGISTRY: config/Caddyfile. Every `<name>.test { reverse_proxy
# localhost:PORT }` block in the tracked Caddyfile is a dev app, and every dev
# app automatically gets a clean tailnet door. A new app needs ZERO work here —
# that is the whole point. Before this, the Caddyfile's apps and
# ~/.config/caddy-tailnet.ports were two hand-maintained lists that drifted
# silently, and an app only reached the tailnet if you remembered the second
# one. That file is now an opt-out file (see the header it seeds).
#
# The Caddyfile is read via `caddy adapt` and the route JSON is walked — never
# regexed. See scripts/lib/caddy-registry.py for why the body defeats regex.
#
# ONE door: a clean wildcard door (https://<app>.$DEV_DOMAIN) — ONE Caddy site
# block on :443 of the tailnet IP, secured by a single wildcard Let's Encrypt
# cert via Cloudflare DNS-01. Opt-in per MACHINE: only emitted once
# ~/.config/caddy-tailnet.conf sets DEV_DOMAIN AND a chmod-600 Cloudflare
# token file exists. Needs `make caddy-dns-build` first — stock Homebrew Caddy
# ships zero DNS provider modules, so the ACME challenge has nowhere to run
# without it. See that target's comment for the brew-upgrade trap it exists to
# catch. (A per-app port-based `.ts.net` fallback door used to exist here too;
# retired — every app now gets only the clean door.)
#
# EXTRA DOORS: an app can ALSO be served at a fully-qualified hostname outside
# $DEV_DOMAIN, e.g. a name on another zone, from the machine-local
# ~/.config/caddy-tailnet.hosts (one `<fqdn> <app-name>` per line, `#` comments
# and blanks ignored; a missing file means no extra doors). Each line becomes its
# own site block with its own Let's Encrypt cert (same Cloudflare DNS-01 token),
# the same source guard and the same upstream handling as the app's wildcard
# door, and no landing page. The record pointing <fqdn> at this host's tailnet
# IP lives in DNS only; the generated include is untracked, the IP never is.
#
# It also serves a LANDING PAGE at https://$DEV_DOMAIN and at
# https://apps.$DEV_DOMAIN — and at any unmatched name, so a typo shows you what
# exists instead of a bare 404. It probes each app same-origin through generated
# `/_up/<name>` routes, so there is no new daemon and no CORS.
#
# The bare $DEV_DOMAIN needs its own A record: a *.$DEV_DOMAIN wildcard covers
# neither the parent name in DNS nor in the cert, so the apex is a second
# subject Caddy provisions separately. devhost-health-check.sh asserts BOTH
# records against the live tailnet IP for that reason — they drift apart.
#
# Why Caddy rather than `tailscale serve`: Tailscale issue #18827 drops
# WebSockets through serve/funnel every 10-40s, which is Vite HMR breaking on a
# timer. Caddy proxies upgrades transparently. `serve` remains right for
# always-on services (rb on :7730, the IU dashboard Funnel on :8443) — those are
# declared in dotfiles-private/tailscale-serve.<machine>.conf and are not this
# script's business.
#
# Certs come from a single wildcard Let's Encrypt cert via Cloudflare DNS-01 —
# real Let's Encrypt, auto-renewed, no local CA for the client to trust.

FLAGS_FILE="${CADDY_TAILNET_PORTS:-$HOME/.config/caddy-tailnet.ports}"
CONF_FILE="${CADDY_TAILNET_CONF:-$HOME/.config/caddy-tailnet.conf}"
BREW_PREFIX="$(brew --prefix)"
CADDYFILE="${CADDY_TAILNET_CADDYFILE:-$BREW_PREFIX/etc/Caddyfile}"
# Every input AND output is overridable, so the whole generator can be exercised
# against scratch files without touching the live config:
#
#   CADDY_TAILNET_CADDYFILE  the registry to parse
#   CADDY_TAILNET_PORTS      the opt-out file
#   CADDY_TAILNET_CONF       DEV_DOMAIN + the token path
#   CADDY_TAILNET_APPS       machine-local extra apps
#   CADDY_TAILNET_HOSTS      machine-local extra FQDN doors
#   CADDY_TAILNET_OUT        the generated include
#   CADDY_TAILNET_PAGE_DIR   the landing page directory
#   CADDY_TAILNET_NO_RELOAD  skip validate + reload
#   CADDY_TAILNET_MINI_APPS_PORT  the control endpoint's loopback port (7797)
#   CADDY_TAILNET_DOOR_LOG   the door log the idle stop reads
#
# That completeness is not a convenience. The INPUTS were overridable long
# before the output was, so the obvious way to test a change — point PORTS/CONF
# at scratch files and run it — quietly rewrote the REAL include and reloaded
# Caddy with it; with an empty scratch DEV_DOMAIN that silently deletes the
# clean door for every app. An OUT outside Caddyfile.d also implies NO_RELOAD,
# since validating the live Caddyfile would be judging a file this run did not
# write. Learned by doing it.
OUT="${CADDY_TAILNET_OUT:-$BREW_PREFIX/etc/Caddyfile.d/tailnet.caddy}"
# Landing page lives outside Caddyfile.d so the `*.caddy` include glob can never
# pick it up. Caddy runs as root and reads it regardless of owner.
PAGE_DIR="${CADDY_TAILNET_PAGE_DIR:-$BREW_PREFIX/var/caddy-tailnet}"
# The apps page control endpoint (mini-apps/, com.jkrumm.mini-apps) and the door log the idle stop reads.
# Caddy's own access log is root-only; this one is written world-readable (docs/mini-registry.md §Apps page).
MINI_APPS_PORT="${CADDY_TAILNET_MINI_APPS_PORT:-7797}"
DOOR_LOG="${CADDY_TAILNET_DOOR_LOG:-$BREW_PREFIX/var/log/caddy-doors.log}"
REGISTRY_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/caddy-registry.py"
# Tailscale CLI resolved by lib/tailscale-cli.sh, never hardcoded. On the mini
# the app-bundle path still exists (dormant macsys extension, kept for rollback)
# and answers with the PRE-MIGRATION IP — which this generator would then write
# into every `bind` line and publish as a DNS A record. That is exactly what
# happened on 2026-08-06; it is a wrong answer, not an error, so nothing failed.
# shellcheck source=lib/tailscale-cli.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/tailscale-cli.sh"

# Stamped into the flags file to mark it as the post-registry format. Migration
# is gated on its ABSENCE, so it can only ever run once.
FLAGS_SENTINEL="# format: registry-v2"

# The subdomain the landing page answers on. Reserved: an app by this name
# would shadow it, so the generator refuses rather than silently losing the page.
LANDING_NAME="apps"

# Tailnet ACL tags whose sources get 403 on every name. The ACL once granted these tags
# tcp:443 on the whole mini for an ingest door that no longer exists (retired 2026-10-27); while that
# grant is still declared, this guard is what keeps the homelab and VPS out of every dev app.
# Drop it together with the grant (dotfiles-private tailscale-acl.jsonc).
GUARD_SRC_TAGS="tag:homelab tag:vps"

die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[33mwarn:\033[0m %s\n' "$*" >&2; }

[[ -n "$TAILSCALE_BIN" ]] || die "no Tailscale CLI found — this is meant to run on the dev host"
[[ -f "$REGISTRY_PY" ]] || die "missing $REGISTRY_PY"
[[ -f "$CADDYFILE" ]] || die "missing $CADDYFILE"

# --- machine-local config ----------------------------------------------------
# Base domain + Cloudflare token path for the clean wildcard door. Shell-sourced
# rather than parsed — two variables, nothing to get wrong. Seeded with an empty
# DEV_DOMAIN so an un-seeded machine is a valid, silent state (no doors at
# all), not an error.
if [[ ! -f "$CONF_FILE" ]]; then
  mkdir -p "$(dirname "$CONF_FILE")"
  cat > "$CONF_FILE" <<'SEED'
# Base domain for clean dev vhosts, e.g. mini.jkrumm.com — leave empty to
# generate no doors at all yet.
#
# SET THIS LAST. It is the feature's on-switch for the heartbeat too:
# devhost-health-check.sh treats a non-empty DEV_DOMAIN as "the clean door is
# supposed to work" and then asserts the DNS module, the cert and the A record.
# Filling it in before `make caddy-dns-build` and the token file exist takes
# the MacMini Dev Host monitor DOWN — correctly, but for a feature you were
# still in the middle of wiring up. Order: token file → caddy-dns-build →
# DEV_DOMAIN → make caddy-tailnet.
DEV_DOMAIN=

# chmod-600 file holding a Cloudflare API token scoped to Zone:Read +
# DNS:Edit on the parent zone. Used for the ACME DNS-01 challenge.
CF_TOKEN_FILE=$HOME/.config/caddy/cloudflare-dns.token
SEED
  printf 'seeded %s — edit it and re-run\n' "$CONF_FILE"
fi
# shellcheck disable=SC1090,SC1091
source "$CONF_FILE"

# --- the registry ------------------------------------------------------------
# Parallel indexed arrays, not associative ones: macOS ships bash 3.2 and there
# is no bash 4 in the Brewfile, so `declare -A` is simply unavailable here.
APP_NAME=()
APP_PORT=()
APP_REWRITE=()   # 1 = rewrite upstream Host to localhost:PORT (derived from the registry)
APP_PATHS=()     # comma-joined path matchers the door is restricted to; "-" = forward everything
APP_EXCLUDED=()  # 1 = no door at all
APP_HOLD=()      # the registry's lb_try_duration in nanoseconds; "-" = a refused upstream is a 502 at once

# Capture the extractor's stderr rather than letting it stream past. It reports
# `.test` blocks it refused to guess about (a block with two reverse_proxy
# handlers, a multi-host match, a non-loopback upstream) and those are exactly
# the apps that end up with NO tailnet door — while the summary below otherwise
# reports a confident "N clean doors" and never mentions the omission. The
# retired `whisper.test` block in config/Caddyfile is that shape, so a
# path-split app is a real pattern here, not a hypothetical. Re-printed in the
# summary where it will actually be read.
skipped_file=$(mktemp -t caddy-tailnet-skipped) || die "could not create a temp file"
# shellcheck disable=SC2064
trap "rm -f '$skipped_file'" EXIT
if ! registry=$(python3 "$REGISTRY_PY" --caddyfile "$CADDYFILE" 2>"$skipped_file"); then
  cat "$skipped_file" >&2
  die "could not read the dev-app registry from $CADDYFILE (see above)"
fi
skipped_blocks=$(cat "$skipped_file")

while IFS=$'\t' read -r name port rewrite paths hold; do
  [[ -n ${name:-} ]] || continue
  APP_NAME+=("$name")
  APP_PORT+=("$port")
  APP_REWRITE+=("$rewrite")
  APP_PATHS+=("${paths:--}")
  APP_HOLD+=("${hold:--}")
  APP_EXCLUDED+=(0)
done <<< "$registry"

# Machine-local apps: `<name> <port> [rewrite]` per line, merged into the same
# arrays. For apps that must not be named in the tracked (public) Caddyfile —
# work repos, internal service names. They get the clean tailnet door only, no
# `.test` twin, since there is no Caddyfile block behind them.
APPS_FILE="${CADDY_TAILNET_APPS:-$HOME/.config/caddy-tailnet.apps}"
if [[ -f "$APPS_FILE" ]]; then
  while read -r l_name l_port l_flag _ || [[ -n ${l_name:-} ]]; do
    [[ -z ${l_name:-} || $l_name == \#* ]] && continue
    [[ $l_name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
      || die "$APPS_FILE: '$l_name' is not a single DNS label"
    [[ ${l_port:-} =~ ^[0-9]+$ ]] || die "$APPS_FILE: '$l_name' needs a numeric port"
    [[ -z ${l_flag:-} || $l_flag == rewrite ]] \
      || die "$APPS_FILE: unknown flag '$l_flag' for '$l_name' (only 'rewrite')"
    for existing in "${APP_NAME[@]}"; do
      [[ $existing != "$l_name" ]] || die "$APPS_FILE: '$l_name' is already in the Caddyfile registry"
    done
    APP_NAME+=("$l_name")
    APP_PORT+=("$l_port")
    APP_REWRITE+=("$([[ ${l_flag:-} == rewrite ]] && echo 1 || echo 0)")
    APP_PATHS+=("-")
    APP_HOLD+=("-")
    APP_EXCLUDED+=(0)
  done < "$APPS_FILE"
fi

(( ${#APP_NAME[@]} > 0 )) || die "registry came back empty — refusing to tear down every dev door"

# The probe path of a path-restricted door: the first matcher with its trailing
# '*' replaced by 'speech' (/v1/audio/* -> /v1/audio/speech, which the audio door
# answers 401 without a bearer = up). Checked against the matcher itself, so a
# probe outside the allowed set cannot be generated. Matchers without a trailing
# '/*' are probed as written.
restricted_probe_path() {
  local first=${1%%,*} cand
  if [[ $first == */\* ]]; then cand="${first%\*}speech"; else cand=$first; fi
  case "$cand" in
    *\**) return 1 ;;
  esac
  local m ok=1 pat
  for m in ${1//,/ }; do
    pat=${m%\*}
    if [[ $m == *\* ]]; then [[ $cand == "$pat"* ]] && ok=0; else [[ $cand == "$m" ]] && ok=0; fi
  done
  (( ok == 0 )) || return 1
  printf '%s' "$cand"
}

# Index of an app by name, or empty. Linear over ~17 entries; a hash would buy
# nothing and bash 3.2 doesn't have one anyway.
app_index() {
  local want="$1" i
  for (( i = 0; i < ${#APP_NAME[@]}; i++ )); do
    if [[ "${APP_NAME[$i]}" == "$want" ]]; then printf '%s' "$i"; return 0; fi
  done
  return 1
}

if idx=$(app_index "$LANDING_NAME"); then
  die "an app is named '$LANDING_NAME' (port ${APP_PORT[$idx]}) — that name is reserved for the landing page at $LANDING_NAME.\$DEV_DOMAIN. Rename the .test block in $CADDYFILE."
fi

# --- flags file: seed only ----------------------------------------------------
# Opt-out, keyed by the .test label. `exclude <name>` is the only directive —
# the port-based fallback door and the manual `host=rewrite` flag are both
# retired (every app now gets exactly one door, and Host-rewrite is derived
# automatically from the registry — see caddy-registry.py).
flags_header() {
  # Quoted heredoc: every $ and backtick below is literal documentation text.
  printf '%s\n' "$FLAGS_SENTINEL"
  cat <<'HEADER'
# Opt-out for the tailnet dev doors. This is NOT the app registry.
#
# The registry is the tracked config/Caddyfile: every `<name>.test {
# reverse_proxy localhost:PORT }` block there automatically gets a clean door at
# https://<name>.$DEV_DOMAIN (see ~/.config/caddy-tailnet.conf). A new app needs
# NO entry here — that is the point. This file records only the exceptions.
#
# Re-run `make caddy-tailnet` after editing. Blank lines and # comments ignored.
#
#   exclude <name>       no door at all for <name>
#
# A dev server that validates Host on dev-only endpoints and cannot be
# allowlisted has its upstream Host header rewritten to localhost:PORT
# automatically — carried over from a `header_up Host localhost:PORT` in the
# app's own .test block (fpp.test has one). There is no flag for this; it is
# derived from the registry, not declared here.
#
# Every app served this way needs its dev server to accept the door's Host
# header — Vite/Astro `server.allowedHosts`, Next `allowedDevOrigins` — or it
# answers 403. The landing page at https://apps.$DEV_DOMAIN names that state
# explicitly, because it looks exactly like a proxy fault and is not one.
HEADER
}

if [[ ! -f "$FLAGS_FILE" ]]; then
  mkdir -p "$(dirname "$FLAGS_FILE")"
  flags_header > "$FLAGS_FILE"
  printf 'seeded %s\n' "$FLAGS_FILE"
elif ! grep -q "^$FLAGS_SENTINEL\$" "$FLAGS_FILE"; then
  # No sentinel => this file predates the registry format entirely (the old
  # `PORT [name] [flags]` shape). That format, and the one-time migration off
  # it, are both retired along with the port-based door they existed to carry
  # forward — fix by hand rather than auto-migrating a directive set that no
  # longer has an equivalent.
  die "$FLAGS_FILE predates the registry format (missing '$FLAGS_SENTINEL') — delete it and re-run to reseed, keeping only any 'exclude <name>' lines you still need"
fi

# Read flags. An unknown name is a WARNING, not fatal: this file outlives the
# Caddyfile blocks it references, and making a removed app break the generator
# would mean a Caddyfile edit can lock you out of regenerating. The warning is
# repeated in the summary, where it is actually read.
stale_flags=""
# `|| [[ -n "$first" ]]` so a final directive with no trailing newline is still
# processed — read returns non-zero at EOF even when it filled the variables,
# which would otherwise drop the last line of a hand-edited file in silence.
while read -r first second rest || [[ -n ${first:-} ]]; do
  [[ -z ${first:-} || $first == \#* ]] && continue

  if [[ "$first" == "exclude" ]]; then
    [[ -n ${second:-} ]] || die "'exclude' with no app name in $FLAGS_FILE"
    if idx=$(app_index "$second"); then
      APP_EXCLUDED[idx]=1
    else
      stale_flags+="exclude $second"$'\n'
    fi
    continue
  fi

  if ! idx=$(app_index "$first"); then
    stale_flags+="$first"$'\n'
    continue
  fi

  # `set -f` around the split: flags are whitespace-separated, but an unquoted
  # expansion is also subject to pathname expansion, so a stray `*` in the file
  # would silently become a list of filenames from the cwd.
  set -f
  # Deliberate word splitting; globbing is disabled by the `set -f` above.
  # shellcheck disable=SC2086
  for flag in ${second:-} ${rest:-}; do
    case "$flag" in
      portdoor|host=rewrite)
        die "'$flag' for '$first' in $FLAGS_FILE is a retired flag — the port-based fallback door is gone (every app now gets only the clean https://<app>.\$DEV_DOMAIN door) and Host-rewrite is derived automatically from the registry. Remove '$flag' from $FLAGS_FILE." ;;
      *) warn "unknown flag '$flag' for '$first' in $FLAGS_FILE — ignored" ;;
    esac
  done
  set +f
done < "$FLAGS_FILE"

# --- extra FQDN doors: input ----------------------------------------------------
# `<fqdn> <app-name>` per line (see the header). Validated here, on every run,
# because a bad line is an input error whether or not the token exists yet; only
# the emission below needs the wildcard prerequisites. Parallel arrays again.
HOSTS_FILE="${CADDY_TAILNET_HOSTS:-$HOME/.config/caddy-tailnet.hosts}"
EXTRA_FQDN=()
EXTRA_APP=()   # index into the APP_* arrays
FQDN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
if [[ -f "$HOSTS_FILE" ]]; then
  while read -r h_fqdn h_app h_rest || [[ -n ${h_fqdn:-} ]]; do
    [[ -z ${h_fqdn:-} || $h_fqdn == \#* ]] && continue
    [[ -n ${h_app:-} && -z ${h_rest:-} ]] \
      || die "$HOSTS_FILE: expected '<fqdn> <app-name>', got '$h_fqdn ${h_app:-} ${h_rest:-}'"
    [[ $h_fqdn =~ $FQDN_RE && ${#h_fqdn} -le 253 ]] \
      || die "$HOSTS_FILE: '$h_fqdn' is not a lowercase DNS name with at least two labels"
    [[ -z "${DEV_DOMAIN:-}" || $h_fqdn != "$LANDING_NAME.${DEV_DOMAIN:-}" ]] \
      || die "$HOSTS_FILE: '$h_fqdn' is the landing page's host"
    # The wildcard block already answers for these, with a cert it already holds.
    if [[ -n "${DEV_DOMAIN:-}" && ( $h_fqdn == "$DEV_DOMAIN" || $h_fqdn == *".$DEV_DOMAIN" ) ]]; then
      die "$HOSTS_FILE: '$h_fqdn' is $DEV_DOMAIN or under it — the wildcard door already covers it (use the app name, not a second door)"
    fi
    idx=$(app_index "$h_app") || die "$HOSTS_FILE: '$h_fqdn' names unknown app '$h_app' (not in the registry)"
    if (( APP_EXCLUDED[idx] )); then
      die "$HOSTS_FILE: '$h_fqdn' names '$h_app', which is excluded in $FLAGS_FILE"
    fi
    for (( j = 0; j < ${#EXTRA_FQDN[@]}; j++ )); do
      [[ ${EXTRA_FQDN[$j]} != "$h_fqdn" ]] || die "$HOSTS_FILE: '$h_fqdn' is listed twice"
    done
    EXTRA_FQDN+=("$h_fqdn")
    EXTRA_APP+=("$idx")
  done < "$HOSTS_FILE"
fi

# --- tailnet identity --------------------------------------------------------
# Live values, never hardcoded: a device rename or IP change must not silently
# leave a stale binding behind (the same failure mode tailscale-serve.sh exists
# to prevent).
ts_json=$(ts_run status --json)
HOSTN=$(printf '%s' "$ts_json" | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
IP=$(printf '%s' "$ts_json" | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["Self"]["TailscaleIPs"][0])')
[[ -n $HOSTN && -n $IP ]] || die "could not read this machine's tailnet identity"

# Tailnet addresses (v4 + v6) of every peer carrying one of GUARD_SRC_TAGS, read live
# so no address enters git. Generation-time, like everything here: a new homelab/VPS
# node is covered by the next `make caddy-tailnet`.
GUARD_SRC_IPS=$(printf '%s' "$ts_json" | GUARD_SRC_TAGS="$GUARD_SRC_TAGS" python3 -c '
import json, os, sys
tags = set(os.environ["GUARD_SRC_TAGS"].split())
peers = json.load(sys.stdin).get("Peer") or {}
ips = sorted({ip for p in peers.values() if tags & set(p.get("Tags") or []) for ip in p.get("TailscaleIPs") or []})
print(" ".join(ips))
')

# --- `tailscale serve` rows, for the landing page ----------------------------
# The dev doors are only PART of what this machine publishes: `tailscale serve`
# has its own bindings, and one of them is a Funnel to the PUBLIC INTERNET. A
# page that lists 18 tailnet-only doors and says nothing about the funneled one
# is worse than no page — it reads as a complete exposure map while omitting the
# only row where "who can reach this" has a different answer.
#
# Read LIVE from tailscaled rather than from the declared conf, because the
# question the page answers is what is actually exposed right now, not what was
# intended. Drift between the two is `make tailscale-serve-check`'s job, and the
# page says so rather than quietly implying it re-checked.
#
# Labels come from an OPTIONAL 4th column of the declared conf in the private
# repo — tailscale-serve.sh normalises with `$1|$2|$3`, so extra fields are
# invisible to the applier and cannot cause drift. A missing repo, file or label
# degrades to showing the proxy target: never to a guessed name, since a wrong
# label on an exposure map is the one failure that matters here.
MACHINE=$(printf '%s' "$ts_json" | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["Self"]["HostName"])')
SERVE_CONF="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}/tailscale-serve.$MACHINE.conf"

# The program is read into a variable and passed with `python3 -c`, NOT piped in
# as `python3 - <<'PY'`: a heredoc IS stdin, so it would take the place of the
# `tailscale serve status` pipe and python would read an empty document without
# erroring — the section silently renders as "no bindings" on a machine that has
# three. That is exactly how this first shipped.
serve_py=$(cat <<'SERVE_PY'
import json, os, sys

labels = {}
conf = sys.argv[1] if len(sys.argv) > 1 else ""
if conf and os.path.exists(conf):
    with open(conf) as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            fields = line.split()
            if len(fields) >= 4:
                labels[fields[0]] = " ".join(fields[3:])

raw = sys.stdin.read().strip()
cfg = json.loads(raw) if raw and raw != "null" else {}
cfg = cfg or {}
funnel = cfg.get("AllowFunnel") or {}

rows = []
for hostport, web in (cfg.get("Web") or {}).items():
    port = hostport.rsplit(":", 1)[-1]
    proxy = ((web.get("Handlers") or {}).get("/") or {}).get("Proxy", "")
    rows.append({
        "p": port,
        "t": proxy,
        "f": bool(funnel.get(hostport)),
        "l": labels.get(port, ""),
    })
rows.sort(key=lambda r: int(r["p"]))
print(json.dumps(rows, separators=(",", ":")))
SERVE_PY
)

serve_json=$( { ts_run serve status --json 2>/dev/null || echo null; } \
  | python3 -c "$serve_py" "$SERVE_CONF" ) || serve_json="[]"
[[ -n "$serve_json" ]] || serve_json="[]"

reload_conflict_report() {
  # Called only after a failed reload. netstat, not lsof: caddy runs as a root
  # LaunchDaemon and is invisible to an unprivileged `lsof -iTCP`, which would
  # report a serene all-clear and send the diagnosis the wrong way entirely.
  #
  # With the port-based fallback door retired there is only one thing this
  # include can bind — the wildcard block's own $IP:443 — so there is only one
  # suspect to name, not one per app.
  (( wildcard_enabled )) || return 0
  local listeners
  listeners=$(/usr/sbin/netstat -an -p tcp 2>/dev/null | grep LISTEN || true)
  if grep -qE "(\*|${IP//./\\.})\.443[[:space:]]" <<<"$listeners"; then
    printf '  %s:443 — something else already holds that address.\n' "$IP" >&2
    printf "    Check for a stray 'tailscale serve' row or another Caddy instance.\n" >&2
  fi
}

# --- door buildable? ---------------------------------------------------------
# Missing DEV_DOMAIN or an unreadable token file is a valid, silent "not seeded
# yet" state — nothing gets generated. A token file that EXISTS but is more
# permissive than 600 is a different thing (a live misconfiguration of a real
# secret) and is refused loudly rather than silently skipped.
wildcard_enabled=0
if [[ -n "${DEV_DOMAIN:-}" ]]; then
  if [[ -r "${CF_TOKEN_FILE:-}" ]]; then
    perms=$(stat -f '%Lp' "$CF_TOKEN_FILE" 2>/dev/null || echo "")
    [[ "$perms" == "600" ]] \
      || die "$CF_TOKEN_FILE is mode ${perms:-unknown}, expected 600 (it holds a Cloudflare API token) — chmod 600 it"
    wildcard_enabled=1
  else
    printf 'hint: DEV_DOMAIN=%s but no readable Cloudflare token at %s — generating port doors only.\n' \
      "$DEV_DOMAIN" "${CF_TOKEN_FILE:-<unset>}" >&2
    printf '      create it (chmod 600) to also get https://<app>.%s\n' "$DEV_DOMAIN" >&2
  fi
fi

token=""
if (( wildcard_enabled )); then
  # Fail here, not 40 lines later. Without the module, `tls { dns cloudflare }`
  # is an unknown directive and the only symptom is `caddy validate` rejecting
  # the whole config with "generated config is invalid — inspect <file>", which
  # points at a file that is in fact perfectly correct. Name the real cause.
  # Capture first, match second: piping into `grep -q` under `set -o pipefail`
  # SIGPIPEs the producer and reports a healthy module list as a failure.
  modules=$(caddy list-modules 2>/dev/null) || true
  grep -q 'dns.providers.cloudflare' <<<"$modules" \
    || die "caddy has no dns.providers.cloudflare module — the wildcard door needs it. Run: make caddy-dns-build"

  # Read once, trim, never print — this value only ever lands inside $OUT via
  # redirection, never on stdout/stderr.
  token=$(< "$CF_TOKEN_FILE")
  token=$(printf '%s' "$token" | tr -d '[:space:]')
  [[ -n "$token" ]] || die "$CF_TOKEN_FILE is empty"
fi

# --- generate ----------------------------------------------------------------
mkdir -p "$(dirname "$OUT")"

# Keep the last known-good include so a failed validate can put it back. Without
# this, a generator bug leaves a BROKEN include on disk: `caddy reload` refuses
# it, so the running server keeps serving the old config and everything looks
# fine — until the next reboot or `brew services restart caddy`, when Caddy
# fails to start and takes down the local `.test` proxy, metabase, and both
# tailnet doors at once, with nothing connecting the failure to this script.
# Mode is preserved by `cp -p`, so the rollback copy is 600 too.
ROLLBACK=""
if [[ -f "$OUT" ]]; then
  ROLLBACK="$OUT.rollback"
  cp -p "$OUT" "$ROLLBACK"
fi
restore_rollback() {
  [[ -n "$ROLLBACK" && -f "$ROLLBACK" ]] || return 0
  mv -f "$ROLLBACK" "$OUT"
  printf '  restored the previous include — the live config is unchanged.\n' >&2
}

# --- site-block pieces shared by the wildcard block and the extra FQDN doors ---
# One definition each, so an extra door can never drift from the wildcard door it
# mirrors (the guard, the path restriction, the Host rewrite).

# Caddy matcher names cannot start with a non-letter and, verified via
# `caddy validate` against 2.11.4, dashes and dots are in fact accepted —
# sanitised to [a-z0-9_] anyway per the house rule of not depending on
# incidental parser leniency for a generated identifier. The registry
# already guarantees the name is one lowercase DNS label.
matcher_name() { printf '%s' "$1" | tr -c 'a-z0-9_' '_'; }

emit_bind_tls() {
  echo "	bind $IP"
  echo "	tls {"
  echo "		dns cloudflare $token"
  echo "		resolvers 1.1.1.1"
  echo "	}"
  echo ""
}

emit_source_guard() {
  echo "	# --- homelab/VPS source guard --------------------------------------------"
  echo "	# The ACL may still grant the homelab and VPS tags tcp:443 on this whole host"
  echo "	# (a portless door cannot be narrower), so those sources get 403 on every name."
  echo "	# Addresses are read from 'tailscale status' at generation time."
  if [[ -n $GUARD_SRC_IPS ]]; then
    echo "	@guard_src {"
    echo "		remote_ip $GUARD_SRC_IPS"
    echo "	}"
    echo "	handle @guard_src {"
    echo "		respond \"forbidden\" 403"
    echo "	}"
  else
    echo "	# (no peer carries $GUARD_SRC_TAGS right now — no source guard emitted)"
  fi
  echo ""
}

# The body of one app's handle, two tabs deep: the upstream, behind the path
# restriction when the registry carries one. $1 = app index.
emit_app_upstream() {
  local i="$1" matcher indent
  matcher=$(matcher_name "${APP_NAME[$i]}")
  # A door restricted to path matchers in the Caddyfile (audio.test) keeps
  # the same restriction here: everything else on the name is a 404, so the
  # upstream's other paths never become reachable over the tailnet.
  indent="		"
  if [[ ${APP_PATHS[$i]} != "-" ]]; then
    echo "		@${matcher}_paths path ${APP_PATHS[$i]//,/ }"
    echo "		handle @${matcher}_paths {"
    indent="			"
  fi
  # Text answers leave compressed. An allow-list, not text/*: Argo relays text/event-stream (the finance market
  # stream), and buffering that would stall it.
  echo "${indent}encode zstd gzip {"
  echo "${indent}	match {"
  for type in text/html text/css text/plain text/javascript application/javascript application/json application/manifest+json image/svg+xml; do
    echo "${indent}		header Content-Type ${type}*"
  done
  echo "${indent}	}"
  echo "${indent}}"
  # The upstream's options, from the registry. The Host rewrite is the escape
  # hatch for a dev server that checks Host on dev-only endpoints and can't be
  # allowlisted (fpp.test in config/Caddyfile); lb_try_duration holds a request
  # while the upstream restarts (argo-live.test).
  local opts=()
  if (( APP_REWRITE[i] )); then opts+=("header_up Host localhost:${APP_PORT[$i]}"); fi
  if [[ ${APP_HOLD[$i]} != "-" ]]; then opts+=("lb_try_duration ${APP_HOLD[$i]}ns"); fi
  if (( ${#opts[@]} )); then
    echo "${indent}reverse_proxy localhost:${APP_PORT[$i]} {"
    printf "${indent}	%s\n" "${opts[@]}"
    echo "${indent}}"
  else
    echo "${indent}reverse_proxy localhost:${APP_PORT[$i]}"
  fi
  if [[ ${APP_PATHS[$i]} != "-" ]]; then
    echo "		}"
    echo "		handle {"
    echo "			respond \"not found\" 404"
    echo "		}"
  fi
}

# The wake and the door log of the wildcard block (mini-apps/, docs/mini-registry.md §Apps page).
#  - /_wake/* on every door host reaches the control endpoint: the wake page's Start button and its polling.
#  - handle_errors: an app that is not running answers 502 from its reverse_proxy; that 502 (and only that: not a
#    /_up probe, not the landing host) is sent to the endpoint with the original Host, which starts an on-demand service and
#    answers a page that reloads until the door answers. A manual service gets a Start button, a core one a plain 502.
#  - /_hooks/* on the landing host reaches the control endpoint too: MacWhisper's webhook rings the meeting export there.
#    It is a control route like the others (not logged, never woken).
#  - the door log: one JSON line per request to a door, world-readable (mode 0644; the main access log is root-only), so the
#    idle job can read when each door was last used. The landing host and the status, wake and page routes are skipped.
emit_apps_control() {
  echo "	# --- apps page control: wake + door log (mini-apps/) ---------------------"
  echo "	log doors {"
  echo "		output file $DOOR_LOG {"
  echo "			mode 0644"
  echo "			roll_size 5MiB"
  echo "			roll_keep 2"
  echo "		}"
  echo "	}"
  echo "	@landing host $LANDING_NAME.$DEV_DOMAIN $DEV_DOMAIN"
  echo "	@control path /_up/* /_wake/* /_apps/* /_hooks/*"
  echo "	log_skip @landing"
  echo "	log_skip @control"
  echo "	handle /_wake/* {"
  echo "		reverse_proxy 127.0.0.1:$MINI_APPS_PORT"
  echo "	}"
  echo "	handle_errors {"
  echo "		@down {"
  echo "			expression {err.status_code} == 502"
  echo "			not path /_up/* /_wake/* /_apps/* /_hooks/*"
  echo "			not host $LANDING_NAME.$DEV_DOMAIN $DEV_DOMAIN"
  echo "		}"
  echo "		handle @down {"
  echo "			rewrite * /_wake/"
  echo "			reverse_proxy 127.0.0.1:$MINI_APPS_PORT"
  echo "		}"
  echo "	}"
  echo ""
}

# Tighten the mode BEFORE a single byte of token is written, not after. A plain
# `> "$OUT"` creates the file at the ambient umask — 644 here — so chmodding
# only at the end leaves a window in which the Cloudflare token sits in a
# world-readable file. `>` truncates in place and preserves the existing mode,
# so pre-creating at 600 closes the window on a fresh machine, and re-asserting
# it is a no-op on one where the file already exists.
if (( wildcard_enabled )); then
  # Subshell umask, so the create itself is 600 — `: > "$OUT"` on its own would
  # obey the ambient 022 and briefly exist as 644 (empty, but needlessly so).
  [[ -e "$OUT" ]] || ( umask 077; : > "$OUT" )
  chmod 600 "$OUT" || die "could not chmod 600 $OUT before writing the Cloudflare token"
fi

{
  echo "# GENERATED by scripts/caddy-tailnet.sh — do not edit by hand."
  echo "# Machine-local: names this host's MagicDNS name + Tailscale IP, so it"
  echo "# is deliberately untracked."
  echo "#"
  echo "# The app list comes from the .test blocks in:"
  echo "#   $CADDYFILE"
  echo "# Opt-outs:"
  echo "#   $FLAGS_FILE"
  echo "# DEV_DOMAIN / the Cloudflare token path:"
  echo "#   $CONF_FILE"
  echo "# Extra FQDN doors (one site block each, after the wildcard block):"
  echo "#   $HOSTS_FILE"
  if (( wildcard_enabled )); then
    echo "#"
    echo "# This file CONTAINS the Cloudflare API token below (tls > dns cloudflare)."
    echo "# It is chmod 600 after generation for exactly that reason — do not relax"
    echo "# that, and do not paste its contents anywhere else."
  fi
  echo "#"
  echo "# bind is load-bearing: without it Caddy takes 0.0.0.0:PORT and collides"
  echo "# with the dev server already on 127.0.0.1:PORT."
  echo "#"
  echo "# Upstreams dial 'localhost:PORT', NOT '127.0.0.1:PORT', matching the .test"
  echo "# blocks in the tracked Caddyfile. A dev server does not reliably bind the"
  echo "# IPv4 loopback: Vite, on finding the port already held on another address,"
  echo "# falls back to binding ::1 ALONE and still prints a cheerful 'ready' line."
  echo "# A hardcoded 127.0.0.1 upstream then 502s against an app that is plainly"
  echo "# running. 'localhost' resolves to both families and Go's dialer tries"
  echo "# each, so it covers the app whichever way it binds."
  echo ""

  # One wildcard block for every app.
  if (( wildcard_enabled )); then
    echo "# --- clean dev door: https://<app>.$DEV_DOMAIN --------------------------"
    echo "#"
    echo "# ONE site block for every app below, not one block per app. Caddy 2.10+"
    echo "# issues a SINGLE wildcard cert (*.$DEV_DOMAIN) that covers every host {}"
    echo "# matcher inside one site block; N site blocks would each provision their"
    echo "# own cert, racing Let's Encrypt's ~50-certs-per-registered-domain-per-week"
    echo "# limit for no benefit."
    echo "#"
    echo "# The bare $DEV_DOMAIN is on the address line as a SECOND subject, not a"
    echo "# third door: a wildcard covers only one label below the name, so the apex"
    echo "# gets its own cert either way. Sharing the block means it falls through"
    echo "# every host matcher into the landing-page fallback below, which is the"
    echo "# whole point — https://$DEV_DOMAIN IS the app index. It needs its own A"
    echo "# record too; the wildcard record does not answer for it."
    echo "#"
    echo "# resolvers 1.1.1.1 works around caddy-dns/cloudflare#96 (the provider's"
    echo "# own zone-detection lookups against Cloudflare's authoritative servers"
    echo "# intermittently fail; a public recursive resolver does not)."
    echo "#"
    echo "# Needs the cloudflare DNS module — stock Homebrew Caddy ships none, see"
    echo "# 'make caddy-dns-build'. A later 'brew upgrade caddy' silently reverts"
    echo "# that build (module gone, nothing errors until the cert fails to renew"
    echo "# ~60 days out) — devhost-health-check.sh asserts the module on every run"
    echo "# for that reason; re-run caddy-dns-build after any caddy upgrade."
    echo "*.$DEV_DOMAIN, $DEV_DOMAIN {"
    emit_bind_tls
    emit_source_guard
    emit_apps_control

    for (( i = 0; i < ${#APP_NAME[@]}; i++ )); do
      (( APP_EXCLUDED[i] )) && continue
      matcher=$(matcher_name "${APP_NAME[$i]}")
      echo "	@$matcher host ${APP_NAME[$i]}.$DEV_DOMAIN"
      echo "	handle @$matcher {"
      emit_app_upstream "$i"
      echo "	}"
      echo ""
    done

    # The bare fallback MUST be last: `handle` blocks in one group are
    # mutually exclusive and first-match, so a bare one written earlier would
    # swallow every named host above.
    echo "	# Landing page + its status probes. Reached at https://$DEV_DOMAIN, at"
    echo "	# https://$LANDING_NAME.$DEV_DOMAIN, and at ANY unmatched name, so a typo"
    echo "	# shows you what exists rather than a bare 404."
    echo "	#"
    echo "	# The /_up/<name> routes are what make the status column work with no"
    echo "	# daemon and no CORS: the page is served from this same origin, so it just"
    echo "	# fetches /_up/<name> and reads the status code. They live nested INSIDE"
    echo "	# this fallback rather than at the top of the block on purpose — at the top"
    echo "	# they would shadow /_up/* on every real app's own subdomain."
    echo "	#"
    echo "	# 'rewrite * /' is load-bearing. Without it the upstream receives"
    echo "	# /_up/<name> and a perfectly healthy dev server answers 404, which is"
    echo "	# indistinguishable from other failures; with it, a live app returns its"
    echo "	# real status. dial_timeout bounds the worst case for a port that hangs"
    echo "	# rather than refusing (a refused connection 502s instantly)."
    echo "	handle {"
    echo "		handle /_apps/* {"
    echo "			reverse_proxy 127.0.0.1:$MINI_APPS_PORT"
    echo "		}"
    echo "		handle /_hooks/* {"
    echo "			reverse_proxy 127.0.0.1:$MINI_APPS_PORT"
    echo "		}"
    for (( i = 0; i < ${#APP_NAME[@]}; i++ )); do
      (( APP_EXCLUDED[i] )) && continue
      echo "		handle /_up/${APP_NAME[$i]} {"
      # A path-restricted door is probed on a path inside its allowed set, never
      # on '/': the landing page's host answers for ANY name, so a '/' probe would
      # reach an upstream path the door itself refuses.
      probe_path="/"
      if [[ ${APP_PATHS[$i]} != "-" ]]; then
        probe_path=$(restricted_probe_path "${APP_PATHS[$i]}") \
          || die "${APP_NAME[$i]}: cannot derive a probe path inside its restriction (${APP_PATHS[$i]})"
      fi
      echo "			rewrite * $probe_path"
      echo "			reverse_proxy localhost:${APP_PORT[$i]} {"
      if (( APP_REWRITE[i] )); then
        echo "				header_up Host localhost:${APP_PORT[$i]}"
      else
        # Send the Host the REAL door sends, not the landing page's own. The
        # probe exists to answer "would this app serve its door?", and the
        # 403 state is decided purely by the Host header — so probing with
        # apps.$DEV_DOMAIN would be testing a hostname no app is configured
        # for. It happens to agree whenever the allowlist is the recommended
        # leading-dot form, and to disagree for anyone who allowlisted their
        # one exact door name.
        echo "				header_up Host ${APP_NAME[$i]}.$DEV_DOMAIN"
      fi
      echo "				transport http {"
      echo "					dial_timeout 1s"
      echo "				}"
      echo "			}"
      echo "		}"
    done
    # Catch-all for /_up/<anything-else>, and it has to exist. Without it an
    # unknown probe path falls through to file_server, which has no such file
    # and answers 404 — and 404 is a status the page classifies as UP, because
    # a running app legitimately 404s. So an app with no door at all would
    # render a green badge. The commonest way to hit that is a page left open
    # across a regeneration that excluded an app. 410 is unambiguous: no other
    # path here produces it.
    echo "		handle /_up/* {"
    echo "			respond \"no probe route for this name — regenerate or reload the page\" 410"
    echo "		}"
    echo "		handle {"
    echo "			root * $PAGE_DIR"
    echo "			file_server"
    echo "		}"
    echo "	}"
    echo "}"
    echo ""
  fi

  # Extra FQDN doors (~/.config/caddy-tailnet.hosts): one site block each, AFTER
  # the wildcard block. Separate blocks because a wildcard cert never covers a
  # name outside its own zone and label set: *.$DEV_DOMAIN cannot serve another
  # zone's hostname, so each of these provisions its own cert (same DNS-01 token).
  # They share the wildcard block's bind, source guard and upstream handling via
  # the helpers above, and have NO landing page: an unmatched path on one of these
  # hosts just proxies to the app.
  if (( wildcard_enabled && ${#EXTRA_FQDN[@]} > 0 )); then
    echo "# --- extra FQDN doors ----------------------------------------------------"
    echo "#"
    echo "# One site block per name, not part of the wildcard block above: a wildcard"
    echo "# cert never covers a name outside its own zone and label set, so each of"
    echo "# these provisions its own Let's Encrypt cert (same Cloudflare DNS-01 token)."
    echo "# No landing page here — an unmatched path just proxies to the app."
    echo ""
    for (( j = 0; j < ${#EXTRA_FQDN[@]}; j++ )); do
      i=${EXTRA_APP[$j]}
      echo "# --- extra door: https://${EXTRA_FQDN[$j]} -> ${APP_NAME[$i]} -------------------"
      echo "${EXTRA_FQDN[$j]} {"
      emit_bind_tls
      emit_source_guard
      echo "	handle {"
      emit_app_upstream "$i"
      echo "	}"
      echo "}"
      echo ""
    done
  fi
} > "$OUT"

if (( wildcard_enabled )); then
  chmod 600 "$OUT" || die "could not chmod 600 $OUT (it now contains a Cloudflare token)"
fi

# --- landing page ------------------------------------------------------------
# Generated to a file and served with root + file_server rather than inlined in
# a `respond` directive: the page is a few KB of HTML/CSS/JS, and every byte of
# it inside the Caddyfile would be a byte inside the chmod-600 token-bearing
# include, re-escaped, and re-parsed by Caddy on every reload.
#
# `root * <dir>` accepts a nonexistent directory at validate time and a
# directory with no index.html returns 404 rather than a listing — neither
# shows up in `caddy validate`, so the only guard is generating both here.
if (( wildcard_enabled )); then
  mkdir -p "$PAGE_DIR"

  apps_json=""
  for (( i = 0; i < ${#APP_NAME[@]}; i++ )); do
    (( APP_EXCLUDED[i] )) && continue
    [[ -n "$apps_json" ]] && apps_json+=","
    apps_json+=$(printf '{"n":"%s","p":%s}' \
      "${APP_NAME[$i]}" "${APP_PORT[$i]}")
  done

  {
    cat <<'PAGE_HEAD'
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>dev apps</title>
<!-- GENERATED by scripts/caddy-tailnet.sh — do not edit by hand. -->
<!-- Empty data: icon suppresses the favicon request outright. Without it the
     browser asks for /favicon.ico, file_server has none, and every visit logs a
     404 next to the probes' legitimate 502s — noise in exactly the console you
     would open to debug a probe. -->
<link rel="icon" href="data:,">
<style>
:root {
	color-scheme: dark light;
	--bg: #1f1f23; --panel: #27272a; --line: #3f3f46;
	--fg: #d4d4d8; --dim: #a1a1aa; --faint: #71717a;
	--up: #4ea172; --warn: #d19a45; --bad: #d16a6a;
}
@media (prefers-color-scheme: light) {
	:root {
		--bg: #f2f2f5; --panel: #e4e4e7; --line: #d4d4d8;
		--fg: #27272a; --dim: #52525b; --faint: #71717a;
		--up: #2f7d55; --warn: #8a5f1c; --bad: #a83f3f;
	}
}
* { box-sizing: border-box; }
body {
	margin: 0; padding: 2.5rem 1.5rem 4rem;
	background: var(--bg); color: var(--fg);
	font: 13.5px/1.55 ui-monospace, SFMono-Regular, "JetBrainsMono Nerd Font Mono", Menlo, monospace;
}
main { max-width: 60rem; margin: 0 auto; }
h1 { font-size: 1.05rem; font-weight: 600; margin: 0 0 .3rem; }
.sub { color: var(--faint); margin: 0 0 2rem; font-size: .8rem; }
table { width: 100%; border-collapse: collapse; }
th {
	text-align: left; font-weight: 500; color: var(--faint);
	font-size: .68rem; letter-spacing: .09em; text-transform: uppercase;
	padding: 0 .7rem .55rem; border-bottom: 1px solid var(--line);
}
td { padding: .5rem .7rem; border-bottom: 1px solid var(--line); vertical-align: baseline; }
tr:hover td { background: var(--panel); }
/* The whole row is the primary link — the door cell's <a> is kept only so the
   URL is visible, copyable and middle-clickable. cursor+focus ring on the row
   are what make that discoverable; without them it reads as a dead table. */
tbody tr { cursor: pointer; }
tbody tr:focus-visible { outline: 2px solid var(--up); outline-offset: -2px; }
.st { white-space: nowrap; font-size: .78rem; }
.st::before { content: "\25CF"; margin-right: .45rem; }
.up { color: var(--up); }
.down { color: var(--warn); }
.host { color: var(--bad); }
.unknown, .wait { color: var(--faint); }
.name { font-weight: 600; }
.port { color: var(--faint); font-variant-numeric: tabular-nums; }
h2.sec {
	font-size: .68rem; letter-spacing: .09em; text-transform: uppercase;
	color: var(--faint); font-weight: 500; margin: 2.5rem 0 .7rem;
}
h2.sec + .sub { margin-bottom: 1rem; }
/* Funnel is the one row on this page the public internet can reach. It gets the
   same red the Host-rejection state uses — loud on purpose, and never the same
   colour as an ordinary tailnet row. */
.reach { white-space: nowrap; font-size: .78rem; }
.reach::before { content: "\25CF"; margin-right: .45rem; }
.tailnet { color: var(--dim); }
.public { color: var(--bad); font-weight: 600; }
.target { color: var(--faint); font-size: .78rem; }
a { color: inherit; text-decoration: none; border-bottom: 1px solid var(--line); }
a:hover { border-bottom-color: currentColor; }
a.alt { color: var(--faint); font-size: .78rem; }
.doors { display: flex; flex-direction: column; gap: .2rem; align-items: flex-start; }
footer { margin-top: 2.5rem; color: var(--dim); font-size: .78rem; }
footer h2 {
	font-size: .68rem; letter-spacing: .09em; text-transform: uppercase;
	color: var(--faint); font-weight: 500; margin: 0 0 .7rem;
}
footer p { margin: 0 0 .6rem; }
code {
	background: var(--panel); padding: .1rem .35rem; border-radius: 3px;
	color: var(--fg);
}
.k { color: var(--fg); }
/* services: the registry's rows with their tier, state and footprint (mini-apps/, docs/mini-registry.md) */
.btn {
	font: inherit; font-size: .78rem; color: var(--fg); background: none; cursor: pointer;
	border: 1px solid var(--line); border-radius: 4px; padding: .15rem .8rem; min-width: 4.5rem;
}
.btn:hover:not(:disabled) { border-color: var(--fg); }
.btn:disabled { color: var(--faint); cursor: default; }
table.svc { table-layout: fixed; }
table.svc td { overflow-wrap: anywhere; }
.mem { white-space: nowrap; font-variant-numeric: tabular-nums; color: var(--dim); }
.mem.over { color: var(--bad); }
.tier-total { color: var(--faint); font-size: .78rem; margin: 0 0 .6rem; }
details.tier > summary { cursor: pointer; color: var(--dim); margin: 0 0 .6rem; }
section.tier { margin-top: 1.4rem; }
.err { color: var(--warn); }
@media (max-width: 640px) {
	body { padding: 1.5rem .75rem 3rem; }
	th, td { padding-left: .4rem; padding-right: .4rem; }
	.narrow { display: none; }
	/* the apps table: a 12rem status column and a long name would run past a phone's edge */
	table.apps { table-layout: fixed; }
	table.apps th:first-child { width: 6.5rem !important; }
	table.apps td { overflow-wrap: anywhere; }
	table.apps .st { white-space: normal; }
	table.serve { table-layout: fixed; }
	table.serve th:first-child { width: 6.5rem !important; }
	table.serve td { overflow-wrap: anywhere; }
	table.serve .reach { white-space: normal; }
	table.svc th:first-child { width: 5.5rem !important; }
	table.svc th:nth-child(3) { width: 6.5rem !important; }
	table.svc th:last-child { width: 5rem !important; }
	.btn { min-width: 0; padding: .15rem .5rem; }
}
</style>
<main>
	<h1>dev apps</h1>
	<p class="sub" id="sub"></p>
	<table class="apps">
		<thead>
			<tr>
				<th style="width:12rem">status</th>
				<th>app</th>
				<th class="narrow" style="width:5rem">port</th>
				<th class="narrow">doors</th>
			</tr>
		</thead>
		<tbody id="rows"></tbody>
	</table>

	<!-- The registry's services (mini-apps/): tier, state and footprint against budget, Start and Stop for an
	     on-demand or manual service. Filled from /_apps/status; stays hidden when the endpoint does not answer. -->
	<section id="services" hidden>
		<h2 class="sec">services</h2>
		<p class="sub" id="servicessub"></p>
		<div id="tiers"></div>
	</section>

	<!-- Hidden until the script finds rows: a machine with no serve bindings
	     shows nothing here, not an empty table under a heading. -->
	<section id="serve" hidden>
		<h2 class="sec">tailscale serve</h2>
		<p class="sub" id="servesub"></p>
		<table class="serve">
			<thead>
				<tr>
					<th style="width:12rem">reach</th>
					<th>binding</th>
					<th class="narrow" style="width:5rem">port</th>
					<th>door</th>
				</tr>
			</thead>
			<tbody id="serverows"></tbody>
		</table>
	</section>

	<footer>
		<h2>reading the status</h2>
		<p><span class="st up">up</span> &mdash; the dev server answered.</p>
		<p><span class="st down">not running</span> &mdash; nothing is listening on that
			port, so Caddy could not dial it (502). Start the app.</p>
		<p><span class="st host">rejects Host</span> &mdash; the dev server IS running but
			answered <code>403</code>. Almost always the Host allowlist rather than the app's
			own auth: an app config fix, not a proxy fault, and the single most common
			failure here. Add <code class="dom"></code> to:</p>
		<p>
			<span class="k">Vite</span> <code>server.allowedHosts</code>
			&nbsp;&middot;&nbsp;
			<span class="k">Astro</span> <code>vite.server.allowedHosts</code>
			&nbsp;&middot;&nbsp;
			<span class="k">Next.js</span> <code>allowedDevOrigins</code>
		</p>
		<p>For Vite and Astro the leading dot matches the domain and every subdomain, so
			one entry covers every door. Next.js does not understand a leading dot &mdash; it
			globs whole segments, so use <code class="star"></code> instead. A server that
			validates <code>Host</code> on dev-only endpoints and cannot be allowlisted gets
			its upstream Host header rewritten to <code>localhost:PORT</code> automatically
			instead.</p>
		<p><span class="st wait">no response</span> &mdash; the port accepted the connection
			but sent nothing back in 8s. Usually a cold start (a first Vite dependency
			optimise), not a fault &mdash; reload in a moment. <span class="st unknown">unreachable</span>
			means the probe itself failed, <span class="st unknown">no door &mdash; reload</span>
			that this page predates a regeneration that removed the app, and
			<span class="st unknown">unknown</span> a status outside the cases above (a 5xx
			other than 502).</p>
		<h2>the door</h2>
		<p>Every app gets one door: a wildcard site block on this host's tailnet
			<code>:443</code>, secured by a single Let's Encrypt cert via Cloudflare
			DNS-01.</p>
		<p>Every row above is <span class="reach tailnet">tailnet only</span>: Caddy binds
			it to this host's Tailscale IP and nothing else. Clicking a row opens its
			door.</p>
		<h2>tailscale serve</h2>
		<p>A separate mechanism, listed because it publishes ports this page would
			otherwise leave unaccounted for. <span class="reach public">public</span> means
			Funnel is on for that port &mdash; reachable from the open internet, not just the
			tailnet. Read live from tailscaled when the doors were last generated; the
			declared state lives in the private repo and
			<code>make tailscale-serve-check</code> is what reports drift.</p>
	</footer>
</main>
<script>
PAGE_HEAD
    printf 'const APPS = [%s];\n' "$apps_json"
    printf 'const SERVE = %s;\n' "$serve_json"
    printf 'const DOMAIN = "%s";\n' "$DEV_DOMAIN"
    printf 'const TSNET = "%s";\n' "$HOSTN"
    cat <<'PAGE_TAIL'

document.getElementById("sub").textContent =
	APPS.length + " apps · " + DOMAIN + " · registry: config/Caddyfile";
for (const el of document.querySelectorAll(".dom")) el.textContent = "." + DOMAIN;
for (const el of document.querySelectorAll(".star")) el.textContent = "*." + DOMAIN;

const STATES = {
	up:      ["up", "up"],
	down:    ["down", "not running"],
	host:    ["host", "rejects Host"],
	stale:   ["unknown", "no door — reload"],
	unknown: ["unknown", "unknown"],
	wait:    ["wait", "checking…"],
};

function link(href, text, cls) {
	const a = document.createElement("a");
	a.href = href;
	a.textContent = text;
	if (cls) a.className = cls;
	return a;
}

function cell(text, cls) {
	const td = document.createElement("td");
	if (cls) td.className = cls;
	td.textContent = text;
	return td;
}

// Make the whole row the link. A click that landed on a real <a> is left alone,
// otherwise the secondary links in the door cell would navigate to the row's
// primary target instead of their own — the one thing they exist for. Modifier-
// and middle-clicks open a new tab, so the row behaves like the link it looks
// like rather than like a table that happens to move.
function rowLink(tr, href) {
	tr.tabIndex = 0;
	tr.addEventListener("click", (ev) => {
		if (ev.target.closest("a")) return;
		if (ev.metaKey || ev.ctrlKey || ev.shiftKey) window.open(href, "_blank", "noopener");
		else window.location.href = href;
	});
	tr.addEventListener("auxclick", (ev) => {
		if (ev.button !== 1 || ev.target.closest("a")) return;
		ev.preventDefault();
		window.open(href, "_blank", "noopener");
	});
	tr.addEventListener("keydown", (ev) => {
		if (ev.key !== "Enter" || ev.target !== tr) return;
		window.location.href = href;
	});
}

const tbody = document.getElementById("rows");
const cells = new Map();

for (const app of APPS) {
	const tr = document.createElement("tr");

	const st = document.createElement("td");
	const badge = document.createElement("span");
	badge.className = "st wait";
	badge.textContent = STATES.wait[1];
	st.appendChild(badge);
	cells.set(app.n, badge);

	const name = document.createElement("td");
	name.className = "name";
	name.textContent = app.n;

	const port = document.createElement("td");
	port.className = "port narrow";
	port.textContent = app.p;

	const doors = document.createElement("td");
	doors.className = "narrow";
	const wrap = document.createElement("div");
	wrap.className = "doors";
	const primary = "https://" + app.n + "." + DOMAIN;
	wrap.appendChild(link(primary, app.n + "." + DOMAIN));
	doors.appendChild(wrap);

	rowLink(tr, primary);

	tr.append(st, name, port, doors);
	tbody.appendChild(tr);
}

// tailscale serve — a different mechanism with a different blast radius, so a
// separate table rather than extra rows above. No probing: these are tailscaled's
// own bindings, there is no same-origin /_up route for them, and a cross-origin
// fetch would report failure for every one regardless of health.
if (SERVE.length) {
	const sbody = document.getElementById("serverows");
	const nPublic = SERVE.filter((r) => r.f).length;
	document.getElementById("servesub").textContent =
		SERVE.length + " binding" + (SERVE.length === 1 ? "" : "s") + " · " +
		(nPublic ? nPublic + " reachable from the public internet (Funnel)" : "all tailnet only");

	for (const row of SERVE) {
		const tr = document.createElement("tr");
		const door = "https://" + TSNET + ":" + row.p;

		const reach = document.createElement("td");
		const badge = document.createElement("span");
		badge.className = "reach " + (row.f ? "public" : "tailnet");
		badge.textContent = row.f ? "public — Funnel" : "tailnet only";
		reach.appendChild(badge);

		const what = document.createElement("td");
		what.className = row.l ? "name" : "target";
		what.textContent = row.l || row.t;

		const doorCell = document.createElement("td");
		const wrap = document.createElement("div");
		wrap.className = "doors";
		wrap.appendChild(link(door, TSNET + ":" + row.p));
		// The target is only worth a second line when the label already said what
		// this is; unlabelled rows show it as the name above instead of twice.
		if (row.l) {
			const t = document.createElement("span");
			t.className = "target";
			t.textContent = "→ " + row.t;
			wrap.appendChild(t);
		}
		doorCell.appendChild(wrap);

		rowLink(tr, door);
		tr.append(reach, what, cell(row.p, "port narrow"), doorCell);
		sbody.appendChild(tr);
	}
	document.getElementById("serve").hidden = false;
}

// Same-origin probes through the generated /_up/<name> routes — no CORS, no
// daemon. Caddy answers 502 itself when it cannot dial the upstream, which is
// what separates "not running" from "running but rejecting the Host header".
function classify(status) {
	if (status === 502) return "down";
	if (status === 403) return "host";
	// 410 is the generated catch-all for a name with no probe route — the page
	// is stale relative to the config. Checked before the 2xx-4xx sweep, which
	// would otherwise call it "up".
	if (status === 410) return "stale";
	if (status >= 200 && status < 500) return "up";
	return "unknown";
}

async function probe(app) {
	const badge = cells.get(app.n);
	try {
		const res = await fetch("/_up/" + app.n, {
			method: "GET",
			cache: "no-store",
			redirect: "manual",
			signal: AbortSignal.timeout(8000),
		});
		// An opaque redirect surfaces as status 0 with type "opaqueredirect";
		// the app answered, so that is up.
		const state = res.type === "opaqueredirect" ? "up" : classify(res.status);
		badge.className = "st " + STATES[state][0];
		badge.textContent = STATES[state][1];
	} catch (err) {
		// Distinguish the two ways this throws, because they mean opposite
		// things. Caddy imposes no RESPONSE timeout — dial_timeout bounds only
		// the TCP connect — so the abort below is the only thing bounding a slow
		// upstream, and a healthy-but-slow dev server (a cold Vite optimise pass
		// easily exceeds this) lands here. Calling that "unreachable" reads as
		// "down" and sends you looking for a dead process that is fine.
		const timedOut = err && (err.name === "TimeoutError" || err.name === "AbortError");
		badge.className = "st " + (timedOut ? "wait" : "unknown");
		badge.textContent = timedOut ? "no response (>8s)" : "unreachable";
	}
}

APPS.forEach(probe);

// ---- services: /_apps/status (mini-apps) -----------------------------------------------------
// Same origin, so the POSTs below carry an Origin the endpoint checks against Host. The endpoint refuses to stop a
// core service and runs only the registry's own command; this page just offers the buttons it would accept.
const TIER_TITLE = { "on-demand": "on-demand", manual: "manual", core: "core" };
const mib = (n) => (n == null ? "–" : n >= 1024 ? (n / 1024).toFixed(1) + "G" : n + "M");
let busy = new Set();

function stateBadge(state) {
	const span = document.createElement("span");
	span.className = "st " + (state === "running" ? "up" : "unknown");
	span.textContent = state;
	return span;
}

function serviceRow(svc, withButton) {
	const tr = document.createElement("tr");
	const st = document.createElement("td");
	st.appendChild(stateBadge(svc.state));
	const name = cell(svc.name, "name");
	const mem = cell(mib(svc.footprint_mib) + " / " + mib(svc.budget_mib || null), "mem" + (svc.over ? " over" : ""));
	const doors = document.createElement("td");
	doors.className = "narrow";
	const wrap = document.createElement("div");
	wrap.className = "doors";
	svc.doors.forEach((d, i) => wrap.appendChild(link("https://" + d + "." + DOMAIN, d + "." + DOMAIN, i ? "alt" : "")));
	doors.appendChild(wrap);
	const act = document.createElement("td");
	if (withButton) {
		const verb = svc.state === "running" ? "stop" : "start";
		if (svc.state === "running" ? svc.can_stop : svc.can_start) {
			const b = document.createElement("button");
			b.className = "btn";
			b.textContent = verb === "stop" ? "Stop" : "Start";
			b.disabled = busy.has(svc.name);
			b.addEventListener("click", () => change(svc.name, verb, b));
			act.appendChild(b);
		}
	}
	tr.append(st, name, mem, doors, act);
	return tr;
}

function tierTable(list, withButton) {
	const table = document.createElement("table");
	table.className = "svc";
	const head = document.createElement("thead");
	const hr = document.createElement("tr");
	for (const [text, cls, width] of [["state", "", "7.5rem"], ["service", "", ""], ["memory / budget", "", "9.5rem"], ["doors", "narrow", "40%"], ["", "", "6.5rem"]]) {
		const th = document.createElement("th");
		th.textContent = text;
		if (cls) th.className = cls;
		if (width) th.style.width = width;
		hr.appendChild(th);
	}
	head.appendChild(hr);
	const body = document.createElement("tbody");
	for (const svc of list) body.appendChild(serviceRow(svc, withButton));
	table.append(head, body);
	return table;
}

function renderServices(list) {
	const root = document.getElementById("tiers");
	root.replaceChildren();
	const running = list.filter((s) => s.state === "running");
	document.getElementById("servicessub").textContent =
		running.length + " of " + list.length + " running · " + mib(Math.round(running.reduce((a, s) => a + (s.footprint_mib || 0), 0))) +
		" in use · registry: config/mini/services.yaml";
	for (const tier of ["on-demand", "manual", "core"]) {
		const part = list.filter((s) => s.tier === tier);
		if (!part.length) continue;
		const up = part.filter((s) => s.state === "running");
		const total = tier + " · " + up.length + " of " + part.length + " running · " + mib(Math.round(up.reduce((a, s) => a + (s.footprint_mib || 0), 0))) +
			" / " + mib(part.reduce((a, s) => a + s.budget_mib, 0));
		if (tier === "core") {
			const d = document.createElement("details");
			d.className = "tier";
			const sum = document.createElement("summary");
			sum.textContent = total;
			d.append(sum, tierTable(part, false));
			root.appendChild(d);
		} else {
			const sec = document.createElement("section");
			sec.className = "tier";
			const p = document.createElement("p");
			p.className = "tier-total";
			p.textContent = total;
			sec.append(p, tierTable(part, true));
			root.appendChild(sec);
		}
	}
	document.getElementById("services").hidden = false;
}

let openCore = false;
async function loadServices() {
	try {
		const res = await fetch("/_apps/status", { cache: "no-store", signal: AbortSignal.timeout(70000) });
		if (!res.ok) throw new Error(String(res.status));
		const was = document.querySelector("details.tier");
		openCore = !!(was && was.open) || openCore;
		renderServices((await res.json()).services);
		if (openCore) { const d = document.querySelector("details.tier"); if (d) d.open = true; }
		return true;
	} catch (err) {
		const sub = document.getElementById("servicessub");
		if (!document.getElementById("tiers").children.length) {
			sub.textContent = "service control is not answering (mini-apps: make mini-apps-setup)";
			sub.className = "sub err";
			document.getElementById("services").hidden = false;
		}
		return false;
	}
}

async function change(name, verb, button) {
	busy.add(name);
	button.disabled = true;
	button.textContent = verb === "start" ? "Starting…" : "Stopping…";
	try {
		const res = await fetch("/_apps/" + verb + "/" + name, { method: "POST" });
		if (!res.ok) { button.textContent = (await res.text()).trim().slice(0, 40) || "refused"; return; }
		// a start returns at once and the server comes up in the background: look until the state changes
		const want = verb === "start" ? "running" : "stopped";
		for (let i = 0; i < 40; i++) {
			await new Promise((r) => setTimeout(r, 2500));
			if (!(await loadServices())) continue;
			const now = [...document.querySelectorAll("#tiers tbody tr")].find((r) => r.children[1].textContent === name);
			if (now && (now.children[0].textContent === "running") === (want === "running")) break;
		}
	} finally {
		busy.delete(name);
		loadServices();
	}
}

loadServices();
setInterval(() => { if (!document.hidden && !busy.size) loadServices(); }, 20000);
</script>
PAGE_TAIL
  } > "$PAGE_DIR/index.html"
  chmod 644 "$PAGE_DIR/index.html"
fi

# --- validate + reload -------------------------------------------------------
# A scratch run (CADDY_TAILNET_OUT elsewhere) must not validate or reload the
# live Caddyfile — the generated file it produced is not the one that would be
# imported, so both the verdict and the reload would be about the wrong config.
if [[ -n "${CADDY_TAILNET_NO_RELOAD:-}" || "$OUT" != "$BREW_PREFIX/etc/Caddyfile.d/"* ]]; then
  printf '\n  scratch run — wrote %s, skipped validate + reload.\n' "$OUT"
  SKIP_RELOAD=1
else
  SKIP_RELOAD=0
fi

# Both failure paths roll the include back. Leaving a rejected include on disk
# is the worst outcome available here: nothing breaks now (the running server
# keeps its old config), so the failure is invisible until the next restart.
# Validate the INCLUDE on its own, not the whole Caddyfile: `caddy validate`
# provisions every module, including the global access-log writer, and that
# file is root-owned (Caddy runs as a root daemon) — so a full-file validate
# fails with "permission denied" for the user running this script no matter
# how good the config is. The include carries everything this script wrote
# (site block, tls/dns module, every handler); the running daemon's own reload
# below is what proves the composed file, and it rolls back on failure.
#
# The include itself names the door log (emit_apps_control), and that file is root:admin
# once the daemon has opened it, so validating the include as the user fails with
# "open …caddy-doors.log: permission denied" — every regeneration rolled back. Validate a
# copy whose door log points at a scratch file instead; that still provisions the same
# log writer module and checks every other line unchanged. The copy holds the Cloudflare
# token, so it lives in a chmod-700 temp dir and is removed at once.
validate_include() {
  local dir copy rc=0
  dir=$(mktemp -d -t caddy-tailnet-validate) || return 1
  chmod 700 "$dir"
  copy="$dir/tailnet.caddy"
  # awk, not ${var//…}: bash 3.2 (macOS /bin/bash) keeps the quotes inside a quoted pattern literally.
  ( umask 077
    awk -v from="output file $DOOR_LOG" -v to="output file $dir/doors.log" '
      { i = index($0, from); if (i) $0 = substr($0, 1, i - 1) to substr($0, i + length(from)); print }
    ' "$OUT" > "$copy" )
  caddy validate --config "$copy" --adapter caddyfile >/dev/null 2>&1 || rc=$?
  rm -rf "$dir"
  return "$rc"
}

if (( ! SKIP_RELOAD )) && ! validate_include; then
  restore_rollback
  die "generated config is invalid — inspect $OUT (it holds the Cloudflare token; redact before sharing)"
fi

if (( ! SKIP_RELOAD )) && ! caddy reload --config "$CADDYFILE" --adapter caddyfile 2>/dev/null; then
  # A bind conflict is by far the likeliest cause and the least obvious from
  # caddy's own message, so name the suspects before giving up.
  reload_conflict_report
  restore_rollback
  die "caddy reload failed (is Caddy running? 'brew services list')"
fi

rm -f "$ROLLBACK"

# --- summary -----------------------------------------------------------------
printf '\n  dev doors on %s\n\n' "$HOSTN"

n_clean=0
n_excluded=0
for (( i = 0; i < ${#APP_NAME[@]}; i++ )); do
  if (( APP_EXCLUDED[i] )); then
    printf '    \033[2m%-20s %s  excluded\033[0m\n' "${APP_NAME[$i]}" "${APP_PORT[$i]}"
    n_excluded=$(( n_excluded + 1 ))
    continue
  fi

  if (( wildcard_enabled )); then
    printf '    %-20s %s  https://%s.%s\n' \
      "${APP_NAME[$i]}" "${APP_PORT[$i]}" "${APP_NAME[$i]}" "$DEV_DOMAIN"
    n_clean=$(( n_clean + 1 ))
  else
    printf '    %-20s %s\n' "${APP_NAME[$i]}" "${APP_PORT[$i]}"
  fi
done

if (( wildcard_enabled )); then
  printf '\n    %-20s    https://%s\n' "index" "$DEV_DOMAIN"
  printf '    %-20s    https://%s.%s\n' "" "$LANDING_NAME" "$DEV_DOMAIN"
  printf '    %-20s    (also served at any unmatched name, with live status)\n' ""
  printf '    %-20s homelab/VPS source guard: %s\n' "" \
    "$([[ -n $GUARD_SRC_IPS ]] && echo "$(wc -w <<<"$GUARD_SRC_IPS" | tr -d ' ') address(es)" || echo "NO peers")"
  printf '\n  %d clean doors, %d excluded — registry: %s\n' \
    "$n_clean" "$n_excluded" "$CADDYFILE"

  if (( ${#EXTRA_FQDN[@]} > 0 )); then
    printf '\n  %d extra door(s) — %s\n' "${#EXTRA_FQDN[@]}" "$HOSTS_FILE"
    for (( j = 0; j < ${#EXTRA_FQDN[@]}; j++ )); do
      printf '    %-20s https://%s\n' "${APP_NAME[${EXTRA_APP[$j]}]}" "${EXTRA_FQDN[$j]}"
    done
  fi

  # Same rows the page shows, for the same reason: this output is the other
  # place someone asks "what does this machine expose", and a summary that
  # counts 18 tailnet doors while omitting a live Funnel answers it wrongly.
  printf '%s' "$serve_json" | python3 -c '
import json, sys
rows = json.load(sys.stdin)
if not rows:
    sys.exit(0)
print("\n  tailscale serve — a separate mechanism, listed so this summary is complete\n")
for r in rows:
    # Pad BEFORE colouring: the escape sequence has no width on screen but does
    # in %-16s, so a coloured cell padded by format() comes out short.
    reach = "%-16s" % ("PUBLIC — Funnel" if r["f"] else "tailnet only")
    if r["f"]:
        reach = "\033[31m%s\033[0m" % reach
    print("    %-20s :%-5s %s %s" % (r["l"] or "", r["p"], reach, r["t"]))
' || true
else
  printf '\n  no clean door — set DEV_DOMAIN + a chmod-600 Cloudflare token in %s\n' "$CONF_FILE"
  if (( ${#EXTRA_FQDN[@]} > 0 )); then
    printf '  %d extra door(s) in %s NOT generated — they need the same token.\n' "${#EXTRA_FQDN[@]}" "$HOSTS_FILE"
  fi
fi

if [[ -n "$skipped_blocks" ]]; then
  printf '\n\033[33m  .test blocks the registry refused to guess about — these have NO door:\033[0m\n'
  printf '%s\n' "$skipped_blocks" | sed 's/^skipped /    /'
  printf '    (a path-split block needs one reverse_proxy per app to be routable by name)\n'
fi

if [[ -n "$stale_flags" ]]; then
  printf '\n\033[33m  stale entries in %s (no such .test app — no effect):\033[0m\n' "$FLAGS_FILE"
  printf '%s' "$stale_flags" | sed 's/^/    /'
fi

printf '\n  Apps need the door'"'"'s Host header allowed (Vite/Astro server.allowedHosts,\n'
printf '  Next allowedDevOrigins) or they answer 403 — the landing page names that state.\n\n'
