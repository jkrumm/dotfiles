---
name: remote-dev
allowed-tools: Bash(rd --help *)
description: Operate the Mac mini remote dev host — connecting from the MacBook through the Herdr app (or `ssh -t mini hc`), running, waiting on and reaping Claude Code agents (rd work) in herdr-core terminals, the core under launchd and its resume/reap/events jobs, the Uptime Kuma readiness heartbeat, and the failure modes specific to a headless always-on Mac. Use when the user mentions herdr-core, hc, the Herdr app, the mini, "remote dev", "dev host", detaching or reattaching agents, "did my agent survive", sessions dying on lid-close, or asks how to reach a dev server running on the mini.
---

# Remote dev — the mini as dev host

**Orientation first.** The SessionStart hook says which machine you're on:
`Backend: cache` = the mini, `Backend: op` = the MacBook. The model behind every
command below (why three layers, why a core restart is survivable, why ssh
can't reach the keychain) lives in `dotfiles/docs/remote-dev.md` and
`dotfiles/AGENTS.md` §Machines & remote dev and `docs/remote-dev.md` — this file is the command
reference and the troubleshooting table, not the rationale.

Verbs of rd, live from the CLI (if you see the command and not its output, run it). hc has its own list in the `herdr` skill:

!`rd --help 2>&1 || echo "rd is not on this machine"`

## Put work on the mini (no terminal)

Most days this is the only thing you need. Commands take a repo **name**, never a path.

Agents rd starts run on the Max subscriptions only. `--kind opencode` is rejected, and with no account room rd pauses
instead of spilling to IU.

Lanes start agent work: a factory Issue (which repo, plans, edges and factory friction are the factory skill) and `@implementer`.
`rd work` is the owner's own session. `agent-dispatch` and
`rd bg` no longer exist, and `claude --bg` is not a lane. <!-- cli-refs: ignore -->

### Looking at an agent

The factory starts and babysits its agents; an orchestrator does not poll: it ends its turn after `factory issue defer <id> --attempt <n> --after issue_<m>` (or `--until`), and the factory wakes it when the Issues it waits for have closed. To look at one agent by hand: `rd read <agent>`, or `hc wait <t>` (returns when it stops working). A wake can mean `blocked` (an approval/question UI): read it before answering.

### Scripting hc directly (stack rules on top of the `herdr` skill)

The global `herdr` skill is the reference: hc run/read/send/wait/labels/machines, placing a terminal in a space and tab, the
API. Read that skill's manual before a flag. What it does not know about this stack:

- **The account is chosen on the command** (`env CLAUDE_CONFIG_DIR=… claude`, none = `iu`), never inherited: a core's env is
  every terminal's. rd and the factory do it for you.
- **launchd owns the core** (on the mini the `com.jkrumm.herdr-core` starter detaches into upstream's launchd job; the MacBook's
  app starts its own). Updates are `make herdr-core-update` only (Rules, below); never start a core from ssh (a stray: no keychain).
- **Never `ssh mini 'claude …'`** (below). Reach a terminal through rd or the app.
- **Placement is labels** (`herdr.space`, `herdr.tab`), set by rd/the factory; the app adopts them. A worker is an unlabelled child.
- Address agents by name or terminal id, never by what the owner has focused. A non-empty input line in a terminal is the owner's
  unsent draft: never press Enter on it or re-send it through `hc send`; name it in the report, or relay the authorized next step in
  your own words. Pass the owner's brief verbatim when steering.
- After steering an agent in a repo whose files are symlinked live (dotfiles, hermes-agent), restore its branch
  (`git -C <repo> switch master`): the branch *is* the running configuration.
- Never close a terminal, tab or space you did not create.

## Go look at the mini

Open the Herdr app on the MacBook: it links the mini's core as machine `mini`, so its spaces and terminals show next to yours
(the machine list says whether the link is up). Terminal only: `ssh -t mini hc` (pick a terminal, Ctrl+\ detaches).

A roam or lid-close ends the link only — reopen, nothing is lost.

## Durable work

A core restart (kickstart) keeps every terminal and its programs. A *lost* program (crash, `kill -9`) is replaced by a shell:
`com.jkrumm.hc-resume` types `claude --resume` into a Claude terminal, but shells, dev servers and loops are gone and a resumed
agent lost its in-flight turn. Do not leave work that must not be interrupted in a bare shell. **Never `ssh mini 'claude …'`**: the session comes up
logged out of Max and silently bills API credits while still looking healthy —
a terminal spawned by the launchd core (`rd work`) inherits the keychain.

## Reaching a dev server on the mini

```bash
# on the mini
vim ~/.config/caddy-tailnet.ports   # PORT [label], one per line
make caddy-tailnet                  # regenerate + reload, prints the URLs
```

Never `tailscale serve` for a dev server (issue #18827 drops WebSockets every
10-40s — HMR breaking on a timer); `serve` is right only for the always-on rows
(`:7730` rb, `:8443` Funnel).

| Symptom | Cause |
|-|-|
| Connection times out, nothing in any log | No ACL grant for that port — add one (`dotfiles-private`, needs a present human) |
| Caddy won't start / dev server can't bind | Generated block missing `bind <tailnet-ip>`, collided with the dev server on `127.0.0.1:PORT` |
| **403** from the app itself | Vite 5.4.12+ DNS-rebinding guard — add the MagicDNS host to `server.allowedHosts` |

## Moving things between the Macs

| Moving | Route |
|-|-|
| A one-off file, human-driven | `~/Shuttle` SMB mount (`smb://mini/jkrumm`) |
| Code / a repo | rd, or git |
| Vault pages | brain-sync through GitHub |
| Anything a mini-side agent/LaunchAgent reads | put it **on the mini** — the SMB mount is client-side and dies with the MacBook |
| Text to an agent on the other machine | `agent-note <mini|macbook>:<terminal> "<text>"`: delivered as a marked note, the reply comes back the same way, no owner step (`agent-note ls` lists who takes notes; exit 75 = queued until the receiver is idle). Never ask the owner to carry a message |
| A file on the MacBook, either direction | `macbook-file ls [<path>] [--depth N] [--newer MIN]` · `get <path> [<dir>]` · `put <file>… [--into <folder>]` (into its `~/Inbox/mini` unless told a folder; never replaces). Any path (from the MacBook's home or absolute; `put --into ~/…` for another folder); no dialog, never an Errand or a hand-written `rsync`/`find` line (`dotfiles/docs/remote-dev.md` §Files) |
| A command on the MacBook | `ssh iumac '<cmd>'` runs any command, `ssh -t iumac` opens a shell (no SSH identity: pull a checkout with `ssh iumac repo-pull <name>`). Work that needs the human (biometric `op`, Touch ID, a physical action) goes through `ask-human ask … --cmd …` |

If the SMB mount fails, check `SMB-NT` before suspecting the tailnet — see
`dotfiles/docs/remote-dev.md` §File shuttle for the deterministic check.

## human-queue — the present-human channel

```bash
ask-human ask "<text>" [--cmd <command> | --need secret|hands|place] [--wait <seconds>] [--no-push]  # on the mini; pushes by default
ask-human ask "…" --cmd "…" --title "ING-Lesung" --mission "Was die Mission ist, 1-2 Zeilen" [--lang de]  # a dialog that says what the request is for
ask-human push <id>       # trigger the dialog for an already-enqueued request
# the same command works in a MacBook session: the dialog opens there and the answer is this call's exit code
make human-queue          # walk pending requests (run/deny/skip each), on the MacBook
make human-queue-count    # just the count, on the MacBook
```

Two ways a request reaches a human: the mini pushes it right away (the default
— `ssh iumac gui-run` runs `human-queue.sh gui-run` there, showing the exact string in
a native dialog that only executes on a click), or, with `--no-push` /
`HUMAN_QUEUE_PUSH=0` or an unreachable MacBook, it queues and the MacBook drains
it with `make human-queue` (typed `yes` on a real TTY). No request runs without a present human; a command that needs
no human is `ssh iumac '<cmd>'`, not a request (the factory refuses it as an Errand). `--wait` polls and exits 0/1/2/3 for
done/denied/failed/timeout; it is ignored when the push resolves synchronously. The output is printed back; a later result
arrives as a line in your terminal.
A pushed `--cmd` runs in an hc terminal on the MacBook (TTY, `sudo`, SSH agent, Full Disk Access); still running at the wait (a `Password:` prompt) it is **pending**, exit 76, with the terminal id on stderr, never failed 124. Don't wrap it in `hc run` yourself.
Give every pushed `--cmd` a `--title` (≤40 characters) and a `--mission` (≤200, two lines): what it is about and what it will do, in the owner's language. They go together; the dialog becomes a native alert with the whole command below the mission. The owner approves on the mission's word, so it states everything the command changes.
Full model: `dotfiles/docs/remote-dev.md` → *human-queue*. Agent notes: `dotfiles/docs/remote-dev.md` → *Agent notes*.

## Monitoring and the maintenance round

```bash
make devhost-health-check      # run once, prints per-component status
make devhost-health-setup      # install the LaunchAgent (mini only)
tail ~/Library/Logs/devhost-health.log
make doctor                    # read-only; self-routes mini vs MacBook
```

When something is red, in order:

1. **Unlock 1Password first** — its agent signs `ssh mini`; a lock reads as a
   transport fault (`Permission denied (publickey)`) and isn't one.
2. `make doctor` — read it before changing anything.
3. On the mini, detached: `make brew-upgrade` (detached because it restarts
   tailscaled, the transport the ssh session rides on).
4. `make mini-macos-update` from the MacBook, if one is pending — never force a
   reboot mid-prepare.
5. One attended applier per remaining drift row: `make collie-upgrade` (needs a
   TTY), a reviewed `XCADDY_VERSION` bump + `make caddy-dns-build`,
   `make secrets-seed` from the MacBook.
6. `make doctor` again.

## Failure modes specific to this host

| Symptom | Cause |
|-|-|
| `launchctl print … sshd` says `state = not running` | Socket-activation idle, not a fault. Check `netstat -an \| grep '\.22 .*LISTEN'` |
| `ssh localhost` fails on the mini | By design — the mini has no key for itself. Verify inbound auth from the MacBook |
| A direct `op read`/`op run` hangs on the mini | No biometric prompt to answer. Use secrets-run |
| `op signin` "worked" but the next command says not signed in | Session lives in the shell that ran it — chain them |
| Agent died when the lid closed | It did not — the lid ends the link only. A *lost* program (not a core kickstart) is replaced by a shell; `hc-resume` brings Claude back, not shells or the in-flight turn |
| An agent runs but does nothing, shows `Not logged in` / API Usage Billing | Spawned over ssh, can't reach the login keychain. Spawn through the core (`rd work`) — never `ssh mini 'claude …'` |
| rd says "herdr-core is not running" | `bash scripts/lib/core-up.sh` prints why and the fix (usually `launchctl kickstart gui/$(id -u)/com.jkrumm.herdr-core` on the mini), or `make doctor`. Never an hc call to "wake" it: that starts a stray core. The `launchctl kickstart` is the owner's: `herdr-core-guard.ts` denies it to an agent |
| A `claude` in a core terminal has no transcript / `--resume` finds nothing | The core was started from inside a Claude session and passed `CLAUDECODE` to every terminal; launchd's clean env is the fix, so restart through launchd |
| A program in a terminal hangs at 0 % CPU on `~/Documents`, `~/Desktop`, `~/Downloads` | TCC dialog nobody sees: `Herdr Core.app` has no Full Disk Access (or the terminal's holder predates the bundle). `make tcc-probe`, `docs/tcc.md` |
| A Claude terminal came back as a bare shell | Its program was lost and `hc-resume` has not typed yet (or the terminal had no `jk.claude.session` label). read the terminal, then `make hc-resume-status`. After a reboot, `make recovery-check` counts resumable vs running vs waiting vs skipped (read-only; `docs/devhost-health.md` §Recovery after a boot); the order to read it in and the owner's quiet-window drill: `docs/recovery-drill.md` |
| The app shows no tab for an rd spawn | Placement is by label and adopted when the app next sees the core: the terminal's labels show `herdr.space`/`herdr.tab`; a worker has none by design (listed under its parent) |
| `claude: command not found` over non-interactive ssh | `make setup`'s `_setup-zshenv` puts Homebrew + `~/.local/bin` on the non-interactive PATH — re-run `make setup` if missing |
| `ssh mini` fails `signing failed … agent refused` → `Permission denied (publickey)` | 1Password is locked. Unlock it |
| A mini service accepts the connection then never answers, though its own log says it's listening | Application Firewall keys on the binary — `sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add <binary> && … --unblockapp <binary>` |
| `git push` on the mini fails `could not read Username for 'https://github.com'` | Credential helper returned nothing — `make git-headless`, reseed with `make secrets-seed` if stale |
| Anything else | Run `make doctor` first — it names the failing layer instead of guessing |

## Rules

- Core updates only through `make herdr-core-update` (official `hc update`) in a quiet window: an agent may run it, never with `FORCE=1` and never on the core its own session runs in (the MacBook's core is the owner's). No unattended job, no wrapper at `~/.local/bin/hc`. `hooks/herdr-core-guard.ts` denies `hc server restart|stop|start`, `launchctl` on the core, reboot and kills of herdr-core to every Claude session: those are the owner's, by hand (`docs/incident-2026-11-13-mini-panic.md`).
- Never run a validation loop or an edit over files a running `@implementer`
  subagent owns — applies across terminals too.
- Do not add `tailscale serve` bindings for dev servers; use Caddy.
- The `:8443` Funnel row is the IU dashboard, public **by design** — don't
  "clean it up".

Full model and rationale: `dotfiles/docs/remote-dev.md`; the core, spawn contract and facts: `dotfiles/docs/herdr-core.md`.
Access/auth model: `dotfiles-private/docs/access-model.md`.
