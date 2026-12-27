#!/usr/bin/env bun
// skill-loads — how often each skill was loaded in the last 30 days (docs/storage.md §Agent history). Claude Code deletes
// transcripts after 7 days, so the nightly agent-history job calls collect() and the count is kept here.
//
//   bun scripts/skill-loads.ts    collect once
//
// Reads ~/.claude*/projects/**/*.jsonl and writes skill-loads.json in the agent-history state directory
// (AGENT_HISTORY_STATE_DIR, default ~/.local/state/agent-history): per transcript a hash of its real path, the day it
// last changed and a count per skill name. No text and no path is stored.
import { createHash } from "node:crypto"
import { createReadStream, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import { createInterface } from "node:readline"

const DAYS = 30
const DAY_MS = 24 * 3600 * 1000
const MARK = "Base directory for this skill: "
const LOADED = /^Base directory for this skill: [^\n]*\/skills\/([^/\n]+)\/?(?:\n|$)/

interface Record30 {
  transcripts: Record<string, { day: string; counts: Record<string, number> }>
}

export const stateDir = () =>
  process.env.AGENT_HISTORY_STATE_DIR ?? join(process.env.HOME ?? homedir(), ".local", "state", "agent-history")

const day = (ms: number) => {
  const d = new Date(ms)
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`
}

// A file or directory that is gone since it was listed (or a dangling link) is skipped; every other failure throws.
function present<T>(read: () => T): T | undefined {
  try {
    return read()
  } catch (e) {
    const code = (e as NodeJS.ErrnoException).code
    if (code === "ENOENT" || code === "ENOTDIR") return undefined
    throw e
  }
}

// The account homes share projects/ directories through symlinks, so every directory and file counts by its real path.
function transcripts(home: string): Map<string, number> {
  const files = new Map<string, number>() // real path -> mtime
  const seen = new Set<string>()
  const visit = (path: string) => {
    const real = present(() => realpathSync(path))
    if (real === undefined || seen.has(real)) return
    seen.add(real)
    const st = present(() => statSync(real))
    if (st?.isDirectory()) {
      for (const name of present(() => readdirSync(real)) ?? []) visit(join(real, name))
    } else if (st?.isFile() && real.endsWith(".jsonl")) {
      files.set(real, st.mtimeMs)
    }
  }
  for (const name of readdirSync(home)) {
    if (name.startsWith(".claude")) visit(join(home, name, "projects"))
  }
  return files
}

// The skill a transcript line loads: a meta user line whose content starts with the skill's base directory. Other line
// types repeat that text (a request blob, an attachment) and are no load.
export function loadedSkill(line: string): string | undefined {
  if (!line.includes(MARK)) return undefined
  let j: { type?: unknown; isMeta?: unknown; message?: { content?: unknown } }
  try {
    j = JSON.parse(line)
  } catch {
    return undefined // a line still being written
  }
  if (j?.type !== "user" || j.isMeta !== true) return undefined
  const content = j.message?.content
  const texts = typeof content === "string" ? [content] : Array.isArray(content) ? content.map((b) => b?.text) : []
  for (const text of texts) {
    const name = typeof text === "string" ? text.match(LOADED)?.[1] : undefined
    if (name) return name
  }
  return undefined
}

async function count(path: string): Promise<Record<string, number>> {
  const counts: Record<string, number> = {}
  for await (const line of createInterface({ input: createReadStream(path), crlfDelay: Infinity })) {
    const name = loadedSkill(line)
    if (name) counts[name] = (counts[name] ?? 0) + 1
  }
  return counts
}

const recordPath = (state: string) => join(state, "skill-loads.json")

function readRecord(state: string): Record30 | null {
  const path = recordPath(state)
  return existsSync(path) ? (JSON.parse(readFileSync(path, "utf8")) as Record30) : null
}

export async function collect({ state = stateDir(), home = process.env.HOME ?? homedir(), now = Date.now() } = {}) {
  const oldest = day(now - DAYS * DAY_MS)
  const record = readRecord(state) ?? { transcripts: {} }
  const unreadable: string[] = []
  for (const [path, mtimeMs] of transcripts(home)) {
    if (day(mtimeMs) < oldest) continue
    let counts: Record<string, number>
    try {
      counts = await count(path)
    } catch (e) {
      // ENOENT: deleted during the run. Any other failure keeps the last entry and is reported once the rest is written.
      if ((e as NodeJS.ErrnoException).code !== "ENOENT") unreadable.push((e as Error).message)
      continue
    }
    const key = createHash("sha256").update(path).digest("hex")
    record.transcripts[key] = { day: day(mtimeMs), counts }
  }
  for (const [key, entry] of Object.entries(record.transcripts)) {
    if (entry.day < oldest) delete record.transcripts[key]
  }
  mkdirSync(state, { recursive: true, mode: 0o700 })
  const path = recordPath(state)
  writeFileSync(`${path}.tmp`, JSON.stringify(record), { mode: 0o600 })
  renameSync(`${path}.tmp`, path)
  if (unreadable.length) throw new Error(`${unreadable.length} transcripts unreadable, the rest counted; first: ${unreadable[0]}`)
}

/** Loads per skill name over the last 30 days; null where no record exists yet. */
export function loads({ state = stateDir(), now = Date.now() } = {}): Map<string, number> | null {
  const record = readRecord(state)
  if (!record) return null
  const oldest = day(now - DAYS * DAY_MS)
  const sum = new Map<string, number>()
  for (const entry of Object.values(record.transcripts)) {
    if (entry.day < oldest) continue
    for (const [name, n] of Object.entries(entry.counts)) sum.set(name, (sum.get(name) ?? 0) + n)
  }
  return sum
}

if (import.meta.main) await collect()
