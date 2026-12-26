#!/usr/bin/env bun

/**
 * Claude session -> herdr-core terminal labels, so `scripts/hc-resume.ts` can restore the session.
 *
 * SessionStart: `hc label $HC_TERMINAL_ID jk.claude.session=<id> jk.claude.config=<CLAUDE_CONFIG_DIR> jk.claude.mcp=<CLAUDE_MCP_ALLOW>`
 * (`jk.claude.config=` removes the label for the `iu` account, so a reused terminal never keeps the
 * previous account; `jk.claude.mcp=` removes the MCP names the same way, a session without `--mcp` has none), and `jk.notes=accept`: the terminal takes notes from other agents (`agent-note`, docs/remote-dev.md
 * §Agent notes; `agent-note accept --off` withdraws it until the next session start). SessionEnd: `jk.claude.session=`
 * and `jk.notes=` — a session the user quit is never resumed and takes no more notes;
 * a lost program fires no SessionEnd, which is the case resume is for.
 *
 * SessionStart of a conversation also tells the core how to start it again: an OSC 7577 report naming Claude's process
 * and `scripts/hc-core-resume.sh`, written to Claude's terminal and signed with the terminal's OSC7577_TOKEN, plus
 * `jk.claude.resume=core` so `hc-resume` gives the core 60 s first. No report for a factory terminal (`factory.key`,
 * except the `plan:` tabs: the factory resumes its own) or for `claude -p`. A deliberate exit withdraws both.
 *
 * Only inside a core terminal (HC_TERMINAL_ID set): any `hc` call auto-starts a core otherwise.
 * Bounded and never fails the session: exit 0 always, errors to stderr.
 */

import { createHash } from "node:crypto"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { releasePlace } from "../scripts/hc-core-resume"
import { modelFlags, RESUME_BY } from "../scripts/hc-resume"

const TIMEOUT_MS = 5000
const RESUME_SCRIPT = join(import.meta.dir, "..", "scripts", "hc-core-resume.sh")
const SHELLS = new Set(["sh", "bash", "zsh", "fish", "dash", "ksh"])

// SessionEnd `reason` values per the Claude Code hooks docs: clear, resume, logout, prompt_input_exit, other.
// Claude also fires SessionEnd on SIGTERM (reboot, logout of the OS), reason `other`: that is the case
// resume exists for, so the label stays. Cleared only for a deliberate exit: `prompt_input_exit` (the user
// quit from the prompt) and `logout` (/logout). `clear` and `resume` start another session whose
// SessionStart relabels the terminal; unknown reasons keep the label.
const DELIBERATE_EXIT = new Set(["prompt_input_exit", "logout"])

type Input = { session_id?: string; hook_event_name?: string; reason?: string }
type Env = Record<string, string | undefined>

/** The `hc label` arguments for a hook event, or null when there is nothing to label. `resume` is what to set
 *  `jk.claude.resume` to on a session start ("core" = a report went out), undefined to leave it alone. */
export function labelArgs(input: Input, env: Env, resume?: "core" | ""): string[] | null {
  const terminal = env.HC_TERMINAL_ID
  if (!terminal) return null
  if (input.hook_event_name === "SessionEnd") {
    return DELIBERATE_EXIT.has(input.reason ?? "") ? ["label", terminal, "jk.claude.session=", "jk.notes=", `${RESUME_BY}=`] : null
  }
  if (input.hook_event_name !== "SessionStart" || !input.session_id) return null
  return [
    "label", terminal,
    `jk.claude.session=${input.session_id}`,
    `jk.claude.config=${env.CLAUDE_CONFIG_DIR ?? ""}`,
    `jk.claude.mcp=${env.CLAUDE_MCP_ALLOW ?? ""}`,
    "jk.notes=accept",
    ...(resume === undefined ? [] : [`${RESUME_BY}=${resume}`]),
  ]
}

/** A session someone talks to: not `claude -p` or the SDK, whose end is its own. */
export const isInteractive = (env: Env): boolean => (env.CLAUDE_CODE_ENTRYPOINT ?? "cli") === "cli"

/** A terminal the factory runs gets no report: it resumes its leads itself and would take a resumed one for lost.
 *  The `plan:<repo>` tabs are the exception, nothing but the core and hc-resume brings them back. */
export const takesReport = (labels: Record<string, string>): boolean => !labels["factory.key"] || labels["factory.key"].startsWith("plan:")

/** The command the core is told to run: the session, its account and MCP names, and what model and effort it runs on. */
export function resumeArgv(session: string, env: Env, claudeArgs: string[], script = RESUME_SCRIPT): string[] {
  const flags = modelFlags(claudeArgs).map((f) => f.replace(/'/g, ""))
  return [script, session, env.CLAUDE_CONFIG_DIR ?? "", env.CLAUDE_MCP_ALLOW ?? "", ...flags]
}

/** One OSC 7577 report for the process `pid`; without `argv` it withdraws that process's earlier one. */
export function report(o: { pid: number; time: number; token: string; argv?: string[] }): string {
  const word = o.argv ? `argv=${o.argv.map((a) => Buffer.from(a).toString("base64")).join(",")}` : "clear=1"
  const body = `pid=${o.pid}:time=${o.time}:${word}`
  return `\x1b]7577;${body}:mac=${createHash("sha256").update(`${body}:${o.token}`).digest("hex")}\x07`
}

function ps(pid: number, field: string): string {
  const r = Bun.spawnSync(["ps", "-o", `${field}=`, "-p", String(pid)], { stdout: "pipe", stderr: "ignore", timeout: TIMEOUT_MS })
  const out = r.stdout.toString().trim()
  if (r.exitCode !== 0 || !out) throw new Error(`ps -o ${field} -p ${pid} failed`)
  return out
}

/** Claude's process: the first ancestor of the hook that is no shell. */
function claudePid(): number {
  let pid = process.ppid
  while (pid > 1 && SHELLS.has(ps(pid, "comm").replace(/^-/, "").split("/").pop()!)) pid = Number(ps(pid, "ppid"))
  if (pid <= 1) throw new Error("no Claude process above the hook")
  return pid
}

/** Writes a report to the terminal Claude runs in: the hook's own output is captured by Claude. */
function send(pid: number, token: string, argv?: string[]): void {
  const tty = ps(pid, "tty")
  if (!/^ttys?\d+$|^pts\/\d+$/.test(tty)) throw new Error(`process ${pid} has no terminal (${tty})`)
  writeFileSync(`/dev/${tty}`, report({ pid, time: Math.floor(Date.now() / 1000), token, argv }))
}

async function hc(args: string[]): Promise<string> {
  const proc = Bun.spawn([process.env.HC_BIN || "hc", ...args], { stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: TIMEOUT_MS })
  const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
  if (code !== 0) throw new Error(`hc exited ${code}: ${err.trim().slice(0, 300)}`)
  return out
}

/** Tells the core how to resume this session; "core" when a report went out, "" when this terminal gets none. */
async function arm(session: string, terminal: string, env: Env): Promise<"core" | "" | undefined> {
  const token = env.OSC7577_TOKEN
  if (!token) return ""
  try {
    const { labels = {} } = JSON.parse(await hc(["get", terminal, "--json"])) as { labels?: Record<string, string> }
    if (!takesReport(labels)) return ""
    const pid = claudePid()
    const args = ps(pid, "args").split(/\s+/)
    // A nested `claude -p` can inherit the outer entrypoint: it must not touch the outer conversation's label.
    if (args.includes("-p") || args.includes("--print")) return undefined
    send(pid, token, resumeArgv(session, env, args))
    return "core"
  } catch (error) {
    console.error(`hc-session-label: no resume report: ${(error as Error).message}`)
    return ""
  }
}

async function main() {
  try {
    const input = JSON.parse(await Bun.stdin.text()) as Input
    const env = process.env
    if (!env.HC_TERMINAL_ID) return
    let resume: "core" | "" | undefined
    if (input.hook_event_name === "SessionStart" && input.session_id && isInteractive(env)) {
      resume = await arm(input.session_id, env.HC_TERMINAL_ID, env)
      releasePlace(input.session_id)
    }
    if (input.hook_event_name === "SessionEnd" && DELIBERATE_EXIT.has(input.reason ?? "") && env.OSC7577_TOKEN && isInteractive(env)) {
      try { send(claudePid(), env.OSC7577_TOKEN) } catch (error) { console.error(`hc-session-label: report not withdrawn: ${(error as Error).message}`) }
    }
    const args = labelArgs(input, env, resume)
    if (args) await hc(args)
  } catch (error) {
    console.error("hc-session-label hook error:", error)
  }
}

if (import.meta.main) {
  await main()
  process.exit(0)
}
