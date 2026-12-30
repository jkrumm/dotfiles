# Lessons of earlier sweeps

Newest evidence wins. Each line: the rule, then what it cost to learn.

## Finding

- **Name the model in every agent() call and check a transcript of each run.** The first night asked for Opus; about 3,100 of the first 3,200 agents ran on Sonnet, because the subagent default is set and the calls named no model. The supervisor had reported "all Opus".
- **Medium effort.** High brought nothing measurable and used 22 to 27 % more tokens.
- **The largest runtime wins came in the last round.** Opus, told what two Sonnet rounds had found, named three costs both had missed (24,466 s of host time in a week was one).
- **The ten most common mistakes** in 3,590 findings: copied logic, duplicate tests, tests that cannot fail, stale comments, unused exports, unhandled boundary values, failure read as success, a sibling path missed, copied test setup, unread fields.
- Ready-made lint rules for tests found nothing real here. CI had 8 % left to save, not the hoped quarter.

## Rows

- **Attack the change, not only the finding.** Sonnet corrected 260 of 441 rows, Opus then 236 of 623. Leading faults: missing steps, then acceptance lines that are green today or can never be met. The rate does not fall with the priority.
- **Read corrections of high faults again:** seven of nine needed another fix. Of ordinary corrections six of fifty did; stop there.
- **Line numbers move before the build.** Four rows named tests to delete by line; three then pointed at the only test of something.
- **Search callers in the other repos.** A row that is right in its own repo broke a reader in the next.
- **More rows than the host can build are worth little.** 651 rows were written in a night in which the factory closed 25 to 50 an hour at best.

## Shipped changes

- 227 read: 151 faults in 105 changes, none high, 9 medium. Worth reading for the medium ones, not as a gate.
- **Fixes of fixes do not converge by themselves:** 15 of 26 fix rows left a neighbouring case open, eight made a new fault. Hence only medium and high become rows.
- The usual fault: a fix covers half of its callers, cases or failure paths. The dangerous one: a skip that hides a run somebody needs.

## Host and accounts

- **Start parts in a stagger.** Fifteen sessions at once took the load to 340, froze the factory server until its watchdog restarted it and used up the GitHub budget merges need.
- **Slow reads pile up.** A CLI that retries a timed-out read leaves the first one running in the server (8.4 GB). Export once, read files.
- **End finished sessions.** 22 idle ones held 6.7 GB; without them free memory went from 44 to 58 % and the leads from 21 to 27.
- **Never resume a session on another account:** a dialog asks, and nobody may answer it for the owner. Start fresh from resume.md (`move.sh`).
- **`claude-account usage` prints UTC,** `status` local time. Two restarts were planned an hour early.
- **`agent-note` does not reach a busy session** or one with a monitor, and drops after 30 minutes. Files in inbox/ and orders.md, and `hc send` when urgent.
- Leave the leads their share: hold at 70 % of a 5-hour window they also use.

## The owner

- Questions come with a default and a number he can answer. The security ones first.
- Say what is measured, calculated or estimated, and which model read what.
- Check a claim before it goes into the report: the first one said a plan was not queued while 34 of its changes were.

## The narrow form

- **One limit, one session, under an hour.** On 30 December 2026 one session ran `sweep.js` in hunt mode with ten questions on one goal (throughput) over three repos (software-factory, basalt-ui and one app) and the mini: 20 Opus agents at medium, 3.76 million tokens, 21 minutes. 39 findings (27 confirmed, 11 plausible, 1 refuted) became 7 Issues.
- **What paid:** a facts section in `brief.md` with the figures already read; the list of decided rows not to propose again; read-only access to the records through one query script (the kit holds no such script yet).
- **When the host is the limit,** a few steps that free the host are worth more than many rows.

## Runs

| Run | Took | Rows | Corrected by the attack | Shipped changes read | Left unread |
|-|-|-|-|-|-|
| 24 to 25 December 2026 | 22:37 to about 09:00, 15 parts first, three accounts | 651 on master | 260 of 441 (Sonnet), 236 of 623 (Opus) | 227 by 09:47: 9 medium, 142 low | most of software-factory's read run; three repos were out of scope |
| 30 December 2026, narrow form | 21 minutes, one session, 20 Opus agents at medium, 3.76 million tokens | 7 Issues from 39 findings | not recorded | not recorded | not recorded |

Its folder is `~/.local/state/plan/sweep` (STATE.md, orders.md, `out/*/report.md`); rows point into it until they are built.
