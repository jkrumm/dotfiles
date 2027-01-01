import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test"
setDefaultTimeout(30_000)
import { spawnSync } from "node:child_process"
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const SCRIPT = join(import.meta.dir, "ntfy-mac-health.ts")
const dir = mkdtempSync(join(tmpdir(), "ntfy-mac-health-"))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

type Check = [name: string, status: string, message?: string]
const OK: Check[] = [["config", "ok", "Server: https://ntfy.example.com"], ["uptime", "ok"], ["delay", "ok"], ["cost", "ok"]]
const GAP = "The app was off for 83 h, 2026-12-27 08:00 to 2026-12-30 19:00"

const doctor = (checks: Check[], rc = 0) =>
  `${JSON.stringify({ checks: checks.map(([name, status, message = "fine"]) => ({ name, status, message })), ok: true })}\n[exit ${rc}]\n`

// A fresh HOME (state file) and a stub ssh on PATH that prints `out` and exits `rc`.
function host(id: string) {
  const home = join(dir, id)
  spawnSync("mkdir", ["-p", join(home, "bin")])
  return (out: string, rc = 0, extra: { script?: string; env?: Record<string, string> } = {}) => {
    writeFileSync(join(home, "out"), out)
    const stub = join(home, "bin", "ssh")
    writeFileSync(stub, `#!/bin/sh\n${extra.script ?? `cat '${join(home, "out")}'; exit ${rc}`}\n`)
    chmodSync(stub, 0o755)
    const r = spawnSync(process.execPath, [SCRIPT], {
      encoding: "utf8",
      env: { ...process.env, HOME: home, PATH: `${join(home, "bin")}:${process.env.PATH}`, ...extra.env },
    })
    return { code: r.status, out: r.stdout + r.stderr }
  }
}

describe("ntfy-mac-health", () => {
  test("an unreachable MacBook is unknown, exit 0: ssh 255 or killed", () => {
    const run = host("unreachable")
    const refused = run("", 255)
    expect(refused).toEqual({ code: 0, out: "unknown: MacBook not reachable\n" })
    const hung = run("", 0, { script: "exec sleep 30", env: { NTFY_MAC_HEALTH_TIMEOUT_MS: "300" } })
    expect(hung).toEqual({ code: 0, out: "unknown: MacBook not reachable\n" })
  })

  test("all ok exits 0", () => {
    expect(host("ok")(doctor(OK)).code).toBe(0)
  })

  test("an uptime warn exits 1 once; the same warn is known on the next run", () => {
    const run = host("uptime")
    const out = doctor([...OK.slice(0, 1), ["uptime", "warn", GAP]])
    const first = run(out)
    expect(first.code).toBe(1)
    expect(first.out).toContain(`new: uptime: ${GAP}`)
    // An unreachable run in between leaves the state alone.
    run("", 255)
    const second = run(out)
    expect(second.code).toBe(0)
    expect(second.out).toContain("known: uptime")
    // Another gap is a new fault.
    expect(run(doctor([["uptime", "warn", "The app was off for 20 min, 2026-12-31 09:00 to 2026-12-31 09:20"]])).code).toBe(1)
  })

  test("a gap that is still open is one fault while its text moves, also once it has closed", () => {
    const run = host("open")
    const open = (now: string) => doctor([["uptime", "warn", `The app was off for 3 h, 2026-12-30 08:00 to still off at ${now}`]])
    expect(run(open("2026-12-30 11:00")).code).toBe(1)
    expect(run(open("2026-12-31 09:30")).code).toBe(0)
    expect(run(doctor([["uptime", "warn", "The app was off for 26 h, 2026-12-30 08:00 to 2026-12-31 10:00"]])).code).toBe(0)
  })

  test("delay and cost are known by name, and a fault that cleared is new again", () => {
    const run = host("delay")
    const late = (n: number) => doctor([...OK.slice(0, 2), ["delay", "warn", `${n} of 100 late`], ["cost", "warn", `${n} MB`]])
    expect(run(late(5)).code).toBe(1)
    expect(run(late(6)).code).toBe(0)
    expect(run(doctor(OK)).code).toBe(0)
    expect(run(late(5)).code).toBe(1)
  })

  test("any other warn is ignored", () => {
    const r = host("duplicate")(doctor([...OK, ["duplicate-install", "warn", "2 copies"]]))
    expect(r.code).toBe(0)
    expect(r.out).not.toContain("2 copies")
  })

  test("a failing check is a fault named alone, its message is never printed", () => {
    const r = host("fail")(doctor([...OK, ["server", "fail", "https://ntfy.example.com unreachable"]], 1))
    expect(r.code).toBe(1)
    expect(r.out).toContain("new: server")
    expect(r.out).not.toContain("example.com")
  })

  test("no uptime check is unknown, exit 0", () => {
    const r = host("old")(doctor([["config", "ok"]]))
    expect(r).toEqual({ code: 0, out: "unknown: app has no health checks yet\n" })
  })

  test("unreadable output and a refused report exit 1 without echoing it", () => {
    const run = host("garbage")
    for (const [out, rc] of [["private-text", 0], ["private-text\n[exit 127]\n", 0], ["", 126]] as const) {
      const r = run(out, rc)
      expect(r.code).toBe(1)
      expect(r.out).not.toContain("private-text")
    }
  })
})
