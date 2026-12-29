import { Database } from "bun:sqlite"
import { afterAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(300_000) // a hang still fails; a niced run on a loaded host takes 90 s for the tests of 15 runs
import { appendFileSync, chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { acquireLock } from "./jobrun.ts"
import { attendeesOf, callFor, flowWaitS, MAX_FLOW_ATTEMPTS, mapPeople, safeTitle, type TeamsCall } from "./macwhisper-export.ts"

const MINUTE = 60_000
const DAY = 24 * 60 * MINUTE
const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))

/** MacWhisper's timestamp, UTC: `2026-11-30 09:45:12.179`. */
const ago = (ms: number) => new Date(Date.now() - ms).toISOString().replace("T", " ").replace("Z", "")

interface Spec {
  n: string
  date: string
  aiTitle?: string | null
  summary?: string | null
  done?: number
  created?: string
  updated?: string | null
  retranscribed?: string | null
  /** No transcript text and no lines: due, never exportable. */
  silent?: boolean
  /** No finished MacWhisper session: no session row, no transcript lines. */
  noSession?: boolean
  recording?: boolean // still recording: no duration
  noApp?: boolean // no app-audio media row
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
  db.run("CREATE TABLE mediafile (id BLOB, type TEXT, filename TEXT, recordedMeetingID BLOB)")
  db.run("INSERT INTO speaker VALUES (x'cc', 'Johannes')")
  for (const s of specs) {
    const session = `${s.n}f`.repeat(16)
    db.run("INSERT INTO recordedmeeting VALUES (unhex(?), ?, NULL, NULL, 'Teams', ?, NULL)", [s.n.repeat(32), s.date, s.recording ? null : 125])
    if (!s.noSession) {
      db.run("INSERT INTO session VALUES (unhex(?), unhex(?), ?, ?, ?, NULL, ?, ?, ?, NULL, 0, 0, 0, ?)", [
        session,
        s.n.repeat(32),
        s.created ?? s.date,
        s.updated ?? null,
        s.retranscribed ?? null,
        s.aiTitle ?? null,
        s.summary ?? null,
        s.silent ? "" : "full",
        s.done ?? 1,
      ])
      if (!s.silent) {
        db.run("INSERT INTO transcriptline VALUES (unhex(?), x'cc', 0, 1, 'Hallo [[x]]'), (unhex(?), x'cc', 4000, 2, 'zusammen.')", [session, session])
      }
    }
    db.run("INSERT INTO mediafile VALUES (x'01', 'meetingMicAudio', ?, unhex(?))", [`mic-${s.n}.m4a`, s.n.repeat(32)])
    if (!s.noApp) db.run("INSERT INTO mediafile VALUES (x'02', 'meetingAppAudio', ?, unhex(?))", [`app-${s.n}.m4a`, s.n.repeat(32)])
  }
  if (drop) db.run(`ALTER TABLE ${drop[0]} DROP COLUMN ${drop[1]}`)
  db.close()
}

const OWN = { speaker: "Johannes", start: 0, end: 3, text: "Hallo [[x]] zusammen." }
const BEA = { speaker: "Bea", start: 3.5, end: 5, text: "Hi." }
const OWN_AGAIN = { speaker: "Johannes", start: 6, end: 7, text: "Weiter." }
const UNKNOWN = { speaker: "Speaker 2", start: 3.5, end: 5, text: "Hi." }
/** What `agw audio meeting --format json` prints. */
const flowJson = (turns: object[], record?: object) =>
  JSON.stringify({ runId: "r1", workflowId: "audio.meeting", status: "done", output: { turns, speakers: [], chunks: [], appTrack: { path: "x", segments: [] }, costUsd: 0, ...(record ? { record } : {}) } })
const LIBRARY_1 = JSON.stringify({ status: "done", output: { people: [{ name: "Cleo", clips: 1, matches: 0, lastMatch: null }] } })
const LIBRARY_2 = JSON.stringify({ status: "done", output: { people: [{ name: "Cleo", clips: 1, matches: 0, lastMatch: null }, { name: "Bea", clips: 1, matches: 0, lastMatch: null }] } })
const MEETING_4 = "44444444-4444-4444-4444-444444444444"
const MEETING_5 = "55555555-5555-5555-5555-555555555555"
const MEETING_7 = "77777777-7777-7777-7777-777777777777"
const RECORD = {
  title: "Daily sync",
  summary: "Daily sync on the export.",
  decisions: ["Ship the record [[x]] first."],
  actions: [
    { text: "Write the tests", owner: "Ada" },
    { text: "  ", owner: "Ada" },
    { text: "Review the diff", owner: null },
  ],
}
const SUMMARIZED: Spec[] = [{ n: "1", date: "2026-11-30 09:45:12.179", aiTitle: "Meeting – Daily: A/B", done: 1, summary: "MacWhisper's own summary." }]

/** A vault, a fixture database, and stubs for ssh (which runs sqlite3 on the fixture), agw and macbook-file. */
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
  const state = join(root, "state")
  const put = (name: string, body: string) => writeFileSync(join(root, name), body)
  put("flow.json", flowJson([OWN, BEA, OWN_AGAIN]))
  put("library.json", LIBRARY_1)
  put("library-next.json", LIBRARY_2)
  put("teams.json", "[]")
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
    MEETING_OWNER_NAME: "Johannes",
    MACWHISPER_VAULT: vault,
    MACWHISPER_STATE: state,
    JOBRUN_STATE_DIR: join(root, "jobs"),
    // The SQL arrives on stdin; the remote command is ignored and sqlite3 reads the fixture.
    MACWHISPER_SSH: stub("ssh", `echo ssh >> '${sshLog}'\nsqlite3 -readonly -list -noheader '${db}'`),
    // `macbook-file get <path> <dir>`: refuses an existing name, as the real one does.
    // `epx teams calls`: a test writes the calls it prints to teams.json, none by default.
    MACWHISPER_TEAMS: stub("teams", `echo "$@" >> '${root}/epx.log'\ncat '${root}/teams.json'`),
    MACWHISPER_FILES: stub("macbook-file", `echo "$2" >> '${root}/files.log'\n[ -e "$3/$(basename "$2")" ] && exit 1\necho audio > "$3/$(basename "$2")"`),
    // The vault port commits the named paths in one commit; the flow and the library answer from files; `fail` and `pending` make the flow fail or run on.
    MACWHISPER_AGW: stub(
      "agw",
      `case "$1 $2" in
"vault write")
  [ -e '${root}/die' ] && { kill -9 $PPID; exit 1; }
  shift 2; paths=(); while [[ $1 != --from-disk ]]; do paths+=("$1"); shift; done
  git -C '${vault}' add -- "${"$"}{paths[@]}" && git -C '${vault}' commit -qm "$3" ;;
"audio meeting")
  echo "$@" >> '${root}/flow.log'
  [ -e '${root}/pending' ] && exit 10
  [ -e '${root}/fail' ] && { echo boom >&2; exit 1; }
  [ -e '${root}/fail-for' ] && grep -qFf '${root}/fail-for' <<<"$*" && { echo boom >&2; exit 1; }
  cat '${root}/flow.json' ;;
"audio voices")
  if [ "$3" = list ]; then cat '${root}/library.json'; else echo "$@" >> '${root}/name.log'; cp "$4" '${root}/named.json'; cp '${root}/library-next.json' '${root}/library.json'; fi ;;
esac`,
    ),
  }
  const run = (extra: Record<string, string> = {}, args: string[] = []) => {
    const p = Bun.spawnSync(["bun", join(import.meta.dir, "macwhisper-export.ts"), ...args], { env: { ...env, ...extra } })
    return { rc: p.exitCode, out: p.stdout.toString() + p.stderr.toString() }
  }
  const commits = () => Number(git("rev-list", "--count", "HEAD").stdout.toString())
  const sshCalls = () => (existsSync(sshLog) ? readFileSync(sshLog, "utf8").trim().split("\n").length : 0)
  const note = (n = 0) => {
    const dir = join(vault, "Records/Meetings/2026")
    const name = readdirSync(dir).sort()[n] as string
    return readFileSync(join(dir, name), "utf8")
  }
  /** The doorbell's file, as mini-apps writes it. */
  const ring = (at = Date.now()) => {
    mkdirSync(state, { recursive: true })
    writeFileSync(join(state, "bell"), `${new Date(at).toISOString()}\n`)
  }
  const folder = (id: string) => join(state, "meetings", id)
  return { vault, root, state, db, run, stub, git, commits, sshCalls, put, note, folder, ring }
}

/** One meeting an hour old: due, recent. */
const RECENT: Spec[] = [{ n: "4", date: ago(60 * MINUTE) }]

describe("macwhisper-export", () => {
  test("one note per due meeting in one commit; a run with nothing new is one ssh call", () => {
    const w = world()
    expect(w.run().rc).toBe(0)
    const notes = readdirSync(join(w.vault, "Records/Meetings/2026")).sort()
    expect(notes).toEqual(["2026-11-30 1045 Meeting – Daily A B.md", "2026-12-02 1451 Teams meeting.md", "2026-12-04 1100 Teams meeting.md"])
    const note = readFileSync(join(w.vault, "Records/Meetings/2026", notes[0] as string), "utf8")
    expect(note).toContain(
      'title: "Meeting – Daily: A/B"\ndate: 2026-11-30\nstart: 2026-11-30T09:45:12Z\ndurationMin: 2\nunnamed: []\napp: "Teams"\npeople: ["Bea"]\ntags: [meeting]\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n',
    )
    expect(note).toContain(`speakers: named\nsession: ${"1F".repeat(16)}\n---`)
    expect(note.indexOf("**Johannes** [00:00] Hallo [ [x]] zusammen.")).toBeGreaterThan(0)
    expect(note.indexOf("**Johannes** [00:00]")).toBeLessThan(note.indexOf("**Bea** [00:03] Hi."))
    expect(note.indexOf("**Bea** [00:03]")).toBeLessThan(note.indexOf("**Johannes** [00:06] Weiter."))
    expect(note).not.toContain("Unknown voices")
    expect(note).toContain("\n2026-11-30 10:45 · Teams · 2 min\n")
    expect(note).not.toContain("retire-after")
    expect(existsSync(w.folder("11111111-1111-1111-1111-111111111111"))).toBe(true)
    expect(readFileSync(join(w.vault, "Records/Meetings/Meetings.md"), "utf8")).toContain("- [[2026-12-02 1451 Teams meeting|Teams meeting]] — 2026-12-02")
    expect(w.commits()).toBe(2)
    const before = w.sshCalls()
    expect(w.run().out).toContain("nothing new: 3 meetings, all exported")
    expect(w.sshCalls() - before).toBe(1)
    expect(w.commits()).toBe(2)
  })

  test("a model record renders Summary, Decisions and Actions and marks the note record: model", () => {
    const w = world()
    w.put("flow.json", flowJson([OWN, BEA, OWN_AGAIN], RECORD))
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain("\ntags: [meeting]\nrecord: model\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n")
    expect(JSON.parse(readFileSync(join(w.folder("11111111-1111-1111-1111-111111111111"), "meeting.json"), "utf8"))).toHaveProperty("turns")
    // MacWhisper made no title for the other two: the record's names them; the titled one keeps its own.
    expect(readdirSync(join(w.vault, "Records/Meetings/2026")).sort()).toEqual(["2026-11-30 1045 Meeting – Daily A B.md", "2026-12-02 1451 Daily sync.md", "2026-12-04 1100 Daily sync.md"])
    expect(note).toContain(
      "## Summary\n\nDaily sync on the export.\n\n## Decisions\n\n- Ship the record [ [x]] first.\n\n## Actions\n\n- [ ] Write the tests (Ada)\n- [ ] Review the diff\n\n## Transcript",
    )
  })

  test("no or an empty model record: MacWhisper's summary stays and the note carries no record key", () => {
    for (const record of [undefined, { summary: " ", decisions: [], actions: [{ text: " ", owner: null }] }]) {
      const w = world(SUMMARIZED)
      w.put("flow.json", flowJson([OWN, BEA, OWN_AGAIN], record))
      expect(w.run().rc).toBe(0)
      expect(w.note()).toContain("## Summary\n\nMacWhisper's own summary.\n\n## Transcript")
      expect(w.note()).not.toContain("record:")
      expect(w.note()).not.toContain("## Decisions")
    }
  })

  test("a note deleted from the vault does not come back", () => {
    const w = world()
    w.run()
    w.git("rm", "-qr", "Records/Meetings/2026")
    w.git("commit", "-qm", "delete")
    const db = new Database(w.db)
    db.run("UPDATE session SET id = unhex(?)", ["AB".repeat(16)])
    db.close()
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
    expect(r.out).toContain("deferred: vault cap reached, 3 meetings wait")
    expect(r.out).toContain("3 finished meetings older than 24 hours still not exported")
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

  /** An edit and its bell just now, then the run: 10 s is what the run may take to start and still find the meeting settling. */
  const runJustAfterEdit = (w: ReturnType<typeof world>, n: string) => {
    const db = new Database(w.db)
    db.run("UPDATE session SET dateUpdated = ? WHERE recordedMeetingID = unhex(?)", [ago(0), n.repeat(32)])
    db.close()
    w.ring(Date.now() + 1)
    return w.run({ MACWHISPER_BELL_SETTLE_MS: "10000" })
  }

  test("a bell that comes seconds after the last edit waits out the rest of the 60 s in its own run", () => {
    const w = world([{ n: "a", date: ago(3 * 60 * MINUTE) }])
    const r = runJustAfterEdit(w, "a")
    expect(r.rc).toBe(0)
    expect(r.out).toMatch(/waiting \d+s for a rung meeting to settle/)
    expect(w.commits()).toBe(2)
  })

  test("the bell wait does not depend on an old meeting that is due and cannot be exported", () => {
    const w = world([
      { n: "c", date: ago(30 * 60 * MINUTE), silent: true },
      { n: "d", date: ago(3 * 60 * MINUTE) },
    ])
    const r = runJustAfterEdit(w, "d")
    expect(r.out).toMatch(/waiting \d+s for a rung meeting to settle/)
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

  test("unnamed labels render as Speaker N with the naming hint; the audio is kept private, the mic file is gone", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    const note = w.note()
    expect(note).toContain("speakers: partial\n")
    expect(note).toContain("**Speaker 2** [00:03] Hi.")
    expect(note).toContain(`Unknown voices: tell any agent which name a Speaker label is, e.g. Speaker 2 in this meeting is <name>;`)
    expect(note).toContain(`macwhisper-export.ts name ${MEETING_4} "Speaker 2" <name>`)
    const dir = w.folder(MEETING_4)
    expect(readdirSync(dir).sort()).toEqual(["app-4.m4a", "meeting.json", "meta.json"])
    expect(statSync(dir).mode & 0o777).toBe(0o700)
    expect(statSync(join(dir, "app-4.m4a")).mode & 0o777).toBe(0o600)
    expect(statSync(join(dir, "meeting.json")).mode & 0o777).toBe(0o600)
    expect(readFileSync(join(w.root, "flow.log"), "utf8")).toContain(`--owner Johannes --format json`)
  })

  test("the flow's wait scales with the meeting: 3 s a minute, from 2 min to 8 min", () => {
    expect(flowWaitS(64 * 60)).toBe(192)
    expect(flowWaitS(20 * 60)).toBe(120)
    expect(flowWaitS(null)).toBe(120)
    expect(flowWaitS(10 * 3600)).toBe(480)
  })

  test("a failed flow leaves MacWhisper's lines and speakers: pending", () => {
    const w = world(RECENT)
    w.put("fail", "")
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("speaker flow failed")
    const note = w.note()
    expect(note).toContain("speakers: pending\n")
    expect(note).toContain("**Johannes** [00:00] Hallo [ [x]] zusammen.")
    expect(note).not.toContain("Unknown voices")
    expect(existsSync(join(w.folder(MEETING_4), "mic-4.m4a"))).toBe(false)
  })

  test("a pending note is retried by the next scheduled run: a flow that fails once ends as a named note, its retry under a new key", () => {
    const w = world(RECENT)
    w.put("fail", "")
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\n")
    rmSync(join(w.root, "fail"))
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("speaker flow attempt 2 of 3")
    expect(w.note()).toContain("speakers: named\n")
    expect(w.commits()).toBe(3)
    const keys = readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n")
    expect(keys.length).toBe(2)
    expect(keys[0]).not.toContain("-try-")
    expect(keys[1]).toContain("-try-2")
  })

  test("a retry that brings a record title replaces the pending note, never a second file", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    rmSync(join(w.root, "fail"))
    w.put("flow.json", flowJson([OWN, BEA], RECORD))
    expect(w.run().rc).toBe(0)
    expect(readdirSync(join(w.vault, "Records/Meetings/2026")).length).toBe(1)
    expect(w.note()).toContain("speakers: named\n")
    expect(w.git("status", "--porcelain").stdout.toString()).toBe("")
  })

  test("a run killed between the note write and the commit is finished by the next run: retry and fix alike", () => {
    for (const args of [[], ["fix", MEETING_4, "--absent", "Cleo"]]) {
      const w = world(RECENT)
      w.put("fail", "")
      w.run()
      rmSync(join(w.root, "fail"))
      w.put("die", "")
      expect(w.run({}, args).rc).not.toBe(0)
      expect(w.note()).toContain("speakers: named\n")
      expect(w.commits()).toBe(2)
      rmSync(join(w.root, "die"))
      expect(w.run({}, args).rc).toBe(0)
      expect(w.commits()).toBe(3)
      expect(w.git("status", "--porcelain").stdout.toString()).toBe("")
    }
  })

  test("a flow that always fails is retried up to the bound, then the note keeps MacWhisper's text", () => {
    const w = world(RECENT)
    w.put("fail", "")
    for (let i = 0; i < MAX_FLOW_ATTEMPTS; i++) expect(w.run().rc).toBe(0)
    expect(w.run().out).toContain("nothing new")
    const keys = readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n")
    expect(keys.length).toBe(MAX_FLOW_ATTEMPTS)
    expect(keys[MAX_FLOW_ATTEMPTS - 1]).toContain(`-try-${MAX_FLOW_ATTEMPTS}`)
    expect(w.note()).toContain("speakers: pending\n")
    expect(w.note()).toContain("**Johannes** [00:00] Hallo [ [x]] zusammen.")
    expect(w.commits()).toBe(2)
  })

  test("a pending note whose track MacWhisper no longer holds is not retried", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    const db = new Database(w.db)
    db.run("DELETE FROM mediafile WHERE type = 'meetingMicAudio'")
    db.close()
    expect(w.run().out).toContain("nothing new")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").length).toBe(1)
  })

  test("a hand-edited pending note is not retried", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    appendFileSync(join(w.vault, "Records/Meetings/2026", readdirSync(join(w.vault, "Records/Meetings/2026"))[0] as string), "my own line\n")
    w.git("commit", "-qam", "my edit")
    rmSync(join(w.root, "fail"))
    expect(w.run().out).toContain("nothing new")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").length).toBe(1)
    expect(w.note()).toContain("my own line")
    expect(w.note()).toContain("speakers: pending\n")
  })

  test("a pending note with an uncommitted edit is not retried", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    appendFileSync(join(w.vault, "Records/Meetings/2026", readdirSync(join(w.vault, "Records/Meetings/2026"))[0] as string), "my own line\n")
    rmSync(join(w.root, "fail"))
    expect(w.run().out).toContain("nothing new")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").length).toBe(1)
    expect(w.note()).toContain("my own line")
  })

  test("a file the MacBook refuses is a pending note; any other fetch failure waits", () => {
    const w = world(RECENT)
    // The real helper names a missing file `reason: notfound` with exit 1.
    const gone = w.run({ MACWHISPER_FILES: w.stub("files-gone", "echo 'reason: notfound' >&2; exit 1") })
    expect(gone.rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\n")
    // A refused file is final: the scheduled runs do not retry it.
    expect(w.run().out).toContain("nothing new")
    for (const code of [69, 1]) {
      const w2 = world(RECENT)
      expect(w2.run({ MACWHISPER_FILES: w2.stub("files-down", `exit ${code}`) }).out).toContain("waiting: 1 meetings")
      expect(w2.commits()).toBe(1)
    }
  })

  test("name runs beside the scheduled export: it writes its meeting's note in that call, ahead of older partial notes", () => {
    const w = world([
      { n: "4", date: ago(3 * DAY) },
      { n: "5", date: ago(60 * MINUTE) },
    ])
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.run()
    const flows = () => readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n")
    const before = flows().length
    const release = acquireLock(join(w.root, "jobs"), "macwhisper-export")
    w.put("flow.json", flowJson([OWN, BEA]))
    const r = w.run({}, ["name", MEETING_5, "Speaker 2", "Bea"])
    release?.()
    expect(r.rc).toBe(0)
    expect(r.out).not.toContain("scheduled export is running")
    expect(readFileSync(join(w.root, "name.log"), "utf8")).toContain("Speaker 2 Bea")
    const rerun = flows().slice(before)
    expect(rerun.length).toBe(1)
    expect(rerun[0]).toContain(MEETING_5)
    expect(w.commits()).toBe(3)
  })

  test("a flow still running writes nothing and is picked up by the next run", () => {
    const w = world(RECENT)
    w.put("pending", "")
    expect(w.run().out).toContain("waiting: 1 meetings")
    expect(w.commits()).toBe(1)
    rmSync(join(w.root, "pending"))
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
    expect(readFileSync(join(w.root, "flow.log"), "utf8").match(/--idempotency-key (\S+)/g)?.length).toBe(2)
  })

  test("every agw call carries the caller macwhisper-export", () => {
    const w = world(RECENT)
    const wrapper = w.stub("agw-caller", `echo "$AGW_CALLER" >> '${w.root}/caller.log'\nexec '${w.root}/agw' "$@"`)
    expect(w.run({ MACWHISPER_AGW: wrapper }).rc).toBe(0)
    const callers = readFileSync(join(w.root, "caller.log"), "utf8").trim().split("\n")
    expect(callers.length).toBeGreaterThan(0)
    expect(new Set(callers)).toEqual(new Set(["macwhisper-export"]))
  })

  test("a newer MacWhisper session does not redo a note the speaker flow wrote", () => {
    const w = world(RECENT)
    w.run()
    expect(w.note()).toContain(`session: ${"4F".repeat(16)}`)
    const db = new Database(w.db)
    db.run("UPDATE session SET id = unhex(?)", ["AB".repeat(16)])
    db.run("UPDATE transcriptline SET sessionId = unhex(?)", ["AB".repeat(16)])
    db.close()
    expect(w.run().out).toContain("nothing new")
    expect(w.note()).toContain(`session: ${"4F".repeat(16)}`)
    expect(w.commits()).toBe(2)
  })

  test("a meeting with no MacWhisper session is exported by the speaker flow: session none, its flow key says none", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\nsession: none\n---")
    expect(w.note()).toContain("# Teams meeting")
    expect(w.note()).toContain("**Johannes** [00:00] Hallo [ [x]] zusammen.")
    expect(readFileSync(join(w.root, "flow.log"), "utf8")).toContain(`--idempotency-key mw-${MEETING_7}-none-`)
    expect(w.commits()).toBe(2)
  })

  test("a meeting with no session that is still recording, or has no app track, waits: no note, no flow", () => {
    const w = world([
      { n: "7", date: ago(60 * MINUTE), noSession: true, recording: true },
      { n: "8", date: ago(60 * MINUTE), noSession: true, noApp: true },
    ])
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("nothing new: 0 meetings")
    expect(w.commits()).toBe(1)
    expect(existsSync(join(w.root, "flow.log"))).toBe(false)
  })

  test("a MacWhisper session that appears after the note does not run the flow again", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    w.run()
    const flows = () => readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").length
    const before = flows()
    const db = new Database(w.db)
    db.run("INSERT INTO session VALUES (unhex(?), unhex(?), ?, NULL, NULL, NULL, NULL, NULL, 'full', NULL, 0, 0, 0, 1)", ["AB".repeat(16), "7".repeat(32), ago(30 * MINUTE)])
    db.close()
    expect(w.run().out).toContain("nothing new")
    expect(flows()).toBe(before)
    expect(w.note()).toContain("session: none\n---")
    expect(w.commits()).toBe(2)
  })

  test("a sessionless meeting whose flow fails writes no note; the next run with a working flow writes it", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    w.put("fail", "")
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("speaker flow failed")
    expect(r.out).toContain("1 sessionless meeting waits for a finished speaker flow")
    expect(w.commits()).toBe(1)
    rmSync(join(w.root, "fail"))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\nsession: none\n---")
    expect(w.commits()).toBe(2)
  })

  /** Simulated time: moves every folder's saved times back. */
  const elapse = (w: ReturnType<typeof world>, ms: number) => {
    const meetings = join(w.state, "meetings")
    for (const id of readdirSync(meetings)) {
      const file = join(meetings, id, "meta.json")
      if (!existsSync(file)) continue
      const meta = JSON.parse(readFileSync(file, "utf8")) as Record<string, string>
      for (const key of ["exportedAt", "lastAttempt"]) if (meta[key]) meta[key] = new Date(Date.parse(meta[key]) - ms).toISOString()
      writeFileSync(file, JSON.stringify(meta))
    }
  }
  /** Three runs, then three days in steps of six hours; the runs that added a line to the log, per run. */
  const threeDays = (w: ReturnType<typeof world>, log: string, match: string, env: Record<string, string> = {}) => {
    const count = () => readFileSync(join(w.root, log), "utf8").split("\n").filter((l) => l.includes(match)).length
    const added: number[] = []
    for (let i = 0; i < 15; i++) {
      if (i >= 3) elapse(w, DAY / 4)
      const before = i ? count() : 0
      w.run(env)
      added.push(count() - before)
    }
    return added
  }

  test("sessionless meetings whose flow always fails start three flows, then one a day, and do not starve the next", () => {
    const sessionless = (n: string): Spec => ({ n, date: ago(60 * MINUTE), noSession: true })
    const w = world([sessionless("7"), sessionless("8"), sessionless("9"), { n: "5", date: ago(60 * MINUTE) }])
    w.put("fail-for", `${MEETING_7}\n88888888-8888-8888-8888-888888888888\n99999999-9999-9999-9999-999999999999\n`)
    const added = threeDays(w, "flow.log", MEETING_7)
    expect(added).toEqual([1, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1])
    // The three held meetings leave their slots: the one listed after them is exported.
    expect(w.note()).toContain(`source: macwhisper:${MEETING_5}`)
    const keys = readFileSync(join(w.root, "flow.log"), "utf8").split("\n").filter((l) => l.includes(MEETING_7))
    expect(keys.at(-1)).toContain("-try-6")
  })

  test("a sessionless meeting whose audio file is missing is fetched once a day", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }, { n: "5", date: ago(60 * MINUTE) }])
    const files = w.stub("files-gone", `echo "$2" >> '${w.root}/files.log'\n[[ $2 == *-7.m4a ]] && { echo 'reason: notfound'; exit 1; }\necho audio > "$3/$(basename "$2")"`)
    const added = threeDays(w, "files.log", "-7.m4a", { MACWHISPER_FILES: files })
    expect(added).toEqual([1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1])
    expect(w.note()).toContain(`source: macwhisper:${MEETING_5}`)
  })

  test("a meeting exported 15 days after its first failure keeps its folder: the 14 days count from the export", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    w.put("fail", "")
    w.run()
    elapse(w, 15 * DAY)
    rmSync(join(w.root, "fail"))
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(2)
    expect(existsSync(join(w.folder(MEETING_7), "meeting.json"))).toBe(true)
  })

  test("a session with only its mic track is still exported, its note pending, as before", () => {
    const w = world([{ n: "4", date: ago(60 * MINUTE), noApp: true }])
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\nsession: " + "4F".repeat(16) + "\n---")
    expect(w.commits()).toBe(2)
  })

  test("name enrolls the voice and redoes the note from the kept app track", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.run()
    const filesBefore = readFileSync(join(w.root, "files.log"), "utf8").trim().split("\n").length
    w.put("flow.json", flowJson([OWN, BEA]))
    const r = w.run({}, ["name", MEETING_4, "Speaker 2", "Bea"])
    expect(r.rc).toBe(0)
    expect(readFileSync(join(w.root, "name.log"), "utf8")).toContain(`${join(w.folder(MEETING_4), "meeting.json")} Speaker 2 Bea --commit`)
    // Only the mic file is fetched again: the app track was kept.
    expect(readFileSync(join(w.root, "files.log"), "utf8").trim().split("\n").length - filesBefore).toBe(1)
    expect(w.note()).toContain("speakers: named\n")
    expect(w.commits()).toBe(3)
  })

  test("name answers for a meeting whose audio is gone, and prints its usage", () => {
    const w = world(RECENT)
    const r = w.run({}, ["name", MEETING_4, "Speaker 2", "Bea"])
    expect(r.rc).toBe(1)
    expect(r.out).toContain("audio no longer kept")
    const help = w.run({}, ["name", "--help"])
    expect(help.rc).toBe(0)
    expect(help.out.trim()).toBe("usage: bun scripts/macwhisper-export.ts name <meeting-id> <label> <name>")
  })

  test("audio is purged after 14 days, and a folder whose note was deleted after a day", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.run()
    const meta = join(w.folder(MEETING_4), "meta.json")
    const aged = (days: number) => writeFileSync(meta, JSON.stringify({ exportedAt: new Date(Date.now() - days * 86_400_000).toISOString(), session: "4F".repeat(16), voices: "x" }))
    aged(13)
    w.run()
    expect(existsSync(w.folder(MEETING_4))).toBe(true)
    aged(15)
    w.run()
    expect(existsSync(w.folder(MEETING_4))).toBe(false)
  })

  const lastFlow = (w: { root: string }) => readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").at(-1) ?? ""

  test("fix redoes a fully named note without the absent person, keeps that, and sends the present ones as --people", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA], RECORD))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\n")
    w.put("flow.json", flowJson([OWN, OWN_AGAIN]))
    const absent = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(absent.rc).toBe(0)
    // The record's title came with the first export; the redo has no record and keeps it.
    expect(w.note()).toContain('title: "Daily sync"')
    expect(lastFlow(w)).toContain("--exclude Bea")
    expect(w.git("log", "-1", "--format=%s").stdout.toString().trim()).toBe("records: meeting corrected")
    expect(w.commits()).toBe(3)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    const present = w.run({}, ["fix", MEETING_4, "--present", "Ada"])
    expect(present.rc).toBe(0)
    expect(lastFlow(w)).toContain("--people Ada --exclude Bea")
    expect(w.commits()).toBe(4)
  })

  test("fix redoes a pending note with no meeting.json, from the audio the failed flow kept", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    rmSync(join(w.root, "fail"))
    expect(existsSync(join(w.folder(MEETING_4), "meeting.json"))).toBe(false)
    const fixed = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(fixed.rc).toBe(0)
    expect(w.note()).toContain("speakers: named\n")
    expect(lastFlow(w)).toContain("--exclude Bea")
    expect(w.git("log", "-1", "--format=%s").stdout.toString().trim()).toBe("records: meeting corrected")
  })

  test("fix refuses a note the owner edited by hand, and a malformed argument", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA]))
    w.run()
    const dir = join(w.vault, "Records/Meetings/2026")
    appendFileSync(join(dir, readdirSync(dir)[0] as string), "\nAn owner's line.\n")
    w.git("commit", "-qam", "owner edit")
    const refused = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(refused.rc).toBe(1)
    expect(refused.out).toContain("edited by hand; not corrected")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").match(/audio meeting/g)?.length).toBe(1)
    expect(w.run({}, ["fix", MEETING_4, "--absent", "Ada;Bea"]).rc).toBe(2)
  })

  test("fix and name refuse a note with an uncommitted edit, and write nothing", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA]))
    w.run()
    const dir = join(w.vault, "Records/Meetings/2026")
    appendFileSync(join(dir, readdirSync(dir)[0] as string), "\nAn owner's line, not committed.\n")
    const refused = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(refused.rc).toBe(1)
    expect(refused.out).toContain("edited by hand; not corrected")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").match(/audio meeting/g)?.length).toBe(1)
    expect(w.note()).toContain("An owner's line, not committed.")
  })

  test("fix answers 'audio no longer kept' for a folder past its 14 days", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA]))
    w.run()
    writeFileSync(join(w.folder(MEETING_4), "meta.json"), JSON.stringify({ exportedAt: new Date(Date.now() - 15 * 86_400_000).toISOString(), session: "4F".repeat(16), voices: "x", joined: [] }))
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(r.rc).toBe(1)
    expect(r.out).toContain("audio no longer kept")
    expect(w.commits()).toBe(2)
  })

  test("the unknown-voices hint and fix's --help name the correction", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("macwhisper-export.ts fix " + MEETING_4 + " --absent <names> --present <names>")
    const help = w.run({}, ["fix", "--help"])
    expect(help.rc).toBe(0)
    expect(help.out).toContain("usage: bun scripts/macwhisper-export.ts fix <meeting-id>")
  })

  test("a fix that changes no byte of the note leaves it and its history alone", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA]))
    w.run()
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Nobody"])
    expect(r.rc).toBe(0)
    expect(r.out).toContain("unchanged: 1 note(s)")
    expect(w.commits()).toBe(2)
  })

  test("fix refuses a meeting MacWhisper no longer lists, and writes nothing", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, BEA]))
    w.run()
    const db = new Database(w.db)
    db.run("DELETE FROM recordedmeeting")
    db.close()
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(r.rc).toBe(1)
    expect(r.out).toContain("no longer lists this meeting")
    expect(JSON.parse(readFileSync(join(w.folder(MEETING_4), "meta.json"), "utf8")).exclude).toBeUndefined()
  })

  test("a note's frontmatter has start, durationMin, unnamed, app, people and tags once; the owner is left out of people and the index", () => {
    const w = world(OLD)
    w.put("flow.json", flowJson([OWN, BEA, OWN_AGAIN, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain(
      'date: 2026-11-30\nstart: 2026-11-30T09:45:12Z\ndurationMin: 2\nunnamed: ["Speaker 2"]\napp: "Teams"\npeople: ["Bea"]\ntags: [meeting]\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n',
    )
    expect(note).toContain("speakers: partial\n")
    for (const old of ["\ntime:", "duration_min:", "unknown_speakers:"]) expect(note).not.toContain(old)
    const index = readFileSync(join(w.vault, "Records/Meetings/Meetings.md"), "utf8")
    expect(index).toContain("— 2026-11-30 — Bea\n")
    expect(index).toContain("2026-12-04 1100 Teams meeting|Teams meeting]] — 2026-12-04 — Bea")
  })

  test("the owner is the mic track, named by MEETING_OWNER_NAME and Johannes by default; a MacWhisper label for him is no person either", () => {
    const named = world(RECENT)
    named.put("flow.json", flowJson([OWN, BEA]))
    expect(named.run({ MEETING_OWNER_NAME: "Bea" }).rc).toBe(0)
    expect(readFileSync(join(named.root, "flow.log"), "utf8")).toContain("--owner Bea --format json")
    expect(named.note()).toContain('people: ["Johannes"]\n')
    const byDefault = world(RECENT)
    byDefault.put("fail", "")
    expect(byDefault.run({ MEETING_OWNER_NAME: " " }).rc).toBe(0)
    expect(byDefault.note()).toContain("people: []\n")
    const label = world(RECENT)
    label.put("flow.json", flowJson([{ ...OWN, speaker: "Johannes Krumm" }, BEA]))
    label.run()
    expect(label.note()).toContain('people: ["Bea"]\n')
  })

  test("a note is written once: a run with nothing new neither redoes nor logs a note, hand-edited or pending", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    appendFileSync(join(w.vault, "Records/Meetings/2026", readdirSync(join(w.vault, "Records/Meetings/2026"))[0] as string), "my own line\n")
    w.git("commit", "-qam", "my edit")
    rmSync(join(w.root, "fail"))
    const db = new Database(w.db)
    db.run("UPDATE session SET id = unhex(?)", ["AB".repeat(16)])
    db.run("UPDATE transcriptline SET sessionId = unhex(?)", ["AB".repeat(16)])
    db.run("UPDATE session SET dateUpdated = ?", [ago(2 * DAY)])
    db.close()
    const r = w.run()
    expect(r.out).toContain("nothing new")
    expect(r.out).not.toContain("edited by hand")
    expect(w.commits()).toBe(3)
    expect(w.note()).toContain("speakers: pending\n")
    expect(readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n").length).toBe(1)
  })

  test("a meeting with no named speaker has an empty people list", () => {
    const w = world(RECENT)
    writeFileSync(join(w.root, "fail"), "")
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("people: []\ntags: [meeting]\n")
  })

  test("a meeting without a duration has no durationMin key", () => {
    const w = world(RECENT)
    const db = new Database(w.db)
    db.run("UPDATE recordedmeeting SET duration = NULL")
    db.close()
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("\nstart: ")
    expect(w.note()).not.toContain("durationMin:")
  })

  test("the reached file is an ISO time after a normal run and stays as it was when the MacBook is away", () => {
    const w = world(RECENT)
    expect(w.run().rc).toBe(0)
    expect(readFileSync(join(w.state, "reached"), "utf8")).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\n$/)
    writeFileSync(join(w.state, "reached"), "before\n")
    expect(w.run({ MACWHISPER_SSH: w.stub("ssh-away", "exit 255") }).out).toContain("skipped")
    expect(readFileSync(join(w.state, "reached"), "utf8")).toBe("before\n")
  })

  const LIBRARY_FABI = JSON.stringify({ status: "done", output: { people: ["Cleo", "Fabi", "Mirjam"].map((name) => ({ name, clips: 1, matches: 0, lastMatch: null })) } })
  const ENDED = ["Krumm, Johannes", "Müller, Fabian", "Koch, Mirjam", "Note Bot"]
  /** A Teams call around a meeting that starts at `date` and is two minutes long. Anchored on the fixture's date, not the clock: a slow run drifts. */
  const callAround = (people: string[], date = RECENT[0].date): TeamsCall => {
    const at = Date.parse(`${date.replace(" ", "T")}Z`)
    return { start: new Date(at - MINUTE).toISOString(), end: new Date(at + 3 * MINUTE).toISOString(), people }
  }
  const flowLog = (w: ReturnType<typeof world>) => readFileSync(join(w.root, "flow.log"), "utf8")
  const alias = (w: ReturnType<typeof world>) => {
    mkdirSync(w.state, { recursive: true })
    writeFileSync(join(w.state, "people.json"), JSON.stringify({ "Müller, Fabian": "Fabi" }))
  }

  test("the people who joined the Teams call go to the flow as --people; a name the library does not know is left out", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.put("library.json", LIBRARY_FABI)
    w.put("teams.json", JSON.stringify([callAround(ENDED)]))
    alias(w)
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: 2 of 4 in the Teams call are in the voice library (Fabi, Mirjam)")
    expect(flowLog(w)).toContain("--people Fabi,Mirjam --format json")
    expect(JSON.parse(readFileSync(join(w.folder(MEETING_4), "meta.json"), "utf8")).joined).toEqual(["Fabi", "Mirjam"])
    expect(w.note()).toContain('tags: [meeting]\njoined: ["Fabi", "Mirjam"]\nattendees: ["Krumm, Johannes", "Fabi", "Mirjam", "Note Bot"]\nsource:')
  })

  test("a malformed people.json logs its path and a fixed reason, never a name from the file", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.put("library.json", LIBRARY_FABI)
    w.put("teams.json", JSON.stringify([callAround(ENDED)]))
    mkdirSync(w.state, { recursive: true })
    writeFileSync(join(w.state, "people.json"), '{"Müller, Fabian": "Fabi", "Secret Colleague": ')
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("people.json could not be read as JSON")
    expect(r.out).not.toContain("Secret Colleague")
    expect(r.out).not.toContain("Müller")
  })

  test("no call: no --people, the reason is logged, joined is left out of the note", () => {
    const w = world(RECENT)
    w.put("library.json", LIBRARY_FABI)
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: none found (no ended Teams call covers the recording)")
    expect(flowLog(w)).not.toContain("--people")
    expect(w.note()).not.toContain("joined:")
  })

  test("a failing epx is a reason too, and the flow runs as it did before", () => {
    const w = world(RECENT)
    const r = w.run({ MACWHISPER_TEAMS: w.stub("teams-down", "echo 'operation not permitted' >&2; exit 1") })
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: none found (epx teams calls failed: rc 1: operation not permitted)")
    expect(flowLog(w)).not.toContain("--people")
  })

  test("epx is asked for the recording and ten minutes around it; everyone in the call is listed as attendees", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.put("library.json", JSON.stringify({ status: "done", output: { people: ["Johannes", "Fabi"].map((name) => ({ name, clips: 1 })) } }))
    w.put("teams.json", JSON.stringify([callAround(ENDED)]))
    alias(w)
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain('joined: ["Fabi"]\nattendees: ["Johannes", "Fabi", "Koch, Mirjam", "Note Bot"]\n')
    const [, from, to] = /^teams calls --from (\S+) --to (\S+)$/m.exec(readFileSync(join(w.root, "epx.log"), "utf8")) ?? []
    expect(Date.parse(to as string) - Date.parse(from as string)).toBe(20 * MINUTE + 125_000)
  })

  test("the call's subject titles a meeting before MacWhisper's own AI title, and after a user's", () => {
    const subject = "Athena daily"
    const date = ago(60 * MINUTE)
    const w = world([{ n: "1", date, aiTitle: "Guessed", done: 1 }])
    w.put("teams.json", JSON.stringify([{ ...callAround(ENDED, date), subject }]))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain('title: "Athena daily"\n')

    const named = world([{ n: "1", date, aiTitle: "Guessed", done: 1 }])
    const db = new Database(named.db)
    db.run("UPDATE recordedmeeting SET title = 'Mine'")
    db.close()
    named.put("teams.json", JSON.stringify([{ ...callAround(ENDED, date), subject }]))
    expect(named.run().rc).toBe(0)
    expect(named.note()).toContain('title: "Mine"\n')
  })

  test("two people who map to one library name keep their display names", () => {
    expect(attendeesOf(["Koch, Ada", "Meyer, Ada", "Koch, Bea"], ["Ada", "Bea"], {})).toEqual(["Koch, Ada", "Meyer, Ada", "Bea"])
  })

  test("a missing epx is a miss, not a failed run", () => {
    const w = world(RECENT)
    const r = w.run({ MACWHISPER_TEAMS: join(w.root, "no-such-epx") })
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: none found (epx teams calls failed:")
  })

  test("a miss keeps the names the folder already holds", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([OWN, UNKNOWN]))
    w.put("library.json", LIBRARY_FABI)
    mkdirSync(w.folder(MEETING_4), { recursive: true })
    writeFileSync(join(w.folder(MEETING_4), "meta.json"), JSON.stringify({ exportedAt: new Date().toISOString(), session: "1f", voices: "x", joined: ["Fabi"] }))
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: no ended Teams call covers the recording, kept the earlier names (Fabi)")
    expect(flowLog(w)).toContain("--people Fabi --format json")
  })

  test("the call is the one the owner is in that covers half the recording; several, or none, is no answer", () => {
    const meeting = { date: "2026-12-14 12:00:52.172", durationS: 3833 }
    const call = (start: string, end: string, people = ["Krumm, Johannes", "Koch, Mirjam"]): TeamsCall => ({ start, end, people })
    const inside = call("2026-12-14T12:00:46Z", "2026-12-14T13:05:42Z")
    const before = call("2026-12-14T11:00:00Z", "2026-12-14T12:10:00Z")
    const others = call("2026-12-14T12:00:00Z", "2026-12-14T13:00:00Z", ["Koch, Mirjam"])
    const none = { reason: "no ended Teams call covers the recording" }
    expect(callFor(meeting, [before, others, inside], "Johannes")).toEqual({ call: inside })
    expect(callFor(meeting, [before, others], "Johannes")).toEqual(none)
    expect(callFor(meeting, [inside, call("2026-12-14T12:00:00Z", "2026-12-14T12:50:00Z")], "Johannes")).toEqual({ reason: "2 Teams calls cover the recording" })
  })

  test("an alias wins, the given name maps otherwise, the owner is left out and each name is once", () => {
    const library = ["Johannes", "Fabi", "Mirjam"]
    const people = ["Krumm, Johannes", "Koch, Mirjam", "Müller, Fabian", "Fabi Test", "Mirjam Other"]
    expect(mapPeople(people, library, { "müller, fabian": "Fabi" }, "Johannes")).toEqual(["Mirjam", "Fabi"])
    expect(mapPeople(["Who, Doctor"], library, { "who, doctor": "Nobody" }, "Johannes")).toEqual([])
    expect(mapPeople(["jk"], ["Johannes"], { jk: "Johannes" }, "Johannes")).toEqual([])
    expect(mapPeople(["Adi Koch"], ["Ada"], { "adi koch": "Ada" }, "Ada Koch")).toEqual([])
    expect(mapPeople(["Meyer, Johannes"], ["Hannes"], { "meyer, johannes": "Hannes" }, "Johannes")).toEqual(["Hannes"])
    // A two-word owner label is found in either order, in the call and among the names.
    expect(mapPeople(["Koch, Ada", "Koch, Mirjam"], ["Ada", "Mirjam"], {}, "Ada Koch")).toEqual(["Mirjam"])
    const call: TeamsCall = { start: "2026-12-14T12:00:00Z", end: "2026-12-14T13:00:00Z", people: ["Koch, Ada"] }
    expect(callFor({ date: "2026-12-14 12:00:00.000", durationS: 3600 }, [call], "Ada Koch")).toEqual({ call })
  })

  test("a failing command that holds note text on stdout leaves none of it in the output", () => {
    const secret = "NOTE-TEXT-MARKER"
    const failing = `echo '${secret}'; echo 'fatal: bad object' >&2; exit 1`

    const history = world(RECENT)
    history.stub("git", `case " $* " in *" log "*) ${failing} ;; esac\nPATH='${process.env.PATH}' exec git "$@"`)
    const log = history.run({ PATH: `${history.root}:${process.env.PATH}` })
    expect(log.rc).toBe(1)
    expect(log.out).toContain("(rc 1: fatal: bad object)")
    expect(log.out).not.toContain(secret)

    const query = world(RECENT)
    const ssh = query.stub("ssh-half", `if [ -e '${query.root}/listed' ]; then printf '["${secret}"]\\n["${secret}'; exit 1; fi\ntouch '${query.root}/listed'\nsqlite3 -readonly -list -noheader '${query.db}'`)
    const transcript = query.run({ MACWHISPER_SSH: ssh })
    expect(transcript.rc).toBe(1)
    expect(transcript.out).toContain("transcript query failed (rc 1)")
    expect(transcript.out).not.toContain(secret)

    const flow = world(RECENT)
    const agw = flow.stub("agw-broken", `case "$1 $2" in\n"audio voices") cat '${flow.root}/library.json' ;;\n*) ${failing} ;;\nesac`)
    const write = flow.run({ MACWHISPER_AGW: agw })
    expect(write.rc).toBe(1)
    expect(write.out).toContain("speaker flow failed (rc 1: fatal: bad object)")
    expect(write.out).toContain("agw vault write failed, nothing kept (rc 1: fatal: bad object)")
    expect(write.out).not.toContain(secret)
  })

  test("a title is a legal file name", () => {
    expect(safeTitle("a/b|c [d] #e?")).toBe("a b c d e")
    expect(Buffer.byteLength(safeTitle("ü".repeat(200)))).toBeLessThanOrEqual(120)
    expect(safeTitle("...")).toBe("Meeting")
  })
})
