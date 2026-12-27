#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.14"
# ///
"""
1Password full vault backup — age-encrypted JSON to HomeLab.

Run manually: opbackup (alias)
Automatically:  com.jkrumm.opbackup fires hourly and runs this once the last
                success is >5 days old, the screen is unlocked and homelab is
                reachable — see scripts/opbackup-auto.sh. It never removes the
                Touch ID approval, only the need to remember. `make opbackup-setup`.
Frequency:      ≤5 days (Uptime Kuma push monitor alerts if overdue at 8 days)

Vaults backed up: every vault `op vault list` returns, minus SKIP_VAULTS (Shared) —
                  a new vault is picked up with no code change
Archived items:   excluded automatically (op item list omits them by default)

How it works:
  1. First op call triggers Touch ID (session lasts ~10min)
  2. Lists all active items per vault — archived items are absent from this list
  3. Fetches full item details in parallel (WORKERS=8) — ~90s for ~370 items.
     Documents and attachments are read too (`op read` by id) and sit base64 in
     their files[] entry as content_base64; one failed read or size mismatch
     aborts the export
  4. Serialises to JSON in memory — unencrypted data never written to disk
  5. Encrypts with age public key (private key in 1Password + paper backup)
  6. Rsyncs encrypted .json.age to homelab — temp file deleted in finally block
  7. Pushes heartbeat to Uptime Kuma (8-day window monitor alerts if overdue)

Security properties (validated 2026-04-02):
  - Unencrypted JSON lives only in memory (json_bytes); passed via stdin to age
  - Temp file holds only age-encrypted output (0o600 permissions, /tmp)
  - finally block deletes temp file on success, exception, and KeyboardInterrupt
  - SIGKILL is the only case where temp file might persist — it contains only
    encrypted data, so exposure risk is nil
  - Secrets (passwords, tokens) are captured from op stdout, never passed as
    subprocess argv — not visible in `ps`
  - Item fetch failures propagate immediately and abort the backup (no silent
    partial exports)
  - No traceback ever reaches stdout/stderr (see main() guard). This matters
    only now that output lands in a LOG FILE rather than a terminal. The risk
    was narrower than it first looks — Python does not print locals in a
    traceback, and neither CalledProcessError.__str__ (argv + exit status) nor
    JSONDecodeError.__str__ (position only) carries the payload — but a
    one-line error is strictly better than a stack that quotes source lines,
    and it costs nothing.
  - Retention prune deletes by an EXPLICIT list built from a strict filename
    regex, never a remote glob. It runs after the recorded success; a failure is
    a warning and exit 3 (PRUNE_FAILED_RC), which opbackup-auto.sh notifies

Recovery (MUST run locally — age is not installed on homelab):
  # 1. Fetch file from homelab:
  rsync -az homelab:~/backups/1password/<file>.json.age .

  # 2a. Decrypt via op CLI (use item ID — avoids name-ambiguity if duplicates exist).
  #     Every backup on homelab is post-quantum (re-encrypted 2026-12-04, backup-age-key-pq):
  op read "op://Private/2zee5ri7gooag6w6gy7wsjl2o4/PRIVATE_KEY" \\
    | age -d -i - -o backup.json <file>.json.age
  #     A copy taken before that date (a snapshot of homelab) needs the classical key:
  #     op://Private/362mxq2lw7s7jvly2lk6ozrb5e/PRIVATE_KEY

  # 2b. Decrypt via paper key (same result):
  echo "AGE-SECRET-KEY-PQ-..." | age -d -i - -o backup.json <file>.json.age

  # 3. Browse:
  cat backup.json | python3 -m json.tool | less

  # 4. One file (document or attachment). Its item and file ids are in backup.json:
  jq -r '.[][] | select(.id=="<item-id>") | .files[] | select(.id=="<file-id>") | .content_base64' \\
    backup.json | base64 -d > <file-name>
  #    A document item without files[] holds it in .document_base64 on the item.
  #    Delete backup.json and the decoded file when done: both are plain text.

Pre-requisites:
  - 1Password desktop app installed + CLI enabled
  - age: brew install age
  - age >= 1.3 (post-quantum recipients)
  - age keypair: private in op://Private/backup-age-key-pq/PRIVATE_KEY (item 2zee5ri7) + paper;
    public in scripts/backup-1password.recipient. The classical backup-age-key (item 362mxq2l)
    stays for copies taken before 2026-12-04; retention keeps one file per month forever,
    so a recipient change means re-encrypting the remote files, not waiting for the prune
  - Uptime Kuma push URL in op://homelab/config/1PASSWORD_BACKUP_PUSH_URL
  - Remote dir: ssh homelab "mkdir -p ~/backups/1password"

Known duplicates / gotchas:
  - backup-age-key had a duplicate item (archived 2026-04-02); always use item ID
    362mxq2lw7s7jvly2lk6ozrb5e in recovery to avoid ambiguity
  - age is not installed on homelab — do not attempt server-side decryption
"""

import base64, json, subprocess, sys, os, re, tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import date
from pathlib import Path

# Post-quantum age recipient (mlkem768x25519, ~2 KB), a public key, not a secret.
# Read as a file path at encrypt time: `age -R` keeps 2 KB off argv and fails on a missing file.
RECIPIENT_FILE = Path(__file__).resolve().with_name("backup-1password.recipient")
OP_ACCOUNT = ["--account", "tkrumm"]

REMOTE_HOST = os.environ.get("OPBACKUP_REMOTE_HOST", "homelab")
REMOTE_DIR = "~/backups/1password"

# Retention. Every file here is a complete copy of every credential owned, and
# an old one stays decryptable with the age key even after a password is
# rotated — so a 2026-04 dump still exposes the password changed in May. That is
# true regardless of cadence; automating just accretes faster. Keep the newest
# N, plus the newest of every calendar month before that, so history thins
# rather than ending at a cliff.
KEEP_RECENT = int(os.environ.get("OPBACKUP_KEEP_RECENT", "8"))
BACKUP_RE = re.compile(r"^1password-(\d{4})-(\d{2})-(\d{2})\.json\.age$")

# Archived items are excluded automatically (op item list omits them without --include-archive).
# To exclude a vault entirely, add its name here.
SKIP_VAULTS: set[str] = {"Shared"}

# Network hang guards (seconds). Deliberately not on `op` / `age`: `op` may wait on a human's Touch ID.
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]
SSH_TIMEOUT = 60
RSYNC_IO_TIMEOUT = 60
RSYNC_TIMEOUT = 900
CURL_MAX_TIME = 30

# A backup whose item count fell by more than this versus the previous one is
# treated as a partial export: it is not published, pruned over, or reported green.
MAX_ITEM_DROP = 0.20
STATE_DIR = Path(os.environ.get("OPBACKUP_STATE_DIR", str(Path.home() / ".local/state/opbackup")))
COUNT_FILE = STATE_DIR / "last_item_count"

# Exit status for "backed up and recorded, but the prune failed".
PRUNE_FAILED_RC = 3

# Max parallel op item get calls — 1Password desktop app handles concurrency well
WORKERS = 8

def item_count_dropped(previous: int | None, current: int, max_drop: float = MAX_ITEM_DROP) -> bool:
    """True when `current` is more than `max_drop` below `previous`. No previous count passes."""
    if previous is None or previous <= 0:
        return False
    return current < previous * (1 - max_drop)

def upload_size_ok(local_size: int, remote_size: int | None) -> bool:
    return remote_size is not None and remote_size == local_size

def read_last_count() -> int | None:
    try:
        return int(COUNT_FILE.read_text().strip())
    except (OSError, ValueError):
        return None

def write_last_count(count: int) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    COUNT_FILE.write_text(f"{count}\n")

def remote_size(filename: str) -> int | None:
    out = subprocess.check_output(
        ["ssh", *SSH_OPTS, REMOTE_HOST, f"wc -c < {REMOTE_DIR}/{filename}"],
        timeout=SSH_TIMEOUT,
    ).decode().strip()
    return int(out) if out.isdigit() else None

def op_json(cmd: list[str]) -> ...:
    return json.loads(subprocess.check_output(["op"] + cmd + OP_ACCOUNT))

def read_file(item_id: str, vault_id: str, file: dict) -> bytes:
    """Bytes of one attached file, addressed by id only: `op read` refuses a name
    with brackets or umlauts."""
    section = (file.get("section") or {}).get("id")
    path = "/".join(p for p in (vault_id, item_id, section, file["id"]) if p)
    data = subprocess.check_output(["op", "read", "--no-newline", f"op://{path}"] + OP_ACCOUNT)
    if len(data) != file["size"]:
        raise RuntimeError(
            f"file {file['id']} of item {item_id}: read {len(data)} B, expected {file['size']} B"
        )
    return data

def fetch_item(item_id: str, vault_id: str) -> dict:
    item = op_json(["item", "get", item_id, "--vault", vault_id, "--format", "json"])
    for file in item.get("files", []):
        file["content_base64"] = base64.b64encode(read_file(item_id, vault_id, file)).decode()
    # A document with no files[] entry has no size to check against, but must not be exported empty.
    if item.get("category") == "DOCUMENT" and not item.get("files"):
        data = subprocess.check_output(["op", "document", "get", item_id, "--vault", vault_id] + OP_ACCOUNT)
        item["document_base64"] = base64.b64encode(data).decode()
    return item

def files_read(item: dict) -> int:
    return len(item.get("files", [])) + ("document_base64" in item)

def prune_doomed(names: list[str], keep_recent: int = KEEP_RECENT) -> list[str]:
    """The backups to delete from a remote listing: everything matching BACKUP_RE
    except the newest `keep_recent` and the newest of each calendar month."""
    backups = sorted(n for n in names if BACKUP_RE.match(n))
    by_month = {n[10:17]: n for n in backups}   # ascending: the month's newest wins
    keep = set(backups[-keep_recent:]) | set(by_month.values())
    return [n for n in backups if n not in keep]

def prune_remote() -> None:
    """Delete what prune_doomed() chooses on the remote.

    Deletion is by explicit filename list — never `rm *.age` or a find. Names
    are matched against BACKUP_RE first, so nothing outside the exact
    `1password-YYYY-MM-DD.json.age` shape can be named, and no shell
    metacharacter can survive into the remote command.
    """
    listing = subprocess.check_output(
        ["ssh", *SSH_OPTS, REMOTE_HOST, f"ls -1 {REMOTE_DIR}"], timeout=SSH_TIMEOUT
    ).decode().split()

    doomed = prune_doomed(listing)
    if not doomed:
        return

    subprocess.run(
        ["ssh", *SSH_OPTS, REMOTE_HOST,
         f"cd {REMOTE_DIR} && rm -f -- " + " ".join(doomed)],
        check=True, timeout=SSH_TIMEOUT
    )
    print(f"  Pruned {len(doomed)}: {', '.join(doomed)}")

def kuma_curl_config(push_url):
    """curl config line carrying the push URL. Its token sits in the path, so it goes
    to curl on stdin (-K -), never on argv where ps lists it. Quotes, backslashes and
    line breaks are escaped for curl's quoted-string syntax."""
    escaped = (push_url.replace("\\", "\\\\").replace('"', '\\"')
               .replace("\n", "\\n").replace("\r", "\\r"))
    return f'url = "{escaped}"\n'.encode()


def main():
    # Auth check — triggers biometric if 1Password desktop is unlocked
    try:
        subprocess.check_output(["op", "vault", "list"] + OP_ACCOUNT + ["--format", "json"], stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        print("1Password not unlocked — open the app and retry")
        sys.exit(1)

    # Export all vaults
    vaults = op_json(["vault", "list", "--format", "json"])
    backup = {}
    total = 0
    for vault in vaults:
        vid, vname = vault["id"], vault["name"]
        if vname in SKIP_VAULTS:
            print(f"  {vname}: skipped")
            continue
        items = op_json(["item", "list", "--vault", vid, "--format", "json"])
        if not items:
            backup[vname] = []
            print(f"  {vname}: 0 items")
            continue

        # Fetch all item details in parallel — archived items are absent from the list above
        vault_items: list[dict] = [None] * len(items)
        with ThreadPoolExecutor(max_workers=WORKERS) as executor:
            future_to_idx = {
                executor.submit(fetch_item, item["id"], vid): i
                for i, item in enumerate(items)
            }
            for future in as_completed(future_to_idx):
                vault_items[future_to_idx[future]] = future.result()

        backup[vname] = vault_items
        total += len(vault_items)
        print(f"  {vname}: {len(vault_items)} items")

    previous = read_last_count()
    if item_count_dropped(previous, total):
        raise RuntimeError(
            f"item count fell from {previous} to {total} (>{int(MAX_ITEM_DROP * 100)}%) — "
            "treating as a partial export; nothing uploaded, pruned or reported. "
            f"If the drop is real, delete {COUNT_FILE} to reset the guard"
        )

    # Encrypt → temp file (JSON never on disk unencrypted)
    json_bytes = json.dumps(backup, indent=2, ensure_ascii=False).encode()
    filename = f"1password-{date.today().isoformat()}.json.age"

    fd, tmp_path = tempfile.mkstemp(suffix=".age")
    os.close(fd)
    try:
        subprocess.run(
            ["age", "--encrypt", "--recipients-file", str(RECIPIENT_FILE), "-o", tmp_path],
            input=json_bytes, check=True
        )
        # rsync to homelab, then prove the remote file is the whole thing
        subprocess.run(
            ["rsync", "-az", f"--timeout={RSYNC_IO_TIMEOUT}", "-e", "ssh " + " ".join(SSH_OPTS),
             tmp_path, f"{REMOTE_HOST}:{REMOTE_DIR}/{filename}"],
            check=True, timeout=RSYNC_TIMEOUT
        )
        local_size = os.path.getsize(tmp_path)
        remote = remote_size(filename)
        if not upload_size_ok(local_size, remote):
            raise RuntimeError(f"upload size mismatch: local {local_size} B, remote {remote} B")
        # Push to Uptime Kuma
        push_url = subprocess.check_output(
            ["op", "read", "op://homelab/config/1PASSWORD_BACKUP_PUSH_URL"] + OP_ACCOUNT
        ).decode().strip()
        subprocess.run(["curl", "-fsS", "--max-time", str(CURL_MAX_TIME), "-K", "-"],
                       input=kuma_curl_config(push_url), capture_output=True, check=True,
                       timeout=CURL_MAX_TIME + 10)
        write_last_count(total)

        size_kb = os.path.getsize(tmp_path) // 1024
        files = sum(files_read(item) for items in backup.values() for item in items)
        print(f"  Done: {total} items, {files} files from {len(backup)} vaults ({size_kb} KB) → homelab")
    finally:
        os.unlink(tmp_path)

    # After the heartbeat, never before: a prune that ran first could delete the
    # previous backup on a run whose own upload then failed.
    try:
        prune_remote()
    except Exception as exc:
        print(f"warning: backup succeeded, prune failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(PRUNE_FAILED_RC)

if __name__ == "__main__":
    # One-line errors, never a traceback — this now runs under a LaunchAgent
    # whose stdout is a file on disk. See "Security properties" above for why
    # the leak risk is narrow but the guard is still worth having.
    try:
        main()
    except KeyboardInterrupt:
        print("interrupted", file=sys.stderr)
        sys.exit(130)
    except Exception as exc:
        print(f"backup failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
