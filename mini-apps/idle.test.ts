import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs"
import { createServer, type Server } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { parseRegistry, type Row } from "../scripts/mini-registry"
import { cachedDoorPorts, lastRequests, main, mergeLast, planIdle } from "./idle"

const MIN = 60000
const NOW = 1_800_000_000_000

const row = (over: Partial<Row>): Row => ({
  name: "pg", tier: "on-demand", kind: "dev-server", state: "running", footprint_mib: 100, budget_mib: 400, over: false, doors: ["basalt-playground"],
  pri: null, below_band: false, can_start: true, can_stop: true, repo: "r", idle_minutes: 30, ...over,
})
const access = (host: string, uri: string, ts: number) => JSON.stringify({ ts: ts / 1000, request: { host, uri } })

describe("lastRequests", () => {
  test("keeps the newest request per door and skips the probes, the wake and the page itself", () => {
    const log = [
      access("basalt-playground.mini.example", "/", NOW - 50 * MIN),
      access("basalt-playground.mini.example", "/src/main.tsx", NOW - 10 * MIN),
      access("basalt-playground.mini.example", "/_up/x", NOW - 1 * MIN),
      access("fpp.mini.example:443", "/_wake/", NOW - 1 * MIN),
      access("fpp.test", "/", NOW - 20 * MIN),
      "not json",
      "",
    ].join("\n")
    const last = lastRequests(log)
    expect(last.get("basalt-playground")).toBe(NOW - 10 * MIN)
    expect(last.get("fpp")).toBe(NOW - 20 * MIN)
  })
})

describe("mergeLast", () => {
  test("a request that scrolled out of the log tail is remembered from an earlier run", () => {
    const merged = mergeLast({ a: NOW - 5 * MIN, gone: 1 }, new Map([["b", NOW - MIN]]), ["a", "b", "c"])
    expect(merged).toEqual({ a: NOW - 5 * MIN, b: NOW - MIN })
  })

  test("the newer of the remembered and the seen time wins", () => {
    expect(mergeLast({ a: NOW - 20 * MIN }, new Map([["a", NOW - 2 * MIN]]), ["a"])).toEqual({ a: NOW - 2 * MIN })
    expect(mergeLast({ a: NOW - 2 * MIN }, new Map([["a", NOW - 20 * MIN]]), ["a"])).toEqual({ a: NOW - 2 * MIN })
  })
})

describe("planIdle", () => {
  const plan = (rows: Row[], last: Record<string, number>, firstSeen: Record<string, number> = {}) =>
    planIdle({ rows, last: new Map(Object.entries(last)), firstSeen, now: NOW })

  test("a server with no request for its window stops", () => {
    const p = plan([row({})], { "basalt-playground": NOW - 31 * MIN }, { pg: NOW - 120 * MIN })
    expect(p.stop).toEqual(["pg"])
  })

  test("a recent request keeps it", () => {
    expect(plan([row({})], { "basalt-playground": NOW - 5 * MIN }, { pg: NOW - 120 * MIN }).stop).toEqual([])
  })

  test("a server just started counts from its start, not from an old request", () => {
    const p = plan([row({})], { "basalt-playground": NOW - 90 * MIN }, { pg: NOW - 2 * MIN })
    expect(p.stop).toEqual([])
  })

  test("a server never seen before is dated now", () => {
    const p = plan([row({})], {})
    expect(p.stop).toEqual([])
    expect(p.firstSeen).toEqual({ pg: NOW })
  })

  test("the window is per service", () => {
    const p = plan([row({ idle_minutes: 5 })], { "basalt-playground": NOW - 6 * MIN }, { pg: NOW - 60 * MIN })
    expect(p.stop).toEqual(["pg"])
  })

  test("any door of the service keeps it up", () => {
    const p = plan([row({ doors: ["fpp", "fpp-server"] })], { fpp: NOW - 90 * MIN, "fpp-server": NOW - 1 * MIN }, { pg: NOW - 200 * MIN })
    expect(p.stop).toEqual([])
  })

  test("only a running on-demand dev server is judged", () => {
    const rows = [row({ name: "a", state: "stopped" }), row({ name: "b", tier: "manual" }), row({ name: "c", kind: "launchd" }), row({ name: "d", can_stop: false })]
    const p = plan(rows, {}, Object.fromEntries(rows.map((r) => [r.name, NOW - 500 * MIN])))
    expect(p.stop).toEqual([])
    expect(Object.keys(p.firstSeen)).toEqual(["d"])
  })

  test("a server that stopped drops out of the first-seen map", () => {
    expect(plan([row({ state: "stopped" })], {}, { pg: NOW - 1 * MIN }).firstSeen).toEqual({})
  })
})

describe("the door probe before ps", () => {
  const listen = (host: string) => new Promise<Server>((resolve) => {
    const server = createServer((sock) => sock.destroy())
    server.listen(0, host, () => resolve(server))
  })
  const portOf = (server: Server) => (server.address() as { port: number }).port
  const close = (server: Server) => new Promise((resolve) => server.close(resolve))

  const load = (extra = "") => parseRegistry(`services:
  - { name: a, repo: r, kind: dev-server, tier: on-demand, door: a, memory_mib: 1${extra} }
  - { name: b, repo: r, kind: dev-server, tier: on-demand, door: b, memory_mib: 1 }
`, "test")

  // runs the job once and returns the registry calls it made
  async function run(ports: [string, number][], { extra = "" } = {}) {
    const dir = mkdtempSync(join(tmpdir(), "idle-"))
    const doorLog = join(dir, "doors.log")
    const stateFile = join(dir, "idle.json")
    writeFileSync(doorLog, "")
    writeFileSync(stateFile, JSON.stringify({ firstSeen: { a: 1 }, last: { a: 2 } }))
    const calls: string[][] = []
    const registry = async (args: string[]) => { calls.push(args); return { rc: 0, out: JSON.stringify({ services: [] }) } }
    const rc = await main({ doorLog, stateFile, load: () => load(extra), doorPorts: async () => new Map(ports), registry })
    const state = JSON.parse(readFileSync(stateFile, "utf8"))
    rmSync(dir, { recursive: true, force: true })
    expect(rc).toBe(0)
    return { calls, state }
  }

  async function closedPort() {
    const server = await listen("127.0.0.1")
    const port = portOf(server)
    await close(server)
    return port
  }

  test("no open port starts no registry process, forgets first-seen and keeps the last requests", async () => {
    const port = await closedPort()
    const { calls, state } = await run([["a", port], ["b", port]])
    expect(calls).toEqual([])
    expect(state).toEqual({ firstSeen: {}, last: { a: 2 } })
  })

  for (const host of ["127.0.0.1", "::1"]) {
    test(`one open port on ${host} runs the full path`, async () => {
      const server = await listen(host)
      const { calls } = await run([["a", await closedPort()], ["b", portOf(server)]])
      await close(server)
      expect(calls).toEqual([["ps", "--format", "json"]])
    })
  }

  test("a process: row runs the full path with every port closed", async () => {
    const { calls } = await run([["a", await closedPort()]], { extra: ", process: node" })
    expect(calls).toEqual([["ps", "--format", "json"]])
  })
})

describe("cachedDoorPorts", () => {
  test("adapts once per Caddyfile mtime", async () => {
    const dir = mkdtempSync(join(tmpdir(), "idle-"))
    const caddyfile = join(dir, "Caddyfile")
    writeFileSync(caddyfile, "")
    let adapted = 0
    const read = () => cachedDoorPorts(caddyfile, join(dir, "doors.json"), async () => { adapted++; return `a\t700${adapted}\t0\t-\t-\n` })
    expect(await read()).toEqual(new Map([["a", 7001]]))
    expect(await read()).toEqual(new Map([["a", 7001]]))
    utimesSync(caddyfile, new Date(), new Date(Date.now() + 5000))
    expect(await read()).toEqual(new Map([["a", 7002]]))
    rmSync(dir, { recursive: true, force: true })
  })

  test("a failed read is null and is not cached", async () => {
    const dir = mkdtempSync(join(tmpdir(), "idle-"))
    writeFileSync(join(dir, "Caddyfile"), "")
    expect(await cachedDoorPorts(join(dir, "Caddyfile"), join(dir, "doors.json"), async () => null)).toBeNull()
    expect(await cachedDoorPorts(join(dir, "Caddyfile"), join(dir, "doors.json"), async () => "a\t7001\t0\t-\t-\n")).toEqual(new Map([["a", 7001]]))
    rmSync(dir, { recursive: true, force: true })
  })
})
