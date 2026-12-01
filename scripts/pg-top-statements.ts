#!/usr/bin/env bun
// The slowest statements of the mini's Postgres by total execution time over the last week, top three
// per declared database (`make pg-top-statements`, docs/postgres.md §Statement statistics). Reads the
// server only; the one thing it writes is its own copy of the counters in the state dir.
//
//   pg-top-statements [--config F] [--port N] [--socket-dir DIR] [--state-dir DIR]
//
// pg_stat_statements has no time axis, so each run keeps the day's first copy of the counters (no
// statement text) in the state dir and subtracts the newest copy at least a week old. Without one, the
// counters count from where they started. Never reset: other readers of the view keep their data.
//
// stdout: database, query id, calls, total ms, mean ms, statement (tab separated). stderr: the window.
// Exit 0, or 2 when the server could not be read.

import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import { connect, loadDecl, parseArgs } from "./pg-cluster.ts"

const TOP = 3
const TEXT_LIMIT = 200
// a weekly run lands a few minutes short of 7 days
const WEEK_MS = 6.5 * 24 * 3600 * 1000
const SNAPSHOT_FILE = /^\d{4}-\d{2}-\d{2}\.json$/

export type Entry = { db: string; userid: string; queryid: string; toplevel: boolean; since: string; calls: number; total_ms: number; query: string }
export type Snapshot = { taken_at: string; counters: Record<string, [calls: number, total_ms: number]> }
export type Statement = { db: string; queryid: string; calls: number; total_ms: number; mean_ms: number; query: string }

// stats_since is part of the key: an entry evicted or reset since the snapshot counts in full.
const key = (e: Entry) => [e.db, e.userid, e.queryid, e.toplevel, e.since].join("|")

export const snapshotOf = (entries: Entry[], now: Date): Snapshot => ({
  taken_at: now.toISOString(),
  counters: Object.fromEntries(entries.map((e) => [key(e), [e.calls, e.total_ms]])),
})

// pg_stat_statements replaces constants with $n, but not always (an entry evicted while its statement
// ran is stored as written) and never in comments: strip both before a line is printed.
const TOKEN = /("(?:[^"]|"")*")|(--[^\n]*|\/\*[\s\S]*?(?:\*\/|$))|([EeBbXxNn]?'(?:[^'\\]|\\[\s\S]|'')*'|(?<![A-Za-z0-9_])\$([A-Za-z_]*)\$[\s\S]*?\$\4\$|'[\s\S]*$)|(\$\d+|[A-Za-z_\u0080-\uffff][A-Za-z0-9_$\u0080-\uffff]*)|(\.?\d[A-Za-z0-9_.]*)/g

export function clean(query: string): string {
  const redacted = query.replace(TOKEN, (match, quotedIdent, comment, literal, _tag, word, number) => {
    if (comment !== undefined) return " "
    if (literal !== undefined || number !== undefined) return "?"
    return match
  })
  const line = redacted.replace(/\s+/g, " ").trim()
  return line.length > TEXT_LIMIT ? line.slice(0, TEXT_LIMIT) : line
}

export function topStatements(entries: Entry[], baseline: Snapshot | undefined, databases: string[], top = TOP): Statement[] {
  const sums = new Map<string, Statement>()
  for (const e of entries) {
    if (!databases.includes(e.db)) continue
    const before = baseline?.counters[key(e)]
    const [calls0, total0] = before && before[0] <= e.calls ? before : [0, 0]
    const calls = e.calls - calls0
    if (calls <= 0) continue
    const id = `${e.db}|${e.queryid}`
    const sum = sums.get(id) ?? { db: e.db, queryid: e.queryid, calls: 0, total_ms: 0, mean_ms: 0, query: clean(e.query) }
    sum.calls += calls
    sum.total_ms += e.total_ms - total0
    sum.mean_ms = sum.total_ms / sum.calls
    sums.set(id, sum)
  }
  return databases.flatMap((db) =>
    [...sums.values()].filter((s) => s.db === db).sort((a, b) => b.total_ms - a.total_ms).slice(0, top),
  )
}

export const line = (s: Statement) => [s.db, s.queryid, `calls=${s.calls}`, `total_ms=${s.total_ms.toFixed(1)}`, `mean_ms=${s.mean_ms.toFixed(2)}`, s.query].join("\t")

// The newest copy at least a week old is the baseline; everything older than it is dead.
export function readBaseline(dir: string, now: Date): { baseline?: Snapshot; stale: string[] } {
  const files = existsSync(dir) ? readdirSync(dir).filter((f) => SNAPSHOT_FILE.test(f)).sort().reverse() : []
  for (const [i, f] of files.entries()) {
    let snapshot: Snapshot
    try { snapshot = JSON.parse(readFileSync(join(dir, f), "utf8")) as Snapshot } catch { continue }
    if (now.getTime() - Date.parse(snapshot.taken_at) >= WEEK_MS) return { baseline: snapshot, stale: files.slice(i + 1) }
  }
  return { stale: [] }
}

export function keepSnapshot(dir: string, snapshot: Snapshot, stale: string[]): void {
  mkdirSync(dir, { recursive: true, mode: 0o700 })
  const file = join(dir, `${snapshot.taken_at.slice(0, 10)}.json`)
  if (!existsSync(file)) {
    writeFileSync(`${file}.tmp`, JSON.stringify(snapshot), { mode: 0o600 })
    renameSync(`${file}.tmp`, file)
  }
  for (const f of stale) rmSync(join(dir, f), { force: true })
}

async function main() {
  const { one } = parseArgs(process.argv.slice(2))
  const decl = loadDecl(readFileSync(one("config", join(import.meta.dir, "..", "config", "postgres", "cluster.yaml"))!, "utf8"))
  const stateDir = one("state-dir", join(homedir(), ".local/state/pg-statements"))!
  const sql = connect({ host: one("socket-dir", "/tmp")!, port: Number(one("port", decl.server.address.port)), user: decl.server.superuser }, "postgres")
  let entries: Entry[]
  try {
    // one database's view shows the statements of all of them
    const rows = await sql`
      SELECT d.datname AS db, s.userid::text AS userid, s.queryid::text AS queryid, s.toplevel, s.stats_since,
             s.calls::float8 AS calls, s.total_exec_time AS total_ms, s.query
        FROM public.pg_stat_statements s JOIN pg_database d ON d.oid = s.dbid
       WHERE s.queryid IS NOT NULL`
    entries = rows.map((r: Entry & { stats_since: Date }) => ({ db: r.db, userid: r.userid, queryid: r.queryid, toplevel: r.toplevel, since: new Date(r.stats_since).toISOString(), calls: Number(r.calls), total_ms: Number(r.total_ms), query: r.query }))
  } finally {
    await sql.close()
  }
  const now = new Date()
  // past this point the server was read: a state dir that fails is a warning, not exit 2
  const warn = (what: string, e: unknown) => console.error(`warning: ${what}: ${(e as Error).message}`)
  let kept: ReturnType<typeof readBaseline> = { stale: [] }
  try {
    kept = readBaseline(stateDir, now)
  } catch (e) {
    warn("no snapshot read", e)
  }
  const { baseline, stale } = kept
  console.error(baseline ? `window: since the snapshot of ${baseline.taken_at}` : "window: since the counters started (no snapshot a week old yet)")
  for (const s of topStatements(entries, baseline, Object.keys(decl.databases))) console.log(line(s))
  try {
    keepSnapshot(stateDir, snapshotOf(entries, now), stale)
  } catch (e) {
    warn("no snapshot kept", e)
  }
}

if (import.meta.main)
  main().catch((e) => {
    console.error(`pg-top-statements: ${(e as Error).message}`)
    process.exit(2)
  })
