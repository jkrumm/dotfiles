import { Database } from "bun:sqlite"
import { afterAll, describe, expect, test } from "bun:test"
import { appendFileSync, chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { acquireLock } from "./jobrun.ts"
import { callFor, flowWaitS, mapPeople, safeTitle } from "./macwhisper-export.ts"
import type { TeamsCall } from "./teams-participants.ts"

const MINUTE = 60_000
const DAY = 24 * 60 * MINUTE
const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))

/** MacWhisper's timestamp, UTC: `2026-11-30 09:45:12.179`. */
const ago = (ms: number) => new Date(Date.now() - ms).toISOString().replace("T", " ").replace("Z", "")

/** The speaker rows the fixture writes; a spec's `labels` name the speakers of its two transcript lines. */
const SPEAKERS = { Ada: "aa", Attendees: "bb", Johannes: "cc", Microphone: "dd" } as const
type Label = keyof typeof SPEAKERS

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
  /** The speakers of the two transcript lines, in order. */
  labels?: [Label, Label]
  /** No finished MacWhisper session: no session row, no transcript lines. */
  noSession?: boolean
  /** Still recording: no duration. */
  recording?: boolean
  /** No app-audio media row. */
  noApp?: boolean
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
  for (const [name, id] of Object.entries(SPEAKERS)) db.run("INSERT INTO speaker VALUES (unhex(?), ?)", [id, name])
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
        const [first, second]: [Label, Label] = s.labels ?? ["Ada", "Ada"]
        db.run("INSERT INTO transcriptline VALUES (unhex(?), unhex(?), 0, 1, 'Hallo [[x]]'), (unhex(?), unhex(?), 4000, 2, 'zusammen.')", [session, SPEAKERS[first], session, SPEAKERS[second]])
      }
    }
    db.run("INSERT INTO mediafile VALUES (x'01', 'meetingMicAudio', ?, unhex(?))", [`mic-${s.n}.m4a`, s.n.repeat(32)])
    if (!s.noApp) db.run("INSERT INTO mediafile VALUES (x'02', 'meetingAppAudio', ?, unhex(?))", [`app-${s.n}.m4a`, s.n.repeat(32)])
  }
  if (drop) db.run(`ALTER TABLE ${drop[0]} DROP COLUMN ${drop[1]}`)
  db.close()
}

const ADA = { speaker: "Ada", start: 0, end: 3, text: "Hallo [[x]] zusammen." }
const BEA = { speaker: "Bea", start: 3.5, end: 5, text: "Hi." }
const ADA_AGAIN = { speaker: "Ada", start: 6, end: 7, text: "Weiter." }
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
  summary: "Daily sync on the export.",
  decisions: ["Ship the record [[x]] first."],
  actions: [
    { text: "Write the tests", owner: "Ada" },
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
  put("flow.json", flowJson([ADA, BEA, ADA_AGAIN]))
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
    MACWHISPER_VAULT: vault,
    MACWHISPER_STATE: state,
    JOBRUN_STATE_DIR: join(root, "jobs"),
    // The SQL arrives on stdin; the remote command is ignored and sqlite3 reads the fixture.
    MACWHISPER_SSH: stub("ssh", `echo ssh >> '${sshLog}'\nsqlite3 -readonly -list -noheader '${db}'`),
    // `macbook-file get <path> <dir>`: refuses an existing name, as the real one does.
    // The Teams reader on the MacBook: a test writes the calls it prints to teams.json, none by default.
    MACWHISPER_TEAMS: stub("teams", `cat '${root}/teams.json'`),
    MACWHISPER_FILES: stub("macbook-file", `echo "$2" >> '${root}/files.log'\n[ -e "$3/$(basename "$2")" ] && exit 1\necho audio > "$3/$(basename "$2")"`),
    // The vault port commits the named paths in one commit; the flow and the library answer from files; `fail` and `pending` make the flow fail or run on.
    MACWHISPER_AGW: stub(
      "agw",
      `case "$1 $2" in
"vault write")
  shift 2; paths=(); while [[ $1 != --from-disk ]]; do paths+=("$1"); shift; done
  git -C '${vault}' add -- "${"$"}{paths[@]}" && git -C '${vault}' commit -qm "$3" ;;
"audio meeting")
  echo "$@" >> '${root}/flow.log'
  [ -e '${root}/pending' ] && exit 10
  [ -e '${root}/fail' ] && { echo boom >&2; exit 1; }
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
      'title: "Meeting – Daily: A/B"\ndate: 2026-11-30\nstart: 2026-11-30T09:45:12Z\ndurationMin: 2\nunnamed: []\ntime: "10:45"\nduration_min: 2\napp: "Teams"\npeople: ["Bea"]\nunknown_speakers: 0\ntags: [meeting]\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n',
    )
    expect(note).toContain(`speakers: named\nsession: ${"1F".repeat(16)}\n---`)
    expect(note.indexOf("**Ada** [00:00] Hallo [ [x]] zusammen.")).toBeGreaterThan(0)
    expect(note.indexOf("**Ada** [00:00]")).toBeLessThan(note.indexOf("**Bea** [00:03] Hi."))
    expect(note.indexOf("**Bea** [00:03]")).toBeLessThan(note.indexOf("**Ada** [00:06] Weiter."))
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
    w.put("flow.json", flowJson([ADA, BEA, ADA_AGAIN], RECORD))
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain("\ntags: [meeting]\nrecord: model\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n")
    expect(note).toContain(
      "## Summary\n\nDaily sync on the export.\n\n## Decisions\n\n- Ship the record [ [x]] first.\n\n## Actions\n\n- [ ] Write the tests (Ada)\n- [ ] Review the diff\n\n## Transcript",
    )
  })

  test("no model record: MacWhisper's summary stays and the note carries no record key", () => {
    const w = world(SUMMARIZED)
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain("## Summary\n\nMacWhisper's own summary.\n\n## Transcript")
    expect(note).not.toContain("record:")
    expect(note).not.toContain("## Decisions")
  })

  test("an empty action is dropped from the Actions list", () => {
    const w = world()
    w.put("flow.json", flowJson([ADA, BEA, ADA_AGAIN], { summary: "Sync.", decisions: [], actions: [{ text: "  ", owner: "Ada" }, { text: "Write the tests", owner: null }] }))
    expect(w.run().rc).toBe(0)
    expect(w.note(0)).toContain("## Actions\n\n- [ ] Write the tests\n\n## Transcript")
  })

  test("an all-empty record keeps MacWhisper's summary and has no key", () => {
    const w = world(SUMMARIZED)
    w.put("flow.json", flowJson([ADA, BEA, ADA_AGAIN], { summary: " ", decisions: [], actions: [{ text: " ", owner: null }] }))
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain("## Summary\n\nMacWhisper's own summary.\n\n## Transcript")
    expect(note).not.toContain("record:")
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

  test("unnamed labels render as Speaker N with the naming hint; the audio is kept private, the mic file is gone", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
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
    expect(readFileSync(join(w.root, "flow.log"), "utf8")).toContain(`--owner Ada --format json`)
  })

  test("meeting.json holds the flow's output, not agw's envelope", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const kept = JSON.parse(readFileSync(join(w.folder(MEETING_4), "meeting.json"), "utf8")) as Record<string, unknown>
    expect(kept).toHaveProperty("turns")
    expect(kept).not.toHaveProperty("runId")
    expect(kept).not.toHaveProperty("output")
  })

  test("name passes the bare output, unwrapping a meeting.json an older export saved as agw's envelope", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const envelope = JSON.parse(flowJson([ADA, UNKNOWN])) as object
    writeFileSync(join(w.folder(MEETING_4), "meeting.json"), JSON.stringify(envelope))
    w.put("flow.json", flowJson([ADA, BEA]))
    const r = w.run({}, ["name", MEETING_4, "Speaker 2", "Bea"])
    expect(r.rc).toBe(0)
    const passed = JSON.parse(readFileSync(join(w.root, "named.json"), "utf8")) as Record<string, unknown>
    expect(passed).toHaveProperty("turns")
    expect(passed).not.toHaveProperty("runId")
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
    expect(note).toContain("**Ada** [00:00] Hallo [ [x]] zusammen.")
    expect(note).not.toContain("Unknown voices")
    expect(existsSync(join(w.folder(MEETING_4), "mic-4.m4a"))).toBe(false)
  })

  test("a file the MacBook refuses is a pending note; any other fetch failure waits", () => {
    const w = world(RECENT)
    // The real helper names a missing file `reason: notfound` with exit 1.
    const gone = w.run({ MACWHISPER_FILES: w.stub("files-gone", "echo 'reason: notfound' >&2; exit 1") })
    expect(gone.rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\n")
    // The refusal is final: meta marks the flow as tried, so a later run does not fetch again.
    expect(existsSync(join(w.folder(MEETING_4), "meta.json"))).toBe(true)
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
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const flows = () => readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n")
    const before = flows().length
    const release = acquireLock(join(w.root, "jobs"), "macwhisper-export")
    w.put("flow.json", flowJson([ADA, BEA]))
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

  test("a partial note is replaced once the voice library changed, and only while untouched", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    expect(w.run().out).toContain("nothing new")
    expect(w.commits()).toBe(2)
    w.put("library.json", LIBRARY_2)
    w.put("flow.json", flowJson([ADA, BEA]))
    const r = w.run()
    expect(r.out).toContain("replaced 1 notes")
    expect(w.commits()).toBe(3)
    expect(w.note()).toContain("speakers: named\n")
    expect(w.note()).toContain("**Bea** [00:03] Hi.")
    expect(existsSync(w.folder(MEETING_4))).toBe(true)
    expect(w.git("log", "--format=%s").stdout.toString().trim().split("\n")).toEqual(["records: meetings export", "records: meetings export", "init"])
  })

  test("a library change reruns a partial note of a meeting at most 14 days old, not an older one", () => {
    const w = world([
      { n: "4", date: ago(20 * DAY) },
      { n: "5", date: ago(5 * DAY) },
    ])
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const flows = () => readFileSync(join(w.root, "flow.log"), "utf8").trim().split("\n")
    const before = flows().length
    w.put("library.json", LIBRARY_2)
    w.put("flow.json", flowJson([ADA, BEA]))
    expect(w.run().out).toContain("replaced 1 notes")
    const rerun = flows().slice(before)
    expect(rerun.length).toBe(1)
    expect(rerun[0]).toContain(MEETING_5)
    expect(rerun[0]).not.toContain(MEETING_4)
    expect(w.commits()).toBe(3)
  })

  test("a note the owner edited is not replaced", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const path = join(w.vault, "Records/Meetings/2026", readdirSync(join(w.vault, "Records/Meetings/2026"))[0] as string)
    appendFileSync(path, "my own line\n")
    w.git("commit", "-qam", "my edit")
    w.put("library.json", LIBRARY_2)
    w.put("flow.json", flowJson([ADA, BEA]))
    const r = w.run()
    expect(r.out).toContain("edited by hand")
    expect(w.commits()).toBe(3)
    expect(w.note()).toContain("speakers: partial\n")
    expect(w.note()).toContain("my own line")
  })

  test("a legacy note with no session key is replaced once, when untouched", () => {
    const w = world(RECENT)
    w.run()
    const dir = join(w.vault, "Records/Meetings/2026")
    const path = join(dir, readdirSync(dir)[0] as string)
    writeFileSync(path, readFileSync(path, "utf8").replace(/^session: .*\n/m, ""))
    w.git("commit", "-qam", "records: meetings export")
    expect(w.note()).not.toContain("session:")
    expect(w.run().out).toContain("replaced 1 notes")
    expect(w.note()).toContain(`session: ${"4F".repeat(16)}`)
    expect(w.commits()).toBe(4)
    expect(w.run().out).toContain("nothing new")
  })

  test("a legacy note with a hand commit is kept", () => {
    const w = world(RECENT)
    w.run()
    const dir = join(w.vault, "Records/Meetings/2026")
    const path = join(dir, readdirSync(dir)[0] as string)
    writeFileSync(path, readFileSync(path, "utf8").replace(/^session: .*\n/m, "") + "my own line\n")
    w.git("commit", "-qam", "my edit")
    expect(w.run().out).toContain("edited by hand")
    expect(w.commits()).toBe(3)
    expect(w.note()).not.toContain("session:")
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

  test("a newer MacWhisper session replaces a note whose speaker flow failed", () => {
    const w = world(RECENT)
    w.put("fail", "")
    w.run()
    expect(w.note()).toContain("speakers: pending\n")
    const db = new Database(w.db)
    db.run("UPDATE session SET id = unhex(?)", ["AB".repeat(16)])
    db.run("UPDATE transcriptline SET sessionId = unhex(?)", ["AB".repeat(16)])
    db.close()
    expect(w.run().out).toContain("replaced 1 notes")
    expect(w.note()).toContain(`session: ${"AB".repeat(16)}`)
    expect(w.note()).toContain("speakers: pending\n")
    expect(w.commits()).toBe(3)
  })

  test("a meeting with no MacWhisper session is exported by the speaker flow: session none, its flow key says none", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\nsession: none\n---")
    expect(w.note()).toContain("# Teams meeting")
    expect(w.note()).toContain("**Ada** [00:00] Hallo [ [x]] zusammen.")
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

  test("a session with only its mic track is still exported, its note pending, as before", () => {
    const w = world([{ n: "4", date: ago(60 * MINUTE), noApp: true }])
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\nsession: " + "4F".repeat(16) + "\n---")
    expect(w.commits()).toBe(2)
  })

  test("a pending note whose second track appears later runs the speaker flow and is rewritten with speakers", () => {
    const w = world([{ n: "4", date: ago(60 * MINUTE), noApp: true }])
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: pending\n")
    expect(existsSync(join(w.root, "flow.log"))).toBe(false)
    expect(w.run().out).toContain("nothing new")
    const db = new Database(w.db)
    db.run("INSERT INTO mediafile VALUES (x'02', 'meetingAppAudio', ?, unhex(?))", ["app-4.m4a", "4".repeat(32)])
    db.close()
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\nsession: " + "4F".repeat(16) + "\n---")
    expect(existsSync(join(w.root, "flow.log"))).toBe(true)
    expect(w.commits()).toBe(3)
    expect(w.run().out).toContain("nothing new")
  })

  test("a sessionless note leaves out the flow's owner: MEETING_OWNER_NAME, or agw's Me", () => {
    const w = world([{ n: "7", date: ago(60 * MINUTE), noSession: true }])
    expect(w.run({ MEETING_OWNER_NAME: "Ada" }).rc).toBe(0)
    expect(w.note()).toContain('people: ["Bea"]\nunknown_speakers: 0\n')
  })

  test("a deleted note is not written again even with a newer session", () => {
    const w = world(RECENT)
    w.run()
    w.git("rm", "-qr", "Records/Meetings/2026")
    w.git("commit", "-qm", "delete")
    const db = new Database(w.db)
    db.run("UPDATE session SET id = unhex(?)", ["AB".repeat(16)])
    db.close()
    expect(w.run().out).toContain("nothing new")
    expect(existsSync(join(w.vault, "Records/Meetings/2026"))).toBe(false)
  })

  test("name enrolls the voice and redoes the note from the kept app track", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.run()
    const filesBefore = readFileSync(join(w.root, "files.log"), "utf8").trim().split("\n").length
    w.put("flow.json", flowJson([ADA, BEA]))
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
    expect(r.out).toContain("audio no longer kept; name the voice from a newer meeting")
    const help = w.run({}, ["name", "--help"])
    expect(help.rc).toBe(0)
    expect(help.out.trim()).toBe("usage: bun scripts/macwhisper-export.ts name <meeting-id> <label> <name>")
  })

  test("audio is purged after 14 days, and a folder whose note was deleted after a day", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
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
    w.put("flow.json", flowJson([ADA, BEA]))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("speakers: named\n")
    w.put("flow.json", flowJson([ADA, ADA_AGAIN]))
    const absent = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(absent.rc).toBe(0)
    expect(lastFlow(w)).toContain("--exclude Bea")
    expect(w.git("log", "-1", "--format=%s").stdout.toString().trim()).toBe("records: meeting corrected")
    expect(w.commits()).toBe(3)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    const present = w.run({}, ["fix", MEETING_4, "--present", "Ada"])
    expect(present.rc).toBe(0)
    expect(lastFlow(w)).toContain("--people Ada --exclude Bea")
    expect(w.commits()).toBe(4)
  })

  test("fix refuses a note the owner edited by hand, and a malformed argument", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, BEA]))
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

  test("fix answers 'audio no longer kept' for a folder past its 14 days", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, BEA]))
    w.run()
    writeFileSync(join(w.folder(MEETING_4), "meta.json"), JSON.stringify({ exportedAt: new Date(Date.now() - 15 * 86_400_000).toISOString(), session: "4F".repeat(16), voices: "x", joined: [] }))
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(r.rc).toBe(1)
    expect(r.out).toContain("audio no longer kept")
    expect(w.commits()).toBe(2)
  })

  test("the unknown-voices hint and fix's --help name the correction", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("macwhisper-export.ts fix " + MEETING_4 + " --absent <names> --present <names>")
    const help = w.run({}, ["fix", "--help"])
    expect(help.rc).toBe(0)
    expect(help.out).toContain("usage: bun scripts/macwhisper-export.ts fix <meeting-id>")
  })

  test("a fix that changes no byte of the note leaves it and its history alone", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, BEA]))
    w.run()
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Nobody"])
    expect(r.rc).toBe(0)
    expect(r.out).toContain("unchanged: 1 note(s)")
    expect(w.commits()).toBe(2)
  })

  test("fix --label enrolls the label first, then redoes the note with the name given", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    w.put("flow.json", flowJson([ADA, BEA]))
    const r = w.run({}, ["fix", MEETING_4, "--label", "Speaker 2=Bea"])
    expect(r.rc).toBe(0)
    expect(readFileSync(join(w.root, "name.log"), "utf8")).toContain(`${join(w.folder(MEETING_4), "meeting.json")} Speaker 2 Bea --commit`)
    expect(w.note()).toContain("speakers: named\n")
  })

  test("fix refuses a meeting MacWhisper no longer lists, and writes nothing", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, BEA]))
    w.run()
    const db = new Database(w.db)
    db.run("DELETE FROM recordedmeeting")
    db.close()
    const r = w.run({}, ["fix", MEETING_4, "--absent", "Bea"])
    expect(r.rc).toBe(1)
    expect(r.out).toContain("no longer lists this meeting")
    expect(JSON.parse(readFileSync(join(w.folder(MEETING_4), "meta.json"), "utf8")).exclude).toBeUndefined()
  })

  test("a note carries its time, duration, app, people and tags; the owner is left out of people and the index", () => {
    const w = world(OLD)
    w.put("flow.json", flowJson([ADA, BEA, ADA_AGAIN, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    const note = w.note(0)
    expect(note).toContain(
      'date: 2026-11-30\nstart: 2026-11-30T09:45:12Z\ndurationMin: 2\nunnamed: ["Speaker 2"]\ntime: "10:45"\nduration_min: 2\napp: "Teams"\npeople: ["Bea"]\nunknown_speakers: 1\ntags: [meeting]\nsource: macwhisper:11111111-1111-1111-1111-111111111111\n',
    )
    expect(note).toContain("speakers: partial\n")
    const index = readFileSync(join(w.vault, "Records/Meetings/Meetings.md"), "utf8")
    expect(index).toContain("— 2026-11-30 — Bea\n")
    expect(index).toContain("2026-12-04 1100 Teams meeting|Teams meeting]] — 2026-12-04 — Ada, Bea")
  })

  test("a meeting with no named speaker has an empty people list and a zero count", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, BEA]))
    writeFileSync(join(w.root, "fail"), "")
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain("people: []\nunknown_speakers: 0\ntags: [meeting]\n")
  })

  test("the owner is the name the labels carry, never a default label; a tie or none passes no --owner", () => {
    const flowOf = (labels: [Label, Label]) => {
      const w = world([{ n: "5", date: ago(60 * MINUTE), labels }])
      w.put("flow.json", flowJson([ADA, BEA, ADA_AGAIN]))
      expect(w.run().rc).toBe(0)
      return readFileSync(join(w.root, "flow.log"), "utf8")
    }
    expect(flowOf(["Attendees", "Johannes"])).toContain("--owner Johannes --format json")
    expect(flowOf(["Attendees", "Microphone"])).not.toContain("--owner")
    expect(flowOf(["Ada", "Johannes"])).not.toContain("--owner")
  })

  test("the people backfill never lists the owner, even on a 1:1 tie with a default label", () => {
    const w = world([])
    const dir = join(w.vault, "Records/Meetings/2026")
    mkdirSync(dir, { recursive: true })
    const tie = join(dir, "2026-12-03 0900 Tie.md")
    writeFileSync(tie, ["---", 'title: "Tie"', "date: 2026-12-03", "source: macwhisper:88888888-8888-8888-8888-888888888888", "speakers: named", "---", "", "# Tie", "", "**Attendees** [00:00] Hi.", "", "**Johannes** [00:03] Ja.", "", "**Attendees** [00:05] Gut.", "", "**Johannes** [00:08] Klar.", ""].join("\n"))
    w.git("add", "-A")
    w.git("commit", "-qm", "records: meetings export")
    expect(w.run().rc).toBe(0)
    expect(readFileSync(tie, "utf8")).toContain("people: []\nunknown_speakers: 0\ntags: [meeting]\n---")
  })

  test("a note that lists its meeting's owner loses him once, in one commit; the remote party who talks more stays; a hand-edited one is kept", () => {
    const w = world([
      { n: "6", date: ago(60 * MINUTE), labels: ["Attendees", "Johannes"] },
      { n: "7", date: ago(50 * MINUTE), labels: ["Attendees", "Johannes"] },
    ])
    const dir = join(w.vault, "Records/Meetings/2026")
    mkdirSync(dir, { recursive: true })
    // Bea speaks more turns than the owner: a repair that trusts the body would strip her.
    const note = (title: string, id: string, session: string) =>
      ["---", `title: "${title}"`, "date: 2026-12-05", "start: 2026-12-05T09:00:00Z", `source: macwhisper:${id}`, `session: ${session}`, "speakers: named", 'people: ["Johannes", "Attendees", "Bea"]', "unknown_speakers: 0", "tags: [meeting]", "---", "", `# ${title}`, "", "**Bea** [00:00] Hi.", "", "**Johannes** [00:03] Ja.", "", "**Bea** [00:05] Gut.", "", "**Bea** [00:08] Klar.", ""].join("\n")
    const repaired = join(dir, "2026-12-05 1000 Repaired.md")
    const hand = join(dir, "2026-12-05 1100 Hand.md")
    writeFileSync(repaired, note("Repaired", "66666666-6666-6666-6666-666666666666", "6F".repeat(16)))
    writeFileSync(hand, note("Hand", "77777777-7777-7777-7777-777777777777", "7F".repeat(16)))
    w.git("add", "-A")
    w.git("commit", "-qm", "records: meetings export")
    writeFileSync(hand, note("Hand", "77777777-7777-7777-7777-777777777777", "7F".repeat(16)) + "\nEdited.\n")
    w.git("commit", "-qam", "edit by hand")
    const before = w.commits()
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(before + 1)
    expect(readFileSync(repaired, "utf8")).toContain('people: ["Bea"]\nunknown_speakers: 0')
    expect(readFileSync(hand, "utf8")).toContain('people: ["Johannes", "Attendees", "Bea"]')
    expect(existsSync(join(w.state, "owner-checked", "66666666-6666-6666-6666-666666666666"))).toBe(true)
    const calls = w.sshCalls()
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(before + 1)
    expect(w.sshCalls() - calls).toBe(1)
  })

  test("a note from before the people keys takes its owner from the MacWhisper labels, not the body's top speaker", () => {
    const w = world([{ n: "8", date: ago(60 * MINUTE), labels: ["Attendees", "Johannes"] }])
    const dir = join(w.vault, "Records/Meetings/2026")
    mkdirSync(dir, { recursive: true })
    const legacy = join(dir, "2026-12-05 1200 Legacy.md")
    writeFileSync(legacy, ["---", 'title: "Legacy"', "date: 2026-12-05", "start: 2026-12-05T10:00:00Z", "source: macwhisper:88888888-8888-8888-8888-888888888888", "speakers: named", `session: ${"8F".repeat(16)}`, "---", "", "# Legacy", "", "**Bea** [00:00] Hi.", "", "**Johannes** [00:03] Ja.", "", "**Bea** [00:05] Gut.", "", "**Bea** [00:08] Klar.", ""].join("\n"))
    w.git("add", "-A")
    w.git("commit", "-qm", "records: meetings export")
    expect(w.run().rc).toBe(0)
    expect(readFileSync(legacy, "utf8")).toContain('people: ["Bea"]\nunknown_speakers: 0\ntags: [meeting]')
  })

  test("a note from before the people keys gets them once, from its body; a hand-edited one is kept", () => {
    const w = world([])
    const dir = join(w.vault, "Records/Meetings/2026")
    mkdirSync(dir, { recursive: true })
    const legacy = (title: string, id: string) =>
      `---\ntitle: "${title}"\ndate: 2026-12-01\nsource: macwhisper:${id}\nspeakers: partial\nsession: ${"AB".repeat(16)}\n---\n\n# ${title}\n\n` +
      "**Ada** [00:00] Hallo.\n\n**Speaker 2** [00:03] Hi.\n\n**Ada** [00:06] Weiter.\n\n**Bea** [00:09] Hi.\n\n**Others** [00:12] Mm.\n"
    const auto = join(dir, "2026-12-01 1000 Legacy.md")
    const hand = join(dir, "2026-12-01 1100 Hand.md")
    const bare = join(dir, "2026-12-01 1200 Bare.md")
    writeFileSync(bare, ["---", 'title: "Bare"', "date: 2026-12-01", "source: macwhisper:77777777-7777-7777-7777-777777777777", "speakers: named", "---", "", "# Bare", "", "**Bea** [00:00] Hi.", "", "**Ada** [00:03] Ja.", "", "**Ada** [00:05] Gut.", ""].join("\n"))
    writeFileSync(auto, legacy("Legacy", "55555555-5555-5555-5555-555555555555"))
    writeFileSync(hand, legacy("Hand", "66666666-6666-6666-6666-666666666666"))
    w.git("add", "-A")
    w.git("commit", "-qm", "records: meetings export")
    writeFileSync(hand, legacy("Hand", "66666666-6666-6666-6666-666666666666") + "\nEdited.\n")
    w.git("commit", "-qam", "edit by hand")
    const before = w.commits()
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(before + 1)
    expect(readFileSync(auto, "utf8")).toContain(`session: ${"AB".repeat(16)}\npeople: ["Bea"]\nunknown_speakers: 1\ntags: [meeting]\n---\n\n# Legacy`)
    expect(readFileSync(bare, "utf8")).toContain('people: ["Bea"]\nunknown_speakers: 0\ntags: [meeting]\n---')
    expect(readFileSync(hand, "utf8")).not.toContain("people:")
    expect(readFileSync(join(w.vault, "Records/Meetings/Meetings.md"), "utf8")).toContain("— 2026-12-01 — Bea\n")
    expect(w.run().rc).toBe(0)
    expect(w.commits()).toBe(before + 1)
  })

  test("a note holds start, durationMin and unnamed", () => {
    const w = world([{ n: "4", date: "2026-11-30 09:45:12.179" }])
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    expect(w.run().rc).toBe(0)
    expect(w.note()).toContain('date: 2026-11-30\nstart: 2026-11-30T09:45:12Z\ndurationMin: 2\nunnamed: ["Speaker 2"]\n')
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

  test("the reached file is an ISO time after a normal run", () => {
    const w = world(RECENT)
    expect(w.run().rc).toBe(0)
    const reached = readFileSync(join(w.state, "reached"), "utf8")
    expect(reached).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\n$/)
  })

  test("an unreachable MacBook leaves the reached file as it was", () => {
    const w = world(RECENT)
    mkdirSync(w.state, { recursive: true })
    writeFileSync(join(w.state, "reached"), "before\n")
    expect(w.run({ MACWHISPER_SSH: w.stub("ssh-away", "exit 255") }).out).toContain("skipped")
    expect(readFileSync(join(w.state, "reached"), "utf8")).toBe("before\n")
  })

  /** One exported meeting whose note then lost its timing keys, committed as the export's own. */
  function stripped(specs: Spec[] = RECENT) {
    const w = world(specs)
    w.run()
    const dir = join(w.vault, "Records/Meetings/2026")
    const path = join(dir, readdirSync(dir)[0] as string)
    const full = readFileSync(path, "utf8")
    const bare = full.replace(/^(start|durationMin|unnamed): .*\n/gm, "")
    writeFileSync(path, bare)
    w.git("commit", "-qam", "records: meetings export")
    return { ...w, path, full, bare }
  }
  const body = (text: string) => text.slice(text.indexOf("\n---\n", 4))

  test("a note without start gets the three keys and keeps its body byte for byte", () => {
    const w = stripped()
    const before = w.commits()
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("timing keys: 1 added, 0 left (meeting gone from the MacBook), 0 left (edited by hand)")
    const patched = readFileSync(w.path, "utf8")
    expect(patched).toBe(w.full)
    expect(patched.replace(/^(date: .*\n)(?:.*\n){3}/m, "$1")).toBe(w.bare)
    expect(body(patched)).toBe(body(w.bare))
    expect(w.commits()).toBe(before + 1)
    expect(w.git("log", "-1", "--format=%s").stdout.toString().trim()).toBe("records: meetings export")
  })

  test("a note with start is not rewritten", () => {
    const w = world(RECENT)
    w.run()
    const note = w.note()
    const before = w.commits()
    const calls = w.sshCalls()
    expect(w.run().out).not.toContain("timing keys:")
    expect(w.note()).toBe(note)
    expect(w.commits()).toBe(before)
    expect(w.sshCalls() - calls).toBe(1)
  })

  test("a note with a hand commit keeps its frontmatter and is counted", () => {
    const w = stripped()
    appendFileSync(w.path, "my own line\n")
    w.git("commit", "-qam", "my edit")
    const before = w.commits()
    const r = w.run()
    expect(r.out).toContain(`kept ${w.path.slice(w.vault.length + 1)}: edited by hand`)
    expect(r.out).toContain("timing keys: 0 added, 0 left (meeting gone from the MacBook), 1 left (edited by hand)")
    expect(readFileSync(w.path, "utf8")).toBe(`${w.bare}my own line\n`)
    expect(w.commits()).toBe(before)
  })

  test("a note whose meeting the MacBook no longer lists is left and counted", () => {
    const w = stripped()
    const db = new Database(w.db)
    db.run("DELETE FROM recordedmeeting")
    db.close()
    const before = w.commits()
    expect(w.run().out).toContain("timing keys: 0 added, 1 left (meeting gone from the MacBook), 0 left (edited by hand)")
    expect(readFileSync(w.path, "utf8")).toBe(w.bare)
    expect(w.commits()).toBe(before)
  })

  test("the keys of old notes ride the run's one commit", () => {
    const w = stripped()
    const db = new Database(w.db)
    db.run("INSERT INTO recordedmeeting SELECT unhex(?), date, title, matchedCalendarTitle, appName, duration, dateDeleted FROM recordedmeeting", ["5".repeat(32)])
    db.run(
      "INSERT INTO session SELECT unhex(?), unhex(?), dateCreated, dateUpdated, dateRetranscribed, userChosenTitle, aiTitle, aiSummary, fullText, dateDeleted, isTransient, isBeingRetranscribed, isIncomingLiveStream, transcriptionDidSucceed FROM session",
      ["5F".repeat(16), "5".repeat(32)],
    )
    db.run("INSERT INTO mediafile SELECT id, type, filename, unhex(?) FROM mediafile", ["5".repeat(32)])
    db.close()
    const before = w.commits()
    const r = w.run()
    expect(r.out).toContain("exported 1 of 1 due meetings")
    expect(r.out).toContain("timing keys: 1 added")
    expect(w.commits()).toBe(before + 1)
    const changed = w.git("show", "--name-only", "--format=", "HEAD").stdout.toString().trim().split("\n")
    expect(changed.filter((f) => f.startsWith("Records/Meetings/2026/")).length).toBe(2)
    expect(readFileSync(w.path, "utf8")).toBe(w.full)
  })

  test("a refused commit puts a patched note back and the next run adds the keys", () => {
    const w = stripped()
    const capped = w.run({ MACWHISPER_AGW: w.stub("agw-capped", "echo VAULT_CAP_REACHED >&2; exit 1") })
    expect(capped.rc).toBe(0)
    expect(capped.out).not.toContain("timing keys:")
    expect(readFileSync(w.path, "utf8")).toBe(w.bare)
    expect(w.run().out).toContain("timing keys: 1 added")
  })

  const LIBRARY_FABI = JSON.stringify({ status: "done", output: { people: ["Cleo", "Fabi", "Mirjam"].map((name) => ({ name, clips: 1, matches: 0, lastMatch: null })) } })
  const ENDED = ["Example, Ada", "Müller, Fabian", "Koch, Mirjam", "Note Bot"]
  /** A Teams call around the fixture meeting, which is an hour old and two minutes long. */
  const callAround = (people: string[]): TeamsCall => ({ start: new Date(Date.now() - 61 * MINUTE).toISOString(), end: new Date(Date.now() - 57 * MINUTE).toISOString(), people })
  const flowLog = (w: ReturnType<typeof world>) => readFileSync(join(w.root, "flow.log"), "utf8")
  const alias = (w: ReturnType<typeof world>) => {
    mkdirSync(w.state, { recursive: true })
    writeFileSync(join(w.state, "people.json"), JSON.stringify({ "Müller, Fabian": "Fabi" }))
  }

  test("the people who joined the Teams call go to the flow as --people; a name the library does not know is left out", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.put("library.json", LIBRARY_FABI)
    w.put("teams.json", JSON.stringify([callAround(ENDED)]))
    alias(w)
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: 2 of 4 in the Teams call are in the voice library (Fabi, Mirjam)")
    expect(flowLog(w)).toContain("--people Fabi,Mirjam --format json")
    expect(JSON.parse(readFileSync(join(w.folder(MEETING_4), "meta.json"), "utf8")).joined).toEqual(["Fabi", "Mirjam"])
    expect(w.note()).toContain('tags: [meeting]\njoined: ["Fabi", "Mirjam"]\nsource:')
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

  test("an unreadable Teams cache is a reason too, and the flow runs as it did before", () => {
    const w = world(RECENT)
    const r = w.run({ MACWHISPER_TEAMS: w.stub("teams-down", "echo 'operation not permitted' >&2; exit 1") })
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: none found (Teams cache unreadable (rc 1): operation not permitted)")
    expect(flowLog(w)).not.toContain("--people")
  })

  test("a miss keeps the names the folder already holds", () => {
    const w = world(RECENT)
    w.put("flow.json", flowJson([ADA, UNKNOWN]))
    w.put("library.json", LIBRARY_FABI)
    mkdirSync(w.folder(MEETING_4), { recursive: true })
    writeFileSync(join(w.folder(MEETING_4), "meta.json"), JSON.stringify({ exportedAt: new Date().toISOString(), session: "1f", voices: "x", joined: ["Fabi"] }))
    const r = w.run()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("joined: no ended Teams call covers the recording, kept the earlier names (Fabi)")
    expect(flowLog(w)).toContain("--people Fabi --format json")
  })

  test("the call is the one the owner is in that covers half the recording; several, or none, is no answer", () => {
    const meeting = { date: "2026-12-14 12:00:52.172", durationS: 3833, owner: "Johannes" }
    const call = (start: string, end: string, people = ["Krumm, Johannes", "Koch, Mirjam"]): TeamsCall => ({ start, end, people })
    const inside = call("2026-12-14T12:00:46Z", "2026-12-14T13:05:42Z")
    const before = call("2026-12-14T11:00:00Z", "2026-12-14T12:10:00Z")
    const others = call("2026-12-14T12:00:00Z", "2026-12-14T13:00:00Z", ["Koch, Mirjam"])
    const none = { reason: "no ended Teams call covers the recording" }
    expect(callFor(meeting, [before, others, inside])).toEqual({ call: inside })
    expect(callFor(meeting, [before, others])).toEqual(none)
    expect(callFor({ ...meeting, owner: null }, [others])).toEqual({ call: others })
    expect(callFor(meeting, [inside, call("2026-12-14T12:00:00Z", "2026-12-14T12:50:00Z")])).toEqual({ reason: "2 Teams calls cover the recording" })
  })

  test("an alias wins, the given name maps otherwise, the owner is left out and each name is once", () => {
    const library = ["Johannes", "Fabi", "Mirjam"]
    const people = ["Krumm, Johannes", "Koch, Mirjam", "Müller, Fabian", "Fabi Test", "Mirjam Other"]
    expect(mapPeople(people, library, { "müller, fabian": "Fabi" }, "Johannes")).toEqual(["Mirjam", "Fabi"])
    expect(mapPeople(["Who, Doctor"], library, { "who, doctor": "Nobody" }, null)).toEqual([])
    expect(mapPeople(["jk"], ["Johannes"], { jk: "Johannes" }, "Johannes")).toEqual([])
    expect(mapPeople(["Adi Koch"], ["Ada"], { "adi koch": "Ada" }, "Ada Koch")).toEqual([])
    expect(mapPeople(["Meyer, Johannes"], ["Hannes"], { "meyer, johannes": "Hannes" }, "Johannes")).toEqual(["Hannes"])
    // A two-word owner label is found in either order, in the call and among the names.
    expect(mapPeople(["Koch, Ada", "Koch, Mirjam"], ["Ada", "Mirjam"], {}, "Ada Koch")).toEqual(["Mirjam"])
    const call: TeamsCall = { start: "2026-12-14T12:00:00Z", end: "2026-12-14T13:00:00Z", people: ["Koch, Ada"] }
    expect(callFor({ date: "2026-12-14 12:00:00.000", durationS: 3600, owner: "Ada Koch" }, [call])).toEqual({ call })
  })

  test("a title is a legal file name", () => {
    expect(safeTitle("a/b|c [d] #e?")).toBe("a b c d e")
    expect(Buffer.byteLength(safeTitle("ü".repeat(200)))).toBeLessThanOrEqual(120)
    expect(safeTitle("...")).toBe("Meeting")
  })
})
