#!/usr/bin/env bun
// macwhisper-export — MacWhisper's recorded meetings on the MacBook into the vault's Records/Meetings (every 10 minutes, under jobrun).
//
// Read-only queries on the MacBook's live database over `ssh iumac`; nothing is copied. A run with nothing due is one ssh
// call (plus one voice-library check while a note with unnamed voices still has its audio). A due meeting (its recording has ended and no edit to its session is younger than 10 minutes, so a title edit or a late update lands in its note; a meeting with no finished session is due too)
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
// Speakers: the MacWhisper lines are one per track and cannot tell attendees apart, so each due meeting's two audio files are
// fetched from the MacBook (`macbook-file get`) into a private state folder and sent through `agw audio meeting`, which returns
// named, interleaved turns (enrolled voices by name, the rest "Speaker <n>"). The mic file is deleted right after the flow; the
// app track and the flow's JSON stay 14 days after the export, named or not. A flow that fails leaves the note
// as MacWhisper has it (`speakers: pending`). A meeting with no finished MacWhisper session has no such text: its note waits for a flow that works, and the next run retries. `name <meeting-id> <label> <name>` enrolls a voice and redoes the note;
// `fix <meeting-id> --absent A,B --present C,D --label X=Name` stores who is in the meeting (sent as --exclude and --people) and redoes it.
// A note is replaced only when every commit to it is this export's or fix's, and either its voices are not all named and the voice
// library changed since (a meeting at most 14 days old), or `fix` asks. A session that appears or changes later redoes only a pending note (its flow failed). A pending note whose flow never ran because a track was missing is redone once both tracks are listed (a meeting at most 14 days old). A note from
// before that key existed counts as older, once: its replacement carries the key, so it is not tried again.
//
// A note's frontmatter names its `time`, `duration_min`, `app`, `people` (the named speakers, the owner left out),
// `unknown_speakers`, `tags` and `joined` (the people sent as `--people`: who was in the meeting's Teams call, read from Teams' cache on the MacBook). A note from before `people` existed gets it once, from its body's turns, in one commit; a note that lists its meeting's owner in `people` loses him once, in one commit.
// A note whose speaker flow returned a record (`record: model`) carries that record's Summary, Decisions and Actions
// in place of MacWhisper's summary.
//
// For a reader that joins notes to calendar events by time it also names `start` (the UTC instant), `durationMin` and
// `unnamed` (the Speaker labels). An untouched note without `start` gets those three lines after `date:`, nothing else
// changed, in the run's own commit; one whose meeting the MacBook no longer lists, or edited by hand, is left and counted.
// <state>/reached holds the time the MacBook last answered: a missing note then means "not recorded", not "away".
//
// Test seams: MACWHISPER_SSH (it gets the SQL on stdin), MACWHISPER_AGW and MACWHISPER_FILES (macbook-file) replace the
// programs, MACWHISPER_VAULT the vault, MACWHISPER_STATE the state directory (the bell, the last run, the audio folders),
// MACWHISPER_BELL_SETTLE_MS the 60 s,
// MACWHISPER_TEAMS (given from and to, prints the calls) the Teams reader.
import { createHash } from "node:crypto"
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, rmdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { basename, dirname, join } from "node:path"
import type { TeamsCall } from "./teams-participants.ts"

const HOST = "iumac"
const DIR = "Records/Meetings"
const FOLDER_NOTE = `${DIR}/Meetings.md`
const COMMIT_MESSAGE = "records: meetings export"
/** The commit of a note `fix` redid: an untouched note has only this and the export's commits. */
const CORRECT_MESSAGE = "records: meeting corrected"
/** A name a person has in the voice library, as `agw audio voices name` takes it; `speaker_N` is a label, not a name. */
const PERSON = /^(?!speaker_\d+$)\p{L}[\p{L}\p{N}_-]{0,39}$/iu
const FIX_USAGE = [
  "usage: bun scripts/macwhisper-export.ts fix <meeting-id> [--absent A,B] [--present C,D] [--label X=Name]...",
  "  --absent   names whose voices the speaker flow never gets; replaces the stored list",
  "  --present  names the flow gets as --people instead of the Teams call's people; replaces the stored list",
  "  --label    enrolls the speaker label X as Name first (agw audio voices name); repeatable",
  "redoes the note from the kept audio, fully named or not; the audio is kept 14 days after the export; a note edited by hand is refused",
].join("\n")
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
/** The `session:` key of a meeting MacWhisper holds no finished session for: its speaker flow is then its only text. */
const NO_SESSION = "none"
const MEETING_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
/** MacWhisper's media folder on the MacBook, written from its home as `macbook-file` takes it. */
const MEDIA = "Library/Application Support/MacWhisper/Database/ExternalMedia"
/** A file name from the database becomes part of a path: no leading dot, no `..` segment. */
const MEDIA_FILE = /^\w[\w .()-]*(\/\w[\w .()-]*)*$/
/** A diarized label the voice library did not name. */
const UNNAMED = /^Speaker \d+$/
/** A track's default label, not a person: MacWhisper's names for the mic and app tracks, and an unnamed Speaker N. */
const DEFAULT_LABEL = /^(Attendees|Microphone|Speaker \d+)$/
/** Speaker flows per run: each is paid and takes minutes. A longer backlog goes to the next run. */
const MAX_FLOWS = 3
/** agw's wait per flow: about 3 s per audio minute, from 2 min to 8 min. Three flows at the top stay inside the grader's window (3 x the 10 min cadence) with room for the fetches. A flow still going is picked up by the next run (same idempotency key). */
const FLOW_WAIT_MIN_S = 120
const FLOW_WAIT_MAX_S = 480
export function flowWaitS(durationS: number | null): number {
  return Math.min(FLOW_WAIT_MAX_S, Math.max(FLOW_WAIT_MIN_S, Math.ceil(((durationS ?? 0) / 60) * 3)))
}
/** How long the app track and the flow's JSON stay after the export. */
const KEEP_MS = 14 * 24 * 3_600_000
const USAGE = "usage: bun scripts/macwhisper-export.ts name <meeting-id> <label> <name>"
/** The columns the queries read. One missing is a schema change: the run names it and stops. */
const COLUMNS: Record<string, string[]> = {
  recordedmeeting: ["id", "date", "title", "matchedCalendarTitle", "appName", "duration", "dateDeleted"],
  session: [
    "id", "recordedMeetingID", "dateCreated", "dateUpdated", "dateRetranscribed", "userChosenTitle", "aiTitle", "aiSummary",
    "fullText", "dateDeleted", "isTransient", "isBeingRetranscribed", "isIncomingLiveStream", "transcriptionDidSucceed",
  ],
  transcriptline: ["sessionId", "speakerID", "start", "orderIndex", "text"],
  speaker: ["id", "name"],
  mediafile: ["filename", "type", "recordedMeetingID"],
}

export type Speakers = "named" | "partial" | "pending"

export interface Line {
  speaker: string | null
  startMs: number
  text: string
}

export interface ModelAction {
  text: string
  owner: string | null
}

/** The speaker flow's record of a meeting: a summary, its decisions and its actions. */
export interface ModelRecord {
  summary: string
  decisions: string[]
  actions: ModelAction[]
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
  /** The newest finished session's id (hex), or NO_SESSION: the note's `session:` key. */
  session: string
  /** The owner: the name the transcript's labels carry; null when none is clear. */
  owner: string | null
  /** The calendar title MacWhisper matched to the meeting, when it did. */
  calendarTitle?: string | null
  /** The voice-library names of the Teams call's people sent to the flow; set once the flow ran. */
  joined?: string[]
  /** The two audio files, relative to MacWhisper's media folder; null when it holds none. */
  micFile: string | null
  appFile: string | null
  speakers: Speakers
  /** The labels the flow left unnamed, in order of appearance. */
  unnamed: string[]
  /** The flow's record of the meeting; null when the flow gave none. */
  record: ModelRecord | null
}

interface MediaRow {
  meeting: string
  type: string
  filename: string
}

/** One row of the meeting list: the meeting's newest finished session, null when it has none. */
interface Listed {
  id: string
  date: string
  title: string | null
  calendarTitle: string | null
  app: string
  duration: number | null
  session: string | null
  created: string | null
  updated: string | null
  retranscribed: string | null
  /** 1 when both audio tracks are in the media table. */
  media: number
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

/** A session the export reads: one still recording or transcribing waits for a later run. */
const finished = (alias: string) =>
  `${alias}.dateDeleted IS NULL AND ${alias}.isTransient = 0 AND ${alias}.isBeingRetranscribed = 0 AND ${alias}.isIncomingLiveStream = 0 AND ${alias}.transcriptionDidSucceed = 1`
/** Both audio tracks of a meeting are in MacWhisper's media table. */
const hasMedia = (alias: string) =>
  `EXISTS (SELECT 1 FROM mediafile f WHERE f.recordedMeetingID = ${alias}.id AND f.type = 'meetingMicAudio') AND EXISTS (SELECT 1 FROM mediafile f WHERE f.recordedMeetingID = ${alias}.id AND f.type = 'meetingAppAudio')`
const COLUMN_SQL = `SELECT json_group_array(json_object('table', t, 'column', c)) FROM (${Object.keys(COLUMNS)
  .map((t) => `SELECT '${t}' AS t, name AS c FROM pragma_table_info('${t}')`)
  .join(" UNION ALL ")});`
/** Every recorded meeting with its newest finished session when it has one. One with none is due only once it has both audio tracks and a duration (one still recording has no duration). */
const LIST_SQL =
  "SELECT json_group_array(json_object('id', id, 'date', date, 'title', title, 'calendarTitle', calendarTitle, 'app', app, " +
  "'duration', duration, 'session', session, 'created', created, 'updated', updated, 'retranscribed', retranscribed, 'media', media)) FROM " +
  "(SELECT lower(hex(m.id)) AS id, m.date AS date, m.title AS title, m.matchedCalendarTitle AS calendarTitle, m.appName AS app, " +
  "m.duration AS duration, NULLIF(hex(s.id), '') AS session, s.dateCreated AS created, s.dateUpdated AS updated, " +
  `s.dateRetranscribed AS retranscribed, ${hasMedia("m")} AS media FROM recordedmeeting m LEFT JOIN session s ON s.recordedMeetingID = m.id AND ` +
  `${finished("s")} AND s.dateCreated = (SELECT MAX(f.dateCreated) FROM session f WHERE f.recordedMeetingID = m.id AND ${finished("f")}) ` +
  `WHERE m.dateDeleted IS NULL AND (s.id IS NOT NULL OR (m.duration IS NOT NULL AND ${hasMedia("m")})));`
const sessionSql = (ids: string) =>
  "SELECT json_group_array(json_object('session', hex(id), 'userTitle', userChosenTitle, 'aiTitle', aiTitle, " +
  `'summary', aiSummary, 'fullText', fullText)) FROM session WHERE hex(id) IN (${ids});`
const lineSql = (ids: string) =>
  "SELECT json_group_array(json_object('session', session, 'orderIndex', orderIndex, 'startMs', startMs, 'speaker', speaker, " +
  "'text', text)) FROM (SELECT hex(t.sessionId) AS session, t.orderIndex AS orderIndex, t.start AS startMs, p.name AS speaker, " +
  `t.text AS text FROM transcriptline t LEFT JOIN speaker p ON p.id = t.speakerID WHERE hex(t.sessionId) IN (${ids}));`

const mediaSql = (ids: string) =>
  "SELECT json_group_array(json_object('meeting', lower(hex(recordedMeetingID)), 'type', type, 'filename', filename)) FROM mediafile " +
  `WHERE type IN ('meetingMicAudio', 'meetingAppAudio') AND lower(hex(recordedMeetingID)) IN (${ids});`

const uuid = (hex: string) => hex.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5")
const utcMs = (date: string): number => {
  const ms = Date.parse(`${date.replace(" ", "T")}Z`)
  if (Number.isNaN(ms)) throw new Error(`unreadable MacWhisper date: ${date}`)
  return ms
}
const pad = (n: number) => String(n).padStart(2, "0")

/** When a meeting was last edited, in ms: the newest of its session's three dates; with no session, when its recording ended. */
function touchedMs(m: Pick<Listed, "date" | "duration" | "created" | "updated" | "retranscribed">): number {
  const dates = [m.created, m.updated, m.retranscribed].filter((d): d is string => !!d)
  if (!dates.length) return utcMs(m.date) + Math.max(0, m.duration ?? 0) * 1000
  return Math.max(...dates.map(utcMs))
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

function unknownVoices(m: Meeting): string {
  const label = m.unnamed[0]
  return `Unknown voices: tell any agent which name a Speaker label is, e.g. ${label} in this meeting is <name>; the agent runs \`bun ~/SourceRoot/dotfiles/scripts/macwhisper-export.ts name ${m.id} "${label}" <name>\`. Wrong people here: the agent runs \`bun ~/SourceRoot/dotfiles/scripts/macwhisper-export.ts fix ${m.id} --absent <names> --present <names>\`.`
}

/** The people a meeting names: its speaker labels in order of first turn, the owner and default labels left out; `unknown` counts the Speaker N labels. */
function attendees(labels: string[], owner: string | null): { people: string[]; unknown: number } {
  const distinct = [...new Set(labels)]
  return {
    people: distinct.filter((l) => l !== owner && !DEFAULT_LABEL.test(l)),
    unknown: distinct.filter((l) => UNNAMED.test(l)).length,
  }
}

/** A YAML flow list of quoted strings: `[]` or `["Ada", "Bea"]`. */
const flowList = (items: string[]) => `[${items.map((i) => JSON.stringify(i)).join(", ")}]`

/** A note's frontmatter: the text before its closing fence. */
const frontmatterOf = (text: string) => text.slice(0, Math.max(0, text.indexOf("\n---", 4)))

/** The people a note's frontmatter lists; none when the key is absent or not a list of strings. */
function peopleOf(text: string): string[] {
  const list = /^people: (\[.*\])$/m.exec(frontmatterOf(text))?.[1]
  if (!list) return []
  try {
    const parsed: unknown = JSON.parse(list)
    return Array.isArray(parsed) ? parsed.filter((p): p is string => typeof p === "string") : []
  } catch {
    // A hand-edited list that is not JSON names no one: the index must not stop the export.
    return []
  }
}

const minutesOf = (durationS: number | null) => (durationS ? Math.max(1, Math.round(durationS / 60)) : null)

/** The labels of a note's `**Name** [` turns, one per turn, in order. */
const turnLabels = (text: string) => [...text.matchAll(/^\*\*(.+?)\*\* \[/gm)].flatMap((t) => (t[1] ? [t[1]] : []))

/** The frontmatter lines a calendar join reads: a new note and a patched one carry the same text. */
function timingKeys(date: string, durationS: number | null, unnamed: string[]): string[] {
  const minutes = minutesOf(durationS)
  return [
    `start: ${new Date(utcMs(date)).toISOString().replace(/\.\d{3}Z$/, "Z")}`,
    ...(minutes ? [`durationMin: ${minutes}`] : []),
    `unnamed: ${flowList(unnamed)}`,
  ]
}

/** One line of record text: a bullet cannot hold a break, and a wikilink would be dead in the vault. */
const oneLine = (text: string) => inert(text.replace(/\s+/g, " ").trim())

/** One bullet per item; "- none stated" for an empty list. */
const bullets = (items: string[]) => (items.length ? items.map((i) => `- ${i}`) : ["- none stated"])

/** The record's Summary, Decisions and Actions; without a record, MacWhisper's summary as it was. */
function summaryBlock(m: Meeting): string[] {
  if (!m.record) return m.summary ? ["## Summary", "", inert(m.summary), ""] : []
  const r = m.record
  return [
    "## Summary",
    "",
    inert(r.summary) || "none stated",
    "",
    "## Decisions",
    "",
    ...bullets(r.decisions.map(oneLine)),
    "",
    "## Actions",
    "",
    ...bullets(r.actions.map((a) => `[ ] ${oneLine(a.text)}${a.owner ? ` (${oneLine(a.owner)})` : ""}`)),
    "",
  ]
}

const isAction = (a: ModelAction | null): a is ModelAction => a !== null

function actionOf(value: unknown): ModelAction | null {
  if (typeof value !== "object" || value === null) return null
  const { text, owner } = value as { text?: unknown; owner?: unknown }
  if (typeof text !== "string" || (owner !== undefined && owner !== null && typeof owner !== "string")) return null
  return { text: text.trim(), owner: typeof owner === "string" && owner.trim() ? owner.trim() : null }
}

/** The flow's record when it has a string summary and lists of strings and actions; anything else is no record. */
function recordOf(value: unknown): ModelRecord | null {
  if (typeof value !== "object" || value === null) return null
  const { summary, decisions, actions } = value as { summary?: unknown; decisions?: unknown; actions?: unknown }
  if (typeof summary !== "string" || !Array.isArray(decisions) || !Array.isArray(actions)) return null
  const texts: unknown[] = decisions
  if (!texts.every((d): d is string => typeof d === "string")) return null
  const owned = actions.map(actionOf)
  if (!owned.every(isAction)) return null
  const record = {
    summary: summary.trim(),
    decisions: texts.map((d) => String(d).trim()).filter(Boolean),
    actions: owned.filter((a) => a.text),
  }
  // An empty record says nothing: MacWhisper's summary stays.
  return record.summary || record.decisions.length || record.actions.length ? record : null
}

/** agw's microphone speaker when no MacWhisper label names one: agw's `audio meeting --owner` default (its help: MEETING_OWNER_NAME, else "Me"). A sessionless note's flow runs on it. */
const flowOwner = (): string => process.env.MEETING_OWNER_NAME?.trim() || "Me"
export function renderNote(m: Meeting): string {
  const when = local(m.date)
  const minutes = minutesOf(m.durationS)
  const facts = [`${when.day} ${when.time}`, m.app, ...(minutes ? [`${minutes} min`] : [])]
  const who = attendees(m.lines.flatMap((l) => (l.speaker ? [l.speaker] : [])), m.owner ?? (m.session === NO_SESSION ? flowOwner() : null))
  return [
    "---",
    `title: ${JSON.stringify(m.title)}`,
    `date: ${when.day}`,
    ...timingKeys(m.date, m.durationS, m.unnamed),
    `time: ${JSON.stringify(when.time)}`,
    ...(minutes ? [`duration_min: ${minutes}`] : []),
    ...(m.app ? [`app: ${JSON.stringify(m.app)}`] : []),
    `people: ${flowList(who.people)}`,
    `unknown_speakers: ${who.unknown}`,
    "tags: [meeting]",
    ...(m.joined?.length ? [`joined: ${flowList(m.joined)}`] : []),
    ...(m.record ? ["record: model"] : []),
    `source: macwhisper:${m.id}`,
    `speakers: ${m.speakers}`,
    `session: ${m.session}`,
    "---",
    "",
    `# ${inert(m.title)}`,
    "",
    facts.join(" · "),
    "",
    ...summaryBlock(m),
    "## Transcript",
    "",
    transcript(m),
    "",
    ...(m.unnamed.length ? [unknownVoices(m), ""] : []),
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
    .map((p) => ({ name: p.slice(p.lastIndexOf("/") + 1, -3), people: peopleOf(readFileSync(join(vault, p), "utf8")) }))
    .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
    .reverse()
    .map(({ name, people }) => {
      const [, day, title] = /^(\d{4}-\d{2}-\d{2}) \d{4} (.*)$/.exec(name) ?? [, "", name]
      return `- [[${name}|${title}]]${day ? ` — ${day}` : ""}${people.length ? ` — ${people.map(inert).join(", ")}` : ""}`
    })
  return ["---", "title: Meetings", "tags: [meeting]", "---", "", "# Meetings", "", "Recorded meetings, exported from MacWhisper.", "", ...items, ""].join("\n")
}

interface Item {
  meeting: Meeting
  /** The vault path of the note to replace; null for a meeting not exported yet. */
  path: string | null
}

/** Writes the notes (at most MAX_NOTES) plus the folder note; `undo` puts the vault back when the commit fails. */
export function writeNotes(vault: string, items: Item[]): { batch: Item[]; paths: string[]; undo: () => void } {
  const batch = items.slice(0, MAX_NOTES)
  if (!batch.length) return { batch, paths: [], undo: () => {} }
  const folderNote = join(vault, FOLDER_NOTE)
  const before = existsSync(folderNote) ? readFileSync(folderNote, "utf8") : null
  const paths: string[] = []
  const replaced = new Map<string, string>()
  for (const { meeting: m, path: existing } of batch) {
    let path = existing ?? ""
    if (existing) replaced.set(existing, readFileSync(join(vault, existing), "utf8"))
    else {
      const when = local(m.date)
      const stem = `${DIR}/${when.year}/${when.day} ${when.hhmm} ${safeTitle(m.title)}`
      path = `${stem}.md`
      const taken = () => existsSync(join(vault, path)) && !readFileSync(join(vault, path), "utf8").includes(`source: macwhisper:${m.id}\n`)
      for (let n = 2; taken(); n++) path = `${stem} ${n}.md`
    }
    mkdirSync(dirname(join(vault, path)), { recursive: true })
    writeFileSync(join(vault, path), renderNote(m))
    paths.push(path)
  }
  writeFileSync(folderNote, renderFolderNote(vault))
  const undo = () => {
    for (const p of paths) {
      const old = replaced.get(p)
      if (old === undefined) rmSync(join(vault, p), { force: true })
      else writeFileSync(join(vault, p), old)
    }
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

/** Adds the timing keys after the `date:` line of at most `room` notes, every other byte kept; `undo` puts them back. */
function addTimingKeys(vault: string, patch: { path: string; meeting: Listed }[], room: number): { paths: string[]; undated: number; undo: () => void } {
  const before = new Map<string, string>()
  let undated = 0
  for (const { path, meeting } of patch) {
    if (before.size >= room) break
    const text = readFileSync(join(vault, path), "utf8")
    const date = /^date: .*$/m.exec(frontmatterOf(text))
    if (!date) {
      undated++
      continue
    }
    // A list row holds no flow result, so the labels come from the note's own turns.
    const unnamed = [...new Set(turnLabels(text.slice(frontmatterOf(text).length)).filter((l) => UNNAMED.test(l)))]
    const at = date.index + date[0].length
    before.set(path, text)
    writeFileSync(join(vault, path), `${text.slice(0, at)}\n${timingKeys(meeting.date, meeting.duration, unnamed).join("\n")}${text.slice(at)}`)
  }
  const undo = () => {
    for (const [path, text] of before) writeFileSync(join(vault, path), text)
  }
  return { paths: [...before.keys()], undated, undo }
}

/** Who the agw calls are for: agw's host reads AGW_CALLER into its usage records (agent-workflows packages/cli/src/host.ts). */
const CALLER = "macwhisper-export"

function run(cmd: string[], timeout = 120_000, stdin?: string): { rc: number; killed: boolean; stdout: string; out: string } {
  const p = Bun.spawnSync(cmd, {
    stdin: stdin === undefined ? "ignore" : new TextEncoder().encode(stdin),
    stdout: "pipe",
    stderr: "pipe",
    timeout,
    env: cmd[0] === agw() ? { ...process.env, AGW_CALLER: CALLER } : process.env,
    maxBuffer: 256 * 1024 * 1024,
  })
  const stdout = p.stdout.toString()
  return { rc: p.exitCode ?? 1, killed: p.exitCode === null, stdout, out: `${stdout}${p.stderr.toString()}`.trim() }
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
  // An ssh call cut off by the timeout is no answer.
  if (!r.killed) {
    mkdirSync(stateBase(), { recursive: true, mode: 0o700 })
    writeFileSync(join(stateBase(), "reached"), `${new Date().toISOString()}\n`)
  }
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
    if (!kept || (r.created ?? "") > (kept.created ?? "")) newest.set(id, { ...r, id })
  }
  return [...newest.values()]
}

/** The owner: the name most labels carry, never a default label. A tie between names is no answer, so the flow gets no --owner and agw's owner stands. */
function ownerOf(labels: (string | null)[]): string | null {
  const counts = new Map<string, number>()
  for (const l of labels) if (l && !DEFAULT_LABEL.test(l) && l.length <= 40) counts.set(l, (counts.get(l) ?? 0) + 1)
  const [top, next] = [...counts].sort((a, b) => b[1] - a[1])
  if (!top || next?.[1] === top[1]) return null
  return top[0]
}

/** The due meetings with their transcripts. A meeting with a session but neither text nor lines is left out; one without a session keeps its place for the speaker flow. */
function transcripts(due: Listed[]): Meeting[] {
  for (const m of due) {
    if (m.session !== null && !SESSION_ID.test(m.session)) throw new Error(`unreadable session id: ${m.session}`)
    if (!MEETING_ID.test(m.id)) throw new Error(`unreadable meeting id: ${m.id}`)
  }
  const ids = due.flatMap((m) => (m.session ? [`'${m.session}'`] : [])).join(",")
  const meetingIds = due.map((m) => `'${m.id.replaceAll("-", "")}'`).join(",")
  const { answers, rc, err } = ask([sessionSql(ids), lineSql(ids), mediaSql(meetingIds)])
  const [sessions, lines, mediaRows] = answers as [SessionRow[] | undefined, LineRow[] | undefined, MediaRow[] | undefined]
  if (!sessions || !lines || !mediaRows) throw new Error(`the MacWhisper transcript query failed (rc ${rc}): ${err}`)
  const media = new Map<string, { mic: string | null; app: string | null }>()
  for (const r of mediaRows) {
    const entry = media.get(r.meeting) ?? { mic: null, app: null }
    const file = MEDIA_FILE.test(r.filename) ? r.filename : null
    if (r.type === "meetingMicAudio") entry.mic = file
    else entry.app = file
    media.set(r.meeting, entry)
  }
  const bySession = new Map(sessions.map((s) => [s.session, s] as const))
  return due.flatMap((m) => {
    const s = m.session === null ? undefined : bySession.get(m.session)
    if (m.session !== null && !s) return []
    const mine = m.session === null
      ? []
      : lines
          .filter((l) => l.session === m.session)
          .sort((a, b) => a.orderIndex - b.orderIndex || a.startMs - b.startMs)
    const title = [s?.userTitle, m.title, m.calendarTitle, s?.aiTitle].map((t) => String(t ?? "").trim()).find(Boolean)
    const meeting: Meeting = {
      id: m.id,
      date: m.date,
      title: title ?? `${m.app} meeting`,
      app: m.app,
      durationS: typeof m.duration === "number" ? m.duration : null,
      summary: String(s?.summary ?? "").trim() || null,
      fullText: String(s?.fullText ?? "").trim(),
      lines: mine.map(({ speaker, startMs, text }) => ({ speaker, startMs, text })),
      touched: touchedMs(m),
      session: m.session ?? NO_SESSION,
      owner: ownerOf(mine.map((l) => l.speaker)),
      micFile: media.get(m.id.replaceAll("-", ""))?.mic ?? null,
      appFile: media.get(m.id.replaceAll("-", ""))?.app ?? null,
      calendarTitle: m.calendarTitle,
      speakers: "pending",
      unnamed: [],
      record: null,
    }
    return m.session === null || meeting.fullText || meeting.lines.length ? [meeting] : []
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

interface NoteInfo {
  path: string
  speakers: string | null
  session: string | null
  start: string | null
}

/** The notes on disk by meeting id, read from their frontmatter. */
function noteIndex(vault: string): Map<string, NoteInfo> {
  const index = new Map<string, NoteInfo>()
  for (const path of notes(vault)) {
    const text = readFileSync(join(vault, path), "utf8")
    const front = frontmatterOf(text)
    const id = /^source: macwhisper:([0-9a-f-]{36})$/m.exec(front)?.[1]
    if (!id) continue
    index.set(id, {
      path,
      speakers: /^speakers: (\w+)$/m.exec(front)?.[1] ?? null,
      session: /^session: (\w+)$/m.exec(front)?.[1] ?? null,
      start: /^start: (\S+)$/m.exec(front)?.[1] ?? null,
    })
  }
  return index
}

/** Replacing a note is for an untouched one: every commit to it is this export's, or fix's. */
function onlyExports(vault: string, path: string): boolean {
  const log = run(["git", "-C", vault, "log", "--no-color", "--format=%s", "--", path], 60_000)
  if (log.rc !== 0) throw new Error(`git log failed in ${vault}: ${log.out}`)
  return log.stdout.split("\n").filter(Boolean).every((s) => s === COMMIT_MESSAGE || s === CORRECT_MESSAGE)
}

/** A note the export wrote before the people keys: it has a `source:` line and no `people:`. */
const predates = (front: string) => /^source: macwhisper:/m.test(front) && !/^people: /m.test(front)

/** The labels a note's body names: its `**Name** [` turns, without the Others and Unknown turns that stand for no one. */
const bodyLabels = (text: string) => turnLabels(text).filter((l) => l !== "Others" && l !== "Unknown")

/** The people a note's body names; the owner, when known, is left out. */
function withPeople(text: string, owner: string | null): string {
  const who = attendees(bodyLabels(text), owner)
  const end = text.indexOf("\n---", 4)
  return `${text.slice(0, end)}\npeople: ${flowList(who.people)}\nunknown_speakers: ${who.unknown}\ntags: [meeting]${text.slice(end)}`
}

/** The people list without the names the `drop` test takes; the rest of the note stays. */
function withoutPeople(text: string, drop: (name: string) => boolean): string {
  const people = flowList(peopleOf(text).filter((p) => !drop(p)))
  return text.replace(/^people: .*$/m, () => `people: ${people}`)
}

type Rewrite = { path: string; before: string; after: string }

/** One commit for the rewritten notes and the folder note; a refusal puts every file back. */
function commitNotes(vault: string, rewrites: Rewrite[]): boolean {
  if (!rewrites.length) return true
  const folderNote = join(vault, FOLDER_NOTE)
  const before = existsSync(folderNote) ? readFileSync(folderNote, "utf8") : null
  for (const r of rewrites) writeFileSync(join(vault, r.path), r.after)
  writeFileSync(folderNote, renderFolderNote(vault))
  const commit = run([agw(), "vault", "write", ...rewrites.map((r) => r.path), FOLDER_NOTE, "--from-disk", "--message", COMMIT_MESSAGE, "--vault", vault, "--commit"], 400_000)
  if (commit.rc === 0) return true
  for (const r of rewrites) writeFileSync(join(vault, r.path), r.before)
  if (before === null) rmSync(folderNote, { force: true })
  else writeFileSync(folderNote, before)
  if (!commit.out.includes("VAULT_CAP_REACHED")) throw new Error(`agw vault write failed (rc ${commit.rc}), nothing kept: ${commit.out}`)
  console.log(`deferred: vault cap reached, ${rewrites.length} notes wait for the next run`)
  return false
}

const ownerMark = (id: string) => join(stateBase(), "owner-checked", id)

/** The note for this meeting already carries the owner rule: the export wrote it, or the repair checked it. */
function markOwner(id: string): void {
  mkdirSync(join(stateBase(), "owner-checked"), { recursive: true, mode: 0o700 })
  writeFileSync(ownerMark(id), "")
}

/** Once per meeting, the people rule: a note from before the people keys gets them, and a note listing its meeting's owner or a default label loses it. The owner is the one the export names from the MacWhisper labels; a meeting MacWhisper no longer holds gives a legacy note the body's labels and leaves any other note alone. A hand-edited note is kept. */
function repairPeople(vault: string, listed: Listed[]): void {
  const meetings = new Map(listed.map((m) => [m.id, m] as const))
  const todo = notes(vault).flatMap((path) => {
    const text = readFileSync(join(vault, path), "utf8")
    const id = /^source: macwhisper:([0-9a-f-]{36})$/m.exec(frontmatterOf(text))?.[1]
    if (!id || existsSync(ownerMark(id))) return []
    if (!predates(frontmatterOf(text)) && !peopleOf(text).length) return []
    return [{ path, id, text }]
  })
  if (!todo.length) return
  const owners = new Map(transcripts(todo.flatMap(({ id }) => meetings.get(id) ?? [])).map((m) => [m.id, m.owner] as const))
  const rewrites = todo.flatMap(({ path, id, text }): Rewrite[] => {
    const legacy = predates(frontmatterOf(text))
    if (!onlyExports(vault, path)) {
      if (legacy) console.log(`kept ${path}: edited by hand`)
      return []
    }
    const known = meetings.has(id)
    if (legacy) return [{ path, before: text, after: withPeople(text, known ? (owners.get(id) ?? null) : ownerOf(bodyLabels(text))) }]
    const owner = known ? (owners.get(id) ?? null) : null
    const drop = (name: string) => name === owner || DEFAULT_LABEL.test(name)
    if (!peopleOf(text).some(drop)) return []
    return [{ path, before: text, after: withoutPeople(text, drop) }]
  })
  if (!commitNotes(vault, rewrites)) return
  for (const { id } of todo) markOwner(id)
  if (rewrites.length) console.log(`people fixed in ${rewrites.length} notes`)
}

const vaultDir = () => process.env.MACWHISPER_VAULT ?? join(homedir(), "SourceRoot", "brain")
const agw = () => process.env.MACWHISPER_AGW ?? "agw"
const stateBase = () => process.env.MACWHISPER_STATE ?? join(homedir(), ".local", "state", "macwhisper-export")
const stateRoot = () => join(stateBase(), "meetings")
const stateDir = (id: string) => join(stateRoot(), id)

function privateDir(path: string): void {
  mkdirSync(path, { recursive: true, mode: 0o700 })
  chmodSync(path, 0o700)
}

interface Meta {
  /** When the folder's meeting was first exported: the 14 days count from here. */
  exportedAt: string
  session: string
  /** The voice library as the last flow saw it. */
  voices: string
  /** The voice-library names the flow was sent as --people. */
  joined: string[]
  /** `fix --absent`: the names whose voices the flow never gets (--exclude). */
  exclude?: string[]
  /** `fix --present`: the names the flow gets as --people instead of the Teams call's. */
  people?: string[]
}

function readMeta(dir: string): Meta | null {
  try {
    return JSON.parse(readFileSync(join(dir, "meta.json"), "utf8")) as Meta
  } catch {
    return null
  }
}

/** A folder's age: since its export, or its mtime when no meta.json says. */
const folderAge = (dir: string, now: number): number => {
  const meta = readMeta(dir)
  return now - (meta ? Date.parse(meta.exportedAt) : statSync(dir).mtimeMs)
}

/** The meeting's audio is kept while its folder holds meeting.json and is at most 14 days old. */
function keptAudio(id: string): boolean {
  const dir = stateDir(id)
  return existsSync(join(dir, "meeting.json")) && folderAge(dir, Date.now()) <= KEEP_MS
}

/** Stores a meeting's corrections in its meta.json; the folder keeps its export day. */
function correctMeta(dir: string, session: string, correction: Pick<Meta, "exclude" | "people">): void {
  const meta: Meta = readMeta(dir) ?? { exportedAt: new Date(statSync(dir).mtimeMs).toISOString(), session, voices: "", joined: [] }
  writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...meta, ...correction }))
}

/** Makes a kept meeting.json the flow's output. Folders exported before it was saved bare hold agw's whole `--format json` answer, the output under `output`. */
function unwrapFlow(file: string): void {
  const json = JSON.parse(readFileSync(file, "utf8")) as { output?: unknown }
  if (json.output === undefined) return
  writeFileSync(file, JSON.stringify(json.output))
  chmodSync(file, 0o600)
}

interface Library {
  /** Who is enrolled, with how many clips; null when the library cannot be read. */
  fingerprint: string | null
  names: string[]
}

let libraryMemo: Library | undefined
/** The voice library: its fingerprint and the names enrolled in it; none when it cannot be read. */
function voiceLibrary(): Library {
  if (libraryMemo) return libraryMemo
  const r = run([agw(), "audio", "voices", "list", "--format", "json", "--wait", "120"], 180_000)
  try {
    const people = (JSON.parse(r.stdout) as { output: { people: { name: string; clips: number }[] } }).output.people
    libraryMemo = {
      fingerprint: createHash("sha256").update(JSON.stringify(people.map((p) => [p.name, p.clips]).sort())).digest("hex").slice(0, 12),
      names: people.map((p) => p.name),
    }
  } catch {
    console.log(`voice library unreadable (rc ${r.rc}): ${r.out.slice(0, 200)}`)
    libraryMemo = { fingerprint: null, names: [] }
  }
  return libraryMemo
}

const voicesNow = (): string | null => voiceLibrary().fingerprint

/** The reader of the Teams cache: MACWHISPER_TEAMS (a program, given from and to) in tests, else teams-participants.ts on the MacBook. */
function readTeams(from: string, to: string): ReturnType<typeof run> {
  if (process.env.MACWHISPER_TEAMS) return run([process.env.MACWHISPER_TEAMS, from, to])
  // Teams' container needs Full Disk Access, which sshd lacks: `hc exec` runs the reader as a child of the MacBook's Herdr
  // core, which holds it (docs/tcc.md). The script goes over stdin, so the MacBook needs no checkout.
  const remote = `"$HOME/.local/bin/hc" exec -i --cwd /var/empty --timeout 240 /opt/homebrew/bin/bun run - '${from}' '${to}'`
  return run(["ssh", ...SSH_OPTS, HOST, remote], 300_000, readFileSync(join(import.meta.dir, "teams-participants.ts"), "utf8"))
}

/** Whether a Teams display name is the owner's: it carries every word of the owner label, in either order. */
function isOwner(person: string, owner: string): boolean {
  const words = person.toLowerCase().split(/[\s,]+/)
  return owner.toLowerCase().trim().split(/\s+/).every((word) => words.includes(word))
}

/** The one call the meeting is: the owner, when known, is in it and it covers at least half the recording. */
export function callFor(meeting: Pick<Meeting, "date" | "durationS" | "owner">, calls: TeamsCall[]): { call: TeamsCall } | { reason: string } {
  const from = utcMs(meeting.date)
  const length = Math.max(60, meeting.durationS ?? 0) * 1000
  const { owner } = meeting
  const covering = calls.filter(
    (c) => Math.min(from + length, Date.parse(c.end)) - Math.max(from, Date.parse(c.start)) >= length / 2 && (!owner || c.people.some((p) => isOwner(p, owner))),
  )
  const [call, second] = covering
  if (!call) return { reason: "no ended Teams call covers the recording" }
  if (second) return { reason: `${covering.length} Teams calls cover the recording` }
  return { call }
}

/**
 * The voice-library names of the people in a call, the owner left out: an alias (by display name) wins, else the given name
 * ("Last, First" or "First Last") when it is a library name. Each name once, in the call's order.
 */
export function mapPeople(people: string[], library: string[], aliases: Record<string, string>, owner: string | null): string[] {
  const known = new Map(library.map((name) => [name.toLowerCase(), name] as const))
  // One rule, on the name that would be sent: a library name that is a word of the owner label is the owner's. A colleague
  // who shares the owner's given name has another library name, through an alias.
  const own = new Set(owner?.toLowerCase().split(/\s+/))
  const names = people.flatMap((person) => {
    const aliased = aliases[person.trim().toLowerCase()]
    const given = (person.slice(person.indexOf(",") + 1).trim().split(/\s+/)[0] ?? "").toLowerCase()
    const name = aliased ? known.get(aliased.toLowerCase()) : known.get(given)
    return name && !own.has(name.toLowerCase()) ? [name] : []
  })
  return [...new Set(names)]
}

/** The alias file, `people.json` in the state folder: {"Teams display name": "LibraryName"}. Missing or unreadable is no aliases. */
function aliasesOf(): Record<string, string> {
  const file = join(stateBase(), "people.json")
  if (!existsSync(file)) return {}
  try {
    const json = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>
    const pairs = Object.entries(json).filter((entry): entry is [string, string] => typeof entry[1] === "string")
    return Object.fromEntries(pairs.map(([key, name]) => [key.trim().toLowerCase(), name.trim()]))
  } catch (error) {
    console.log(`people.json unreadable: ${error instanceof Error ? error.message : String(error)}`)
    return {}
  }
}

interface Joined {
  /** The voice-library names sent to the flow as --people; empty sends none. */
  people: string[]
  /** The line the run logs. */
  note: string
}

/**
 * Who joined the meeting's Teams call, as voice-library names. Nothing found is an empty list and its reason, never a guess;
 * a past call's people do not change, so a miss keeps the `kept` names the folder already holds.
 */
function joinedFor(m: Meeting, library: string[], kept: string[]): Joined {
  const miss = (reason: string): Joined =>
    kept.length ? { people: kept, note: `joined: ${reason}, kept the earlier names (${kept.join(", ")})` } : { people: [], note: `joined: none found (${reason})` }
  const from = utcMs(m.date)
  const r = readTeams(new Date(from).toISOString(), new Date(from + Math.max(60, m.durationS ?? 0) * 1000).toISOString())
  if (r.rc !== 0) return miss(`Teams cache unreadable (rc ${r.rc}): ${r.out.slice(0, 160)}`)
  let calls: TeamsCall[]
  try {
    calls = JSON.parse(r.stdout) as TeamsCall[]
  } catch {
    return miss("the Teams reader answered nothing usable")
  }
  const found = callFor(m, calls)
  if ("reason" in found) return miss(found.reason)
  const people = mapPeople(found.call.people, library, aliasesOf(), m.owner ?? null)
  if (!people.length) return miss(`${found.call.people.length} in the call, none in the voice library`)
  return { people, note: `joined: ${people.length} of ${found.call.people.length} in the Teams call are in the voice library (${people.join(", ")})` }
}

/** Fetches one of MacWhisper's media files into `dir`. */
function fetchMedia(remote: string, dir: string): "ok" | "unreachable" | "missing" {
  const local = join(dir, basename(remote))
  if (existsSync(local)) return "ok"
  const r = run([process.env.MACWHISPER_FILES ?? "macbook-file", "get", `${MEDIA}/${remote}`, dir], 300_000)
  if (r.rc !== 0 || !existsSync(local)) {
    rmSync(local, { force: true })
    console.log(`audio fetch failed (rc ${r.rc}): ${r.out.slice(0, 200)}`)
    // A file the MacBook does not have (or refuses) is final: its helper names it `reason: notfound` (exit 1) or exits 126. Every
    // other failure (a timeout, a failed copy) may pass.
    return r.rc === 126 || r.out.includes("reason: notfound") ? "missing" : "unreachable"
  }
  chmodSync(local, 0o600)
  return "ok"
}

type Flow = { kind: "ok"; turns: Line[]; unnamed: string[]; record: ModelRecord | null; joined: string[] } | { kind: "failed" } | { kind: "waiting" }

/** The speaker flow for one meeting. A run still going is "waiting": the same idempotency key picks it up next time. */
function runFlow(m: Meeting, voices: string): Flow {
  const { micFile, appFile } = m
  if (!micFile || !appFile) return { kind: "failed" }
  const dir = stateDir(m.id)
  privateDir(dirname(dir))
  privateDir(dir)
  const keep = new Set([basename(micFile), basename(appFile), "meta.json", "meeting.json"])
  for (const f of readdirSync(dir)) if (!keep.has(f)) rmSync(join(dir, f), { recursive: true, force: true })
  const mic = join(dir, basename(micFile))
  const app = join(dir, basename(appFile))
  try {
    for (const remote of [appFile, micFile]) {
      const got = fetchMedia(remote, dir)
      // A refused file is final and the note goes out as MacWhisper has it; any other failure waits, and the 24 h stale check bounds it.
      if (got === "unreachable") return { kind: "waiting" }
      if (got === "missing") {
        // Meta marks the flow as tried: a pending note without it is rerun when its second track appears.
        if (!readMeta(dir)) writeFileSync(join(dir, "meta.json"), JSON.stringify({ exportedAt: new Date().toISOString(), session: m.session, voices, joined: [] } satisfies Meta))
        return { kind: "failed" }
      }
    }
    const prev = readMeta(dir)
    const joined = prev?.people ? { people: prev.people, note: "joined: set by fix (" + prev.people.join(", ") + ")" } : joinedFor(m, voiceLibrary().names, prev?.joined ?? [])
    console.log(joined.note)
    const exclude = prev?.exclude ?? []
    const peopleFlag = joined.people.length ? ["--people", joined.people.join(",")] : []
    const excludeFlag = exclude.length ? ["--exclude", exclude.join(",")] : []
    const wait = flowWaitS(m.durationS)
    const flow = run(
      [
        agw(), "audio", "meeting", "--mic", mic, "--app", app, ...(m.owner ? ["--owner", m.owner] : []), ...peopleFlag, ...excludeFlag,
        "--format", "json", "--wait", String(wait), "--idempotency-key", `mw-${m.id}-${m.session}-${voices || "none"}${peopleFlag.length ? `-${joined.people.join("-")}` : ""}${exclude.length ? `-x-${exclude.join("-")}` : ""}`,
      ],
      (wait + 120) * 1000,
    )
    if (flow.rc === 10) return { kind: "waiting" }
    // fix may have stored a correction while this flow ran: keep the stored one, not the copy read before the flow.
    const latest = readMeta(dir)
    writeFileSync(join(dir, "meta.json"), JSON.stringify({ exportedAt: prev && prev.session === m.session ? prev.exportedAt : new Date().toISOString(), session: m.session, voices, joined: joined.people, ...(latest?.exclude && { exclude: latest.exclude }), ...(latest?.people && { people: latest.people }) } satisfies Meta))
    if (flow.rc !== 0) {
      console.log(`speaker flow failed (rc ${flow.rc}): ${flow.out.slice(0, 300)}`)
      return { kind: "failed" }
    }
    try {
      const parsed = JSON.parse(flow.stdout) as { status?: string; output?: { turns?: { speaker: string; start: number; text: string }[]; record?: unknown } }
      const turns = (parsed.output?.turns ?? [])
        .filter((t) => t.text.trim())
        .map((t) => ({ speaker: t.speaker, startMs: Math.round(t.start * 1000), text: t.text }))
        .sort((a, b) => a.startMs - b.startMs)
      if (parsed.status !== "done" || !turns.length) throw new Error(`status ${parsed.status}, ${turns.length} turns`)
      writeFileSync(join(dir, "meeting.json"), JSON.stringify(parsed.output))
      chmodSync(join(dir, "meeting.json"), 0o600)
      const raw = parsed.output?.record
      const record = recordOf(raw)
      if (raw !== undefined && raw !== null && !record) console.log("speaker flow's record is empty or not usable: MacWhisper's summary stays")
      return {
        kind: "ok",
        turns,
        unnamed: [...new Set(turns.map((t) => t.speaker).filter((s) => UNNAMED.test(s)))],
        record,
        joined: joined.people,
      }
    } catch (error) {
      console.log(`speaker flow answered nothing usable: ${error instanceof Error ? error.message : String(error)}`)
      return { kind: "failed" }
    }
  } finally {
    rmSync(mic, { force: true })
  }
}

/** Removes the folders nothing needs: 14 days after the export, named or not; a folder with no note yet gets a day. */
function purge(index: Map<string, NoteInfo>, now: number): void {
  const root = stateRoot()
  if (!existsSync(root)) return
  for (const id of readdirSync(root)) {
    const dir = join(root, id)
    const limit = index.has(id) ? KEEP_MS : 24 * 3_600_000
    if (folderAge(dir, now) > limit) rmSync(dir, { recursive: true, force: true })
  }
}

function main(only?: string, correct = false): void {
  const vault = vaultDir()
  const base = stateBase()
  let now = Date.now()
  // `name` runs beside the schedule: it neither reads nor consumes the bell.
  const bell = only ? null : savedAt(join(base, "bell"))
  const previous = savedAt(join(base, "lastrun"))
  const rung = bell !== null && (previous === null || bell > previous)
  if (!only) {
    console.log(`trigger=${rung ? "bell" : "poll"}`)
    mkdirSync(base, { recursive: true, mode: 0o700 })
    writeFileSync(join(base, "lastrun"), `${new Date(now).toISOString()}\n`)
  }
  purge(noteIndex(vault), now)
  let listed = listMeetings()
  if (!only) repairPeople(vault, listed)
  const done = exported(vault)
  // The bell can come seconds after a meeting's last edit: the run it started waits out the rest of the 60 s, not the poll.
  if (rung) {
    const waits = listed.filter((m) => !done.has(m.id) && touchedMs(m) < (bell as number)).map((m) => touchedMs(m) + BELL_SETTLE_MS - now)
    const wait = Math.max(0, ...waits.filter((w) => w > 0 && w <= BELL_SETTLE_MS))
    if (wait > 0) {
      console.log(`waiting ${Math.ceil(wait / 1000)}s for a rung meeting to settle`)
      Bun.sleepSync(wait)
      now = Date.now()
      listed = listMeetings()
    }
  }
  const index = noteIndex(vault)
  const exportedCount = listed.filter((m) => done.has(m.id)).length
  const settled = (m: Listed) => now - touchedMs(m) >= settleMs(touchedMs(m), bell)
  const mine = listed.filter((m) => !only || m.id === only)
  const due = mine.filter((m) => !done.has(m.id) && settled(m))
  const again = mine.filter((m) => {
    const note = index.get(m.id)
    if (!done.has(m.id) || !note) return false
    if (correct) return onlyExports(vault, note.path)
    if (!settled(m)) return false
    // A note the speaker flow wrote keeps its text when a MacWhisper session appears or changes; a note from before the
    // `session:` key is replaced once, as before.
    const flowWrote = note.speakers === "named" || note.speakers === "partial"
    const newer = (m.session ?? NO_SESSION) !== note.session && (note.session === null || !flowWrote)
    if (!newer) {
      const meta = readMeta(stateDir(m.id))
      // A pending note the flow never ran for (no meta: a second track was missing) is redone once both tracks are there, within the audio keep window.
      const tracksArrived = note.speakers === "pending" && !meta && m.media === 1 && (only || now - utcMs(m.date) <= KEEP_MS)
      // A library change reruns a meeting dated at most 14 days ago, the length of the audio keep window; `name` names that meeting itself.
      const library = note.speakers === "named" || !meta || !(only || now - utcMs(m.date) <= KEEP_MS) ? null : voicesNow()
      if (!tracksArrived && (library === null || library === meta?.voices)) return false
    }
    if (onlyExports(vault, note.path)) return true
    console.log(`kept ${note.path}: edited by hand`)
    return false
  })
  if (correct && only && !again.length) throw new Error("the note was not redone: MacWhisper no longer lists this meeting with a finished transcript")
  const patch: { id: string; path: string; meeting: Listed }[] = []
  let gone = 0
  let edited = 0
  const rows = new Map(listed.map((m) => [m.id, m] as const))
  for (const [id, note] of only ? [] : index) {
    if (note.start !== null) continue
    const meeting = rows.get(id)
    if (!meeting) gone++
    else if (!onlyExports(vault, note.path)) {
      console.log(`kept ${note.path}: edited by hand`)
      edited++
    } else patch.push({ id, path: note.path, meeting })
  }
  const logTiming = (added: number) => {
    if (added || gone || edited) console.log(`timing keys: ${added} added, ${gone} left (meeting gone from the MacBook), ${edited} left (edited by hand)`)
  }
  const exporting = due.length > 0 || again.length > 0
  if (!exporting) {
    const settling = listed.length - exportedCount
    console.log(`nothing new: ${listed.length} meetings, ${settling ? `${settling} still settling` : "all exported"}`)
    if (!patch.length) return logTiming(0)
  }
  const meetings = exporting ? transcripts([...due, ...again]) : []
  const replacing = new Set(again.map((m) => m.id))
  const items: Item[] = []
  // A replacement whose note would not change keeps the note it has, and is no commit.
  const unchanged = new Set<string>()
  let flows = 0
  for (const m of meetings) {
    const replace = replacing.has(m.id)
    if (m.micFile && m.appFile) {
      if (flows >= MAX_FLOWS) continue
      flows++
      const flow = runFlow(m, voicesNow() ?? "")
      if (flow.kind === "waiting") continue
      if (flow.kind === "ok") {
        m.lines = flow.turns
        m.unnamed = flow.unnamed
        m.record = flow.record
        m.joined = flow.joined
        m.speakers = flow.unnamed.length ? "partial" : "named"
      }
    }
    // Without a session the speaker flow is the note's only text: no flow, no note; the next run retries.
    if (m.session === NO_SESSION && m.speakers === "pending") continue
    // A replacement that got no better flow keeps the note it has.
    if (replace && m.speakers === "pending" && m.session === index.get(m.id)?.session) continue
    const existing = replace ? index.get(m.id)?.path : undefined
    if (existing && renderNote(m) === readFileSync(join(vault, existing), "utf8")) {
      unchanged.add(m.id)
      continue
    }
    items.push({ meeting: m, path: replace ? (index.get(m.id)?.path ?? null) : null })
  }
  const { batch, paths: notePaths, undo: undoNotes } = writeNotes(vault, items)
  // A note replaced in this run already carries the keys.
  const rewritten = new Set(batch.map((i) => i.meeting.id))
  const timing = addTimingKeys(vault, patch.filter((p) => !rewritten.has(p.id)), MAX_NOTES - batch.length)
  edited += timing.undated
  // One commit for both: the vault port allows few records commits a day.
  const paths = [...notePaths, ...timing.paths]
  const undo = () => {
    undoNotes()
    timing.undo()
  }
  let wrote: string[] = []
  let added = 0
  if (paths.length) {
    const commit = run([agw(), "vault", "write", ...paths, "--from-disk", "--message", correct ? CORRECT_MESSAGE : COMMIT_MESSAGE, "--vault", vault, "--commit"], 400_000)
    if (commit.rc === 0) {
      wrote = batch.map((i) => i.meeting.id)
      for (const id of wrote) markOwner(id)
      added = timing.paths.length
      for (const p of paths) console.log(`wrote ${p}`)
      purge(noteIndex(vault), Date.now())
    } else {
      undo()
      if (!commit.out.includes("VAULT_CAP_REACHED")) throw new Error(`agw vault write failed (rc ${commit.rc}), nothing kept: ${commit.out}`)
      console.log(`deferred: vault cap reached, ${exporting ? `${due.length} meetings wait` : `${timing.paths.length} notes wait for their timing keys`}`)
    }
  }
  if (correct && only && !wrote.includes(only) && !unchanged.has(only)) throw new Error("the note was not redone: its speaker flow did not finish, or the vault deferred the commit (the lines above say which)")
  logTiming(added)
  // A due meeting with no transcript is waiting too: it reaches the stale check instead of staying silent.
  const waiting = due.filter((m) => !wrote.includes(m.id))
  const unflowed = waiting.filter((m) => m.session === null).length
  if (unflowed) console.log(`${unflowed} sessionless ${unflowed === 1 ? "meeting waits" : "meetings wait"} for a finished speaker flow; the next run retries`)
  const replaced = again.filter((m) => wrote.includes(m.id)).length
  if (wrote.length) {
    console.log(
      `exported ${wrote.length - replaced} of ${due.length} due meetings in one commit${replaced ? `, replaced ${replaced} notes` : ""}${waiting.length ? `, ${waiting.length} left for the next run` : ""}`,
    )
  } else if (exporting && !meetings.length) console.log(`nothing new: ${listed.length} meetings, no due one has a transcript`)
  else if (unchanged.size) console.log("unchanged: " + unchanged.size + " note(s) already say what the flow gave")
  else if (exporting && !items.length) console.log(`waiting: ${meetings.length} meetings for the speaker flow or their audio`)
  const stale = waiting.filter((m) => now - touchedMs(m) >= STALE_MS)
  if (stale.length) throw new Error(`${stale.length} finished meetings older than 24 hours still not exported`)
}

/** `name <meeting-id> <label> <name>`: enrolls the voice, then redoes the meeting's note from the kept app track. */
function nameVoice(args: string[]): void {
  if (args[0] === "--help" || args[0] === "-h") return console.log(USAGE)
  const [id, label, name] = args
  if (args.length !== 3 || !id || !label || !name || !MEETING_ID.test(id)) {
    console.error(USAGE)
    process.exit(2)
  }
  const meeting = join(stateDir(id), "meeting.json")
  if (!keptAudio(id)) {
    console.error("audio no longer kept; name the voice from a newer meeting")
    process.exit(1)
  }
  unwrapFlow(meeting)
  const named = run([agw(), "audio", "voices", "name", meeting, label, name, "--commit", "--format", "json", "--wait", "300"], 420_000)
  if (named.rc !== 0) throw new Error(`agw audio voices name failed (rc ${named.rc}): ${named.out}`)
  console.log(`named ${label} as ${name}`)
  main(id)
}

/** The names of a comma list; null when one of them is not a name a person can have. */
function namesOf(list: string): string[] | null {
  const names = list.split(",").map((n) => n.trim())
  return names.every((n) => PERSON.test(n)) ? names : null
}

interface FixArgs {
  id: string
  absent: string[] | null
  present: string[] | null
  labels: { label: string; name: string }[]
}

/** The arguments of `fix`: the meeting, then flag and value pairs; null for anything else, or when nothing is to be fixed. */
function fixArgs(args: string[]): FixArgs | null {
  const [id, ...flags] = args
  if (!id || !MEETING_ID.test(id)) return null
  const out: FixArgs = { id, absent: null, present: null, labels: [] }
  for (let i = 0; i < flags.length; i += 2) {
    const flag = flags[i]
    const value = flags[i + 1]
    if (value === undefined) return null
    if (flag === "--label") {
      const eq = value.indexOf("=")
      const name = value.slice(eq + 1)
      if (eq < 1 || !PERSON.test(name)) return null
      out.labels.push({ label: value.slice(0, eq), name })
      continue
    }
    const names = namesOf(value)
    if (!names || (flag !== "--absent" && flag !== "--present")) return null
    if (flag === "--absent") out.absent = names
    else out.present = names
  }
  return out.absent || out.present || out.labels.length ? out : null
}

function fail(message: string): never {
  console.error(message)
  process.exit(1)
}

/** `fix <meeting-id>`: stores who is in the meeting, enrolls the labels given, and redoes the note from the kept audio, fully named or not. */
function fixMeeting(args: string[]): void {
  if (args[0] === "--help" || args[0] === "-h") return console.log(FIX_USAGE)
  const fix = fixArgs(args)
  if (!fix) {
    console.error(FIX_USAGE)
    process.exit(2)
  }
  if (!keptAudio(fix.id)) fail("audio no longer kept: a meeting's folder is kept 14 days after its export")
  const vault = vaultDir()
  const note = noteIndex(vault).get(fix.id)
  if (!note || !exported(vault).has(fix.id)) fail("no exported note for this meeting; nothing to correct")
  if (!onlyExports(vault, note.path)) fail("kept " + note.path + ": edited by hand; not corrected")
  if (!listMeetings().some((m) => m.id === fix.id)) fail("MacWhisper no longer lists this meeting with a finished transcript; nothing corrected")
  const dir = stateDir(fix.id)
  correctMeta(dir, note.session ?? "", { ...(fix.absent && { exclude: fix.absent }), ...(fix.present && { people: fix.present }) })
  const meeting = join(dir, "meeting.json")
  unwrapFlow(meeting)
  for (const { label, name } of fix.labels) {
    const named = run([agw(), "audio", "voices", "name", meeting, label, name, "--commit", "--format", "json", "--wait", "300"], 420_000)
    if (named.rc !== 0) throw new Error("agw audio voices name failed for " + label + " (rc " + named.rc + "): " + named.out)
    console.log("named " + label + " as " + name)
  }
  main(fix.id, true)
}

if (import.meta.main) {
  try {
    const [command, ...rest] = process.argv.slice(2)
    if (command === "name") nameVoice(rest)
    else if (command === "fix") fixMeeting(rest)
    else if (command === undefined) main()
    else {
      console.error([USAGE, FIX_USAGE].join("\n"))
      process.exit(2)
    }
  } catch (error) {
    if (error instanceof Skipped) console.log(`skipped: ${error.message}`)
    else {
      console.error(error instanceof Error ? error.message : String(error))
      process.exit(1)
    }
  }
}
