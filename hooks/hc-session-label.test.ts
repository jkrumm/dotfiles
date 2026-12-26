import { afterAll, beforeAll, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { isInteractive, labelArgs, report, resumeArgv, takesReport } from "./hc-session-label"
import { resumeLine } from "../scripts/hc-resume"

const HOOK = join(import.meta.dir, "hc-session-label.ts")
let dir: string
let fake: string
let calls: string

beforeAll(() => {
  dir = mkdtempSync(join(tmpdir(), "hc-label-"))
  calls = join(dir, "calls")
  fake = join(dir, "hc")
  writeFileSync(fake, `#!/bin/sh\necho "$@" >> "${calls}"\n[ -n "$HC_FAIL" ] && { echo boom >&2; exit 2; }\nexit 0\n`)
  chmodSync(fake, 0o755)
})
afterAll(() => rmSync(dir, { recursive: true, force: true }))

function run(event: object, env: Record<string, string>) {
  rmSync(calls, { force: true })
  const base: Record<string, string> = { ...(process.env as Record<string, string>) }
  for (const k of ["HC_TERMINAL_ID", "CLAUDE_CONFIG_DIR", "CLAUDE_MCP_ALLOW", "HC_FAIL", "OSC7577_TOKEN", "CLAUDE_CODE_ENTRYPOINT"]) delete base[k]
  const r = Bun.spawnSync(["bun", HOOK], {
    env: { ...base, HC_BIN: fake, ...env },
    stdin: new TextEncoder().encode(JSON.stringify(event)),
    stdout: "pipe", stderr: "pipe",
  })
  let log = ""
  try { log = readFileSync(calls, "utf8").trim() } catch {}
  return { code: r.exitCode, log, stderr: r.stderr.toString() }
}

test("SessionStart labels the terminal with session and config", () => {
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7", CLAUDE_CONFIG_DIR: "/h/.claude-me" })
  expect(r.code).toBe(0)
  expect(r.log).toBe("label t7 jk.claude.session=s1 jk.claude.config=/h/.claude-me jk.claude.mcp= jk.notes=accept jk.claude.resume=")
})

test("iu (CLAUDE_CONFIG_DIR unset) removes the config label", () => {
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7" })
  expect(r.log).toBe("label t7 jk.claude.session=s1 jk.claude.config= jk.claude.mcp= jk.notes=accept jk.claude.resume=")
})

test("the named MCP servers ride in jk.claude.mcp, comma-separated", () => {
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7", CLAUDE_MCP_ALLOW: "onepagelove,paper" })
  expect(r.log).toBe("label t7 jk.claude.session=s1 jk.claude.config= jk.claude.mcp=onepagelove,paper jk.notes=accept jk.claude.resume=")
})

test("SessionEnd clears the session label only for a deliberate exit", () => {
  for (const reason of ["prompt_input_exit", "logout"]) {
    const r = run({ session_id: "s1", hook_event_name: "SessionEnd", reason }, { HC_TERMINAL_ID: "t7" })
    expect(r.log).toBe("label t7 jk.claude.session= jk.notes= jk.claude.resume=")
  }
})

test("SessionEnd keeps the label for other, clear, resume, unknown or missing reasons (SIGTERM fires `other`)", () => {
  for (const reason of ["other", "clear", "resume", "weird", undefined]) {
    const r = run({ session_id: "s1", hook_event_name: "SessionEnd", reason }, { HC_TERMINAL_ID: "t7" })
    expect(r.code).toBe(0)
    expect(r.log).toBe("")
  }
})

test("no HC_TERMINAL_ID: hc is never called", () => {
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, {})
  expect(r.code).toBe(0)
  expect(r.log).toBe("")
})

test("a failing hc or bad stdin still exits 0", () => {
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7", HC_FAIL: "1" })
  expect(r.code).toBe(0)
  expect(r.stderr).toContain("hc exited 2")
  expect(labelArgs({ hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7" })).toBeNull()
})

test("a lead's terminal gets no report: the label says the core resumes nothing", () => {
  writeFileSync(fake, `#!/bin/sh\necho "$@" >> "${calls}"\n[ "$1" = get ] && echo '{"labels":{"factory.key":"lead-1-1"}}'\nexit 0\n`)
  const r = run({ session_id: "s1", hook_event_name: "SessionStart" }, { HC_TERMINAL_ID: "t7", OSC7577_TOKEN: "x" })
  writeFileSync(fake, `#!/bin/sh\necho "$@" >> "${calls}"\n[ -n "$HC_FAIL" ] && { echo boom >&2; exit 2; }\nexit 0\n`)
  expect(r.log).toBe("get t7 --json\nlabel t7 jk.claude.session=s1 jk.claude.config= jk.claude.mcp= jk.notes=accept jk.claude.resume=")
})

test("who gets a report: conversations and planning tabs, no lead, team member or claude -p", () => {
  expect(takesReport({})).toBe(true)
  expect(takesReport({ "factory.key": "plan:dotfiles" })).toBe(true)
  expect(takesReport({ "factory.key": "lead-1-1" })).toBe(false)
  expect(isInteractive({})).toBe(true)
  expect(isInteractive({ CLAUDE_CODE_ENTRYPOINT: "cli" })).toBe(true)
  expect(isInteractive({ CLAUDE_CODE_ENTRYPOINT: "sdk-cli" })).toBe(false)
})

test("the labels of a session start and a deliberate exit", () => {
  const env = { HC_TERMINAL_ID: "t7" }
  expect(labelArgs({ session_id: "s1", hook_event_name: "SessionStart" }, env, "core")).toContain("jk.claude.resume=core")
  expect(labelArgs({ hook_event_name: "SessionEnd", reason: "logout" }, env)).toContain("jk.claude.resume=")
  expect(labelArgs({ hook_event_name: "SessionEnd", reason: "other" }, env)).toBeNull()
})

test("a second account, a model and an effort come back through the reported command", () => {
  const id = "0d6f3a52-1c1e-4a55-9d0e-aaaaaaaaaaaa"
  const me = join(process.env.HOME!, ".claude-me")
  const [script, session, config, mcp, ...flags] = resumeArgv(id, { CLAUDE_CONFIG_DIR: me }, ["claude", "--model", "sonnet", "--effort=high", "--settings", "{}"], "/r/s.sh")
  expect([script, session, config, mcp]).toEqual(["/r/s.sh", id, me, ""])
  expect(flags).toEqual(["--model", "sonnet", "--effort", "high"])
  expect(resumeLine({ "jk.claude.session": session, "jk.claude.config": config, "jk.claude.mcp": mcp }, flags)).toBe(
    `CLAUDE_CONFIG_DIR='${me}' CLAUDE_ACCOUNT_PICKED=me claude --dangerously-skip-permissions --strict-mcp-config --model 'sonnet' --effort 'high' --resume ${id}`
  )
})

test("the report is signed as the core checks it (its own published test vector)", () => {
  expect(report({ pid: 74877, time: 1795543200, token: "dummy-token-replace-me" })).toBe(
    "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x07"
  )
  expect(report({ pid: 5, time: 9, token: "t", argv: ["/a", ""] })).toContain(";pid=5:time=9:argv=L2E=,:mac=")
})
