import { Database } from "bun:sqlite"
import { afterAll, describe, expect, test } from "bun:test"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { safeTitle } from "./macwhisper-export.ts"

const MINUTE = 60_000
const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))

/** MacWhisper's timestamp, UTC: `2026-11-30 09:45:12.179`. */
const ago = (ms: number) => new Date(Date.now() - ms).toISOString().replace("T", " ").replace("Z", "")

interface Spec {
  n: string
  date: string
  aiTitle?: string | null
  done?: number
  created?: string
  updated?: string | null
  retranscribed?: string | null
  /** No transcript text and no lines: due, never exportable. */
  silent?: boolean
}

/** Old meetings: one run writes both finished ones. */
const OLD: Spec[] = [
  { n: "1", date: "2026-11-30 09:45:12.179", aiTitle: "Meeting – Daily: A/B", done: 1 },
  { n: "2", date: "2026-12-02 13:51:41.969", done: 1 },
  { n: "3", date: "2026-12-04 10:00:00.000", aiTitle: "not transcribed yet", done: 0 },
]

/** The live database's shape: WAL, and the columns the export reads. `drop` removes one column, as a schema change would. */
function fixtureDb(path: string, specs: Spec[], drop?: [string, string]): void {
  const db = new Database(path)
  db.run("PRAGMA journal_mode = WAL")
  db.run("CREATE TABLE recordedmeeting (id BLOB, date TEXT, title TEXT, matchedCalendarTitle TEXT, appName TEXT, duration REAL, dateDeleted REAL)")
  db.run(
    "CREATE TABLE session (id BLOB, recordedMeetingID BLOB, dateCreated TEXT, dateUpdated TEXT, dateRetranscribed TEXT, userChosenTitle TEXT, aiTitle TEXT, aiSummary TEXT, fullText TEXT, dateDeleted REAL, isTransient INT, isBeingRetranscribed INT, isIncomingLiveStream INT, transcriptionDidSucceed INT)",
  )
  db.run("CREATE TABLE transcriptline (sessionId BLOB, speakerID BLOB, start INT, orderIndex INT, text TEXT)")
  db.run("CREATE TABLE speaker (id BLOB, name TEXT)")
  db.run("INSERT INTO speaker VALUES (x'aa', 'Speaker 1')")
  for (const s of specs) {
    const session = `${s.n}f`.repeat(16)
    db.run("INSERT INTO recordedmeeting VALUES (unhex(?), ?, NULL, NULL, 'Teams', 125, NULL)", [s.n.repeat(32), s.date])
    db.run("INSERT INTO session VALUES (unhex(?), unhex(?), ?, ?, ?, NULL, ?, NULL, ?, NULL, 0, 0, 0, ?)", [
      session,
      s.n.repeat(32),
      s.created ?? s.date,
      s.updated ?? null,
      s.retranscribed ?? null,
      s.aiTitle ?? null,
      s.silent ? "" : "full",
      s.done ?? 1,
    ])
    if (!s.silent) db.run("INSERT INTO transcriptline VALUES (unhex(?), x'aa', 0, 1, 'Hallo [[x]]'), (unhex(?), x'aa', 4000, 2, 'zusammen.')", [session, session])
  }
  if (drop) db.run(`ALTER TABLE ${drop[0]} DROP COLUMN ${drop[1]}`)
  db.close()
}

/** A vault, a fixture database, and stubs for ssh (which runs sqlite3 on the fixture) and agw. */
function world(specs: Spec[] = OLD, drop?: [string, string]) {
  const root = mkdtempSync(join(tmpdir(), "mw-"))
  roots.push(root)
  const vault = join(root, "vault")
  mkdirSync(vault)
  const git = (...args: string[]) =>
    Bun.spawnSync(["git", "-C", vault, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", ...args])
  git("init", "-q")
  git("commit", "-q", "--allow-empty", "-m", "init")
  const db = join(root, "main.sqlite")
  fixtureDb(db, specs, drop)
  const sshLog = join(root, "ssh.log")
  const stub = (name: string, body: string) => {
    const path = join(root, name)
    writeFileSync(path, `#!/bin/bash\n${body}\n`)
    chmodSync(path, 0o755)
    return path
  }
  const state = join(root, "state")
  const env = {
    ...process.env,
    MACWHISPER_STATE: state,
    TZ: "Europe/Berlin",
    GIT_AUTHOR_NAME: "t",
    GIT_AUTHOR_EMAIL: "t@example.com",
    GIT_COMMITTER_NAME: "t",
    GIT_COMMITTER_EMAIL: "t@example.com",
    GIT_CONFIG_GLOBAL: "/dev/null",
    MACWHISPER_VAULT: vault,
    // The SQL arrives on stdin; the remote command is ignored and sqlite3 reads the fixture.
    MACWHISPER_SSH: stub("ssh", `echo ssh >> '${sshLog}'\nsqlite3 -readonly -list -noheader '${db}'`),
    // Commits like the port: the named paths, one commit.
    MACWHISPER_AGW: stub(
      "agw",
      `shift 2; paths=(); while [[ $1 != --from-disk ]]; do paths+=("$1"); shift; done
git -C '${vault}' add -- "${"$"}{paths[@]}" && git -C '${vault}' commit -qm "$3"`,
    ),
  }
  const run = (extra: Record<string, string> = {}) => {
    const p = Bun.spawnSync(["bun", join(import.meta.dir, "macwhisper-export.ts")], { env: { ...env, ...extra } })
    return { rc: p.exitCode, out: p.stdout.toString() + p.stderr.toString() }
  }
  const commits = () => Number(git("rev-list", "--count", "HEAD").stdout.toString())
  const sshCalls = () => (existsSync(sshLog) ? readFileSync(sshLog, "utf8").trim().split("\n").length : 0)
  /** The doorbell's file, as mini-apps writes it. */
  const ring = (at = Date.now()) => {
    mkdirSync(state, { recursive: true })
    writeFileSync(join(state, "bell"), `${new Date(at).toISOString()}\n`)
  }
  return { vault, run, stub, git, commits, sshCalls, ring }
}

describe("macwhisper-export", () => {
  test("one note per due meeting in one commit; a run with nothing new is one ssh call", () => {
    const w = world()
    expect(w.run().rc).toBe(0)
    const notes = readdirSync(join(w.vault, "Records/Meetings/2026")).sort()
    expect(notes).toEqual(["2026-11-30 1045 Meeting – Daily A B.md", "2026-12-02 1451 Teams meeting.md"])
    const note = readFileSync(join(w.vault, "Records/Meetings/2026", notes[0] as string), "utf8")
    expect(note).toContain('title: "Meeting – Daily: A/B"\ndate: 2026-11-30\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n')
    expect(note).toContain("**Speaker 1** [00:00] Hallo [ [x]] zusammen.")
    expect(note).not.toContain("retire-after")
    expect(readFileSync(join(w.vault, "Records/Meetings/Meetings.md"), "utf8")).toContain("- [[2026-12-02 1451 Teams meeting|Teams meeting]] — 2026-12-02")
    expect(w.commits()).toBe(2)
    const before = w.sshCalls()
    expect(w.run().out).toContain("nothing new: 2 meetings, all exported")
    expect(w.sshCalls() - before).toBe(1)
    expect(w.commits()).toBe(2)
  })

  test("a note deleted from the vault does not come back", () => {
    const w = world()
    w.run()
    w.git("rm", "-qr", "Records/Meetings/2026")
    w.git("commit", "-qm", "delete")
    expect(w.run().out).toContain("nothing new")
    expect(existsSync(join(w.vault, "Records/Meetings/2026"))).toBe(false)
  })

  test("notes a killed run left uncommitted are committed by the next one", () => {
    const w = world()
    w.run()
    w.git("reset", "-q", "HEAD~1")
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
    expect(readdirSync(join(w.vault, "Records/Meetings/2026")).filter((f) => f.endsWith(" 2.md"))).toEqual([])
  })

  test("a commit refused at the vault cap keeps nothing and waits for the next run", () => {
    const w = world([{ n: "4", date: ago(60 * MINUTE) }])
    const capped = w.run({ MACWHISPER_AGW: w.stub("agw-capped", "echo VAULT_CAP_REACHED >&2; exit 1") })
    expect(capped.rc).toBe(0)
    expect(capped.out).toContain("deferred: vault cap reached, 1 meetings wait")
    expect(existsSync(join(w.vault, "Records/Meetings"))).toBe(false)
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
  })

  test("a vault cap that holds past a day fails the run", () => {
    const w = world()
    const r = w.run({ MACWHISPER_AGW: w.stub("agw-capped-old", "echo VAULT_CAP_REACHED >&2; exit 1") })
    expect(r.rc).toBe(1)
    expect(r.out).toContain("deferred: vault cap reached, 2 meetings wait")
    expect(r.out).toContain("2 finished meetings older than 24 hours still not exported")
    expect(w.commits()).toBe(1)
  })

  test("a meeting is due ten minutes after its last edit, not before", () => {
    const early = world([{ n: "4", date: ago(3 * 60 * MINUTE), updated: ago(5 * MINUTE) }])
    expect(early.run().out).toContain("nothing new: 1 meetings, 1 still settling")
    expect(early.commits()).toBe(1)
    const late = world([{ n: "5", date: ago(3 * 60 * MINUTE), updated: ago(11 * MINUTE) }])
    expect(late.run().rc).toBe(0)
    expect(late.commits()).toBe(2)
  })

  test("a bell after a meeting's last edit makes it due after 60 s, not 10 minutes", () => {
    const quiet = world([{ n: "7", date: ago(3 * 60 * MINUTE), updated: ago(2 * MINUTE) }])
    const polled = quiet.run()
    expect(polled.out).toContain("trigger=poll")
    expect(polled.out).toContain("nothing new: 1 meetings, 1 still settling")
    expect(quiet.commits()).toBe(1)

    const rung = world([{ n: "8", date: ago(3 * 60 * MINUTE), updated: ago(2 * MINUTE) }])
    rung.ring()
    const r = rung.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("trigger=bell")
    expect(rung.commits()).toBe(2)
  })

  test("a bell does not hurry a meeting edited after it", () => {
    const edited = world([{ n: "9", date: ago(3 * 60 * MINUTE), updated: ago(2 * MINUTE) }])
    edited.ring(Date.now() - 5 * MINUTE)
    expect(edited.run().out).toContain("nothing new: 1 meetings, 1 still settling")
  })

  test("a bell that comes seconds after the last edit waits out the rest of the 60 s in its own run", () => {
    const w = world([{ n: "a", date: ago(3 * 60 * MINUTE), updated: ago(200) }])
    w.ring()
    const r = w.run({ MACWHISPER_BELL_SETTLE_MS: "1200" })
    expect(r.rc).toBe(0)
    expect(r.out).toContain("waiting 1s for a rung meeting to settle")
    expect(w.commits()).toBe(2)
  })

  test("the bell wait does not depend on an old meeting that is due and cannot be exported", () => {
    const w = world([
      { n: "c", date: ago(30 * 60 * MINUTE), silent: true },
      { n: "d", date: ago(3 * 60 * MINUTE), updated: ago(200) },
    ])
    w.ring()
    const r = w.run({ MACWHISPER_BELL_SETTLE_MS: "1200" })
    expect(r.out).toContain("waiting 1s for a rung meeting to settle")
    expect(w.commits()).toBe(2)
  })

  test("the next run after a bell is a poll", () => {
    const w = world([{ n: "b", date: ago(3 * 60 * MINUTE), updated: ago(2 * MINUTE) }])
    w.ring(Date.now() - 1000)
    expect(w.run().out).toContain("trigger=bell")
    expect(w.run().out).toContain("trigger=poll")
  })

  test("a due meeting with no transcript is not silent: it reaches the stale check", () => {
    const w = world([{ n: "6", date: ago(30 * 60 * MINUTE), silent: true }])
    const r = w.run()
    expect(r.rc).toBe(1)
    expect(r.out).toContain("1 finished meetings older than 24 hours still not exported")
    expect(w.commits()).toBe(1)
  })

  test("a missing column stops the run, naming table and column", () => {
    const r = world(OLD, ["session", "dateRetranscribed"]).run()
    expect(r.rc).toBe(1)
    expect(r.out).toContain("session.dateRetranscribed")
  })

  test("an unreachable MacBook is skipped, exit 0", () => {
    const w = world()
    for (const code of [255, 69]) {
      const r = w.run({ MACWHISPER_SSH: w.stub(`ssh-${code}`, `exit ${code}`) })
      expect(r.rc).toBe(0)
      expect(r.out).toContain("skipped: MacBook unreachable")
    }
  })

  test("a query that fails on a reachable MacBook is a failure", () => {
    const w = world()
    expect(w.run({ MACWHISPER_SSH: w.stub("ssh-broken", "echo 'unable to open database' >&2; exit 1") }).rc).toBe(1)
  })

  test("a title is a legal file name", () => {
    expect(safeTitle("a/b|c [d] #e?")).toBe("a b c d e")
    expect(Buffer.byteLength(safeTitle("ü".repeat(200)))).toBeLessThanOrEqual(120)
    expect(safeTitle("...")).toBe("Meeting")
  })
})
