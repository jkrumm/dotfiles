import { afterEach, beforeEach, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { releasePlace, takePlace } from "./hc-core-resume"

let dir: string
beforeEach(() => { dir = mkdtempSync(join(tmpdir(), "hc-places-")) })
afterEach(() => rmSync(dir, { recursive: true, force: true }))

const held = () => readdirSync(dir).filter((n) => n.endsWith(".place")).length

test("five resumes at once: three start, the others as places free; never more than three", async () => {
  const started: string[] = []
  const granted: number[] = [] // each grant's own stamp, the one the stagger is enforced on
  const all = Promise.all([1, 2, 3, 4, 5].map(async (i) => {
    granted.push(await takePlace(`s${i}`, process.pid, { dir, max: 3, staggerMs: 20 }))
    started.push(`s${i}`)
  }))
  // Places are given up here and not after a fixed hold: on a loaded host a hold can end before the next grant.
  const startedReach = async (n: number) => { while (started.length < n) await Bun.sleep(10) }
  for (const n of [3, 4]) {
    await startedReach(n)
    await Bun.sleep(300) // a waiter asks every 100 ms: one more would be in by now
    expect(started).toHaveLength(n)
    expect(held()).toBe(3)
    releasePlace(started[n - 3]!, dir)
  }
  await all
  expect(held()).toBe(3)
  granted.sort((a, b) => a - b)
  for (let i = 1; i < 5; i++) expect(granted[i]! - granted[i - 1]!).toBeGreaterThanOrEqual(15)
  expect(readFileSync(join(dir, "places.log"), "utf8").match(/ start /g)).toHaveLength(5)
  expect(existsSync(join(dir, "lock"))).toBe(false)
})

test("a place whose script is gone, or that went stale, is taken over", async () => {
  const gone = Bun.spawn(["true"])
  await gone.exited
  await takePlace("dead", gone.pid, { dir, max: 1, staggerMs: 0 })
  await takePlace("next", process.pid, { dir, max: 1, staggerMs: 0 })
  await takePlace("after", process.pid, { dir, max: 1, staggerMs: 0, staleMs: 100 })
  expect(readdirSync(dir).filter((n) => n.endsWith(".place"))).toEqual(["after.place"])
})

test("releasing a place nobody holds is quiet", () => {
  releasePlace("never", dir)
  expect(existsSync(join(dir, "places.log"))).toBe(false)
})

test("the line for a second account with a model and an effort", async () => {
  const me = join(process.env.HOME!, ".claude-me")
  const id = "0d6f3a52-1c1e-4a55-9d0e-aaaaaaaaaaaa"
  const r = Bun.spawnSync(["bun", join(import.meta.dir, "hc-core-resume.ts"), id, me, "", "--model", "sonnet", "--effort", "high"], {
    env: { ...(process.env as Record<string, string>), HC_RESUME_PLACES: dir, HC_RESUME_TAILNET_WAIT_MS: "0" },
    stdout: "pipe", stderr: "pipe", timeout: 20_000,
  })
  expect(r.stdout.toString().trim()).toBe(`CLAUDE_CONFIG_DIR='${me}' CLAUDE_ACCOUNT_PICKED=me claude --dangerously-skip-permissions --strict-mcp-config --model 'sonnet' --effort 'high' --resume ${id}`)
})
