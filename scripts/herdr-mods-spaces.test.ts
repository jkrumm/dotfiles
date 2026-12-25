// What the Herdr mod jk-spaces asks its host: which repo each space's place is in, and nothing it does not draw. The host
// modules exist only inside the app, so they are stubbed, and every exec and folder watch is recorded.
import { afterEach, beforeEach, expect, mock, setDefaultTimeout, setSystemTime, test } from "bun:test"
setDefaultTimeout(30_000)

type Call = { cmd: string; args: string[]; cwd?: string }
let calls: Call[] = []
let watched: string[] = []
let sp: Record<string, unknown>[] = []
let ps: Record<string, unknown>[] = []
let repos: Record<string, [top: string, common: string]> = {}
let away = new Set<string>()
let slow: Promise<unknown> | undefined

const stubClass = class {}
const stub = (): unknown => new Proxy(() => stub(), { get: () => stub() })
const exec = async (cmd: string, args: string[], opts: { cwd?: string } = {}) => {
  calls.push({ cmd, args, cwd: opts.cwd })
  if (cmd !== "git") return { code: 1, stdout: "", stderr: "" }
  await slow
  if (away.has(opts.cwd ?? "")) throw new Error("machine away")
  const repo = repos[opts.cwd ?? ""]
  if (!repo) return { code: 128, stdout: "", stderr: "fatal: not a git repository" }
  if (args.includes("status")) return { code: 0, stdout: "# branch.head master\n", stderr: "" }
  const stdout = args.flatMap((a) => (a === "--show-toplevel" ? [repo[0]] : a === "--git-common-dir" ? [repo[1]] : [])).join("\n")
  return { code: 0, stdout: `${stdout}\n`, stderr: "" }
}
const host = () => {
  mock.module("gpui-kit", () => ({ View: stubClass, div: stub, svg: stub }))
  mock.module("gpui-base", () => ({ h_flex: stub, v_flex: stub }))
  mock.module("herdr", () => ({
    spaces: () => sp, panes: () => ps, machines: () => [{ name: "mini", layout: "ready" }], window: () => ({ active: true }),
    exec, hc: async () => ({ code: 1, stdout: "", stderr: "" }), home: () => "/home/x",
    watchFolder: (path: string) => (watched.push(path), Promise.reject(new Error("a watch never ends in the app"))),
    layout: stub, run: stub, openOverlay: stub, theme: stub, shared: stub, setShared: stub,
  }))
}
host()
const { default: Spaces } = await import("../config/herdr-app/mods/jk-spaces/main.js")
;(globalThis as Record<string, unknown>).localStorage = { getItem: () => null, setItem: () => {} }

const space = (id: string, folder: string, machine?: string) => ({ id, folder, machine, name: id, tabs: [{ id: `t-${id}` }] })
const pane = (id: string, cwd: string, program: Record<string, boolean>) => ({ pane: `p-${id}`, tab: `t-${id}`, terminal: true, cwd, program })

let spawned: Promise<unknown>[] = []
let timers: ((cx: unknown) => void)[] = []
const cx = {
  notify: () => {},
  spawn: (fn: (c: unknown) => Promise<unknown>) => void spawned.push(fn(cx)),
  timer: { every: (_ms: number, fn: (c: unknown) => void) => void timers.push(fn) },
}
const settle = async () => {
  while (spawned.length) await Promise.all(spawned.splice(0))
}
// Every timer of the mod fires once, a while after the last time.
let clock = 0
const tick = async (ms = 1000) => {
  setSystemTime(new Date((clock += ms)))
  for (const fn of timers) fn(cx)
  await settle()
}
const git = () => calls.filter((c) => c.cmd === "git")
const start = async () => {
  const view = new Spaces() as unknown as {
    init(p: unknown, c: unknown): void
    ordered(): { w: { id: string }; tree: string | null }[]
  }
  view.init({}, cx)
  await settle()
  await tick()
  return view
}

beforeEach(() => {
  host()
  calls = []
  watched = []
  spawned = []
  timers = []
  away = new Set()
  slow = undefined
  clock = 1_800_000_000_000
  setSystemTime(new Date(clock))
  sp = [space("app", "/src/app"), space("plain", "/src/plain"), space("wt", "/src/app-wt"), space("far", "/src/far", "mini")]
  ps = []
  repos = {
    "/src/app": ["/src/app", "/src/app/.git"],
    "/src/app-wt": ["/src/app-wt", "/src/app/.git"],
    "/src/far": ["/src/far", "/src/far/.git"],
  }
})
afterEach(() => void setSystemTime())

test("one rev-parse per new place, nothing else about git or agents, and no folder watch", async () => {
  await start()
  for (let i = 0; i < 5; i++) await tick(120_000)
  expect(calls.filter((c) => c.cmd === "sh")).toEqual([])
  expect(git().map((c) => [c.args[0], c.cwd])).toEqual(
    ["/src/app", "/src/plain", "/src/app-wt", "/src/far"].map((cwd) => ["rev-parse", cwd]),
  )
  expect(watched).toEqual([])
})

test("a git call that answers after the second tick asks each place once", async () => {
  let answer = () => {}
  slow = new Promise<void>((r) => (answer = r))
  const view = new Spaces() as unknown as { init(p: unknown, c: unknown): void }
  view.init({}, cx)
  for (let i = 0; i < 2; i++) for (const fn of timers) fn(cx)
  answer()
  await settle()
  await tick()
  expect(git().map((c) => c.cwd)).toEqual(["/src/app", "/src/plain", "/src/app-wt", "/src/far"])
})

test("a place that was no repo is asked again when a command ends, a repo is not", async () => {
  ps = [pane("app", "/src/app", {}), pane("plain", "/src/plain", {})]
  await start()
  calls = []
  repos["/src/plain"] = ["/src/plain", "/src/plain/.git"]
  ps = [pane("app", "/src/app", { shell: true }), pane("plain", "/src/plain", { shell: true })]
  await tick()
  expect(git().map((c) => c.cwd)).toEqual(["/src/plain"])
})

test("a place git could not answer for is asked again after a while", async () => {
  away = new Set(["/src/far"])
  await start()
  calls = []
  await tick()
  expect(git()).toEqual([])
  away = new Set()
  await tick(61_000)
  await tick(61_000)
  expect(git().map((c) => c.cwd)).toEqual(["/src/far"])
})

test("a worktree is listed under its checkout", async () => {
  const view = await start()
  expect(view.ordered().map((r) => [r.w.id, r.tree])).toEqual([["app", null], ["wt", "└─"], ["plain", null], ["far", null]])
})
