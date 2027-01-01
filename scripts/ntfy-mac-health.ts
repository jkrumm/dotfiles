#!/usr/bin/env bun
// ntfy-mac-health — reads `ntfy-mac doctor` on the MacBook through `ssh iumac 'report ntfy-mac-doctor'` (read only).
//
// The daily run is the jobrun job com.jkrumm.ntfy-mac-health, so jobs-grade turns a red run into an Issue on dotfiles.
// A fault is a check at "fail", or uptime, delay or cost at "warn". Exit 1 only for a fault the last run did not have
// (or a report that cannot be read); a MacBook that does not answer is unknown, exit 0, and keeps the state.
// Only the messages of uptime, delay and cost are printed: other checks can name the server.
// Environment (tests): NTFY_MAC_HEALTH_TIMEOUT_MS (default 90000). HOME is read as is.
import { spawnSync } from "node:child_process"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"

const HEALTH = new Set(["uptime", "delay", "cost"])

type Check = { name: string; status: string; message: string }

// A gap is known by its start: the text of one that is still open moves with every run.
function key({ name, message }: Check): string {
  if (name !== "uptime") return name
  const start = /, (.+?) to /.exec(message)?.[1]
  return `uptime: ${start ?? message}`
}

function parse(out: string): Check[] | undefined {
  const end = out.lastIndexOf("[exit ")
  if (end < 0) return
  try {
    const { checks } = JSON.parse(out.slice(out.indexOf("{"), end)) as { checks?: Check[] }
    if (Array.isArray(checks) && checks.every((c) => typeof c?.name === "string" && typeof c.status === "string")) return checks
  } catch {}
}

function readState(file: string): Set<string> {
  try {
    return new Set((JSON.parse(readFileSync(file, "utf8")) as { faults: string[] }).faults)
  } catch {
    return new Set()
  }
}

function main(): number {
  const r = spawnSync("ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "iumac", "report ntfy-mac-doctor"], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
    timeout: Number(process.env.NTFY_MAC_HEALTH_TIMEOUT_MS) || 90_000,
    killSignal: "SIGKILL",
  })
  if (r.status === 255 || r.signal) {
    console.log("unknown: MacBook not reachable")
    return 0
  }
  const checks = r.status === 0 ? parse(r.stdout) : undefined
  if (!checks) {
    console.error(`ntfy-mac-health: no readable report (ssh ${r.error?.message ?? `exit ${r.status}`})`)
    return 1
  }
  if (!checks.some((c) => c.name === "uptime")) {
    console.log("unknown: app has no health checks yet")
    return 0
  }

  const faults = checks.filter((c) => c.status === "fail" || (c.status === "warn" && HEALTH.has(c.name)))
  const file = join(process.env.HOME!, ".local", "state", "ntfy-mac-health", "state.json")
  const known = readState(file)
  let fresh = false
  for (const c of faults) {
    const seen = known.has(key(c))
    fresh ||= !seen
    console.log(`${seen ? "known" : "new"}: ${c.name}${HEALTH.has(c.name) ? `: ${c.message}` : ""}`)
  }
  if (faults.length === 0) console.log("ok")
  mkdirSync(dirname(file), { recursive: true })
  writeFileSync(file, `${JSON.stringify({ faults: faults.map(key) })}\n`)
  return fresh ? 1 : 0
}

if (import.meta.main) process.exitCode = main()
