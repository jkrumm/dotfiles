"""Edit a Cloudflare Tunnel's ingress list. PUT replaces the whole list, so nothing is sent without a good GET first.

Run on the server under `op run`, fed over stdin (the command is in SKILL.md):
  insert HOSTNAME SERVICE_URL  add one host before the catch-all, keeping every other entry
  init   HOSTNAME SERVICE_URL  first list of a tunnel that holds no hostname entry yet
  remove HOSTNAME              drop the one entry of a host, keeping every other entry
"""

import json
import os
import sys
import urllib.error
import urllib.request


def die(message):
    sys.exit(f"ERR: {message} (nothing was PUT)")


def call(method, url, body=None):
    request = urllib.request.Request(
        url,
        data=None if body is None else json.dumps(body).encode(),
        method=method,
        headers={
            "Authorization": f"Bearer {os.environ['CLOUDFLARE_MANAGE_TOKEN']}",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            answer = json.load(response)
    except urllib.error.HTTPError as error:
        sys.exit(f"ERR: {method} answered HTTP {error.code}: {error.read().decode(errors='replace')[:300]}")
    except (OSError, ValueError) as error:
        sys.exit(f"ERR: {method} failed: {error}")
    if not isinstance(answer, dict) or answer.get("success") is not True:
        sys.exit(f"ERR: {method} was not successful: {answer.get('errors') if isinstance(answer, dict) else answer}")
    return answer["result"]


def entry(host, service):
    new = {"hostname": host, "service": service}
    if service.startswith("https://"):
        # Traefik serves an internal certificate
        new["originRequest"] = {"noTLSVerify": True}
    return new


def main(argv):
    mode = argv[0] if argv else None
    if mode == "remove" and len(argv) == 2 and argv[1]:
        host, service = argv[1], None
    elif mode in ("insert", "init") and len(argv) == 3 and argv[1] and "://" in argv[2]:
        host, service = argv[1], argv[2]
    else:
        die("usage: insert|init HOSTNAME SERVICE_URL, or remove HOSTNAME")
    missing = [n for n in ("CLOUDFLARE_MANAGE_TOKEN", "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_TUNNEL_ID") if not os.environ.get(n)]
    if missing:
        die(f"not set: {', '.join(missing)}")
    base = os.environ.get("CLOUDFLARE_API_BASE", "https://api.cloudflare.com/client/v4")
    url = f"{base}/accounts/{os.environ['CLOUDFLARE_ACCOUNT_ID']}/cfd_tunnel/{os.environ['CLOUDFLARE_TUNNEL_ID']}/configurations"

    result = call("GET", url)
    config = result.get("config") or {}
    ingress = config.get("ingress") or []

    if mode == "init":
        if any(e.get("hostname") for e in ingress):
            die("the tunnel already holds hostname entries, use insert")
        config["ingress"] = [entry(host, service), {"service": "http_status:404"}]
    else:
        listed = [e for e in ingress if e.get("hostname") == host]
        if mode == "insert" and listed:
            print(f"{host} is already listed -> {listed[0]['service']}, nothing was PUT")
            return
        if mode == "remove" and not listed:
            print(f"{host} is not listed, nothing was PUT")
            return
        if not ingress or ingress[-1].get("hostname") or ingress[-1].get("path"):
            die("the list has no catch-all as its last entry")
        if mode == "insert":
            config["ingress"] = ingress[:-1] + [entry(host, service), ingress[-1]]
        elif len(listed) > 1:
            die(f"{host} is listed {len(listed)} times, remove drops only a single entry")
        else:
            config["ingress"] = [e for e in ingress if e.get("hostname") != host]

    done = call("PUT", url, {"config": config})
    print(f"OK version {done.get('version')}")
    for e in config["ingress"]:
        print(f"  {e.get('hostname', 'catch-all')} -> {e['service']}")


if __name__ == "__main__":
    main(sys.argv[1:])
