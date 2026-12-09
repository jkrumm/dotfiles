#!/usr/bin/env bun
// macwhisper-export — MacWhisper's recorded meetings on the MacBook into the vault's Records/Meetings (every 10 minutes, under jobrun).
//
// Read-only queries on the MacBook's live database over `ssh iumac`; nothing is copied. A run with nothing due is one ssh
// call. A due meeting (no edit to its session in the last 10 minutes, so a title edit or a late update lands in its note)
// gets a second call for its transcript. One note per due meeting, the folder note rebuilt, ONE commit through
// `agw vault write` (the vault port allows 3 records commits a day). A MacBook that does not answer is "skipped", exit 0.
//
// A record is write-once: a meeting counts as exported when its `source:` line is anywhere in git history, so a note the
// owner deleted does not come back, and one a killed run left uncommitted is written again and committed.
//
// A bell rings it early: mini-apps' POST /_hooks/macwhisper (MacWhisper's custom webhook, body discarded unread) writes the time
// to <state>/bell and kickstarts this job. A meeting last edited before the bell is finished, so it is due after 60 s instead of
// 10 minutes. Every run logs `trigger=bell` (the bell came after the previous run started) or `trigger=poll`; the 10-minute
// poll stays as the backstop for a bell that never came (MacBook offline, mini restarting).
//
// Test seams: MACWHISPER_STATE (the state directory), MACWHISPER_BELL_SETTLE_MS (the 60 s), MACWHISPER_SSH (it gets the SQL on stdin) and MACWHISPER_AGW replace the programs, MACWHISPER_VAULT the vault.
import { existsSync, mkdirSync, readdirSync, readFileSync, rmdirSync, rmSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

const HOST = "iumac"
const DIR = "Records/Meetings"
const FOLDER_NOTE = `${DIR}/Meetings.md`
const COMMIT_MESSAGE = "records: meetings export"
/** `agw vault write` takes 50 paths: 49 notes and the folder note. A longer backlog goes to the next run. */
const MAX_NOTES = 49
/** A meeting is due once no edit to its session is younger than this. */
const SETTLE_MS = 10 * 60_000
/** A meeting last edited before the latest bell is due after this. */
const BELL_SETTLE_MS = Math.max(1, Number(process.env.MACWHISPER_BELL_SETTLE_MS) || 60_000)
/** A finished meeting still not exported this long after its last edit fails the run. */
const STALE_MS = 24 * 3_600_000
const SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"]
const DB = '$HOME/Library/Application Support/MacWhisper/Database/main.sqlite'
const SESSION_ID = /^[0-9A-F]{32}$/
/** The columns the queries read. One missing is a schema change: the run names it and stops. */
const COLUMNS: Record<string, string[]> = {
  recordedmeeting: ["id", "date", "title", "matchedCalendarTitle", "appName", "duration", "dateDeleted"],
  session: [
    "id", "recordedMeetingID", "dateCreated", "dateUpdated", "dateRetranscribed", "userChosenTitle", "aiTitle", "aiSummary",
    "fullText", "dateDeleted", "isTransient", "isBeingRetranscribed", "isIncomingLiveStream", "transcriptionDidSucceed",
  ],
  transcriptline: ["sessionId", "speakerID", "start", "orderIndex", "text"],
  speaker: ["id", "name"],
}

export interface Line {
  speaker: string | null
  startMs: number
  text: string
}

export interface Meeting {
  id: string
  /** UTC, as MacWhisper stores it: `2026-11-30 09:45:12.179`. */
  date: string
  title: string
  app: string
  durationS: number | null
  summary: string | null
  fullText: string
  lines: Line[]
  /** When the meeting was last edited, in ms: the newest of its session's dates. */
  touched: number
}

/** One row of the meeting list: the meeting's newest finished session. */
interface Listed {
  id: string
  date: string
  title: string | null
  calendarTitle: string | null
  app: string
  duration: number | null
  session: string
  created: string
  updated: string | null
  retranscribed: string | null
}

interface ColumnRow {
  table: string
  column: string
}

interface SessionRow {
  session: string
  userTitle: string | null
  aiTitle: string | null
  summary: string | null
  fullText: string | null
}

interface LineRow extends Line {
  session: string
  orderIndex: number
}

/** Every finished session: one still recording or transcribing waits for a later run. */
const FINISHED =
  "m.dateDeleted IS NULL AND s.dateDeleted IS NULL AND s.isTransient = 0 AND s.isBeingRetranscribed = 0 " +
  "AND s.isIncomingLiveStream = 0 AND s.transcriptionDidSucceed = 1"
const COLUMN_SQL = `SELECT json_group_array(json_object('table', t, 'column', c)) FROM (${Object.keys(COLUMNS)
  .map((t) => `SELECT '${t}' AS t, name AS c FROM pragma_table_info('${t}')`)
  .join(" UNION ALL ")});`
const LIST_SQL =
  "SELECT json_group_array(json_object('id', id, 'date', date, 'title', title, 'calendarTitle', calendarTitle, 'app', app, " +
  "'duration', duration, 'session', session, 'created', created, 'updated', updated, 'retranscribed', retranscribed)) FROM " +
  "(SELECT lower(hex(m.id)) AS id, m.date AS date, m.title AS title, m.matchedCalendarTitle AS calendarTitle, m.appName AS app, " +
  "m.duration AS duration, hex(s.id) AS session, s.dateCreated AS created, s.dateUpdated AS updated, " +
  `s.dateRetranscribed AS retranscribed FROM recordedmeeting m JOIN session s ON s.recordedMeetingID = m.id WHERE ${FINISHED});`
const sessionSql = (ids: string) =>
  "SELECT json_group_array(json_object('session', hex(id), 'userTitle', userChosenTitle, 'aiTitle', aiTitle, " +
  `'summary', aiSummary, 'fullText', fullText)) FROM session WHERE hex(id) IN (${ids});`
const lineSql = (ids: string) =>
  "SELECT json_group_array(json_object('session', session, 'orderIndex', orderIndex, 'startMs', startMs, 'speaker', speaker, " +
  "'text', text)) FROM (SELECT hex(t.sessionId) AS session, t.orderIndex AS orderIndex, t.start AS startMs, p.name AS speaker, " +
  `t.text AS text FROM transcriptline t LEFT JOIN speaker p ON p.id = t.speakerID WHERE hex(t.sessionId) IN (${ids}));`

const uuid = (hex: string) => hex.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5")
const utcMs = (date: string): number => {
  const ms = Date.parse(`${date.replace(" ", "T")}Z`)
  if (Number.isNaN(ms)) throw new Error(`unreadable MacWhisper date: ${date}`)
  return ms
}
const pad = (n: number) => String(n).padStart(2, "0")

/** When a meeting was last edited, in ms: the newest of its session's three dates. */
function touchedMs(m: Pick<Listed, "created" | "updated" | "retranscribed">): number {
  return Math.max(...[m.created, m.updated, m.retranscribed].filter((d): d is string => !!d).map(utcMs))
}

/** The meeting's start in this host's time zone. */
function local(date: string): { year: string; day: string; hhmm: string; time: string } {
  const d = new Date(`${date.replace(" ", "T")}Z`)
  if (Number.isNaN(d.getTime())) throw new Error(`unreadable meeting date: ${date}`)
  const day = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`
  return { year: String(d.getFullYear()), day, hhmm: `${pad(d.getHours())}${pad(d.getMinutes())}`, time: `${pad(d.getHours())}:${pad(d.getMinutes())}` }
}

/** A title as a file name and wikilink alias: none of the characters either forbids, at most 120 bytes. */
export function safeTitle(title: string): string {
  let safe = title.replace(/[\u0000-\u001f/\\:*?"<>|#^[\]]+/g, " ").replace(/\s+/g, " ").trim()
  while (Buffer.byteLength(safe) > 120) safe = [...safe].slice(0, -1).join("")
  return safe.replace(/[. ]+$/, "") || "Meeting"
}

/** Transcript and summary text is data: it must not make a wikilink the vault's lint would call dead. */
const inert = (text: string) => text.replaceAll("[[", "[ [")

function clock(ms: number): string {
  const s = Math.floor(ms / 1000)
  const mmss = `${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}`
  return s >= 3600 ? `${Math.floor(s / 3600)}:${mmss}` : mmss
}

/** Consecutive lines of one speaker are one paragraph. */
function transcript(m: Meeting): string {
  if (!m.lines.length) return inert(m.fullText)
  const turns: { speaker: string | null; startMs: number; text: string[] }[] = []
  for (const line of m.lines) {
    const text = line.text.trim()
    if (!text) continue
    const last = turns.at(-1)
    if (last && last.speaker === line.speaker) last.text.push(text)
    else turns.push({ speaker: line.speaker, startMs: line.startMs, text: [text] })
  }
  // A meeting is two tracks: the mic, labelled with its speaker, and the system audio, which has none.
  const other = turns.some((t) => t.speaker) ? "Others" : "Unknown"
  return turns.map((t) => inert(`**${t.speaker ?? other}** [${clock(t.startMs)}] ${t.text.join(" ")}`)).join("\n\n")
}

export function renderNote(m: Meeting): string {
  const when = local(m.date)
  const facts = [`${when.day} ${when.time}`, m.app, ...(m.durationS ? [`${Math.max(1, Math.round(m.durationS / 60))} min`] : [])]
  return [
    "---",
    `title: ${JSON.stringify(m.title)}`,
    `date: ${when.day}`,
    `source: macwhisper:${m.id}`,
    "---",
    "",
    `# ${inert(m.title)}`,
    "",
    facts.join(" · "),
    "",
    ...(m.summary ? ["## Summary", "", inert(m.summary), ""] : []),
    "## Transcript",
    "",
    transcript(m),
    "",
  ].join("\n")
}

/** The notes on disk, as vault-relative paths. */
function notes(vault: string): string[] {
  const root = join(vault, DIR)
  if (!existsSync(root)) return []
  return readdirSync(root, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .flatMap((year) => readdirSync(join(root, year.name)).filter((f) => f.endsWith(".md")).map((f) => `${DIR}/${year.name}/${f}`))
}

const SOURCE = /^\+source: macwhisper:([0-9a-f-]{36})$/gm

function exported(vault: string): Set<string> {
  const history = run(["git", "-C", vault, "log", "--no-color", "--format=", "-p", "-G^source: macwhisper:", "--", DIR], 60_000)
  if (history.rc !== 0) throw new Error(`git log failed in ${vault}: ${history.out}`)
  return new Set([...history.out.matchAll(SOURCE)].map((m) => m[1] as string))
}

export function renderFolderNote(vault: string): string {
  const items = notes(vault)
    .map((p) => p.slice(p.lastIndexOf("/") + 1, -3))
    .sort()
    .reverse()
    .map((name) => {
      const [, day, title] = /^(\d{4}-\d{2}-\d{2}) \d{4} (.*)$/.exec(name) ?? [, "", name]
      return `- [[${name}|${title}]]${day ? ` — ${day}` : ""}`
    })
  return ["---", "title: Meetings", "tags: [meeting]", "---", "", "# Meetings", "", "Recorded meetings, exported from MacWhisper.", "", ...items, ""].join("\n")
}

/** Writes the notes of meetings not yet exported (at most MAX_NOTES) plus the folder note; `undo` puts the vault back when the commit fails. */
export function writeNotes(vault: string, meetings: Meeting[]): { batch: Meeting[]; paths: string[]; undo: () => void } {
  const batch = meetings.slice(0, MAX_NOTES)
  if (!batch.length) return { batch, paths: [], undo: () => {} }
  const folderNote = join(vault, FOLDER_NOTE)
  const before = existsSync(folderNote) ? readFileSync(folderNote, "utf8") : null
  const paths: string[] = []
  for (const m of batch) {
    const when = local(m.date)
    const stem = `${DIR}/${when.year}/${when.day} ${when.hhmm} ${safeTitle(m.title)}`
    let path = `${stem}.md`
    const taken = () => existsSync(join(vault, path)) && !readFileSync(join(vault, path), "utf8").includes(`source: macwhisper:${m.id}\n`)
    for (let n = 2; taken(); n++) path = `${stem} ${n}.md`
    mkdirSync(dirname(join(vault, path)), { recursive: true })
    writeFileSync(join(vault, path), renderNote(m))
    paths.push(path)
  }
  writeFileSync(folderNote, renderFolderNote(vault))
  const undo = () => {
    for (const p of paths) rmSync(join(vault, p), { force: true })
    if (before === null) rmSync(folderNote, { force: true })
    else writeFileSync(folderNote, before)
    for (const dir of [...new Set(paths.map((p) => dirname(join(vault, p)))), join(vault, DIR)]) {
      try {
        rmdirSync(dir) // only an empty one goes
      } catch {}
    }
  }
  return { batch, paths: [...paths, FOLDER_NOTE], undo }
}

function run(cmd: string[], timeout = 120_000, stdin?: string): { rc: number; stdout: string; out: string } {
  const p = Bun.spawnSync(cmd, {
    stdin: stdin === undefined ? "ignore" : new TextEncoder().encode(stdin),
    stdout: "pipe",
    stderr: "pipe",
    timeout,
    env: process.env,
    maxBuffer: 256 * 1024 * 1024,
  })
  const stdout = p.stdout.toString()
  return { rc: p.exitCode ?? 1, stdout, out: `${stdout}${p.stderr.toString()}`.trim() }
}

class Skipped extends Error {}

/** Runs the statements on the MacBook, one ssh call. Each answers one JSON line, in order; a failing one leaves its line out. */
function ask(statements: string[]): { answers: unknown[]; rc: number; err: string } {
  const r = run(
    [process.env.MACWHISPER_SSH ?? "ssh", ...SSH_OPTS, HOST, `sqlite3 -readonly -list -noheader "${DB}"`],
    60_000,
    statements.map((s) => `${s}\n`).join(""),
  )
  // ssh's own 255, and the 69 and 99 the MacBook's helpers gave before: the MacBook is not there tonight.
  if (r.rc === 255 || r.rc === 69) throw new Skipped("MacBook unreachable")
  if (r.rc === 99) throw new Skipped("the MacBook's Herdr core is down")
  const answers = r.stdout.split("\n").filter((line) => line.startsWith("[")).map((line) => JSON.parse(line) as unknown)
  return { answers, rc: r.rc, err: r.out }
}

/** The meetings with a finished transcript, each with its newest session. One ssh call: the schema check, then the list. */
function listMeetings(): Listed[] {
  const { answers, rc, err } = ask([COLUMN_SQL, LIST_SQL])
  const [columns, rows] = answers as [ColumnRow[] | undefined, (Listed)[] | undefined]
  if (!columns) throw new Error(`the MacWhisper query failed (rc ${rc}): ${err}`)
  const present = new Set(columns.map((c) => `${c.table}.${c.column}`))
  const missing = Object.entries(COLUMNS).flatMap(([table, names]) =>
    names.filter((n) => !present.has(`${table}.${n}`)).map((n) => `${table}.${n}`),
  )
  if (missing.length) throw new Error(`MacWhisper's database lacks ${missing.join(", ")}`)
  if (!rows) throw new Error(`the MacWhisper meeting query failed (rc ${rc}): ${err}`)
  const newest = new Map<string, Listed>()
  for (const r of rows) {
    const id = uuid(r.id)
    const kept = newest.get(id)
    if (!kept || r.created > kept.created) newest.set(id, { ...r, id })
  }
  return [...newest.values()]
}

/** The due meetings with their transcripts; a meeting with neither text nor lines is left out. */
function transcripts(due: Listed[]): Meeting[] {
  for (const m of due) if (!SESSION_ID.test(m.session)) throw new Error(`unreadable session id: ${m.session}`)
  const ids = due.map((m) => `'${m.session}'`).join(",")
  const { answers, rc, err } = ask([sessionSql(ids), lineSql(ids)])
  const [sessions, lines] = answers as [SessionRow[] | undefined, LineRow[] | undefined]
  if (!sessions || !lines) throw new Error(`the MacWhisper transcript query failed (rc ${rc}): ${err}`)
  const bySession = new Map(sessions.map((s) => [s.session, s] as const))
  return due.flatMap((m) => {
    const s = bySession.get(m.session)
    if (!s) return []
    const mine = lines
      .filter((l) => l.session === m.session)
      .sort((a, b) => a.orderIndex - b.orderIndex || a.startMs - b.startMs)
    const title = [s.userTitle, m.title, m.calendarTitle, s.aiTitle].map((t) => String(t ?? "").trim()).find(Boolean)
    const meeting: Meeting = {
      id: m.id,
      date: m.date,
      title: title ?? `${m.app} meeting`,
      app: m.app,
      durationS: typeof m.duration === "number" ? m.duration : null,
      summary: String(s.summary ?? "").trim() || null,
      fullText: String(s.fullText ?? "").trim(),
      lines: mine.map(({ speaker, startMs, text }) => ({ speaker, startMs, text })),
      touched: touchedMs(m),
    }
    return meeting.fullText || meeting.lines.length ? [meeting] : []
  })
}

/** A time saved by a run or a bell, in ms; null when there is none or it is unreadable. */
function savedAt(file: string): number | null {
  if (!existsSync(file)) return null
  const ms = Date.parse(readFileSync(file, "utf8").trim())
  return Number.isNaN(ms) ? null : ms
}

/** How long a meeting must rest after its last edit: a bell after that edit says its transcript is finished. */
export function settleMs(touched: number, bell: number | null): number {
  return bell !== null && touched < bell ? BELL_SETTLE_MS : SETTLE_MS
}

function main(): void {
  const vault = process.env.MACWHISPER_VAULT ?? join(homedir(), "SourceRoot", "brain")
  const stateDir = process.env.MACWHISPER_STATE ?? join(homedir(), ".local", "state", "macwhisper-export")
  let now = Date.now()
  const bell = savedAt(join(stateDir, "bell"))
  const previous = savedAt(join(stateDir, "lastrun"))
  const rung = bell !== null && (previous === null || bell > previous)
  console.log(`trigger=${rung ? "bell" : "poll"}`)
  mkdirSync(stateDir, { recursive: true, mode: 0o700 })
  writeFileSync(join(stateDir, "lastrun"), `${new Date(now).toISOString()}\n`)
  let listed = listMeetings()
  const done = exported(vault)
  const dueNow = () => listed.filter((m) => !done.has(m.id) && now - touchedMs(m) >= settleMs(touchedMs(m), bell))
  let due = dueNow()
  // The bell can come seconds after a meeting's last edit: the run it started waits out the rest of the 60 s, not the poll.
  if (rung) {
    const waits = listed.filter((m) => !done.has(m.id) && touchedMs(m) < (bell as number)).map((m) => touchedMs(m) + BELL_SETTLE_MS - now)
    const wait = Math.max(0, ...waits.filter((w) => w > 0 && w <= BELL_SETTLE_MS))
    if (wait > 0) {
      console.log(`waiting ${Math.ceil(wait / 1000)}s for a rung meeting to settle`)
      Bun.sleepSync(wait)
      now = Date.now()
      listed = listMeetings()
      due = dueNow()
    }
  }
  const exportedCount = listed.filter((m) => done.has(m.id)).length
  if (!due.length) {
    const settling = listed.length - exportedCount
    console.log(`nothing new: ${listed.length} meetings, ${settling ? `${settling} still settling` : "all exported"}`)
    return
  }
  const meetings = transcripts(due)
  const { batch, paths, undo } = writeNotes(vault, meetings)
  let wrote: string[] = []
  if (paths.length) {
    const agw = process.env.MACWHISPER_AGW ?? "agw"
    const commit = run([agw, "vault", "write", ...paths, "--from-disk", "--message", COMMIT_MESSAGE, "--vault", vault, "--commit"], 400_000)
    if (commit.rc === 0) {
      wrote = batch.map((m) => m.id)
      for (const p of paths) console.log(`wrote ${p}`)
    } else {
      undo()
      if (!commit.out.includes("VAULT_CAP_REACHED")) throw new Error(`agw vault write failed (rc ${commit.rc}), nothing kept: ${commit.out}`)
      console.log(`deferred: vault cap reached, ${due.length} meetings wait`)
    }
  }
  // A due meeting with no transcript is waiting too: it reaches the stale check instead of staying silent.
  const waiting = due.filter((m) => !wrote.includes(m.id))
  if (wrote.length) console.log(`exported ${wrote.length} of ${due.length} due meetings in one commit${waiting.length ? `, ${waiting.length} left for the next run` : ""}`)
  else if (!meetings.length) console.log(`nothing new: ${listed.length} meetings, no due one has a transcript`)
  const stale = waiting.filter((m) => now - touchedMs(m) >= STALE_MS)
  if (stale.length) throw new Error(`${stale.length} finished meetings older than 24 hours still not exported`)
}

if (import.meta.main) {
  try {
    main()
  } catch (error) {
    if (error instanceof Skipped) console.log(`skipped: ${error.message}`)
    else {
      console.error(error instanceof Error ? error.message : String(error))
      process.exit(1)
    }
  }
}
