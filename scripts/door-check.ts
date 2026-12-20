#!/usr/bin/env bun
// door-check — runs the status command of every agent door in config/doors.yaml.
//
//   door-check.ts [--file F]                 run every door in parallel, one line each; exit 1 when any failed
//   door-check.ts --only <domain>            run one door
//   door-check.ts --list                     print the rows without running anything
//
// A status command's stdout is discarded unread (argo finance summary prints personal figures): a line carries the exit code and
// at most 200 characters of stderr. The daily run is the jobrun job com.jkrumm.door-check, so jobs-grade turns a red
// door into an Issue on dotfiles.
//
// A red door is probed once more after DOOR_CHECK_RETRY_DELAY_MS (default 30000): a probe that fails once on a loaded host is not a
// broken door. Both attempts are printed; a door red twice fails the run.
// Environment (tests): DOOR_CHECK_TIMEOUT_MS (default 240000), DOOR_CHECK_RETRY_DELAY_MS. HOME is read as is.
// The default probe timeout is 240 s: a worst case of 240 s + 30 s retry + 240 s stays inside the jobrun job's 600 s timeout (com.jkrumm.door-check.plist.template). A 120 s cap read factory-load contention at 06:30 as a broken door (2026-12-19, 2026-12-20).
import { spawn } from "node:child_process"
import { readFileSync } from "node:fs"
import { join, resolve } from "node:path"

const DEFAULT_FILE = join(resolve(import.meta.dir, ".."), "config", "doors.yaml")
const FIELDS = ["domain", "owner", "cli", "status"] as const
const STDERR_CHARS = 200

type Door = Record<(typeof FIELDS)[number], string>

function parseDoors(text: string): Door[] {
  const rows = (Bun.YAML.parse(text) as { doors?: unknown })?.doors
  if (!Array.isArray(rows) || rows.length === 0) throw new Error("doors must be a non-empty list")
  const seen = new Set<string>()
  return rows.map((row, i) => {
    for (const f of FIELDS) if (typeof row?.[f] !== "string" || row[f].trim() === "") throw new Error(`doors[${i}]: ${f} is missing`)
    if (seen.has(row.domain)) throw new Error(`doors[${i}]: duplicate domain ${row.domain}`)
    seen.add(row.domain)
    return row as Door
  })
}

interface Result { door: Door; code: number | string; ms: number; stderr: string }

function probe(door: Door, timeoutMs: number): Promise<Result> {
  // ~/.local/bin first: argo and paper live there.
  const PATH = `${process.env.HOME}/.local/bin:${process.env.PATH ?? "/usr/bin:/bin"}`
  const started = Date.now()
  return new Promise((done) => {
    // Its own process group, so a timeout also kills what the shell started.
    const child = spawn("sh", ["-c", door.status], { env: { ...process.env, PATH }, stdio: ["ignore", "ignore", "pipe"], detached: true })
    let stderr = ""
    let timedOut = false
    let settled = false
    const kill = () => { try { process.kill(-child.pid!, "SIGKILL") } catch {} }
    const timer = setTimeout(() => { timedOut = true; kill() }, timeoutMs)
    const finish = (code: number | string) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      child.stderr!.destroy()
      done({ door, code: timedOut ? "timeout" : code, ms: Date.now() - started, stderr })
    }
    child.stderr!.setEncoding("utf8")
    child.stderr!.on("data", (chunk: string) => { if (stderr.length < 4096) stderr += chunk })
    child.on("error", (e) => { stderr = e.message; finish(127) })
    child.on("close", (code, signal) => finish(code ?? signal ?? 1))
    // A background grandchild can hold stderr open after the shell is gone: do not wait for it.
    child.on("exit", (code, signal) => setTimeout(() => { kill(); finish(code ?? signal ?? 1) }, 1000))
  })
}

function line({ door, code, ms, stderr }: Result): string {
  if (code === 0) return `ok ${door.domain} ${ms}`
  const excerpt = stderr.replace(/\s+/g, " ").trim().slice(0, STDERR_CHARS)
  return `FAIL ${door.domain} (${door.owner}) ${code}${excerpt ? ` ${excerpt}` : ""}`
}

async function main(argv: string[]): Promise<number> {
  let file = DEFAULT_FILE
  let only: string | undefined
  let list = false
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--list") list = true
    else if (arg === "--only" && argv[i + 1]) only = argv[++i]
    else if (arg === "--file" && argv[i + 1]) file = argv[++i]!
    else { console.error("usage: door-check.ts [--list] [--only <domain>] [--file <doors.yaml>]"); return 2 }
  }
  let doors = parseDoors(readFileSync(file, "utf8"))
  if (only) {
    doors = doors.filter((d) => d.domain === only)
    if (doors.length === 0) { console.error(`door-check: no door named ${only}`); return 2 }
  }
  if (list) {
    for (const d of doors) console.log(`${d.domain} ${d.owner} ${d.cli}: ${d.status}`)
    return 0
  }
  const timeoutMs = Number(process.env.DOOR_CHECK_TIMEOUT_MS) || 240_000
  const retryDelayMs = Number(process.env.DOOR_CHECK_RETRY_DELAY_MS ?? 30_000)
  const first = await Promise.all(doors.map((d) => probe(d, timeoutMs)))
  for (const r of first) console.log(line(r))
  const red = first.filter((r) => r.code !== 0)
  if (red.length === 0) return 0
  await new Promise((done) => setTimeout(done, retryDelayMs))
  const second = await Promise.all(red.map((r) => probe(r.door, timeoutMs)))
  for (const r of second) console.log(r.code === 0 ? `${line(r)} retried` : line(r))
  return second.every((r) => r.code === 0) ? 0 : 1
}

if (import.meta.main) {
  process.exitCode = await main(process.argv.slice(2)).catch((e: Error) => { console.error(`door-check: ${e.message}`); return 2 })
}
