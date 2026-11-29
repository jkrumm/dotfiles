#!/usr/bin/env bun

/**
 * Machine-role SessionStart hook
 *
 * Injects the headless-secrets backend of THIS machine into the model's context
 * at session start, so the agent knows whether it is on the headless Mac mini
 * (cache backend — a direct `op` call HANGS on the biometric prompt) or a
 * present-human machine (op backend — live biometric `op` works).
 *
 * Contract: a SessionStart hook adds whatever it writes to stdout to Claude's
 * context (plain text, no JSON wrapper). We read the per-machine backend marker
 * `~/.config/secrets/backend` (`cache` | `op`) and emit a short note. It reads
 * only that marker (a two-word role, never a secret) and always exits 0 — a
 * secrets hint must never block a session.
 *
 * See ~/.claude/CLAUDE.md → "Headless secrets — the `secrets-run` shim".
 */

import { readFileSync, existsSync } from "fs";
import { join } from "path";
import { homedir } from "os";
import { execFileSync } from "child_process";

const BACKEND_MARKER = join(homedir(), ".config", "secrets", "backend");
const HUMAN_QUEUE_SCRIPT = join(
  homedir(),
  "SourceRoot",
  "dotfiles",
  "scripts",
  "human-queue.sh",
);

// How many present-human requests the mini's agents have queued, or 0 on
// anything short of a clean small non-negative integer on stdout. This must
// never throw and never block a session over a queue-depth hint, so every
// failure mode collapses to "0, stay silent" rather than surfacing an error:
// an unreachable mini (asleep, off the tailnet), a slow ssh handshake (capped
// at 2.5s here, well under human-queue.sh's own 8s ConnectTimeout, so a
// SessionStart hook never waits out a full ssh timeout), a missing script
// (an older checkout), or a non-numeric line (a future format change). The
// script itself already fails toward "0, exit 0" for the same reason on its
// own side — this is the same posture applied one layer up.
function pendingHumanQueueCount(): number {
  try {
    if (!existsSync(HUMAN_QUEUE_SCRIPT)) return 0;
    const out = execFileSync("bash", [HUMAN_QUEUE_SCRIPT, "count"], {
      timeout: 2500,
      stdio: ["ignore", "pipe", "ignore"],
    })
      .toString()
      .trim();
    return /^\d+$/.test(out) ? parseInt(out, 10) : 0;
  } catch {
    return 0;
  }
}

function contextFor(backend: string): string | null {
  switch (backend) {
    case "cache":
      return [
        "[secrets] Backend: cache — this is the headless Mac mini. `op` is NOT interactively",
        "signed in, so a direct `op read` / `op run` HANGS on the biometric prompt. Resolve",
        "secrets via the `secrets-run` shim (reads the age-encrypted cache):",
        "`secrets-run read op://vault/item/field`, `secrets-run run --env-file=<tpl> -- <cmd>`.",
        "A personal (tkrumm) ref the cache lacks, in a vault of `dotfiles-private/headless.refs`, needs nobody: secrets-run reads it once",
        "through the mini's 1Password service account and keeps it in the cache. A work-account ref the cache lacks, or one that read",
        "names as not served or rate-limited: run `make -C ~/SourceRoot/dotfiles secrets-reseal-request` —",
        "it fetches what it can the same way, raises ONE request per remaining missing-ref set naming the refs and accounts, and runs the incremental seal (one `op` read per new ref).",
        "Never hand-write that ask. `make secrets-seed` (the full reseal) is interactive (biometric) — it can't be driven from a",
        "non-interactive tool call; run `ask-human.sh ask '…' --cmd \"cd ~/SourceRoot/dotfiles && hc run --timeout 900 'make secrets-seed'\"` yourself (`hc run` puts op in a",
        "MacBook core terminal, whose launcher holds the Full Disk Access that spares the owner the macOS app-data dialog) —",
        "it pushes a native approval dialog to the MacBook right away (the default), the owner",
        "clicks Run, and you get the result back. Never tell the owner a thing 'needs him' or to",
        "drain `make human-queue`; only an unreachable MacBook or unanswered dialog queues it. Which refs the",
        "mini may hold is `dotfiles-private/headless.refs`. See ~/.claude/CLAUDE.md → \"Headless secrets\".",
        "Outbound access from this machine: `ssh homelab` / `ssh vps` are Tailscale SSH —",
        "keyless, headless-safe, use them freely; GitHub goes over HTTPS via",
        "`~/.gitconfig-headless`, whose credential helper is",
        "`scripts/git-credential-secrets-cache` resolving `op://mini/github/token` from the",
        "same cache (NOT the `gh` keyring token — that path was retired 2026-07-26 because",
        "`gh auth git-credential get` exits 0 with an empty body on expiry); and `ssh iumac` accepts",
        "only fixed verbs over a dedicated key (`~/.ssh/id_ed25519_iumac`, no agent forwarding, never",
        "an arbitrary command). A file on the MacBook is no request to the owner: `macbook-file ls|get|put` lists and fetches from",
        "its granted folders and drops into its inbox, with no dialog. Anything",
        "else MacBook-side goes via `ask-human.sh ask --cmd`. NEVER rely on the 1Password SSH agent for `ssh homelab`/`ssh vps` — it",
        "hangs like `op` does; `Host iumac` pins `IdentityAgent none` so that leg is unaffected.",
        "Route MacBook-side work (`op`, git, installers) through",
        "`ask-human.sh ask '…' --cmd '…'` (pushes the dialog), which shows the human the exact command first.",
        "Write the command as an auto-run form (no dialog once granted, byte for byte): `ls -la ~/…`, `find ~/… -maxdepth N -type f -mtime -N`,",
        "`<tool> --version`, `tail -n N ~/Library/Logs/…` (several joined by `;`);",
        "`git -C ~/SourceRoot/<repo> pull --ff-only && make -C ~/SourceRoot/<repo> macbook-sync`; `make -C ~/SourceRoot/<repo> macbook-proof`;",
        "`open 'https://…'`.",
        "Full model: dotfiles-private/docs/access-model.md.",
      ].join(" ");
    case "op": {
      const lines = [
        "[secrets] Backend: op — present-human machine (e.g. MacBook). `secrets-run` proxies to",
        "live biometric `op`; a direct `op --account <acct>` also works (a Touch ID prompt may",
        "appear). See ~/.claude/CLAUDE.md → \"Headless secrets\".",
      ];
      // Only this backend ever asks — the mini enqueues, this machine drains.
      // That split is a deliberate choice about where the typed-`yes` happens
      // (human-queue.sh run requires a real TTY and full human privileges),
      // not a reach constraint: the mini can now ssh back to this machine too.
      // A zero count (by far the common case) says nothing; a nonzero one is
      // the whole reason to interrupt context with an extra line, so the
      // check only costs a line when it has something to report.
      const pending = pendingHumanQueueCount();
      if (pending > 0) {
        lines.push(
          `[human-queue] ${pending} request(s) from the mini await you — run 'make human-queue' to walk them (run/deny each).`,
        );
      }
      return lines.join(" ");
    }
    default:
      return null; // unknown/unset marker — stay silent rather than clutter context
  }
}

async function main() {
  try {
    // Drain stdin (the SessionStart hook payload) so the writer never sees EPIPE.
    // We don't need its fields — the machine role comes from the local marker.
    await Bun.stdin.text().catch(() => "");

    if (existsSync(BACKEND_MARKER)) {
      const backend = readFileSync(BACKEND_MARKER, "utf-8").trim();
      const ctx = contextFor(backend);
      if (ctx) process.stdout.write(ctx + "\n");
    }
  } catch {
    // A secrets hint must never block a session — swallow everything.
  }
  process.exit(0);
}

main();
