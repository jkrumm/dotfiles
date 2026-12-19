#!/usr/bin/env bun
// ui-sdk-watch — a weekly watch on two moving targets for the basalt-ui UI SDK rebuild (plan row loop-sdk-watch).
//
//   ui-sdk-watch.ts check   read npm's dist-tags.latest of @ui-sdk/react, shadcn's DEFAULT_CONFIG base and basalt-ui's
//                           exact pin (when it holds one), then file one factory signal on basalt-ui per event and value
//
// Events:
//   latest has no prerelease part          "UI SDK 1.0 trigger: latest is <v>"
//   shadcn's default base is ui-sdk        "shadcn default trigger: DEFAULT_CONFIG base is ui-sdk"
//   the exact pin differs from latest      "UI SDK moved from <pin> to <latest>"  (only once basalt-ui pins the package)
// The first run only records the baseline in state.json, so a trigger that already holds then files on the next weekly run.
// A run that sees an event it already filed files nothing.
// A source in an unexpected shape, or a refused signal, fails the run (exit 1) with the reason on stderr; the event
// is not recorded as filed, so the next run retries it.
//
// Environment (tests and tools): UI_SDK_WATCH_STATE_DIR (default ~/.local/state/ui-sdk-watch), UI_SDK_WATCH_FACTORY
// (default factory), UI_SDK_WATCH_PACKAGE_JSON (default ~/SourceRoot/basalt-ui/packages/basalt-ui/package.json),
// UI_SDK_WATCH_REGISTRY_URL, UI_SDK_WATCH_SHADCN_URL.
import { spawnSync } from "node:child_process"
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"

export const PACKAGE = "@ui-sdk/react"
const SIGNAL_REPO = "basalt-ui"
const EXACT = /^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$/
const STABLE = /^\d+\.\d+\.\d+$/

export interface Config {
  stateDir: string
  factory: string
  packageJson: string
  registryUrl: string
  shadcnUrl: string
  now: Date
}
export type FetchText = (url: string) => Promise<string>

export interface Values {
  latest: string
  base: string
  pin: string | null
}
export interface Event {
  key: string
  title: string
  text: string
}
interface State {
  baseline_at: string
  last: Values
  filed: Record<string, { at: string; title: string }>
}

// The default base of shadcn's DEFAULT_CONFIG object. A file without that object, or without a string base in it, throws.
export function defaultBase(source: string): string {
  const object = source.match(/DEFAULT_CONFIG\b[^=]*=\s*\{([\s\S]*?)\n\}/)
  if (!object) throw new Error("shadcn config.ts has no DEFAULT_CONFIG object: the shape the watch reads has moved")
  const base = object[1]!.match(/\bbase\s*:\s*["']([^"']+)["']/)
  if (!base) throw new Error("shadcn DEFAULT_CONFIG has no string base: the shape the watch reads has moved")
  return base[1]!
}

// basalt-ui's pin: an exact version of the package in any dependency list. A range (^, ~) is no pin.
export function readPin(packageJson: string): string | null {
  if (!existsSync(packageJson)) return null
  const pkg = JSON.parse(readFileSync(packageJson, "utf8"))
  for (const field of ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"]) {
    const v = pkg?.[field]?.[PACKAGE]
    if (typeof v === "string" && EXACT.test(v)) return v
  }
  return null
}

export function events(v: Values): Event[] {
  const facts = (what: string) => [
    `event: ${what}`,
    `package: ${PACKAGE}`,
    `latest: ${v.latest}`,
    `pin: ${v.pin ?? "none (basalt-ui does not pin an exact version)"}`,
    `default base: ${v.base}`,
    `sources: https://registry.npmjs.org/${PACKAGE} (dist-tags.latest), shadcn-ui/ui apps/v4/registry/config.ts (DEFAULT_CONFIG base)`,
    `plan: loop-sdk-watch (docs/plan.yaml)`,
  ].join("\n")
  const out: Event[] = []
  if (STABLE.test(v.latest)) {
    const title = `UI SDK 1.0 trigger: latest is ${v.latest}`
    out.push({ key: `trigger-1.0:${v.latest}`, title, text: `${facts(title)}\n\nThe first trigger of the plan: latest has lost its prerelease part. Start the rebuild of src/ui on an exact pin.` })
  }
  if (v.base === "ui-sdk") {
    const title = "shadcn default trigger: DEFAULT_CONFIG base is ui-sdk"
    out.push({ key: "trigger-shadcn-default:ui-sdk", title, text: `${facts(title)}\n\nThe second trigger of the plan: shadcn now defaults to ui-sdk. The rebuild is the same work; decide the default base for the generated components.` })
  }
  if (v.pin && v.pin !== v.latest) {
    const title = `UI SDK moved from ${v.pin} to ${v.latest}`
    out.push({ key: `moved:${v.pin}->${v.latest}`, title, text: `${facts(title)}\n\nThe pinned tag moved. Decide whether the pin moves, and re-run the matrices if it does.` })
  }
  return out
}

async function readValues(cfg: Config, fetchText: FetchText): Promise<Values> {
  const registry = JSON.parse(await fetchText(cfg.registryUrl))
  const latest = registry?.["dist-tags"]?.latest
  if (typeof latest !== "string" || !EXACT.test(latest)) throw new Error(`npm ${PACKAGE} dist-tags.latest is not a version: ${String(latest)}`)
  const base = defaultBase(await fetchText(cfg.shadcnUrl))
  return { latest, base, pin: readPin(cfg.packageJson) }
}

function readState(file: string): State | null {
  if (!existsSync(file)) return null
  try {
    return JSON.parse(readFileSync(file, "utf8")) as State
  } catch {
    throw new Error(`${file} is unreadable: move it aside to take a new baseline`)
  }
}

function writeAtomic(file: string, state: State) {
  mkdirSync(dirname(file), { recursive: true })
  const tmp = `${file}.${process.pid}.tmp`
  writeFileSync(tmp, JSON.stringify(state, null, 2) + "\n")
  renameSync(tmp, file)
}

function fileSignal(cfg: Config, ev: Event): boolean {
  const r = spawnSync(cfg.factory, ["signal", "file", "--from", "agent:dotfiles", "--repo", SIGNAL_REPO, "--title", ev.title, "--text", ev.text], { encoding: "utf8", timeout: 60_000 })
  if (r.status !== 0) console.error(`ui-sdk-watch: signal to ${SIGNAL_REPO} refused: ${(r.stderr || r.stdout || r.error?.message || "").trim().slice(0, 300)}`)
  return r.status === 0
}

export async function check(cfg: Config, fetchText: FetchText): Promise<number> {
  const v = await readValues(cfg, fetchText)
  const file = join(cfg.stateDir, "state.json")
  const at = cfg.now.toISOString()
  const prev = readState(file)
  const shown = `latest ${v.latest}, default base ${v.base}, pin ${v.pin ?? "none"}`
  if (!prev) {
    writeAtomic(file, { baseline_at: at, last: v, filed: {} })
    console.log(`ui-sdk-watch: baseline recorded: ${shown}; no signal on the first run`)
    return 0
  }
  const filed = { ...prev.filed }
  let failures = 0
  for (const ev of events(v)) {
    if (filed[ev.key]) {
      console.log(`ui-sdk-watch: already filed: ${ev.title}`)
      continue
    }
    if (!fileSignal(cfg, ev)) {
      failures++
      continue
    }
    filed[ev.key] = { at, title: ev.title }
    console.log(`ui-sdk-watch: filed: ${ev.title}`)
  }
  writeAtomic(file, { baseline_at: prev.baseline_at, last: v, filed })
  console.log(`ui-sdk-watch: ${shown}`)
  return failures ? 1 : 0
}

if (import.meta.main) {
  const home = process.env.HOME ?? ""
  const cfg: Config = {
    stateDir: process.env.UI_SDK_WATCH_STATE_DIR ?? join(home, ".local", "state", "ui-sdk-watch"),
    factory: process.env.UI_SDK_WATCH_FACTORY ?? "factory",
    packageJson: process.env.UI_SDK_WATCH_PACKAGE_JSON ?? join(home, "SourceRoot", "basalt-ui", "packages", "basalt-ui", "package.json"),
    registryUrl: process.env.UI_SDK_WATCH_REGISTRY_URL ?? `https://registry.npmjs.org/${PACKAGE}`,
    shadcnUrl: process.env.UI_SDK_WATCH_SHADCN_URL ?? "https://raw.githubusercontent.com/shadcn-ui/ui/main/apps/v4/registry/config.ts",
    now: new Date(),
  }
  const fetchText: FetchText = async (url) => {
    const r = await fetch(url, { signal: AbortSignal.timeout(30_000) })
    if (!r.ok) throw new Error(`${url} answered ${r.status}`)
    return r.text()
  }
  const cmd = process.argv[2] ?? "check"
  if (cmd !== "check") {
    console.error("usage: ui-sdk-watch.ts check")
    process.exit(64)
  }
  check(cfg, fetchText).then(
    (rc) => process.exit(rc),
    (e: Error) => {
      console.error(`ui-sdk-watch: ${e.message}`)
      process.exit(1)
    },
  )
}
