#!/usr/bin/env bun
// macwhisper-export — MacWhisper's recorded meetings on the MacBook into the vault's Records/Meetings (every 10 minutes, under jobrun).
// Read-only queries on the MacBook's live database over `ssh iumac`; nothing is copied. A run with nothing due is one ssh call. A due
// meeting (its recording has ended and no edit to its session is younger than 10 minutes; a meeting with no finished session is due
// too) gets a second call for its transcript. One note per due meeting, the folder note rebuilt, ONE commit through `agw vault write`
// (the vault port allows 3 records commits a day). A MacBook that does not answer is "skipped", exit 0.
//
// A note is written once: a meeting counts as exported when its `source:` line is anywhere in git history, so a note the owner deleted
// does not come back, and one a killed run left uncommitted is written again and committed (a killed redo is first restored to HEAD). `name` and `fix` are the only manual redo, and a `speakers: pending` note is also redone by the retry above;
// both only of a note nobody edited (every commit to it is this export's or fix's; an uncommitted edit counts too).
// A bell rings it early: mini-apps' POST /_hooks/macwhisper (MacWhisper's custom webhook, body discarded unread) writes the time
// to <state>/bell and kickstarts this job. A meeting last edited before the bell is finished, so it is due after 60 s instead of
// 10 minutes. Every run logs `trigger=bell` or `trigger=poll`; the 10-minute poll stays as the backstop for a bell that never came.
// Speakers: the MacWhisper lines are one per track and cannot tell attendees apart, so each due meeting's two audio files are
// fetched from the MacBook (`macbook-file get`) into a private state folder and sent through `agw audio meeting`, which returns
// named, interleaved turns (enrolled voices by name, the rest "Speaker <n>"). The owner is the mic track, named by MEETING_OWNER_NAME
// (default Johannes) and sent as `--owner`; `--people` are the voice-library names of who joined the meeting's Teams call (read from
// Microsoft 365 through `epx teams calls`, on this host). The mic file is deleted right after the flow; the app track and the flow's JSON stay 14 days after
// the export. A flow that fails leaves the note as MacWhisper has it (`speakers: pending`), and the scheduled runs retry it while nobody has edited
// the note: up to MAX_FLOW_ATTEMPTS flows in all, counted in the folder's meta.json; a retry gets a key of its own, since the failed run's
// key would answer with its failure again. A meeting with no finished MacWhisper session has no such text, so its note waits for a flow
// that works: the next run retries, and after MAX_FLOW_ATTEMPTS failures one flow a day does.
// `name <meeting-id> <label> <name>` enrolls a voice and redoes the note;
// `fix <meeting-id> --absent A,B --present C,D --label X=Name` stores who is in the meeting (sent as --exclude and --people) and redoes it.
//
// A note's frontmatter: `start` (the UTC instant), `durationMin`, `unnamed` (the Speaker labels), `app`, `people` (the named
// speakers, the owner left out), `tags`, `joined` (the people sent as `--people`), `attendees` (everyone in the matched Teams call,
// owner included, by voice-library name where one maps, else display name), `record`, `source`, `speakers`, `session`.
// A note whose speaker flow returned a record (`record: model`) carries that record's Summary, Decisions and Actions in place of
// MacWhisper's summary. <state>/reached holds the time the MacBook last answered: a missing note then means "not recorded", not "away".
//
// Test seams: MACWHISPER_SSH (it gets the SQL on stdin), MACWHISPER_AGW and MACWHISPER_FILES (macbook-file) replace the
// programs, MACWHISPER_VAULT the vault, MACWHISPER_STATE the state directory, MACWHISPER_BELL_SETTLE_MS the 60 s,
// MACWHISPER_TEAMS (given `teams calls --from <iso> --to <iso>`, prints the calls) `epx`.
import { createHash } from "node:crypto"
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, rmdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { basename, dirname, join } from "node:path"

/** One call of `epx teams calls`: who joined, and the calendar's subject and invitees (none for an ad-hoc call). */
export interface TeamsCall {
  start: string
  end: string
  people: string[]
  subject?: string | null
  invitees?: { name: string; email: string; response: string }[]
}

const HOST = "iumac"
const DIR = "Records/Meetings"
const FOLDER_NOTE = `${DIR}/Meetings.md`
const COMMIT_MESSAGE = "records: meetings export"
/** The commit of a note `name` or `fix` redid: an untouched note has only this and the export's commits. */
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
const USAGE = "usage: bun scripts/macwhisper-export.ts name <meeting-id> <label> <name>"
/** `agw vault write` takes 50 paths: 49 notes and the folder note. A longer backlog goes to the next run. */
const MAX_NOTES = 49
/** A meeting is due once no edit to its session is younger than this; after a bell, BELL_SETTLE_MS. */
const SETTLE_MS = 10 * 60_000
const BELL_SETTLE_MS = Math.max(1, Number(process.env.MACWHISPER_BELL_SETTLE_MS) || 60_000)
/** A history read takes under a second on a quiet host and over a minute on an overloaded one. */
const GIT_TIMEOUT_MS = 5 * 60_000
/** How far the Teams window reaches past the recording: a call can start before it and end after it. */
const TEAMS_PAD_MS = 10 * 60_000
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
/** A diarized label the voice library did not name; the default labels are not people either. */
const UNNAMED = /^Speaker \d+$/
const DEFAULT_LABEL = /^(Attendees|Microphone|Speaker \d+)$/
/** Speaker flows per run: each is paid and takes minutes. A longer backlog goes to the next run. */
const MAX_FLOWS = 3
/** Flows for a meeting, the first included, before a `speakers: pending` note stops being retried and a sessionless meeting with no note backs off to one a day. */
export const MAX_FLOW_ATTEMPTS = 3
const BACKOFF_MS = 24 * 3_600_000
/** agw's wait per flow: about 3 s per audio minute, from 2 min to 8 min, so three flows stay inside the grader's window (3 x the 10 min cadence). A flow still going is picked up by the next run (same idempotency key). */
export function flowWaitS(durationS: number | null): number {
  return Math.min(480, Math.max(120, Math.ceil(((durationS ?? 0) / 60) * 3)))
}
/** How long the app track and the flow's JSON stay after the export. */
const KEEP_MS = 14 * 24 * 3_600_000
const COLUMNS: Record<string, string[]> = {
  recordedmeeting: ["id", "date", "title", "matchedCalendarTitle", "appName", "duration", "dateDeleted"],
  session: ["id", "recordedMeetingID", "dateCreated", "dateUpdated", "dateRetranscribed", "userChosenTitle", "aiTitle", "aiSummary", "fullText", "dateDeleted", "isTransient", "isBeingRetranscribed", "isIncomingLiveStream", "transcriptionDidSucceed"],
  transcriptline: ["sessionId", "speakerID", "start", "orderIndex", "text"],
  speaker: ["id", "name"],
  mediafile: ["filename", "type", "recordedMeetingID"],
}

export type Speakers = "named" | "partial" | "pending"
export interface Line { speaker: string | null; startMs: number; text: string }
export interface ModelAction { text: string; owner: string | null }
/** The speaker flow's record of a meeting: a summary, its decisions and its actions. */
/** `title`: the record step's short title, for a note MacWhisper gave none (agw may not return one yet). */
export interface ModelRecord { summary: string; decisions: string[]; actions: ModelAction[]; title: string | null }

export interface Meeting {
  id: string
  /** UTC, as MacWhisper stores it: `2026-11-30 09:45:12.179`. */
  date: string
  title: string
  /** Whether the title is the owner's, MacWhisper's or the calendar's; else the Teams call's subject replaces it. */
  titled: boolean
  app: string
  durationS: number | null
  summary: string | null
  fullText: string
  lines: Line[]
  /** The newest finished session's id (hex), or NO_SESSION: the note's `session:` key. */
  session: string
  /** The voice-library names of the Teams call's people sent to the flow; set once the flow ran. */
  joined?: string[]
  /** Everyone in the meeting's Teams call, the owner included: the library name where one maps, else the display name. */
  attendees?: string[]
  /** The two audio files, relative to MacWhisper's media folder; null when it holds none. */
  micFile: string | null
  appFile: string | null
  speakers: Speakers
  /** The labels the flow left unnamed, in order of appearance. */
  unnamed: string[]
  record: ModelRecord | null
}

/** One row of the meeting list: the meeting's newest finished session, null when it has none. */
interface Listed {
  id: string; date: string; title: string | null; calendarTitle: string | null; app: string; duration: number | null
  session: string | null; created: string | null; updated: string | null; retranscribed: string | null; micFile: string | null; appFile: string | null
}

interface ColumnRow { table: string; column: string }
interface SessionRow { session: string; userTitle: string | null; aiTitle: string | null; summary: string | null; fullText: string | null }
interface LineRow extends Line { session: string; orderIndex: number }

/** A session the export reads: one still recording or transcribing waits for a later run. */
const finished = (alias: string) =>
  `${alias}.dateDeleted IS NULL AND ${alias}.isTransient = 0 AND ${alias}.isBeingRetranscribed = 0 AND ${alias}.isIncomingLiveStream = 0 AND ${alias}.transcriptionDidSucceed = 1`
const COLUMN_SQL = `SELECT json_group_array(json_object('table', t, 'column', c)) FROM (${Object.keys(COLUMNS)
  .map((t) => `SELECT '${t}' AS t, name AS c FROM pragma_table_info('${t}')`)
  .join(" UNION ALL ")});`
/** The file of a meeting's audio track of one type, as MacWhisper's media table names it. */
const media = (type: string) => `(SELECT filename FROM mediafile f WHERE f.recordedMeetingID = m.id AND f.type = '${type}')`
/** Every recorded meeting with its newest finished session when it has one. One with none is due only once it has both audio tracks and a duration (one still recording has no duration). */
const LIST_SQL =
  "SELECT json_group_array(json_object('id', id, 'date', date, 'title', title, 'calendarTitle', calendarTitle, 'app', app, 'duration', duration, " +
  "'session', session, 'created', created, 'updated', updated, 'retranscribed', retranscribed, 'micFile', micFile, 'appFile', appFile)) FROM " +
  "(SELECT lower(hex(m.id)) AS id, m.date AS date, m.title AS title, m.matchedCalendarTitle AS calendarTitle, m.appName AS app, m.duration AS duration, " +
  "NULLIF(hex(s.id), '') AS session, s.dateCreated AS created, s.dateUpdated AS updated, s.dateRetranscribed AS retranscribed, " +
  `${media("meetingMicAudio")} AS micFile, ${media("meetingAppAudio")} AS appFile FROM recordedmeeting m LEFT JOIN session s ON s.recordedMeetingID = m.id AND ` +
  `${finished("s")} AND s.dateCreated = (SELECT MAX(f.dateCreated) FROM session f WHERE f.recordedMeetingID = m.id AND ${finished("f")}) ` +
  "WHERE m.dateDeleted IS NULL) WHERE session IS NOT NULL OR (duration IS NOT NULL AND micFile IS NOT NULL AND appFile IS NOT NULL);"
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

/** The mic track's speaker: MEETING_OWNER_NAME, as agw's `audio meeting --owner` takes it. */
const ownerName = (): string => process.env.MEETING_OWNER_NAME?.trim() || "Johannes"

/** The people a meeting names: its speaker labels in order of first turn, without the owner and the default labels. */
const peopleIn = (labels: string[]): string[] => [...new Set(labels)].filter((l) => !DEFAULT_LABEL.test(l) && !isOwner(l, ownerName()))

/** A YAML flow list of quoted strings: `[]` or `["Ada", "Bea"]`. */
const flowList = (items: string[]) => `[${items.map((i) => JSON.stringify(i)).join(", ")}]`

/** A note's frontmatter: the text before its closing fence. */
const frontmatterOf = (text: string) => text.slice(0, Math.max(0, text.indexOf("\n---", 4)))

/** The people a note's frontmatter lists; none when the key is absent or not a list of strings (a hand-edited list must not stop the export). */
function peopleOf(text: string): string[] {
  try {
    const parsed: unknown = JSON.parse(/^people: (\[.*\])$/m.exec(frontmatterOf(text))?.[1] ?? "[]")
    return Array.isArray(parsed) ? parsed.filter((p): p is string => typeof p === "string") : []
  } catch {
    return []
  }
}

const minutesOf = (durationS: number | null) => (durationS ? Math.max(1, Math.round(durationS / 60)) : null)

/** One line of record text: a bullet cannot hold a break, and a wikilink would be dead in the vault. */
const oneLine = (text: string) => inert(text.replace(/\s+/g, " ").trim())

/** One bullet per item; "- none stated" for an empty list. */
const bullets = (items: string[]) => (items.length ? items.map((i) => `- ${i}`) : ["- none stated"])

const section = (title: string, body: string[]) => [`## ${title}`, "", ...body, ""]

/** The record's Summary, Decisions and Actions; without a record, MacWhisper's summary as it was. */
function summaryBlock(m: Meeting): string[] {
  const r = m.record
  if (!r) return m.summary ? section("Summary", [inert(m.summary)]) : []
  return [
    ...section("Summary", [inert(r.summary) || "none stated"]),
    ...section("Decisions", bullets(r.decisions.map(oneLine))),
    ...section("Actions", bullets(r.actions.map((a) => `[ ] ${oneLine(a.text)}${a.owner ? ` (${oneLine(a.owner)})` : ""}`))),
  ]
}

function actionOf(value: unknown): ModelAction | null {
  const { text, owner } = (value ?? {}) as { text?: unknown; owner?: unknown }
  if (typeof text !== "string" || (owner != null && typeof owner !== "string")) return null
  return { text: text.trim(), owner: owner?.trim() || null }
}

/** The flow's record when it has a string summary and lists of strings and actions; anything else is no record. An empty record says nothing: MacWhisper's summary stays. */
function recordOf(value: unknown): ModelRecord | null {
  const { summary, decisions, actions, title } = (value ?? {}) as { summary?: unknown; decisions?: unknown; actions?: unknown; title?: unknown }
  if (typeof summary !== "string" || !Array.isArray(decisions) || !Array.isArray(actions)) return null
  const owned = actions.map(actionOf)
  if (!decisions.every((d) => typeof d === "string") || owned.includes(null)) return null
  const record = {
    summary: summary.trim(),
    decisions: (decisions as string[]).map((d) => d.trim()).filter(Boolean),
    actions: (owned as ModelAction[]).filter((a) => a.text),
    title: (typeof title === "string" && title.trim()) || null,
  }
  return record.summary || record.decisions.length || record.actions.length ? record : null
}

export function renderNote(m: Meeting): string {
  const when = local(m.date)
  const minutes = minutesOf(m.durationS)
  const facts = [`${when.day} ${when.time}`, m.app, ...(minutes ? [`${minutes} min`] : [])]
  return [
    "---",
    `title: ${JSON.stringify(m.title)}`,
    `date: ${when.day}`,
    `start: ${new Date(utcMs(m.date)).toISOString().replace(/\.\d{3}Z$/, "Z")}`,
    ...(minutes ? [`durationMin: ${minutes}`] : []),
    `unnamed: ${flowList(m.unnamed)}`,
    ...(m.app ? [`app: ${JSON.stringify(m.app)}`] : []),
    `people: ${flowList(peopleIn(m.lines.flatMap((l) => (l.speaker ? [l.speaker] : []))))}`,
    "tags: [meeting]",
    ...(m.joined?.length ? [`joined: ${flowList(m.joined)}`] : []),
    ...(m.attendees?.length ? [`attendees: ${flowList(m.attendees)}`] : []),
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

/** The meetings with a `source:` line anywhere in the vault's git history. */
function exported(vault: string): Set<string> {
  const history = run(["git", "-C", vault, "log", "--no-color", "--format=", "-p", "-G^source: macwhisper:", "--", DIR], GIT_TIMEOUT_MS)
  if (history.rc !== 0) throw new Error(`git log failed in ${vault} (${why(history)})`)
  return new Set([...history.out.matchAll(/^\+source: macwhisper:([0-9a-f-]{36})$/gm)].map((m) => m[1] as string))
}

export function renderFolderNote(vault: string): string {
  const items = notes(vault)
    .map((p) => ({ name: p.slice(p.lastIndexOf("/") + 1, -3), people: peopleOf(readFileSync(join(vault, p), "utf8")) }))
    .sort((a, b) => (a.name < b.name ? 1 : -1))
    .map(({ name, people }) => {
      const [, day, title] = /^(\d{4}-\d{2}-\d{2}) \d{4} (.*)$/.exec(name) ?? [, "", name]
      return `- [[${name}|${title}]]${day ? ` — ${day}` : ""}${people.length ? ` — ${people.map(inert).join(", ")}` : ""}`
    })
  return ["---", "title: Meetings", "tags: [meeting]", "---", "", "# Meetings", "", "Recorded meetings, exported from MacWhisper.", "", ...items, ""].join("\n")
}

/** A note to write: the vault path of the one to replace, null for a meeting not exported yet. */
interface Item { meeting: Meeting; path: string | null }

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

/** Who the agw calls are for: agw's host reads AGW_CALLER into its usage records (agent-workflows packages/cli/src/host.ts). */
const CALLER = "macwhisper-export"

type Run = { rc: number; killed: boolean; stdout: string; stderr: string; out: string }

/** `out` is stdout and stderr, for matching a marker only: a message about a failed command takes `why`. */
function run(cmd: string[], timeout = 120_000, stdin?: string): Run {
  const env = cmd[0] === agw() ? { ...process.env, AGW_CALLER: CALLER } : process.env
  const p = Bun.spawnSync(cmd, { stdin: stdin === undefined ? "ignore" : new TextEncoder().encode(stdin), stdout: "pipe", stderr: "pipe", timeout, env, maxBuffer: 256 * 1024 * 1024 })
  const stdout = p.stdout.toString()
  const stderr = p.stderr.toString()
  return { rc: p.exitCode ?? 1, killed: p.exitCode === null, stdout, stderr, out: `${stdout}${stderr}`.trim() }
}

/** A failed command for a message: exit code, whether it was killed, the first lines of stderr. Never stdout: it can hold note text, and this job's output is a log. */
function why(r: Run): string {
  const err = r.stderr.trim().split("\n").slice(0, 3).join(" | ").slice(0, 300)
  return `rc ${r.rc}${r.killed ? ", killed" : ""}${err ? `: ${err}` : ""}`
}

class Skipped extends Error {}

/** Runs the statements on the MacBook, one ssh call. Each answers one JSON line, in order; a failing one leaves its line out. */
function ask(statements: string[]): { answers: unknown[]; err: string } {
  const r = run(
    [process.env.MACWHISPER_SSH ?? "ssh", ...SSH_OPTS, HOST, `sqlite3 -readonly -list -noheader "${DB}"`],
    60_000,
    statements.map((s) => `${s}\n`).join(""),
  )
  // ssh's own 255, and the 69 and 99 the MacBook's helpers gave before: the MacBook is not there tonight.
  if (r.rc === 255 || r.rc === 69 || r.rc === 99) throw new Skipped("MacBook unreachable")
  // An ssh call cut off by the timeout is no answer.
  if (!r.killed) {
    mkdirSync(stateBase(), { recursive: true, mode: 0o700 })
    writeFileSync(join(stateBase(), "reached"), `${new Date().toISOString()}\n`)
  }
  const answers = r.stdout.split("\n").filter((line) => line.startsWith("[")).flatMap((line) => {
    try {
      return [JSON.parse(line) as unknown]
    } catch {
      return [] // a cut-off line: the parser's message would quote it
    }
  })
  return { answers, err: why(r) }
}

/** The meetings with a finished transcript, each with its newest session. One ssh call: the schema check, then the list. */
function listMeetings(): Listed[] {
  const { answers, err } = ask([COLUMN_SQL, LIST_SQL])
  const [columns, rows] = answers as [ColumnRow[] | undefined, (Listed)[] | undefined]
  if (!columns) throw new Error(`the MacWhisper query failed (${err})`)
  const present = new Set(columns.map((c) => `${c.table}.${c.column}`))
  const missing = Object.entries(COLUMNS).flatMap(([table, names]) => names.map((n) => `${table}.${n}`)).filter((c) => !present.has(c))
  if (missing.length) throw new Error(`MacWhisper's database lacks ${missing.join(", ")}`)
  if (!rows) throw new Error(`the MacWhisper meeting query failed (${err})`)
  const newest = new Map<string, Listed>()
  for (const r of rows) {
    const id = uuid(r.id)
    const kept = newest.get(id)
    if (!kept || (r.created ?? "") > (kept.created ?? "")) newest.set(id, { ...r, id })
  }
  return [...newest.values()]
}

/** The due meetings with their transcripts. A meeting with a session but neither text nor lines is left out; one without a session keeps its place for the speaker flow. */
function transcripts(due: Listed[]): Meeting[] {
  for (const m of due) {
    if (m.session !== null && !SESSION_ID.test(m.session)) throw new Error(`unreadable session id: ${m.session}`)
    if (!MEETING_ID.test(m.id)) throw new Error(`unreadable meeting id: ${m.id}`)
  }
  const ids = due.flatMap((m) => (m.session ? [`'${m.session}'`] : [])).join(",")
  const { answers, err } = ask([sessionSql(ids), lineSql(ids)])
  const [sessions, lines] = answers as [SessionRow[] | undefined, LineRow[] | undefined]
  if (!sessions || !lines) throw new Error(`the MacWhisper transcript query failed (${err})`)
  const bySession = new Map(sessions.map((s) => [s.session, s] as const))
  const file = (name: string | null) => (name && MEDIA_FILE.test(name) ? name : null)
  return due.flatMap((m) => {
    const s = m.session === null ? undefined : bySession.get(m.session)
    if (m.session !== null && !s) return []
    const mine = lines.filter((l) => l.session === m.session).sort((a, b) => a.orderIndex - b.orderIndex || a.startMs - b.startMs)
    const named = [s?.userTitle, m.title, m.calendarTitle].map((t) => String(t ?? "").trim()).find(Boolean)
    const title = named || String(s?.aiTitle ?? "").trim()
    const meeting: Meeting = {
      id: m.id,
      date: m.date,
      title: title || `${m.app} meeting`,
      titled: !!named,
      app: m.app,
      durationS: typeof m.duration === "number" ? m.duration : null,
      summary: String(s?.summary ?? "").trim() || null,
      fullText: String(s?.fullText ?? "").trim(),
      lines: mine.map(({ speaker, startMs, text }) => ({ speaker, startMs, text })),
      session: m.session ?? NO_SESSION,
      micFile: file(m.micFile),
      appFile: file(m.appFile),
      speakers: "pending",
      unnamed: [],
      record: null,
    }
    return m.session === null || meeting.fullText || meeting.lines.length ? [meeting] : []
  })
}

/** A time saved by a run or a bell, in ms; null when there is none or it is unreadable. */
function savedAt(file: string): number | null {
  const ms = existsSync(file) ? Date.parse(readFileSync(file, "utf8").trim()) : NaN
  return Number.isNaN(ms) ? null : ms
}

/** How long a meeting must rest after its last edit: a bell after that edit says its transcript is finished. */
export function settleMs(touched: number, bell: number | null): number {
  return bell !== null && touched < bell ? BELL_SETTLE_MS : SETTLE_MS
}

/** The notes on disk by meeting id, read from their `source:` line. */
function noteIndex(vault: string): Map<string, string> {
  const index = new Map<string, string>()
  for (const path of notes(vault)) {
    const id = /^source: macwhisper:([0-9a-f-]{36})$/m.exec(frontmatterOf(readFileSync(join(vault, path), "utf8")))?.[1]
    if (id) index.set(id, path)
  }
  return index
}

/** Replacing a note is for an untouched one: every commit to it is this export's, or fix's. */
function onlyExports(vault: string, path: string): boolean {
  const log = run(["git", "-C", vault, "log", "--no-color", "--format=%s", "--", path], GIT_TIMEOUT_MS)
  if (log.rc !== 0) throw new Error(`git log failed in ${vault} (${why(log)})`)
  return log.stdout.split("\n").filter(Boolean).every((s) => s === COMMIT_MESSAGE || s === CORRECT_MESSAGE)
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

/** exportedAt: when the folder's meeting was first exported (the 14 days count from here); joined: the names the flow was sent as --people; exclude and people: `fix --absent` and `fix --present`; attempts: the flows that failed, counted toward MAX_FLOW_ATTEMPTS; lastAttempt: when the last one failed; writing: the hash of the note a redo last wrote. */
interface Meta { exportedAt: string; joined: string[]; attendees?: string[]; subject?: string; exclude?: string[]; people?: string[]; attempts?: number; lastAttempt?: string; writing?: string }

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

/** The meeting's audio is kept while its folder holds a flow's files (meeting.json, or the meta.json of a flow that failed) and is at most 14 days old. */
function keptAudio(id: string): boolean {
  const dir = stateDir(id)
  return existsSync(dir) && (existsSync(join(dir, "meeting.json")) || existsSync(join(dir, "meta.json"))) && folderAge(dir, Date.now()) <= KEEP_MS
}

/** Stores a meeting's corrections in its meta.json; the folder keeps its export day. */
function correctMeta(dir: string, correction: Pick<Meta, "exclude" | "people">): void {
  const meta: Meta = readMeta(dir) ?? { exportedAt: new Date(statSync(dir).mtimeMs).toISOString(), joined: [] }
  writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...meta, ...correction }))
}

/** Merges into a meeting's meta.json. `attempts`: a pending note is retried while the count is below MAX_FLOW_ATTEMPTS. */
function updateMeta(dir: string, patch: Partial<Meta>): void {
  mkdirSync(dir, { recursive: true, mode: 0o700 })
  const meta: Meta = readMeta(dir) ?? { exportedAt: new Date().toISOString(), joined: [] }
  writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...meta, ...patch }))
}

/** Counts a failed flow. Written when it fails, never when it starts: a flow still running is picked up by the next run. */
function recordFailure(dir: string, attempts: number): void {
  updateMeta(dir, { attempts, lastAttempt: new Date().toISOString() })
}

/** A sessionless meeting has no note whose retries could stop: after MAX_FLOW_ATTEMPTS failures it gets one flow a day. */
function backedOff(m: Meeting, now: number): boolean {
  const meta = readMeta(stateDir(m.id))
  return m.session === NO_SESSION && (meta?.attempts ?? 0) >= MAX_FLOW_ATTEMPTS && now - Date.parse(meta?.lastAttempt ?? "") < BACKOFF_MS
}

type Library = { fingerprint: string | null; names: string[] }
let libraryMemo: Library | undefined
/** The voice library: a fingerprint of who is enrolled with how many clips, and the names; none when it cannot be read. */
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
    console.log(`voice library unreadable (${why(r)})`)
    libraryMemo = { fingerprint: null, names: [] }
  }
  return libraryMemo
}

/** `epx teams calls` (the owner's Microsoft 365 grant, read-only); MACWHISPER_TEAMS replaces the program in tests. */
function readTeams(from: string, to: string): ReturnType<typeof run> {
  return run([process.env.MACWHISPER_TEAMS ?? "epx", "teams", "calls", "--from", from, "--to", to])
}

/** Whether a name is the owner's: it carries every word of the owner label, in either order. */
function isOwner(person: string, owner: string): boolean {
  const words = person.toLowerCase().split(/[\s,]+/)
  return owner.toLowerCase().trim().split(/\s+/).every((word) => words.includes(word))
}

/** The one call the meeting is: the owner is in it and it covers at least half the recording. */
export function callFor(meeting: Pick<Meeting, "date" | "durationS">, calls: TeamsCall[], owner: string): { call: TeamsCall } | { reason: string } {
  const from = utcMs(meeting.date)
  const length = Math.max(60, meeting.durationS ?? 0) * 1000
  const covering = calls.filter(
    (c) => Math.min(from + length, Date.parse(c.end)) - Math.max(from, Date.parse(c.start)) >= length / 2 && c.people.some((p) => isOwner(p, owner)),
  )
  const [call, second] = covering
  if (!call) return { reason: "no ended Teams call covers the recording" }
  if (second) return { reason: `${covering.length} Teams calls cover the recording` }
  return { call }
}

/** A display name's voice-library name: an alias wins, else the given name ("Last, First" or "First Last") when the library has it. */
function libraryName(person: string, known: Map<string, string>, aliases: Record<string, string>): string | undefined {
  const aliased = aliases[person.trim().toLowerCase()]
  const given = (person.slice(person.indexOf(",") + 1).trim().split(/\s+/)[0] ?? "").toLowerCase()
  return known.get(aliased ? aliased.toLowerCase() : given)
}

const byLowerCase = (library: string[]) => new Map(library.map((name) => [name.toLowerCase(), name] as const))

/** The voice-library names of the people in a call, the owner left out. Each name once, in the call's order. */
export function mapPeople(people: string[], library: string[], aliases: Record<string, string>, owner: string): string[] {
  const known = byLowerCase(library)
  // One rule, on the name that would be sent: a library name that is a word of the owner label is the owner's. A colleague
  // who shares the owner's given name has another library name, through an alias.
  const own = new Set(owner.toLowerCase().split(/\s+/))
  const names = people.flatMap((person) => {
    const name = libraryName(person, known, aliases)
    return name && !own.has(name.toLowerCase()) ? [name] : []
  })
  return [...new Set(names)]
}

/** Everyone in a call, the owner included: the library name where one maps, else the display name. Two people who map to one
 * library name keep their display names, so nobody disappears from the list. */
export function attendeesOf(people: string[], library: string[], aliases: Record<string, string>): string[] {
  const known = byLowerCase(library)
  const mapped = people.map((person) => ({ person, name: libraryName(person, known, aliases) }))
  const shared = (name: string) => mapped.filter((m) => m.name === name).length > 1
  return [...new Set(mapped.map(({ person, name }) => (name && !shared(name) ? name : person)))]
}

/** The alias file, `people.json` in the state folder: {"Teams display name": "LibraryName"}. Missing or unreadable is no aliases. */
function aliasesOf(): Record<string, string> {
  const file = join(stateBase(), "people.json")
  if (!existsSync(file)) return {}
  try {
    const json = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>
    return Object.fromEntries(Object.entries(json).flatMap(([key, name]) => (typeof name === "string" ? [[key.trim().toLowerCase(), name.trim()]] : [])))
  } catch {
    console.log(`${file}: people.json could not be read as JSON, no aliases used`)
    return {}
  }
}

/** The names sent as --people, what the Teams call said about the meeting, and the log line. */
type Joined = { people: string[]; attendees: string[]; subject: string; note: string }

/**
 * Who joined the meeting's Teams call. Nothing found is an empty list and its reason, never a guess; a past call's people do
 * not change, so a miss keeps what the folder already holds. The names `fix --present` stored replace --people, not the call.
 */
function joinedFor(m: Meeting, library: string[], prev: Meta | null): Joined {
  const stored = { attendees: prev?.attendees ?? [], subject: prev?.subject ?? "" }
  const kept = prev?.joined ?? []
  const set = prev?.people
  const found = lookupCall(m)
  const call = "call" in found ? { attendees: attendeesOf(found.call.people, library, aliasesOf()), subject: found.call.subject?.trim() ?? "" } : stored
  if (set) return { ...call, people: set, note: `joined: set by fix (${set.join(", ")})` }
  const miss = (reason: string): Joined =>
    ({ ...call, people: kept, note: kept.length ? `joined: ${reason}, kept the earlier names (${kept.join(", ")})` : `joined: none found (${reason})` })
  if ("reason" in found) return miss(found.reason)
  const people = mapPeople(found.call.people, library, aliasesOf(), ownerName())
  if (!people.length) return miss(`${found.call.people.length} in the call, none in the voice library`)
  return { ...call, people, note: `joined: ${people.length} of ${found.call.people.length} in the Teams call are in the voice library (${people.join(", ")})` }
}

/** The meeting's Teams call, or why there is none. */
function lookupCall(m: Meeting): { call: TeamsCall } | { reason: string } {
  const from = utcMs(m.date)
  const to = from + Math.max(60, m.durationS ?? 0) * 1000
  try {
    // spawnSync throws for a program that is not there; that is a miss too.
    const r = readTeams(new Date(from - TEAMS_PAD_MS).toISOString(), new Date(to + TEAMS_PAD_MS).toISOString())
    if (r.rc !== 0) return { reason: `epx teams calls failed: ${why(r)}` }
    return callFor(m, JSON.parse(r.stdout) as TeamsCall[], ownerName())
  } catch (error) {
    // A SyntaxError quotes the output, which holds names; every other error says what broke.
    const what = error instanceof Error && !(error instanceof SyntaxError) ? error.message : "it answered nothing usable"
    return { reason: `epx teams calls failed: ${what}` }
  }
}

/** Fetches one of MacWhisper's media files into `dir`. */
function fetchMedia(remote: string, dir: string): "ok" | "unreachable" | "missing" {
  const local = join(dir, basename(remote))
  if (existsSync(local)) return "ok"
  const r = run([process.env.MACWHISPER_FILES ?? "macbook-file", "get", `${MEDIA}/${remote}`, dir], 300_000)
  if (r.rc !== 0 || !existsSync(local)) {
    rmSync(local, { force: true })
    console.log(`audio fetch failed (${why(r)})`)
    // A file the MacBook does not have (or refuses) is final: its helper names it `reason: notfound` (exit 1) or exits 126. Every
    // other failure (a timeout, a failed copy) may pass.
    return r.rc === 126 || r.out.includes("reason: notfound") ? "missing" : "unreachable"
  }
  chmodSync(local, 0o600)
  return "ok"
}

type Flow = { kind: "ok"; turns: Line[]; unnamed: string[]; record: ModelRecord | null; joined: string[] } | { kind: "failed" } | { kind: "waiting" }

/** The speaker flow for one meeting. A run still going is "waiting": the same idempotency key picks it up next time. */
function runFlow(m: Meeting, joined: Joined): Flow {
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
      // A refused file is final and the note goes out as MacWhisper has it; any other failure waits, bounded by the 24 h stale check for a first export and by the folder's 14 days for a retry.
      if (got === "unreachable") return { kind: "waiting" }
      if (got === "missing") {
        // The audio is gone: no more retries of a note. The count never goes down, or a later key would repeat.
        recordFailure(dir, Math.max(MAX_FLOW_ATTEMPTS, readMeta(dir)?.attempts ?? 0))
        return { kind: "failed" }
      }
    }
    const prev = readMeta(dir)
    // A retry (or a fix after a failure) gets a key of its own: the failed run's key would answer with its failure again.
    const attempt = (prev?.attempts ?? 0) + 1
    if (attempt > 1) console.log(`speaker flow attempt ${attempt}${attempt > MAX_FLOW_ATTEMPTS ? ", one a day" : ` of ${MAX_FLOW_ATTEMPTS}`}`)
    const exclude = prev?.exclude ?? []
    const peopleFlag = joined.people.length ? ["--people", joined.people.join(",")] : []
    const excludeFlag = exclude.length ? ["--exclude", exclude.join(",")] : []
    const wait = flowWaitS(m.durationS)
    // The key names the voice library, so a voice enrolled by `name` runs the flow again instead of answering with the earlier run.
    const voices = voiceLibrary().fingerprint
    const flow = run(
      [
        agw(), "audio", "meeting", "--mic", mic, "--app", app, "--owner", ownerName(), ...peopleFlag, ...excludeFlag,
        "--format", "json", "--wait", String(wait), "--idempotency-key", `mw-${m.id}-${m.session}-${voices || "none"}${peopleFlag.length ? `-${joined.people.join("-")}` : ""}${exclude.length ? `-x-${exclude.join("-")}` : ""}${attempt > 1 ? `-try-${attempt}` : ""}`,
      ],
      (wait + 120) * 1000,
    )
    if (flow.rc === 10) return { kind: "waiting" }
    // fix may have stored a correction while this flow ran: keep the stored one, not the copy read before the flow.
    writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...readMeta(dir), exportedAt: prev?.exportedAt ?? new Date().toISOString(), joined: joined.people, attendees: joined.attendees, subject: joined.subject } satisfies Meta))
    if (flow.rc !== 0) {
      console.log(`speaker flow failed (${why(flow)})`)
      recordFailure(dir, attempt)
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
      const record = recordOf(parsed.output?.record)
      if (!record && parsed.output?.record != null) console.log("speaker flow's record is empty or not usable: MacWhisper's summary stays")
      return { kind: "ok", turns, unnamed: [...new Set(turns.map((t) => t.speaker).filter((s) => UNNAMED.test(s)))], record, joined: joined.people }
    } catch (error) {
      console.log(`speaker flow answered nothing usable: ${error instanceof SyntaxError ? "not JSON" : error instanceof Error ? error.message : String(error)}`)
      recordFailure(dir, attempt)
      return { kind: "failed" }
    }
  } finally {
    rmSync(mic, { force: true })
  }
}

/**
 * Removes what nothing needs: a folder 14 days after its export, named or not; one with no note after a day. A meeting that is
 * still listed and not exported keeps its meta.json, which counts its failed flows. `listed` is null before the list is read: a
 * meeting not exported then waits for it.
 */
function purge(index: Map<string, string>, done: Set<string>, listed: Set<string> | null, now: number): void {
  const root = stateRoot()
  if (!existsSync(root)) return
  for (const id of readdirSync(root)) {
    const dir = join(root, id)
    const unexported = !index.has(id) && !done.has(id)
    if (unexported && !listed) continue
    if (folderAge(dir, now) <= (index.has(id) ? KEEP_MS : 24 * 3_600_000)) continue
    if (unexported && listed?.has(id)) {
      for (const f of readdirSync(dir)) if (f !== "meta.json") rmSync(join(dir, f), { recursive: true, force: true })
    } else rmSync(dir, { recursive: true, force: true })
  }
}

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex")

function uncommitted(vault: string, path: string): boolean {
  const status = run(["git", "-C", vault, "status", "--porcelain", "--", path], GIT_TIMEOUT_MS)
  if (status.rc !== 0) throw new Error(`git status failed in ${vault} (${why(status)})`)
  return !!status.stdout.trim()
}

/** A redo a killed run wrote and never committed is restored to HEAD, so the redo runs again. Any other content is left alone. */
function settle(vault: string, id: string, path: string): void {
  const writing = readMeta(stateDir(id))?.writing
  if (!writing || !uncommitted(vault, path) || sha256(readFileSync(join(vault, path), "utf8")) !== writing) return
  const restore = run(["git", "-C", vault, "checkout", "-q", "HEAD", "--", path], GIT_TIMEOUT_MS)
  if (restore.rc !== 0) throw new Error(`git checkout failed in ${vault} (${why(restore)})`)
  console.log(`restored ${path}: a killed run's uncommitted redo`)
}

/** A note nobody edited: every commit to it is this export's or fix's, and nothing is uncommitted. */
function untouched(vault: string, path: string): boolean {
  return onlyExports(vault, path) && !uncommitted(vault, path)
}

/** The pending notes a scheduled run retries: still `speakers: pending`, untouched, with flows left under MAX_FLOW_ATTEMPTS. */
function retryable(vault: string, index: Map<string, string>): Set<string> {
  const out = new Set<string>()
  for (const [id, path] of index) {
    settle(vault, id, path)
    if (!/^speakers: pending$/m.test(frontmatterOf(readFileSync(join(vault, path), "utf8")))) continue
    const meta = readMeta(stateDir(id))
    if (!meta || (meta.attempts ?? 0) >= MAX_FLOW_ATTEMPTS) continue
    if (untouched(vault, path)) out.add(id)
  }
  return out
}

/** The meetings of this run: the due ones, or with `only` (name, fix) that one meeting, whose note is then redone. */
function main(only?: string): void {
  const vault = vaultDir()
  const base = stateBase()
  let now = Date.now()
  // `name` and `fix` run beside the schedule: they neither read nor consume the bell.
  const bell = only ? null : savedAt(join(base, "bell"))
  const previous = savedAt(join(base, "lastrun"))
  const rung = bell !== null && (previous === null || bell > previous)
  if (!only) {
    console.log(`trigger=${rung ? "bell" : "poll"}`)
    mkdirSync(base, { recursive: true, mode: 0o700 })
    writeFileSync(join(base, "lastrun"), `${new Date(now).toISOString()}\n`)
  }
  const done = exported(vault)
  // Exported meetings' audio expires whether or not the MacBook answers.
  purge(noteIndex(vault), done, null, now)
  let listed = listMeetings()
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
  const ids = new Set(listed.map((m) => m.id))
  purge(index, done, ids, now)
  const retry = retryable(vault, index)
  const due = listed.filter((m) => (only ? m.id === only : (retry.has(m.id) && !!(m.micFile && m.appFile)) || (!done.has(m.id) && now - touchedMs(m) >= settleMs(touchedMs(m), bell))))
  if (only && !due.length) throw new Error("the note was not redone: MacWhisper no longer lists this meeting with a finished transcript")
  if (!due.length) {
    const settling = listed.filter((m) => !done.has(m.id)).length
    return console.log(`nothing new: ${listed.length} meetings, ${settling ? `${settling} still settling` : "all exported"}`)
  }
  const meetings = transcripts(due)
  const items: Item[] = []
  const unchanged = new Set<string>() // a redo whose note would not change keeps the note it has, and is no commit
  let flows = 0
  for (const m of meetings) {
    const audio = !!(m.micFile && m.appFile)
    if (audio && flows >= MAX_FLOWS) continue
    // Before the Teams lookup and the flow count: a meeting backed off costs neither.
    if (!done.has(m.id) && backedOff(m, now)) continue
    const joined = joinedFor(m, voiceLibrary().names, readMeta(stateDir(m.id)))
    console.log(joined.note)
    m.attendees = joined.attendees
    if (!m.titled && joined.subject) m.title = joined.subject
    if (audio) {
      flows++
      const flow = runFlow(m, joined)
      if (flow.kind === "waiting") continue
      if (flow.kind === "ok") Object.assign(m, { lines: flow.turns, unnamed: flow.unnamed, record: flow.record, joined: flow.joined, speakers: flow.unnamed.length ? "partial" : "named" })
    }
    const existing = only || retry.has(m.id) ? index.get(m.id) : undefined
    const old = existing ? readFileSync(join(vault, existing), "utf8") : ""
    // A redo keeps the title its file name carries; a new note MacWhisper gave no title takes the record's.
    const kept = /^title: (".*")$/m.exec(frontmatterOf(old))?.[1]
    if (kept) m.title = JSON.parse(kept) as string
    else if (m.title === `${m.app} meeting` && m.record?.title) m.title = m.record.title
    // A sessionless meeting has no text but the flow's, and a redo or retry that got no better flow keeps the note it has.
    if (m.speakers === "pending" && (only || retry.has(m.id) || m.session === NO_SESSION)) continue
    if (existing && renderNote(m) === old) {
      unchanged.add(m.id)
      continue
    }
    items.push({ meeting: m, path: existing ?? null })
  }
  // What a redo is about to write: a run killed before its commit leaves exactly this, which `settle` can tell from a hand edit.
  for (const { meeting: m, path } of items) if (path) updateMeta(stateDir(m.id), { writing: sha256(renderNote(m)) })
  const { batch, paths, undo } = writeNotes(vault, items)
  let wrote: string[] = []
  if (paths.length) {
    const commit = run([agw(), "vault", "write", ...paths, "--from-disk", "--message", only ? CORRECT_MESSAGE : COMMIT_MESSAGE, "--vault", vault, "--commit"], 400_000)
    if (commit.rc === 0) {
      wrote = batch.map((i) => i.meeting.id)
      for (const p of paths) console.log(`wrote ${p}`)
      // The 14 days count from the first export, not from a failed flow that made the folder.
      for (const { meeting: m, path } of batch)
        if (!path && existsSync(join(stateDir(m.id), "meta.json"))) updateMeta(stateDir(m.id), { exportedAt: new Date().toISOString() })
      purge(noteIndex(vault), done, ids, Date.now())
    } else {
      undo()
      if (!commit.out.includes("VAULT_CAP_REACHED")) throw new Error(`agw vault write failed, nothing kept (${why(commit)})`)
      console.log(`deferred: vault cap reached, ${due.length} meetings wait`)
    }
  }
  if (only && !wrote.includes(only) && !unchanged.has(only)) throw new Error("the note was not redone: its speaker flow did not finish, or the vault deferred the commit (the lines above say which)")
  // A due meeting with no transcript is waiting too: it reaches the stale check instead of staying silent.
  const waiting = due.filter((m) => !wrote.includes(m.id))
  const unflowed = waiting.filter((m) => m.session === null).length
  if (unflowed) console.log(`${unflowed} sessionless ${unflowed === 1 ? "meeting waits" : "meetings wait"} for a finished speaker flow; a later run retries`)
  if (wrote.length) console.log(`exported ${wrote.length} of ${due.length} due meetings in one commit${waiting.length ? `, ${waiting.length} left for the next run` : ""}`)
  else if (!meetings.length) console.log(`nothing new: ${listed.length} meetings, no due one has a transcript`)
  else if (unchanged.size) console.log(`unchanged: ${unchanged.size} note(s) already say what the flow gave`)
  else if (!items.length) console.log(`waiting: ${meetings.length} meetings for the speaker flow or their audio`)
  const stale = waiting.filter((m) => !done.has(m.id) && now - touchedMs(m) >= STALE_MS)
  if (stale.length) throw new Error(`${stale.length} finished meetings older than 24 hours still not exported`)
}

/** The note `name` or `fix` redoes must be exported and untouched: every commit to it is this export's or fix's. */
function assertRedoable(id: string): void {
  const vault = vaultDir()
  const path = noteIndex(vault).get(id)
  if (!path || !exported(vault).has(id)) fail("no exported note for this meeting; nothing to correct")
  settle(vault, id, path)
  if (!untouched(vault, path)) fail(`kept ${path}: edited by hand; not corrected`)
}

/** `name <meeting-id> <label> <name>`: `fix <meeting-id> --label <label>=<name>`. */
function nameVoice(args: string[]): void {
  if (args[0] === "--help" || args[0] === "-h") return console.log(USAGE)
  const [id, label, name] = args
  if (args.length !== 3 || !id || !label || !name) {
    console.error(USAGE)
    process.exit(2)
  }
  fixMeeting([id, "--label", `${label}=${name}`])
}

interface FixArgs { id: string; absent: string[] | null; present: string[] | null; labels: { label: string; name: string }[] }

/** The arguments of `fix`: the meeting, then flag and value pairs; null for anything else, or when nothing is to be fixed. */
function fixArgs(args: string[]): FixArgs | null {
  const [id, ...flags] = args
  if (!id || !MEETING_ID.test(id) || flags.length % 2) return null
  const out: FixArgs = { id, absent: null, present: null, labels: [] }
  for (let i = 0; i < flags.length; i += 2) {
    const [flag, value] = [flags[i], flags[i + 1] as string]
    if (flag === "--label") {
      const eq = value.indexOf("=")
      const name = value.slice(eq + 1)
      if (eq < 1 || !PERSON.test(name)) return null
      out.labels.push({ label: value.slice(0, eq), name })
    } else if (flag === "--absent" || flag === "--present") {
      const names = value.split(",").map((n) => n.trim())
      if (!names.every((n) => PERSON.test(n))) return null
      out[flag === "--absent" ? "absent" : "present"] = names
    } else return null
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
  assertRedoable(fix.id)
  if (!listMeetings().some((m) => m.id === fix.id)) fail("MacWhisper no longer lists this meeting with a finished transcript; nothing corrected")
  const dir = stateDir(fix.id)
  correctMeta(dir, { ...(fix.absent && { exclude: fix.absent }), ...(fix.present && { people: fix.present }) })
  const meeting = join(dir, "meeting.json")
  for (const { label, name } of fix.labels) {
    const named = run([agw(), "audio", "voices", "name", meeting, label, name, "--commit", "--format", "json", "--wait", "300"], 420_000)
    if (named.rc !== 0) throw new Error(`agw audio voices name failed for ${label} (${why(named)})`)
    console.log("named " + label + " as " + name)
  }
  main(fix.id)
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
