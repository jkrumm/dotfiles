#!/usr/bin/env bun

/**
 * Tells Iris when a session Hermes started stops or needs the owner: a push for "waits for you" and "needs you".
 *
 * Stop -> kind `waits` (the last 200 characters of the turn's final message), Notification -> kind `needs-you`
 * (its message, cut to 200 characters). Does nothing unless RD_STARTED_BY=hermes (set by the session skill on
 * every start, copied into the spawn's env by `rd`: docs/remote-dev.md), so the owner's own sessions stay silent.
 * Sends the tab name (FACTORY_SESSION), the event and that text to Iris's `POST /v1/notify` {title, body, key};
 * the transcript file is never read.
 *
 * The base URL and the bearer token are secrets-run refs (NOTIFY_URL_REF, NOTIFY_TOKEN_REF): no host or key in
 * this file. Debounce: one post per session id and event per 120 s, a timestamp file under ~/.claude/hermes-notify/.
 * Bounded by a 5 s timeout and never fails the session: exit 0 always, errors to stderr.
 */

import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

const TIMEOUT_MS = 5000
const DEBOUNCE_MS = 120_000
const TITLE_MAX = 100
const BODY_MAX = 200
const KEY_MAX = 64
const NOTIFY_URL_REF = "op://mini/iris/notify-url"
const NOTIFY_TOKEN_REF = "op://mini/iris/agent-notify-token"

type Env = Record<string, string | undefined>
type HookInput = { session_id?: string; hook_event_name?: string; message?: string; last_assistant_message?: string }
type Kind = "waits" | "needs-you"
export type Notice = { title: string; body: string; key: string }

const KINDS: Record<string, Kind> = { Stop: "waits", Notification: "needs-you" }
const HEADLINE: Record<Kind, string> = { waits: "waits for you", "needs-you": "needs you" }
const FALLBACK_BODY: Record<Kind, string> = { waits: "The session waits for you.", "needs-you": "The session waits for you." }

/** Cut to `max` code points (a surrogate pair is never split). */
function cut(text: string, max: number): string {
  const points = Array.from(text.trim())
  return points.length <= max ? points.join("") : points.slice(0, max).join("")
}

/** The last `max` code points of the text (a surrogate pair is never split). */
function tail(text: string, max: number): string {
  const points = Array.from(text)
  return points.slice(Math.max(0, points.length - max)).join("")
}

/** The push for a hook event, or null when this session or event is not to be announced. */
export function buildNotice(input: HookInput, env: Env): Notice | null {
  if (env.RD_STARTED_BY !== "hermes") return null
  const kind = KINDS[input.hook_event_name ?? ""]
  if (!kind) return null
  const tab = env.FACTORY_SESSION?.trim() || "session"
  const flat = (kind === "waits" ? input.last_assistant_message : input.message)?.replace(/\s+/g, " ").trim() ?? ""
  const body = kind === "waits" ? tail(flat, BODY_MAX) : cut(flat, BODY_MAX)
  return {
    title: cut(`${tab} ${HEADLINE[kind]}`, TITLE_MAX),
    body: body || FALLBACK_BODY[kind],
    // Same tab and kind replace an earlier banner (APNs collapse id: [A-Za-z0-9._:-], at most 64).
    key: cut(`hermes:${tab}:${kind}`.replace(/[^A-Za-z0-9._:-]/g, "_"), KEY_MAX),
  }
}

export type Deps = {
  now: () => number
  fetch: (url: string, init: RequestInit) => Promise<Response>
  secret: (ref: string) => Promise<string>
  stateDir: string
}

function stamp(dir: string, input: HookInput): string {
  const safe = `${input.session_id ?? "none"}.${input.hook_event_name}`.replace(/[^A-Za-z0-9._-]/g, "_")
  return join(dir, safe)
}

function recentlySent(file: string, now: number): boolean {
  try {
    const sentAt = Number(readFileSync(file, "utf8"))
    return Number.isFinite(sentAt) && now - sentAt < DEBOUNCE_MS
  } catch {
    return false
  }
}

/** Posts the notice for a hook event; true when one went out. Throws on a failed post (the caller logs it). */
export async function notify(input: HookInput, env: Env, deps: Deps): Promise<boolean> {
  const notice = buildNotice(input, env)
  if (!notice) return false
  const file = stamp(deps.stateDir, input)
  if (recentlySent(file, deps.now())) return false
  const [base, token] = await Promise.all([deps.secret(NOTIFY_URL_REF), deps.secret(NOTIFY_TOKEN_REF)])
  const res = await deps.fetch(`${base.replace(/\/+$/, "")}/v1/notify`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify(notice),
    signal: AbortSignal.timeout(TIMEOUT_MS - 1000),
  })
  if (!res.ok) throw new Error(`notify answered ${res.status}`)
  mkdirSync(deps.stateDir, { recursive: true })
  writeFileSync(file, String(deps.now()))
  return true
}

async function readSecret(ref: string): Promise<string> {
  const proc = Bun.spawn([process.env.SECRETS_RUN_BIN || "secrets-run", "read", ref], {
    stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: TIMEOUT_MS - 1000,
  })
  const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
  if (code !== 0 || !out.trim()) throw new Error(`secrets-run read ${ref} exited ${code}: ${err.trim().slice(0, 200)}`)
  return out.trim()
}

async function main() {
  try {
    const input = JSON.parse(await Bun.stdin.text()) as HookInput
    await notify(input, process.env, {
      now: Date.now,
      fetch,
      secret: readSecret,
      stateDir: process.env.HERMES_NOTIFY_DIR || join(homedir(), ".claude", "hermes-notify"),
    })
  } catch (error) {
    console.error("hermes-notify hook error:", error instanceof Error ? error.message : error)
  }
}

if (import.meta.main) {
  await main()
  process.exit(0)
}
