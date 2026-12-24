import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const HOOK = join(import.meta.dir, "machine-role.ts")
let root: string
const STALE_SECTION = "Headless" + " secrets" // the CLAUDE.md section that no longer exists

beforeAll(() => {
  root = mkdtempSync(join(tmpdir(), "machine-role-"))
})
afterAll(() => rmSync(root, { recursive: true, force: true }))

// A fresh HOME per case; `backend` null leaves the marker file out.
function run(backend: string | null) {
  const home = mkdtempSync(join(root, "home-"))
  if (backend !== null) {
    mkdirSync(join(home, ".config", "secrets"), { recursive: true })
    writeFileSync(join(home, ".config", "secrets", "backend"), backend + "\n")
  }
  const r = Bun.spawnSync(["bun", HOOK], {
    env: { ...(process.env as Record<string, string>), HOME: home },
    stdin: new TextEncoder().encode(JSON.stringify({ hook_event_name: "SessionStart" })),
    stdout: "pipe",
    stderr: "pipe",
  })
  return { out: r.stdout.toString(), code: r.exitCode }
}

describe("machine-role SessionStart text", () => {
  test("cache: short, names secrets-run and ask-human ask, no stale pointers", () => {
    const { out, code } = run("cache")
    expect(code).toBe(0)
    expect(Buffer.byteLength(out)).toBeLessThanOrEqual(460)
    expect(out).toContain("secrets-run")
    expect(out).toContain("ask-human ask")
    for (const stale of ["ask-human" + ".sh", STALE_SECTION, "CLAUDE.md"]) expect(out).not.toContain(stale)
  })
  test("op: names secrets-run, no stale pointer", () => {
    const { out, code } = run("op")
    expect(code).toBe(0)
    expect(out).toContain("secrets-run")
    expect(out).not.toContain(STALE_SECTION)
  })
  test("an unknown word prints nothing", () => {
    const { out, code } = run("bogus")
    expect(code).toBe(0)
    expect(out).toBe("")
  })
  test("a missing marker prints nothing", () => {
    const { out, code } = run(null)
    expect(code).toBe(0)
    expect(out).toBe("")
  })
})
