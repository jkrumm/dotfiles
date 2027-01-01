#!/usr/bin/env bun
// ardia-sidebar: bring the pinned part of Ardia's sidebar (tiles and folders) to the layout in dotfiles-private.
//
// Usage: ardia-sidebar.ts [--check]
//
// The layout is data in dotfiles-private (ardia/sidebar.json, a private repo): this script carries no address.
// It only adds, moves, orders, renames and re-homes pins through the app's own control socket, so Ardia has to be open. It never
// removes one: a pin the file does not know is named and left alone. An existing pin is taken over when it carries the
// entry's name, else when its home is the entry's address, else when it is on the same host and was never renamed.
// --check reads only: exit 0 when nothing would change, else exit 1 naming the changes.

import { readFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

export type Entry = { name: string; url: string }
export type Folder = { name: string; icon?: string; color?: string; collapsed?: boolean; tabs: Entry[] }
export type Layout = { tiles: Entry[]; folders: Folder[] }
export type Pin = { id: string; kind: "tile" | "row"; group: string | null; customTitle: string | null; title: string; home: string }
export type Group = { id: string; name: string }
export type Op = Record<string, unknown> & { op: string }
export type Plan = { ops: Op[]; homes: { tab: string; url: string; inFolder: boolean }[]; changes: string[]; unknown: Pin[] }

const isEntry = (e: unknown): e is Entry =>
  typeof e === "object" && e !== null && typeof (e as Entry).name === "string" && /^https?:\/\//.test((e as Entry).url)

export function parseLayout(text: string): Layout {
  const data = JSON.parse(text) as Layout
  if (!Array.isArray(data.tiles) || !Array.isArray(data.folders)) throw new Error("the layout needs tiles and folders")
  const entries = [...data.tiles, ...data.folders.flatMap((f) => f.tabs)]
  const bad = entries.find((e) => !isEntry(e))
  if (bad) throw new Error(`not a {name, url} entry: ${JSON.stringify(bad)}`)
  for (const names of [entries.map((e) => e.name), data.folders.map((f) => f.name)]) {
    const twice = names.find((n, i) => names.indexOf(n) !== i)
    if (twice) throw new Error(`the name "${twice}" is used twice`)
  }
  return data
}

/** Ardia drops a given name that equals the page's own title, so that title counts as the name. */
const named = (p: Pin, name: string) => (p.customTitle ?? p.title) === name
const same = (a: string, b: string) => a.replace(/\/$/, "") === b.replace(/\/$/, "")
const host = (url: string) => /^https?:\/\/([^/?#]+)/.exec(url)?.[1] ?? url

export function plan(layout: Layout, pins: Pin[], groups: Group[]): Plan {
  const entries = [...layout.tiles, ...layout.folders.flatMap((f) => f.tabs)]
  const claimed = new Map<Entry, Pin>()
  const free = new Set(pins)
  const claim = (matches: (e: Entry, p: Pin) => boolean) => {
    for (const e of entries) {
      if (claimed.has(e)) continue
      const pin = [...free].find((p) => matches(e, p))
      if (!pin) continue
      claimed.set(e, pin)
      free.delete(pin)
    }
  }
  claim((e, p) => p.customTitle === e.name)
  claim((e, p) => named(p, e.name) && host(p.home) === host(e.url))
  claim((e, p) => same(p.home, e.url))
  claim((e, p) => p.customTitle === null && host(p.home) === host(e.url))

  const out: Plan = { ops: [], homes: [], changes: [], unknown: [...free] }
  const opened: string[] = []
  const push = (op: Op) => `$${out.ops.push(op) - 1}`

  /** The entry's tab as an id the next operations can name; opened when no pin holds it. */
  const ensure = (e: Entry, kind: "tile" | "row"): { ref: string; pin?: Pin } => {
    const pin = claimed.get(e)
    if (!pin) {
      const ref = push({ op: "open", urls: [e.url], pin: kind })
      push({ op: "tab.rename", tab: ref, title: e.name })
      opened.push(ref)
      out.changes.push(`add ${e.name}`)
      return { ref }
    }
    if (!named(pin, e.name)) {
      push({ op: "tab.rename", tab: pin.id, title: e.name })
      out.changes.push(`rename to ${e.name}`)
    }
    if (!same(pin.home, e.url)) {
      out.homes.push({ tab: pin.id, url: e.url, inFolder: pin.group !== null })
      out.changes.push(`set the address of ${e.name}`)
    }
    return { ref: pin.id, pin }
  }

  /** True when the pins already stand in the order of the entries; `pins` is in sidebar order. */
  const inOrder = (tabs: { pin?: Pin }[]) => {
    const at = tabs.map((t) => (t.pin ? pins.indexOf(t.pin) : -1))
    return at.every((n, i) => n >= 0 && (i === 0 || n > at[i - 1]!))
  }

  const tiles = layout.tiles.map((e) => ({ e, ...ensure(e, "tile") }))
  for (const t of tiles) {
    if (!t.pin || t.pin.kind === "tile") continue
    push({ op: "tab.pin", tabs: [t.ref], as: "tile" })
    out.changes.push(`make ${t.e.name} a tile`)
  }
  /** The order of a move holds only beside an anchor: without one Ardia keeps the order the sidebar had. */
  const order = ([first, ...rest]: string[]) => {
    if (first && rest.length > 0) push({ op: "tab.move", tabs: rest, after: first })
  }
  if (!inOrder(tiles)) {
    order(tiles.map((t) => t.ref))
    out.changes.push("order the tiles")
  }
  for (const f of layout.folders) {
    const group = groups.find((g) => g.name === f.name)
    const tabs = f.tabs.map((e) => ({ e, ...ensure(e, "row") }))
    for (const t of tabs) if (t.pin?.kind === "tile") push({ op: "tab.pin", tabs: [t.ref], as: "row" })
    const refs = tabs.map((t) => t.ref)
    const moving = tabs.filter((t) => !group || t.pin?.group !== group.id)
    if (!group) {
      const { icon, color, collapsed } = f
      push({ op: "group.create", tabs: refs, name: f.name, ...(icon && { icon }), ...(color && { color }), collapsed: collapsed ?? true })
      order(refs)
      out.changes.push(`create the folder ${f.name}`)
    } else if (moving.length > 0 || !inOrder(tabs)) {
      if (moving.length > 0) push({ op: "tab.move", tabs: moving.map((t) => t.ref), group: group.id })
      order(refs)
      for (const t of moving) if (t.pin) out.changes.push(`move ${t.e.name} to ${f.name}`)
      if (moving.length === 0) out.changes.push(`order ${f.name}`)
    }
  }
  if (opened.length > 0) push({ op: "tab.sleep", tabs: opened })
  return out
}

function call<T>(args: string[], input?: unknown): T {
  const run = Bun.spawnSync(["ardia", ...args], {
    stdin: input === undefined ? "ignore" : new TextEncoder().encode(JSON.stringify(input)),
    stdout: "pipe",
    stderr: "pipe",
  })
  const text = run.stdout.toString()
  if (run.exitCode !== 0) throw new Error(`ardia ${args[0]} ${args[1] ?? ""}: ${run.stderr.toString().trim() || text.trim()}`)
  return JSON.parse(text) as T
}

/** A batch that stops half way is a normal reply with ok false, so the reply decides, not the exit code alone. */
function apply(ops: Op[]): void {
  const reply = call<{ ok: boolean; error?: { message: string } | null }>(["apply", "--json"], ops)
  if (!reply.ok) throw new Error(`Ardia stopped the batch: ${reply.error?.message ?? "no reason given"}`)
}

type Node = { type: string; id: string; name?: string; items?: Node[] }
type Space = { shown: boolean; topApps: Node[]; pinned: Node[] }

function readPins(): { pins: Pin[]; groups: Group[] } {
  const tree = call<{ windows: { focused: boolean; kind: string; spaces: Space[] }[] }>(["tabs", "--json"])
  const normal = tree.windows.filter((w) => w.kind === "normal")
  const space = (normal.find((w) => w.focused) ?? normal[0])?.spaces.find((s) => s.shown)
  if (!space) throw new Error("Ardia has no open window")
  const pins: Pin[] = []
  const groups: Group[] = []
  const walk = (nodes: Node[], kind: "tile" | "row", group: string | null) => {
    for (const n of nodes) {
      if (n.type === "tab") {
        const tab = call<{ customTitle: string | null; title: string; pinnedUrl: string | null; url: string }>(["call", "tabs.get", "-p", `tab=${n.id}`, "--json"])
        pins.push({ id: n.id, kind, group, customTitle: tab.customTitle, title: tab.title, home: tab.pinnedUrl ?? tab.url })
        continue
      }
      if (n.type === "group") groups.push({ id: n.id, name: n.name ?? "" })
      walk(n.items ?? [], kind, n.type === "group" ? n.id : group)
    }
  }
  walk(space.topApps, "tile", null)
  walk(space.pinned, "row", null)
  return { pins, groups }
}

function main(argv: string[]): number {
  const check = argv[0] === "--check"
  if (argv.length > (check ? 1 : 0)) throw new Error("usage: ardia-sidebar.ts [--check]")
  const repo = process.env.SECRETS_PRIVATE_REPO ?? join(homedir(), "SourceRoot/dotfiles-private")
  const layout = parseLayout(readFileSync(join(repo, "ardia/sidebar.json"), "utf8"))
  const read = () => {
    const { pins, groups } = readPins()
    return plan(layout, pins, groups)
  }
  let todo = read()
  for (const p of todo.unknown) console.log(`ardia-sidebar: not in the layout, left alone: ${p.customTitle ?? p.home}`)
  if (todo.changes.length === 0) {
    console.log("ardia-sidebar: ok — the sidebar matches the layout, nothing written")
    return 0
  }
  if (check) {
    console.error(`ardia-sidebar: drift: ${todo.changes.join(", ")} — run make ardia-sidebar`)
    return 1
  }
  const changes = todo.changes
  // Ardia refuses a new home for a tab in a folder, and a move into a folder makes the loaded page the home. So such a tab
  // comes out, gets its home and sleeps; the moves below file it again.
  for (const h of todo.homes) {
    if (h.inFolder) apply([{ op: "tab.move", tabs: [h.tab], group: null }])
    call(["call", "tabs.setPinnedUrl", "-p", `tab=${h.tab}`, "-p", `url=${h.url}`, "--json"])
    apply([{ op: "tab.sleep", tabs: [h.tab] }])
  }
  if (todo.homes.length > 0) todo = read()
  if (todo.ops.length > 0) apply(todo.ops)
  todo = read()
  if (todo.changes.length > 0) throw new Error(`the write did not converge, still open: ${todo.changes.join(", ")}`)
  console.log(`ardia-sidebar: ok — ${changes.length} changes: ${changes.join(", ")}`)
  return 0
}

if (import.meta.main) {
  try {
    process.exit(main(process.argv.slice(2)))
  } catch (e) {
    console.error(`ardia-sidebar: ${e instanceof Error ? e.message : String(e)}`)
    process.exit(1)
  }
}
