import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { type JobState, gradeAll } from "./lib/jobs-grade.ts"
import { HELP, OPTIONS, acquireLock, nextState, parseArgs, wantsHelp, writeAtomic } from "./jobrun.ts"
import { scratchTmp } from "./lib/test-tmp.ts"

scratchTmp("jobrun")

const SCRIPT = join(import.meta.dir, "jobrun.ts")
let dir: string

beforeAll(() => {
  dir = mkdtempSync(join(tmpdir(), "jobrun-"))
})
afterAll(() => rmSync(dir, { recursive: true, force: true }))

function jobrun(args: string[], env: Record<string, string> = {}) {
  const r = Bun.spawnSync(["bun", SCRIPT, ...args], {
    env: { ...process.env, JOBRUN_STATE_DIR: dir, JOBRUN_SOURCEROOT: join(dir, "src"), JOBRUN_OTLP_ENDPOINT: "off", ...env },
    stdout: "pipe", stderr: "pipe",
  })
  return { rc: r.exitCode, out: r.stdout.toString(), err: r.stderr.toString() }
}
async function jobrunAsync(args: string[], env: Record<string, string> = {}) {
  const p = Bun.spawn(["bun", SCRIPT, ...args], { env: { ...process.env, JOBRUN_STATE_DIR: dir, JOBRUN_SOURCEROOT: join(dir, "src"), JOBRUN_OTLP_ENDPOINT: "off", ...env }, stdout: "ignore", stderr: "ignore" })
  return { rc: await p.exited }
}
// Short TERM -> KILL grace and pipe drain; production defaults are 10 s and 2 s.
const FAST = { JOBRUN_KILL_GRACE_MS: "300", JOBRUN_DRAIN_MS: "200" }
const state = (label: string) => JSON.parse(readFileSync(join(dir, `${label}.json`), "utf8")) as JobState

describe("help", () => {
  test("every environment variable jobrun reads for its callers is in the help text", () => {
    const names = new Set(readFileSync(SCRIPT, "utf8").match(/(?<=process\.env\.)JOBRUN_(?!KILL_GRACE|DRAIN)[A-Z_]+/g))
    expect(names).toContain("JOBRUN_OTLP_ENDPOINT")
    for (const n of names) expect(HELP, n).toContain(n)
  })
  test("every option the parser accepts is in the help text", () => {
    // parseArgs reads its allowed set from OPTIONS; a flag it accepts that is not in OPTIONS throws "unknown option"
    for (const o of OPTIONS) {
      expect(HELP, o.flag).toContain(o.flag)
      expect(() => parseArgs(["l", "--owner", "d", ...(o.flag === "--owner" ? [] : [o.flag, "1"]), "--", "true"])).not.toThrow()
    }
    expect(() => parseArgs(["l", "--owner", "d", "--bogus", "1", "--", "true"])).toThrow(/unknown option/)
  })
  test("--help before the first -- asks for help; one after it belongs to the command", () => {
    expect(wantsHelp([])).toBe(true)
    expect(wantsHelp(["--help"])).toBe(true)
    expect(wantsHelp(["-h"])).toBe(true)
    expect(wantsHelp(["help"])).toBe(true)
    expect(wantsHelp(["l", "--help"])).toBe(true)
    expect(wantsHelp(["l", "--owner", "d", "--timeout", "5", "--help"])).toBe(true)
    expect(wantsHelp(["l", "--owner", "d", "--", "cmd", "--help"])).toBe(false)
    expect(wantsHelp(["l", "--owner", "d", "--", "true"])).toBe(false)
  })
  test("`jobrun <label> --help` prints the help on stdout, exits 0 and runs no job", () => {
    const marker = join(dir, "help-ran")
    for (const args of [["--help"], ["-h"], ["help"], [], ["helpjob", "--help"], ["helpjob", "--owner", "dotfiles", "--timeout", "5", "--help", "--", "touch", marker]]) {
      const r = jobrun(args)
      expect(r.rc, args.join(" ")).toBe(0)
      expect(r.out, args.join(" ")).toBe(HELP)
    }
    expect(existsSync(marker)).toBe(false)
    expect(existsSync(join(dir, "helpjob.json"))).toBe(false)
  })
  test("a --help after -- still reaches the command", () => {
    const r = jobrun(["passthru", "--owner", "dotfiles", "--", "echo", "--help"])
    expect(r.rc).toBe(0)
    expect(r.out).toContain("--help")
    expect(r.out).not.toContain("Usage: jobrun")
  })
})

describe("parseArgs", () => {
  test("full form", () => {
    const a = parseArgs(["l", "--owner", "dotfiles", "--every", "300", "--timeout", "20", "--lock", "x", "--kuma", "op://a/b/c", "--", "echo", "hi"])
    expect(a).toEqual({ label: "l", owner: "dotfiles", every: 300, timeout: 20, lock: "x", kuma: "op://a/b/c", cmd: ["echo", "hi"] })
  })
  test("rejects missing owner, missing command, bad label, bad number", () => {
    expect(() => parseArgs(["l", "--", "true"])).toThrow(/owner/)
    expect(() => parseArgs(["l", "--owner", "d"])).toThrow(/usage/)
    expect(() => parseArgs(["a/b", "--owner", "d", "--", "true"])).toThrow(/label/)
    expect(() => parseArgs(["l", "--owner", "d", "--every", "0", "--", "true"])).toThrow(/positive/)
    expect(() => parseArgs(["l", "--owner", "d", "--evry", "5", "--", "true"])).toThrow(/unknown option/)
    expect(() => parseArgs(["l", "--owner", "../x", "--", "true"])).toThrow(/bad owner/)
  })
})

describe("state + atomic write", () => {
  test("writeAtomic leaves no tmp file and replaces content", () => {
    const p = join(dir, "atomic", "x.json")
    writeAtomic(p, "1")
    writeAtomic(p, "2")
    expect(readFileSync(p, "utf8")).toBe("2")
    expect(Array.from(new Bun.Glob("*.tmp").scanSync(join(dir, "atomic")))).toEqual([])
  })
  test("nextState counters: fail, fail, ok resets; last_ok survives failures", () => {
    const a = { label: "c", owner: "o", every: 60, timeout: null, lock: null, kuma: null, cmd: ["x"] }
    const t0 = Date.parse("2026-10-16T10:00:00Z")
    const run = (rc: number, at: number) => ({ run_id: `r${at}`, started: at, finished: at + 1000, rc, tail: [], sha: null })
    const s1 = nextState(null, a, run(0, t0))
    const s2 = nextState(s1, a, run(1, t0 + 60_000))
    const s3 = nextState(s2, a, run(1, t0 + 120_000))
    expect([s2.consecutive_fail, s3.consecutive_fail, s3.fails_24h]).toEqual([1, 2, 2])
    expect(s3.last_ok).toBe(s1.last_ok)
    const s4 = nextState(s3, a, run(0, t0 + 180_000))
    expect([s4.consecutive_fail, s4.fails_24h]).toEqual([0, 2])
  })
  test("an interrupted run (jobrun told to stop) is not counted as a failure", () => {
    const a = { label: "c", owner: "o", every: 60, timeout: null, lock: null, kuma: null, cmd: ["x"] }
    const t0 = Date.parse("2026-10-16T10:00:00Z")
    const ok = nextState(null, a, { run_id: "a", started: t0, finished: t0 + 1, rc: 0, tail: [], sha: null })
    const intr = nextState(ok, a, { run_id: "b", started: t0 + 100, finished: t0 + 200, rc: 143, tail: [], sha: null, interrupted: true })
    expect([intr.consecutive_fail, intr.fails_24h, intr.rc, intr.last_ok]).toEqual([0, 0, 143, ok.last_ok])
  })
  test("an undelivered push (75) and a timeout on an overloaded host are not the job's failures; a timeout on a healthy host is", () => {
    const a = { label: "c", owner: "o", every: 60, timeout: null, lock: null, kuma: null, cmd: ["x"] }
    const t0 = Date.parse("2026-10-16T10:00:00Z")
    const ok = nextState(null, a, { run_id: "a", started: t0, finished: t0 + 1, rc: 0, tail: [], sha: null })
    const run = (rc: number, hostOverloaded?: boolean) => nextState(ok, a, { run_id: "b", started: t0 + 100, finished: t0 + 200, rc, tail: [], sha: null, hostOverloaded })
    expect([run(75).consecutive_fail, run(75).fails_24h, run(75).rc, run(75).last_ok]).toEqual([0, 0, 75, ok.last_ok])
    expect([run(124, true).consecutive_fail, run(124, true).fails_24h, run(124, true).host_overloaded]).toEqual([0, 0, true])
    expect(run(124, true).runs[run(124, true).runs.length - 1]).toMatchObject({ rc: 124, host_overloaded: true })
    expect(run(124, false).runs[1]?.host_overloaded).toBeUndefined()
    expect([run(124, false).consecutive_fail, run(124, false).fails_24h]).toEqual([1, 1])
    expect(run(1, true).consecutive_fail).toBe(1) // overload excuses a timeout, nothing else
  })
  test("fail_times older than 24 h age out; runs keeps the last 5", () => {
    const a = { label: "c", owner: "o", every: 60, timeout: null, lock: null, kuma: null, cmd: ["x"] }
    let s: JobState | null = null
    const t0 = Date.parse("2026-10-16T00:00:00Z")
    for (let i = 0; i < 7; i++) s = nextState(s, a, { run_id: `r${i}`, started: t0 + i * 1000, finished: t0 + i * 1000 + 1, rc: 1, tail: [], sha: null })
    expect(s?.runs.length).toBe(5)
    const later = nextState(s, a, { run_id: "z", started: t0 + 2 * 86_400_000, finished: t0 + 2 * 86_400_000 + 1, rc: 0, tail: [], sha: null })
    expect(later.fails_24h).toBe(0)
  })
})

describe("lock", () => {
  const holder = (name: string, info: object) => {
    mkdirSync(join(dir, "locks", name), { recursive: true })
    writeFileSync(join(dir, "locks", name, "holder.json"), JSON.stringify(info))
  }
  test("second holder is refused, release frees it", () => {
    const rel = acquireLock(dir, "l1")
    expect(rel).not.toBeNull()
    expect(acquireLock(dir, "l1")).toBeNull()
    rel?.()
    const again = acquireLock(dir, "l1")
    expect(again).not.toBeNull()
    again?.()
  })
  test("a dead holder is stolen", () => {
    holder("dead", { pid: 999999, lstart: "x" })
    const stolen = acquireLock(dir, "dead")
    expect(stolen).not.toBeNull()
    stolen?.()
  })
  test("pid reuse: live pid with a different start time is stale", () => {
    holder("reused", { pid: process.pid, lstart: "Thu Jan  1 00:00:00 1970" })
    const stolen = acquireLock(dir, "reused")
    expect(stolen).not.toBeNull()
    stolen?.()
  })
  test("debris without holder.json is stale", () => {
    mkdirSync(join(dir, "locks", "debris"), { recursive: true })
    const stolen = acquireLock(dir, "debris")
    expect(stolen).not.toBeNull()
    stolen?.()
  })
  test("a stolen-then-released lock is not removed by the previous owner", () => {
    const first = acquireLock(dir, "own")
    holder("own", { pid: 999999, lstart: "x" }) // someone else's record now sits there
    first?.()
    expect(existsSync(join(dir, "locks", "own"))).toBe(true)
    rmSync(join(dir, "locks", "own"), { recursive: true })
  })
  test("unknown start time is held, never stolen", () => {
    holder("unknown", { pid: process.pid, lstart: null })
    expect(acquireLock(dir, "unknown")).toBeNull()
    rmSync(join(dir, "locks", "unknown"), { recursive: true })
  })
  test("bad lock names are rejected (no path escape)", () => {
    for (const n of ["../x", "a/b", "..", ".", "/etc"]) expect(() => acquireLock(dir, n)).toThrow(/bad lock name/)
  })
  test("an unwritable state dir throws instead of reading as 'held'", () => {
    if (process.getuid?.() === 0) return console.log("skipped: root writes into a 0500 dir, the permission-denied path cannot be exercised")
    const ro = mkdtempSync(join(tmpdir(), "jobrun-ro-"))
    mkdirSync(join(ro, "locks"))
    chmodSync(join(ro, "locks"), 0o500)
    try {
      expect(() => acquireLock(ro, "x")).toThrow()
    } finally {
      chmodSync(join(ro, "locks"), 0o700)
    }
  })
})

describe("jobrun end to end", () => {
  test("success: timestamps every line, writes state, rc 0", () => {
    const r = jobrun(["ok", "--owner", "dotfiles", "--every", "300", "--", "sh", "-c", "echo hello; echo oops >&2"])
    expect(r.rc).toBe(0)
    expect(r.out).toMatch(/^\d{4}-\d\d-\d\dT[\d:.]+Z hello$/m)
    expect(r.out).toMatch(/Z oops$/m)
    const s = state("ok")
    expect([s.rc, s.consecutive_fail, s.owner, s.every]).toEqual([0, 0, "dotfiles", 300])
    expect(s.last_ok).not.toBeNull()
    expect(s.tail).toEqual(expect.arrayContaining([expect.stringContaining("hello")]))
  })
  test("failure rc propagates and counts", () => {
    jobrun(["bad", "--owner", "o", "--", "sh", "-c", "exit 3"])
    const r = jobrun(["bad", "--owner", "o", "--", "sh", "-c", "exit 3"])
    expect(r.rc).toBe(3)
    expect(state("bad").consecutive_fail).toBe(2)
  })
  test("tail keeps only the last 40 lines", () => {
    jobrun(["long", "--owner", "o", "--", "sh", "-c", "i=0; while [ $i -lt 100 ]; do echo l$i; i=$((i+1)); done"])
    const s = state("long")
    expect(s.tail.length).toBe(40)
    expect(s.tail[39]).toContain("l99")
  })
  test("deadline: TERM kills the whole group, rc 124, state recorded", () => {
    const t = Date.now()
    const r = jobrun(["slow", "--owner", "o", "--timeout", "1", "--", "sh", "-c", "sleep 30 & sleep 30"], FAST)
    expect(r.rc).toBe(124)
    expect(Date.now() - t).toBeLessThan(8000)
    expect(state("slow").rc).toBe(124)
  })
  test("deadline escalates to KILL when TERM is ignored", () => {
    const t = Date.now()
    const r = jobrun(["stubborn", "--owner", "o", "--timeout", "1", "--", "sh", "-c", "trap '' TERM; while :; do sleep 1; done"], FAST)
    expect(r.rc).toBe(124)
    expect(Date.now() - t).toBeLessThan(20000)
  }, 30000)
  test("lock held by a live process: skip with rc 0 and no state", () => {
    const rel = acquireLock(dir, "shared")
    const r = jobrun(["locked", "--owner", "o", "--lock", "shared", "--", "true"])
    rel?.()
    expect(r.rc).toBe(0)
    expect(r.out).toContain("held")
    expect(existsSync(join(dir, "locked.json"))).toBe(false)
  })
  test("a grandchild holding the pipes open does not block the finish", () => {
    const t = Date.now()
    const r = jobrun(["gc", "--owner", "o", "--", "sh", "-c", "sleep 30 & echo started"], FAST)
    expect(r.rc).toBe(0)
    expect(Date.now() - t).toBeLessThan(10000)
    expect(state("gc").rc).toBe(0)
  }, 15000)
  test("unknown command: rc 127, recorded as a failure", () => {
    const r = jobrun(["nocmd", "--owner", "o", "--", "/nonexistent/binary"])
    expect(r.rc).toBe(127)
    expect(state("nocmd").rc).toBe(127)
  })
  test("usage errors exit 64 and write nothing", () => {
    expect(jobrun(["x", "--", "true"]).rc).toBe(64)
  })
  test("--kuma pushes only on success, URL via secrets-run (fake)", async () => {
    const hits: string[] = []
    const srv = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: (req) => (hits.push(new URL(req.url).search), new Response("ok")) })
    const fake = join(dir, "fake-secrets-run")
    writeFileSync(fake, `#!/bin/sh\n[ "$1" = read ] && echo "http://127.0.0.1:${srv.port}/api/push/tok"\n`)
    chmodSync(fake, 0o755)
    const env = { JOBRUN_SECRETS_RUN: fake }
    try {
      expect((await jobrunAsync(["kok", "--owner", "o", "--kuma", "op://v/i/f", "--", "true"], env)).rc).toBe(0)
      expect(hits.length).toBe(1)
      expect(hits[0]).toContain("status=up")
      expect((await jobrunAsync(["kfail", "--owner", "o", "--kuma", "op://v/i/f", "--", "false"], env)).rc).toBe(1)
      expect(hits.length).toBe(1)
    } finally {
      srv.stop(true)
    }
  })
  test("--kuma with an unresolvable ref fails loudly but still records the run", () => {
    const fake = join(dir, "broken-secrets-run")
    writeFileSync(fake, "#!/bin/sh\nexit 1\n")
    chmodSync(fake, 0o755)
    const r = jobrun(["knoref", "--owner", "o", "--kuma", "op://v/i/f", "--", "true"], { JOBRUN_SECRETS_RUN: fake })
    expect(r.rc).toBe(75)
    const s = state("knoref")
    expect([s.rc, s.runs.at(-1).rc]).toEqual([75, 75]) // what jobs-grade grades undelivered
    expect([s.consecutive_fail, s.last_ok]).toEqual([0, s.finished]) // the command itself succeeded
    expect(gradeAll(dir, { now: Date.now(), loaded: () => true }).find((x) => x.label === "knoref")?.grade).toBe("undelivered")
  })
  test("jobrun state is graded by jobs-grade (producer/consumer contract)", () => {
    jobrun(["contract", "--owner", "o", "--every", "300", "--", "true"])
    const rows = gradeAll(dir, { now: Date.now(), loaded: () => true })
    expect(rows.find((x) => x.label === "contract")?.grade).toBe("ok")
  })
})

describe("telemetry", () => {
  // `any`: the body is the parsed OTLP JSON, read only by the assertions below
  type Hit = { path: string; type: string | null; body: any }
  /** A fake agent on a free port; `answer` replaces the 200. */
  async function withReceiver(run: (url: string, hits: Hit[]) => Promise<void>, answer?: () => Response | Promise<Response>) {
    const hits: Hit[] = []
    // Loopback, not the wildcard: a wildcard port 0 can land on a port another process holds on 127.0.0.1, which
    // then answers instead (a run read "HTTP 405").
    const srv = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: async (req) => {
        hits.push({ path: new URL(req.url).pathname, type: req.headers.get("content-type"), body: await req.json() })
        return answer ? answer() : new Response("{}")
      },
    })
    try {
      await run(`http://127.0.0.1:${srv.port}`, hits)
    } finally {
      srv.stop(true)
    }
  }
  async function traced(args: string[], env: Record<string, string>) {
    const p = Bun.spawn(["bun", SCRIPT, ...args], { env: { ...process.env, JOBRUN_STATE_DIR: dir, JOBRUN_SOURCEROOT: join(dir, "src"), ...FAST, ...env }, stdout: "pipe", stderr: "pipe" })
    const [err, rc] = await Promise.all([new Response(p.stderr).text(), p.exited, new Response(p.stdout).text()])
    return { rc, err }
  }
  const span = (hits: Hit[]) => hits.find((h) => h.path === "/v1/traces")?.body.resourceSpans[0].scopeSpans[0].spans[0]
  const metricNames = (hits: Hit[]) => hits.find((h) => h.path === "/v1/metrics")?.body.resourceMetrics[0].scopeMetrics[0].metrics.map((m: { name: string }) => m.name)

  for (const c of [
    { label: "t-ok", rc: 0, code: 1, args: ["--", "true"] },
    { label: "t-fail", rc: 3, code: 2, args: ["--", "sh", "-c", "exit 3"] },
    { label: "t-slow", rc: 124, code: 2, args: ["--timeout", "1", "--", "sleep", "30"] },
  ]) {
    test(`a run with rc ${c.rc} sends its span and both metrics`, () =>
      withReceiver(async (url, hits) => {
        const r = await traced([c.label, "--owner", "o", ...c.args], { JOBRUN_OTLP_ENDPOINT: url })
        expect(r.rc).toBe(c.rc)
        expect(r.err).not.toContain("telemetry")
        expect(hits.map((h) => h.type)).toEqual(["application/json", "application/json"])
        expect([span(hits).name, span(hits).status.code]).toEqual([`job.${c.label}`, c.code])
        expect(metricNames(hits)).toEqual(["basalt.job.runs", "basalt.job.duration"])
      }), 15000)
  }

  test("an undelivered push is sent as rc 75 and not as an error", () =>
    withReceiver(async (url, hits) => {
      const r = await traced(["t-undelivered", "--owner", "o", "--kuma", "op://v/i/f", "--", "true"], { JOBRUN_OTLP_ENDPOINT: url, JOBRUN_SECRETS_RUN: "false" })
      expect(r.rc).toBe(75)
      expect(span(hits).status.code).toBe(1)
      expect(span(hits).attributes).toContainEqual({ key: "job.rc", value: { intValue: "75" } })
    }))

  test("an interrupted run and a skipped one send nothing", () =>
    withReceiver(async (url, hits) => {
      const rel = acquireLock(dir, "t-lock")
      await traced(["t-skipped", "--owner", "o", "--lock", "t-lock", "--", "true"], { JOBRUN_OTLP_ENDPOINT: url })
      rel?.()
      const p = Bun.spawn(["bun", SCRIPT, "t-stopped", "--owner", "o", "--", "sh", "-c", "echo up; sleep 30"], { env: { ...process.env, JOBRUN_STATE_DIR: dir, JOBRUN_SOURCEROOT: join(dir, "src"), ...FAST, JOBRUN_OTLP_ENDPOINT: url }, stdout: "pipe", stderr: "ignore" })
      await p.stdout.getReader().read() // the job runs, so jobrun's signal handlers are in place
      p.kill("SIGTERM")
      await p.exited
      expect(hits).toEqual([])
    }), 15000)

  /** The run against a dead or broken agent: same rc, same kind of state file, at most one line, and the 5 s hang is not waited out. */
  async function unharmed(label: string, url: string) {
    let at = Date.now()
    const base = await traced([`${label}-base`, "--owner", "o", "--", "sh", "-c", "exit 3"], { JOBRUN_OTLP_ENDPOINT: "off" })
    const baseMs = Date.now() - at
    at = Date.now()
    const r = await traced([label, "--owner", "o", "--", "sh", "-c", "exit 3"], { JOBRUN_OTLP_ENDPOINT: url })
    // the send gives up after 1.5 s; the rest is room for a niced run on a loaded host, still under the 5 s hang
    expect(Date.now() - at - baseMs).toBeLessThan(4000)
    expect([base.rc, r.rc]).toEqual([3, 3])
    expect(r.err.match(/^jobrun: telemetry: .*$/gm)).toHaveLength(1)
    const shape = (s: JobState) => ({ keys: Object.keys(s), rc: s.rc, fails: s.consecutive_fail, tail: s.tail.length })
    expect(shape(state(label))).toEqual(shape(state(`${label}-base`)))
  }

  test("a refused port changes nothing", async () => {
    const srv = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") })
    const url = `http://127.0.0.1:${srv.port}`
    srv.stop(true)
    await unharmed("t-refused", url)
  }, 15000)
  test("a receiver answering 500 changes nothing", () => withReceiver((url) => unharmed("t-500", url), () => new Response("no", { status: 500 })), 15000)
  test("a receiver that hangs 5 s changes nothing", () => withReceiver((url) => unharmed("t-hang", url), () => Bun.sleep(5000).then(() => new Response("{}"))), 15000)
})

describe("dotfiles job deadlines", () => {
  // A deadline is a hang guard (docs/background-jobs.md §Pattern, Deadline). devhost-health ends under its 300 s push
  // interval and bounds each component itself.
  const HANG_GUARD_S = 600
  const SHORTER = new Set(["com.jkrumm.devhost-health"])
  test("every jobrun plist template has a --timeout of at least 600 s", () => {
    const root = join(import.meta.dir, "..")
    const jobs = [...new Bun.Glob("*/*.plist.template").scanSync(root)]
      .map((path) => ({ path, xml: readFileSync(join(root, path), "utf8") }))
      .filter(({ xml }) => /<string>[^<]*\/jobrun<\/string>/.test(xml))
    expect(jobs.length).toBeGreaterThan(15)
    const short = jobs
      .filter(({ path }) => !SHORTER.has(path.split("/")[1].replace(".plist.template", "")))
      .filter(({ xml }) => !(Number(/<string>--timeout<\/string>\s*<string>(\d+)<\/string>/.exec(xml)?.[1]) >= HANG_GUARD_S))
      .map(({ path }) => path)
    expect(short).toEqual([])
  })
})
