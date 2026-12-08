#!/usr/bin/env bun
// macwhisper-export — MacWhisper's recorded meetings on the MacBook into the vault's Records/Meetings (nightly, under jobrun).
//
// Snapshot on the MacBook with sqlite3's `.backup` (never a copy of a live -wal database), fetched with `macbook-file get`,
// read read-only here. One note per meeting not yet exported, the folder note rebuilt, ONE commit through `agw vault write`
// (the vault port allows 3 records commits a day). A MacBook that does not answer is "skipped", exit 0.
//
// A record is write-once: a meeting counts as exported when its `source:` line is anywhere in git history, so a note the
// owner deleted does not come back, and one a killed run left uncommitted is written again and committed.
//
// Test seams: MACWHISPER_SSH, MACWHISPER_FILE, MACWHISPER_AGW replace the programs, MACWHISPER_VAULT the vault.
import { Database } from "bun:sqlite"
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmdirSync, rmSync, writeFileSync } from "node:fs"
import { homedir, tmpdir } from "node:os"
import { dirname, join } from "node:path"

const HOST = "iumac"
const DIR = "Records/Meetings"
const FOLDER_NOTE = `${DIR}/Meetings.md`
const COMMIT_MESSAGE = "records: meetings export"
/** `agw vault write` takes 50 paths: 49 notes and the folder note. A longer backlog goes the next night. */
const MAX_NOTES = 49
const SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"]
const DB = '$HOME/Library/Application Support/MacWhisper/Database/main.sqlite'
/** Prints the snapshot's directory. Runs in the MacBook's login shell. */
const SNAPSHOT = `d=$(mktemp -d "${"$"}{TMPDIR:-/tmp}/macwhisper-export.XXXXXX") && { sqlite3 -readonly "${DB}" ".backup '$d/main.sqlite'" && echo "$d" || { rm -rf "$d"; exit 1; }; }`
const SNAPSHOT_DIR = /^\/[\w./-]+\/macwhisper-export\.\w+$/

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
}

/** Every meeting with a finished transcript. One that is still recording or transcribing waits for a later run. */
export function readMeetings(path: string): Meeting[] {
  // Not opened readonly: the snapshot keeps the source's WAL flag, and SQLite cannot open such a file readonly without its -shm.
  const db = new Database(path)
  try {
    db.run("PRAGMA query_only = 1")
    const rows = db
      .query<Record<string, string | number | null>, []>(
        `SELECT lower(hex(m.id)) AS id, m.date AS date, m.title AS title, m.matchedCalendarTitle AS calendarTitle,
                m.appName AS app, m.duration AS duration, hex(s.id) AS session, s.userChosenTitle AS userTitle,
                s.aiTitle AS aiTitle, s.aiSummary AS summary, s.fullText AS fullText
         FROM recordedmeeting m JOIN session s ON s.recordedMeetingID = m.id
         WHERE m.dateDeleted IS NULL AND s.dateDeleted IS NULL AND s.isTransient = 0 AND s.isBeingRetranscribed = 0
           AND s.isIncomingLiveStream = 0 AND s.transcriptionDidSucceed = 1
         ORDER BY m.date, s.dateCreated DESC`,
      )
      .all()
    const lines = db.query<{ speaker: string | null; startMs: number; text: string }, [string]>(
      `SELECT p.name AS speaker, t.start AS startMs, t.text AS text
       FROM transcriptline t LEFT JOIN speaker p ON p.id = t.speakerID
       WHERE hex(t.sessionId) = ? ORDER BY t.orderIndex, t.start`,
    )
    const meetings = new Map<string, Meeting>()
    for (const r of rows) {
      const id = uuid(String(r.id))
      if (meetings.has(id)) continue // the newest session of a meeting
      const app = String(r.app)
      const title = [r.userTitle, r.title, r.calendarTitle, r.aiTitle].map((t) => String(t ?? "").trim()).find(Boolean)
      const meeting: Meeting = {
        id,
        date: String(r.date),
        title: title ?? `${app} meeting`,
        app,
        durationS: typeof r.duration === "number" ? r.duration : null,
        summary: String(r.summary ?? "").trim() || null,
        fullText: String(r.fullText ?? "").trim(),
        lines: lines.all(String(r.session)),
      }
      if (meeting.fullText || meeting.lines.length) meetings.set(id, meeting)
    }
    return [...meetings.values()]
  } finally {
    db.close()
  }
}

const uuid = (hex: string) => hex.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5")
const pad = (n: number) => String(n).padStart(2, "0")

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
  const history = run(["git", "-C", vault, "log", "--no-color", "--format=", "-p", "-G^source: macwhisper:", "--", DIR])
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

/** Writes the notes not yet exported plus the folder note; `undo` puts the vault back when the commit fails. */
export function writeNotes(vault: string, meetings: Meeting[]): { paths: string[]; left: number; undo: () => void } {
  const done = exported(vault)
  const fresh = meetings.filter((m) => !done.has(m.id))
  const batch = fresh.slice(0, MAX_NOTES)
  if (!batch.length) return { paths: [], left: 0, undo: () => {} }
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
  return { paths: [...paths, FOLDER_NOTE], left: fresh.length - batch.length, undo }
}

function run(cmd: string[], timeout = 120_000): { rc: number; stdout: string; out: string } {
  const p = Bun.spawnSync(cmd, { stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout, env: process.env, maxBuffer: 256 * 1024 * 1024 })
  const stdout = p.stdout.toString()
  return { rc: p.exitCode ?? 1, stdout, out: `${stdout}${p.stderr.toString()}`.trim() }
}

class Skipped extends Error {}

/** ssh's own 255, `macbook-file`'s 69 (unreachable) and 99 (its Herdr core is down): the MacBook is not there tonight. */
function reach(cmd: string[], what: string): string {
  const r = run(cmd, 600_000)
  if (r.rc === 255 || r.rc === 69) throw new Skipped("MacBook unreachable")
  if (r.rc === 99) throw new Skipped("the MacBook's Herdr core is down")
  if (r.rc !== 0) throw new Error(`${what} failed (rc ${r.rc}): ${r.out}`)
  return r.stdout
}

function fetchMeetings(): Meeting[] {
  const ssh = [process.env.MACWHISPER_SSH ?? "ssh", ...SSH_OPTS, HOST]
  const remote = reach([...ssh, SNAPSHOT], "the snapshot on the MacBook").trim().split("\n").at(-1) ?? ""
  if (!SNAPSHOT_DIR.test(remote)) throw new Error(`the MacBook named no snapshot directory: ${remote}`)
  const local = mkdtempSync(join(tmpdir(), "macwhisper-export-"))
  try {
    reach([process.env.MACWHISPER_FILE ?? "macbook-file", "get", `${remote}/main.sqlite`, local], "macbook-file get")
    return readMeetings(join(local, "main.sqlite"))
  } finally {
    rmSync(local, { recursive: true, force: true })
    const rm = run([...ssh, `rm -rf '${remote}'`])
    if (rm.rc !== 0) console.log(`left on the MacBook: ${remote} (rm rc ${rm.rc})`)
  }
}

function main(): void {
  const vault = process.env.MACWHISPER_VAULT ?? join(homedir(), "SourceRoot", "brain")
  const meetings = fetchMeetings()
  const { paths, left, undo } = writeNotes(vault, meetings)
  if (!paths.length) {
    console.log(`nothing new: ${meetings.length} meetings, all exported`)
    return
  }
  const agw = process.env.MACWHISPER_AGW ?? "agw"
  const commit = run([agw, "vault", "write", ...paths, "--from-disk", "--message", COMMIT_MESSAGE, "--vault", vault, "--commit"], 600_000)
  if (commit.rc !== 0) {
    undo()
    throw new Error(`agw vault write failed (rc ${commit.rc}), nothing kept: ${commit.out}`)
  }
  for (const p of paths) console.log(`wrote ${p}`)
  console.log(`exported ${paths.length - 1} of ${meetings.length} meetings in one commit${left ? `, ${left} left for the next run` : ""}`)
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
