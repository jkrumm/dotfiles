# herdr-core and the Herdr app

The core is upstream's `Herdr Core.app`, installed by the official installer and **not Homebrew**: a brew core has no bundle
identity and `hc update` refuses it. The Herdr app (MacBook) updates itself. Neither is part of `brew upgrade`, and `make
herdr-core-update` is the only core updater. Facts, measurements and the changelog triage examples: `docs/herdr-core.md`
(the Updates paragraph and Reading the changelogs).

Done when both machines report the same `hc --version`, `core_up` is silent, `make tcc-probe` passes and every changelog item
sits in one of the three piles of step 1.

1. **Changelog triage, before any command.** `bash scripts/herdr-changelog.sh` prints the core and app sections newer than what
   is installed (`herdrdev/herdr-core` and `herdrdev/herdr-app`, `CHANGELOG.md` on `master`; `latest.json` carries only the
   newest note). Sort every item into one pile: **needs an action** (reopen terminals, a `keys.json` or config key to add, a
   mod API change against `config/herdr-app/mods`, a new macOS prompt), **fixes something we hit**, **worth adopting** (config
   keys, app features). Adopt through a tracked change (`scripts/herdr-app-keys.sh`, `config/`), never a hand edit, and say in
   one line what was left out.
2. **Preflight.** `bash scripts/herdr-core-preflight.sh` prints installed vs latest (exit 3 = current), the headlines, the new
   bundle's signing requirement against the installed one (exit 4 = Full Disk Access must be re-granted at the machine's
   screen after the update; so far it has stayed unchanged across updates), and agents mid-turn (exit 5). Compare the app too:
   `CFBundleShortVersionString` of `~/Applications/Herdr.app` against `releases.herdr.dev/app/latest.json`. The daily drift
   check names a behind core as well (`scripts/drift-check.sh`); applying it is step 4.
3. **Quiet window.** An update is possible with agents live: terminals and programs survive (measured 2026-11-13). The open
   risk, a program ended inside a terminal, is in `docs/herdr-core.md`. `make herdr-core-update` refuses while a terminal is
   `working`: wait for idle or done. `FORCE=1` is the owner's override, typed by him, never by an agent. The invoking session
   counts as working, so never run the update from the session whose core is being updated.
4. **Update.** Plain `make herdr-core-update` only, never over ssh. The mini, from the MacBook session:
   `hc run --on mini --no-parent --bg --name core-update --cwd <mini checkout, absolute> "make herdr-core-update"`, then
   `hc read mini/<t>`. A repo name as `--cwd` fails with `cannot start "sh"`. The MacBook's core is the owner's: he runs it in a
   plain terminal outside Herdr and Claude, because every program in the MacBook's terminals ends then, a Claude session there
   included; the MacBook has no `hc-resume` (`claude --resume` instead). The mini's restarted core can come up a stray (the
   MacBook link races launchd): the target repairs it with `hc server restart`, which keeps programs running. **Never `hc
   server stop` as a repair: it ends every program.** Update the cores yourself rather than waiting for the app.
5. **Verify, both machines.** Run each, and read the lines it prints:
   - `hc --version` equal on both.
   - `bash scripts/lib/core-up.sh` silent.
   - `python3 scripts/hc-responsible.py`: the core and its holders run under `Herdr Core.app`, nothing is tainted. A tainted
     environment is cured by `hc server restart --fresh` from a terminal outside Herdr, which keeps programs.
   - `make tcc-probe`, and `make op-tcc-probe` on the MacBook.
   - The tail of `~/Library/Logs/hc-resume.log` on the mini: a resumed session takes minutes to draw and comes back idle.
   - `make doctor`.
   New Local Network or microphone prompts are answered at the machine's screen, never "Allow" on an AppData dialog as a fix.
6. **An agent never starts a core or opens the app.** A core's environment becomes every terminal's, and `open` passes the
   caller's: one `open -a Herdr` from Claude put `CLAUDE_CODE_CHILD_SESSION` in every terminal.
