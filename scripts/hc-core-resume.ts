#!/usr/bin/env bun
// hc-core-resume — what scripts/hc-core-resume.sh runs before the resume line: waits for the tailnet and for a place,
// then prints the line (stdout; everything else goes to stderr, which is the terminal).
//
// Every conversation of a dead holder starts at once, so the places are shared through files: at most
// DEFAULT_MAX_INFLIGHT starting, DEFAULT_STAGGER_MS apart (hc-resume's figures, docs/herdr-core.md §Resume pacing).
// A place is free again when the resumed session's SessionStart hook runs (releasePlace), when its script ended, or
// after PLACE_STALE_MS.
import { appendFileSync, mkdirSync, readdirSync, readFileSync, rmdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { DEFAULT_MAX_INFLIGHT, DEFAULT_STAGGER_MS, pacingFromEnv, resumeLine, tailnetRunning, waitForTailnet } from "./hc-resume"

export const PLACE_STALE_MS = 30000
const LOCK_STALE_MS = 10000

export const placesDir = (env: Record<string, string | undefined> = process.env) =>
  env.HC_RESUME_PLACES || join(env.HOME ?? "", ".local/state/hc-resume/places")

const place = (dir: string, session: string) => join(dir, `${session}.place`)

/** A line per start and release, so a run of resumes can be read back. */
function note(dir: string, line: string): void {
  appendFileSync(join(dir, "places.log"), `${new Date().toISOString()} ${line}\n`)
}

function alive(pid: number): boolean {
  try { process.kill(pid, 0); return true } catch (e) { return (e as NodeJS.ErrnoException).code === "EPERM" }
}

/** Places held right now; a stale one or one whose script is gone is removed. */
function held(dir: string, staleMs: number): number {
  let n = 0
  for (const name of readdirSync(dir)) {
    if (!name.endsWith(".place")) continue
    const path = join(dir, name)
    try {
      if (Date.now() - statSync(path).mtimeMs < staleMs && alive(Number(readFileSync(path, "utf8")))) n++
      else rmSync(path, { force: true })
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code !== "ENOENT") throw e // released between the listing and the read
    }
  }
  return n
}

function lastStart(dir: string): number {
  try { return statSync(join(dir, "last-start")).mtimeMs } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return 0
    throw e
  }
}

export interface Places { dir: string; max?: number; staggerMs?: number; staleMs?: number }

/** Resolves once this session holds a place, with the start stamp it wrote: what the next start is spaced from.
 * `pid` is the process whose end gives the place up. */
export async function takePlace(session: string, pid: number, o: Places): Promise<number> {
  const { dir, max = DEFAULT_MAX_INFLIGHT, staggerMs = DEFAULT_STAGGER_MS, staleMs = PLACE_STALE_MS } = o
  mkdirSync(dir, { recursive: true })
  const lock = join(dir, "lock")
  for (;;) {
    try {
      mkdirSync(lock)
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code !== "EEXIST") throw e
      // A holder that died inside the lock: take it away. It can vanish under us, which is the same thing.
      try { if (Date.now() - statSync(lock).mtimeMs > LOCK_STALE_MS) rmdirSync(lock) } catch { /* gone */ }
      await Bun.sleep(100)
      continue
    }
    try {
      const n = held(dir, staleMs)
      if (n < max && Date.now() - lastStart(dir) >= staggerMs) {
        writeFileSync(place(dir, session), String(pid))
        writeFileSync(join(dir, "last-start"), "")
        note(dir, `start ${session} (${n + 1} of ${max} places)`)
        return lastStart(dir)
      }
    } finally {
      rmdirSync(lock)
    }
    await Bun.sleep(100)
  }
}

export function releasePlace(session: string, dir = placesDir()): void {
  try { rmSync(place(dir, session)) } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return // no place held: every ordinary session start
    throw e
  }
  note(dir, `release ${session}`)
}

async function main() {
  const [session, config, mcp, ...flags] = process.argv.slice(2)
  const line = resumeLine({ "jk.claude.session": session ?? "", "jk.claude.config": config ?? "", "jk.claude.mcp": mcp ?? "" }, flags)
  if (!line) {
    console.error(`hc-core-resume: unusable session id or MCP name, not resuming ${session}`)
    process.exit(1)
  }
  const log = (l: string) => console.error(`hc-core-resume: ${l}`)
  log(`resuming ${session}, waiting for the tailnet and a place`)
  await waitForTailnet(tailnetRunning, pacingFromEnv().tailnetWaitMs, 2000, log)
  try {
    await takePlace(session, process.ppid, { dir: placesDir() })
  } catch (e) {
    // Pacing changes when, never whether: an unwritable state directory must not keep a conversation down.
    log(`no pacing: ${(e as Error).message}`)
  }
  console.log(line)
}

if (import.meta.main) await main()
