import { afterAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { spawnSync } from "node:child_process"
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const SCRIPT = join(import.meta.dir, "door-check.ts")
const dir = mkdtempSync(join(tmpdir(), "door-check-"))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

function table(name: string, doors: Record<string, string>): string {
  const file = join(dir, `${name}.yaml`)
  const rows = Object.entries(doors).map(([domain, status]) => ({ domain, owner: `${domain}-repo`, cli: "stub", status }))
  writeFileSync(file, JSON.stringify({ doors: rows }))
  return file
}

function run(args: string[], env: Record<string, string> = {}) {
  const r = spawnSync(process.execPath, [SCRIPT, ...args], { encoding: "utf8", env: { DOOR_CHECK_RETRY_DELAY_MS: "10", ...process.env, ...env } })
  return { code: r.status, out: r.stdout + r.stderr }
}

describe("door-check", () => {
  const mixed = table("mixed", {
    good: "echo secret-figure-1",
    bad: "echo secret-figure-2; echo broken pipe to the door >&2; exit 3",
  })

  test("names the failing door, exits 1 and never prints a command's stdout", () => {
    const r = run(["--file", mixed])
    expect(r.code).toBe(1)
    expect(r.out).toMatch(/^ok good \d+$/m)
    expect(r.out).toMatch(/^FAIL bad \(bad-repo\) 3 broken pipe to the door$/m)
    // Red twice: the first attempt and the retry both print.
    expect(r.out.match(/^FAIL bad /gm)).toHaveLength(2)
    // The stubs' stdout; the command text itself is only printed by --list.
    expect(r.out).not.toContain("secret-figure")
  })

  test("a door that fails once and passes on the retry exits 0, and the first failure stays in the output", () => {
    const marker = join(dir, "once")
    const file = table("once", { flaky: `if [ -e ${marker} ]; then exit 0; fi; touch ${marker}; echo scanner busy >&2; exit 1` })
    const r = run(["--file", file])
    expect(r.code).toBe(0)
    expect(r.out).toContain("FAIL flaky (flaky-repo) 1 scanner busy")
    expect(r.out).toMatch(/^ok flaky \d+ retried$/m)
  })

  test("the scanner door names its red check on stderr and prints ok when green", () => {
    const stubHome = (name: string, body: string[]) => {
      const home = join(dir, name)
      mkdirSync(join(home, ".local", "bin"), { recursive: true })
      const stub = join(home, ".local", "bin", "paper")
      writeFileSync(stub, ["#!/bin/sh", ...body, ""].join("\n"))
      chmodSync(stub, 0o755)
      return home
    }
    const red = stubHome("scanner-red", [
      "printf '%s\\n' '{\"ok\":false,\"checks\":[{\"name\":\"share\",\"ok\":true,\"message\":\"reachable\"},{\"name\":\"scanner\",\"ok\":false,\"message\":\"no answer from the device\"}]}'",
      "exit 1",
    ])
    const bad = run(["--only", "scanner"], { HOME: red })
    expect(bad.code).toBe(1)
    expect(bad.out).toMatch(/^FAIL scanner \(paper\) 1 scanner: no answer from the device$/m)
    expect(bad.out).not.toContain("share")
    const green = stubHome("scanner-green", [
      "printf '%s\\n' '{\"ok\":true,\"checks\":[{\"name\":\"scanner\",\"ok\":true,\"message\":\"reachable\"}]}'",
      "exit 0",
    ])
    const ok = run(["--only", "scanner"], { HOME: green })
    expect(ok.code).toBe(0)
    expect(ok.out).toMatch(/^ok scanner \d+$/m)
  })

  test("--only runs one door and exits 0 when it works", () => {
    const r = run(["--file", mixed, "--only", "good"])
    expect(r.code).toBe(0)
    expect(r.out).not.toContain("bad")
    expect(run(["--file", mixed, "--only", "nope"]).code).toBe(2)
  })

  test("a failure carries at most 200 characters of stderr", () => {
    const file = table("long", { loud: "printf 'x%.0s' $(seq 1 500) >&2; exit 1" })
    expect(run(["--file", file]).out.split("\n")[0]).toBe(`FAIL loud (loud-repo) 1 ${"x".repeat(200)}`)
  })

  test("a hanging door fails as a timeout, children included", () => {
    const file = table("hang", { stuck: "sleep 30 & wait" })
    const r = run(["--file", file], { DOOR_CHECK_TIMEOUT_MS: "300" })
    expect(r.code).toBe(1)
    expect(r.out).toContain("FAIL stuck (stuck-repo) timeout")
  })

  test("--list prints every row and runs nothing", () => {
    const marker = join(dir, "ran")
    const file = table("list", { one: `touch ${marker}`, two: "false" })
    const r = run(["--file", file, "--list"])
    expect(r.code).toBe(0)
    expect(r.out.trim().split("\n")).toHaveLength(2)
    expect(spawnSync("test", ["-e", marker]).status).toBe(1)
  })

  test("the committed table lists its nine domains", () => {
    const rows = run(["--list"]).out.trim().split("\n")
    expect(rows.map((l) => l.split(" ")[0])).toEqual(["vault", "documents", "scanner", "files", "finance", "mail", "calendar", "tasks", "argo"])
  })
})
