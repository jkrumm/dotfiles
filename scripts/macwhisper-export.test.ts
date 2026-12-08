import { Database } from "bun:sqlite"
import { afterAll, describe, expect, test } from "bun:test"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { safeTitle } from "./macwhisper-export.ts"

const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))

function fixtureDb(path: string): void {
  const db = new Database(path)
  db.run("PRAGMA journal_mode = WAL") // like a real snapshot
  db.run("CREATE TABLE recordedmeeting (id BLOB, date TEXT, title TEXT, matchedCalendarTitle TEXT, appName TEXT, duration REAL, dateDeleted REAL)")
  db.run("CREATE TABLE session (id BLOB, recordedMeetingID BLOB, dateCreated TEXT, userChosenTitle TEXT, aiTitle TEXT, aiSummary TEXT, fullText TEXT, dateDeleted REAL, isTransient INT, isBeingRetranscribed INT, isIncomingLiveStream INT, transcriptionDidSucceed INT)")
  db.run("CREATE TABLE transcriptline (sessionId BLOB, speakerID BLOB, start INT, orderIndex INT, text TEXT)")
  db.run("CREATE TABLE speaker (id BLOB, name TEXT)")
  db.run("INSERT INTO speaker VALUES (x'aa', 'Speaker 1')")
  const meeting = (n: string, date: string, aiTitle: string | null, done: number) => {
    db.run("INSERT INTO recordedmeeting VALUES (unhex(?), ?, NULL, NULL, 'Teams', 125, NULL)", [n.repeat(32), date])
    db.run("INSERT INTO session VALUES (unhex(?), unhex(?), ?, NULL, ?, NULL, 'full', NULL, 0, 0, 0, ?)", [`${n}f`.repeat(16), n.repeat(32), date, aiTitle, done])
    db.run("INSERT INTO transcriptline VALUES (unhex(?), x'aa', 0, 1, 'Hallo [[x]]'), (unhex(?), x'aa', 4000, 2, 'zusammen.')", [`${n}f`.repeat(16), `${n}f`.repeat(16)])
  }
  meeting("1", "2026-11-30 09:45:12.179", "Meeting – Daily: A/B", 1)
  meeting("2", "2026-12-02 13:51:41.969", null, 1)
  meeting("3", "2026-12-04 10:00:00.000", "not transcribed yet", 0)
  db.close()
}

/** A vault, a MacBook that is a folder, and stubs for ssh, macbook-file and agw. */
function world() {
  const root = mkdtempSync(join(tmpdir(), "mw-"))
  roots.push(root)
  const vault = join(root, "vault")
  mkdirSync(vault)
  const git = (...args: string[]) => Bun.spawnSync(["git", "-C", vault, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", ...args])
  git("init", "-q")
  git("commit", "-q", "--allow-empty", "-m", "init")
  const db = join(root, "main.sqlite")
  fixtureDb(db)
  const stub = (name: string, body: string) => {
    const path = join(root, name)
    writeFileSync(path, `#!/bin/bash\n${body}\n`)
    chmodSync(path, 0o755)
    return path
  }
  const env = {
    ...process.env,
    TZ: "Europe/Berlin",
    GIT_AUTHOR_NAME: "t",
    GIT_AUTHOR_EMAIL: "t@example.com",
    GIT_COMMITTER_NAME: "t",
    GIT_COMMITTER_EMAIL: "t@example.com",
    GIT_CONFIG_GLOBAL: "/dev/null",
    MACWHISPER_VAULT: vault,
    MACWHISPER_SSH: stub("ssh", `case "${"$"}{!#}" in rm*) exit 0 ;; *) echo /tmp/macwhisper-export.abc123 ;; esac`),
    MACWHISPER_FILE: stub("macbook-file", `cp '${db}' "$3/main.sqlite"`),
    // Commits like the port: the named paths, one commit.
    MACWHISPER_AGW: stub("agw", `shift 2; paths=(); while [[ $1 != --from-disk ]]; do paths+=("$1"); shift; done
git -C '${vault}' add -- "${"$"}{paths[@]}" && git -C '${vault}' commit -qm "$3"`),
  }
  const run = (extra: Record<string, string> = {}) => {
    const p = Bun.spawnSync(["bun", join(import.meta.dir, "macwhisper-export.ts")], { env: { ...env, ...extra } })
    return { rc: p.exitCode, out: p.stdout.toString() + p.stderr.toString() }
  }
  const commits = () => Number(git("rev-list", "--count", "HEAD").stdout.toString())
  return { vault, run, stub, git, commits }
}

describe("macwhisper-export", () => {
  test("one note per finished meeting in one commit, nothing on the second run", () => {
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
    expect(w.run().out).toContain("nothing new")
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

  test("a refused commit keeps nothing, so the next run retries", () => {
    const w = world()
    const red = w.run({ MACWHISPER_AGW: w.stub("agw-red", "echo VAULT_CAP_REACHED >&2; exit 1") })
    expect(red.rc).toBe(1)
    expect(red.out).toContain("VAULT_CAP_REACHED")
    expect(existsSync(join(w.vault, "Records/Meetings"))).toBe(false)
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
  })

  test("notes a killed run left uncommitted are committed by the next one", () => {
    const w = world()
    w.run()
    w.git("reset", "-q", "HEAD~1")
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
    expect(readdirSync(join(w.vault, "Records/Meetings/2026")).filter((f) => f.endsWith(" 2.md"))).toEqual([])
  })

  test("an unreachable MacBook is skipped, exit 0", () => {
    const w = world()
    for (const extra of [{ MACWHISPER_SSH: w.stub("ssh-away", "exit 255") }, { MACWHISPER_FILE: w.stub("file-away", "exit 69") }]) {
      const r = w.run(extra)
      expect(r.rc).toBe(0)
      expect(r.out).toContain("skipped: MacBook unreachable")
    }
  })

  test("a snapshot that fails on a reachable MacBook is a failure", () => {
    const w = world()
    expect(w.run({ MACWHISPER_SSH: w.stub("ssh-broken", "echo 'unable to open database' >&2; exit 1") }).rc).toBe(1)
  })

  test("a title is a legal file name", () => {
    expect(safeTitle("a/b|c [d] #e?")).toBe("a b c d e")
    expect(Buffer.byteLength(safeTitle("ü".repeat(200)))).toBeLessThanOrEqual(120)
    expect(safeTitle("...")).toBe("Meeting")
  })
})
