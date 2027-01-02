import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, closeSync, linkSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, symlinkSync, writeFileSync, writeSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { commit, findUnknown, lint, parseBudget, renderTable } from "./disk-budget.ts"

const SCRIPT = join(import.meta.dir, "disk-budget.ts")
let tmp: string
let home: string
let fakeFactory: string
let calls: string
let fakeHc: string
let hcCalls: string
let coreUp: string
let coreDown: string

const yaml = (rows: string) => `
volume: /
volume_gib: 100
system_gib: 10
max_commit_pct: 80
unknown_gib: 0.001
scan_depth: 3
scan: ["~"]
rows:
${rows}
`

const row = (path: string, owner: string, cap: number) => `  - { path: ${path}, owner: ${owner}, cap_gib: ${cap}, class: data, enforced_by: the app }`

function run(budgetText: string, env: Record<string, string> = {}) {
  const file = join(tmp, "budget.yaml")
  writeFileSync(file, budgetText)
  const r = Bun.spawnSync(["bun", SCRIPT, "check", "--file", file], {
    env: { ...process.env, HOME: home, DISK_BUDGET_STATE_DIR: join(tmp, "state"), DISK_BUDGET_TMPDIR: join(tmp, "no-tmpdir"), DISK_BUDGET_FACTORY: fakeFactory, DISK_BUDGET_HC: fakeHc, DISK_BUDGET_CORE_UP: coreUp, ...env },
  })
  return { rc: r.exitCode, out: r.stdout.toString() + r.stderr.toString() }
}
// One entry per factory call: a signal's text spans lines.
const logged = () => readFileSync(calls, "utf8").split("CALL ").filter(Boolean)
const status = () => JSON.parse(readFileSync(join(tmp, "state", "status.json"), "utf8"))
const bytes = (path: string, n: number) => {
  mkdirSync(join(path, ".."), { recursive: true })
  writeFileSync(path, Buffer.alloc(n, 1))
}
const resetState = () => {
  rmSync(join(tmp, "state"), { recursive: true, force: true })
  writeFileSync(calls, "")
}

beforeAll(() => {
  tmp = mkdtempSync(join(tmpdir(), "disk-budget-"))
  home = join(tmp, "home")
  mkdirSync(home)
  calls = join(tmp, "factory-calls")
  writeFileSync(calls, "")
  fakeFactory = join(tmp, "factory")
  // Logs its argv, one line per call; refuses a repo named unknown-repo the way the factory refuses a repo it does not know.
  writeFileSync(fakeFactory, '#!/bin/sh\nprintf "CALL %s\\n" "$*" >> "' + calls + '"\ncase "$*" in *"--repo unknown-repo"*) echo "no such repo" >&2; exit 1;; *"--repo dropped-repo"*) echo \'{"outcome":"dropped","detail":"no_project"}\'; exit 0;; esac\n')
  chmodSync(fakeFactory, 0o755)
  // `hc exec --timeout N -- argv`: logs the call and runs argv.
  fakeHc = join(tmp, "hc")
  hcCalls = join(tmp, "hc-calls")
  writeFileSync(fakeHc, '#!/bin/sh\nprintf "%s\\n" "$*" >> "' + hcCalls + '"\nshift 4\nexec "$@"\n')
  chmodSync(fakeHc, 0o755)
  coreUp = join(tmp, "core-up.sh")
  writeFileSync(coreUp, "exit 0\n")
  coreDown = join(tmp, "core-down.sh")
  writeFileSync(coreDown, "echo no core; exit 1\n")
})
afterAll(() => rmSync(tmp, { recursive: true, force: true }))

describe("the committed table", () => {
  test("is valid, under the commit limit, and rendered into docs/disk.md", () => {
    expect(lint(join(import.meta.dir, "..", "config", "mini", "disk-budget.yaml"), join(import.meta.dir, "..", "docs", "disk.md"))).toEqual([])
  })
})

describe("the table", () => {
  test("a table whose caps over-commit the volume fails lint", () => {
    const file = join(tmp, "over.yaml")
    writeFileSync(file, yaml(row("~/a", "x", 40) + "\n" + row("~/b", "y", 40)))
    const errors = lint(file, join(tmp, "no-doc.md"))
    expect(errors.length).toBe(1)
    expect(errors[0]).toContain("over-commits")
  })

  test("caps plus the system share exactly at the limit pass", () => {
    const { budget } = parseBudget(yaml(row("~/a", "x", 70)))
    const c = commit(budget!)
    expect(c.total).toBe(80)
    expect(c.total <= c.limit).toBe(true)
  })

  test("a row inside another row, a duplicate, a bad class and a missing owner are refused", () => {
    const bad = yaml([row("~/a", "x", 1), row("~/a/b", "x", 1), row("~/a", "x", 1), '  - { path: ~/c, owner: "", cap_gib: 1, class: nope, enforced_by: x }'].join("\n"))
    const { errors } = parseBudget(bad)
    expect(errors.some((e) => e.includes("inside"))).toBe(true)
    expect(errors.some((e) => e.includes("duplicate"))).toBe(true)
    expect(errors.some((e) => e.includes("class"))).toBe(true)
    expect(errors.some((e) => e.includes("owner"))).toBe(true)
  })

  test("the rendered table lists every row once", () => {
    const { budget } = parseBudget(yaml(row("~/a", "x", 5) + "\n" + row("~/b", "y", 6)))
    const table = renderTable(budget!)
    expect(table).toContain("| `~/a` | x | 5 | data | the app |")
    expect(table).toContain("Caps 11.0 + system 10.0 = 21.0 GiB")
  })
})

describe("the unknown rule", () => {
  test("reports the shallowest uncovered path over the line, not a covered one or a container", () => {
    const sizes = new Map<string, number>([
      ["/h", 900], ["/h/row", 500], ["/h/row/inner", 400], ["/h/loose", 300], ["/h/loose/deep", 290], ["/h/small", 5],
    ])
    const found = findUnknown(sizes, [{ path: "/h/row", owner: "x", cap_gib: 1, class: "data", enforced_by: "x" }], 100)
    expect(found.map(([p]) => p)).toEqual(["/h/loose"])
  })
})

describe("the check", () => {
  test("a planted over-cap row files one signal naming its owner; the status file shows measured and cap for every row", () => {
    bytes(join(home, "big", "blob"), 2 * 1024 * 1024)
    bytes(join(home, "fine", "blob"), 16 * 1024)
    const { rc, out } = run(yaml([row("~/big", "ownerrepo", 0.001), row("~/fine", "other", 5), row("~/missing", "other", 5)].join("\n")))
    expect(rc).toBe(0)
    const sent = logged()
    expect(sent.length).toBe(1)
    expect(sent[0]).toContain("signal file")
    expect(sent[0]).toContain("--repo ownerrepo")
    expect(sent[0]).toContain("--from agent:dotfiles")
    expect(sent[0]).toContain("~/big")
    expect(sent[0]).toContain("cap 0.001 GiB")
    const rows = status().rows
    expect(rows.map((r: { path: string }) => r.path)).toEqual(["~/big", "~/fine", "~/missing"])
    expect(rows[0]).toMatchObject({ over: true, cap_gib: 0.001, signal: "filed" })
    expect(rows[0].measured_gib).toBeGreaterThan(0.001)
    expect(rows[1]).toMatchObject({ over: false, cap_gib: 5, signal: null })
    expect(rows[2]).toMatchObject({ present: false, measured_gib: 0 })
    expect(out).toContain("OVER ~/big")
  })

  test("a second run stays quiet while the row is over cap, files again once it has been under, and again after 14 days", () => {
    const over = yaml([row("~/big", "ownerrepo", 0.001), row("~/fine", "other", 5)].join("\n"))
    run(over)
    expect(logged().length).toBe(1)
    expect(status().rows[0].signal).toBe("open")

    run(yaml([row("~/big", "ownerrepo", 5), row("~/fine", "other", 5)].join("\n")))
    expect(JSON.parse(readFileSync(join(tmp, "state", "state.json"), "utf8")).filed).toEqual({})
    run(over)
    expect(logged().length).toBe(2)

    const statePath = join(tmp, "state", "state.json")
    const state = JSON.parse(readFileSync(statePath, "utf8"))
    state.filed["~/big"].at = new Date(Date.now() - 15 * 86_400_000).toISOString()
    writeFileSync(statePath, JSON.stringify(state))
    run(over)
    expect(logged().length).toBe(3)
  })

  test("a repo the factory refuses gets the signal on dotfiles with the owner in the title", () => {
    resetState()
    const { rc } = run(yaml(row("~/big", "unknown-repo", 0.001)))
    expect(rc).toBe(0)
    const sent = logged()
    expect(sent.length).toBe(2)
    expect(sent[1]).toContain("--repo dotfiles")
    expect(sent[1]).toContain("[owner unknown-repo]")
  })

  test("a path over the line that no row covers is reported and signalled on dotfiles", () => {
    resetState()
    bytes(join(home, "stray", "blob"), 2 * 1024 * 1024)
    const { rc, out } = run(yaml(row("~/fine", "other", 5)))
    expect(rc).toBe(0)
    expect(out).toContain("UNKNOWN ~/stray")
    expect(status().unknown.map((u: { path: string }) => u.path)).toContain(join(home, "stray"))
    expect(logged().some((l) => l.includes("--repo dotfiles") && l.includes("no row covers it"))).toBe(true)
  })

  test("du below HOME runs through the core, one call per directory; a file at the top is sized too", () => {
    resetState()
    writeFileSync(hcCalls, "")
    bytes(join(home, "viacore", "blob"), 16 * 1024)
    bytes(join(home, "loose.bin"), 2 * 1024 * 1024)
    const { rc } = run(yaml(row("~/fine", "other", 5)))
    expect(rc).toBe(0)
    const sent = readFileSync(hcCalls, "utf8")
    expect(sent).toContain(`du -xk -d 2 ${join(home, "viacore")}\n`)
    expect(sent).not.toContain(`${home}\n`)
    expect(status().unknown.map((u: { path: string }) => u.path)).toContain(join(home, "loose.bin"))
  })

  test("without a core nothing is measured, hc is not called and the run fails", () => {
    resetState()
    writeFileSync(hcCalls, "")
    const { rc, out } = run(yaml(row("~/fine", "other", 5)), { DISK_BUDGET_CORE_UP: coreDown })
    expect(rc).toBe(1)
    expect(out).toContain("no core")
    expect(readFileSync(hcCalls, "utf8")).toBe("")
  })

  // APFS only: elsewhere there are no clones to tell apart.
  test.skipIf(process.platform !== "darwin")("a build row counts a clone family once, a written clone and any other class in full", () => {
    resetState()
    const dir = join(home, "clones")
    const blob = (name: string) => join(dir, name)
    bytes(blob("a"), 4 * 1024 * 1024)
    for (const name of ["b", "c"]) expect(Bun.spawnSync(["cp", "-c", blob("a"), blob(name)]).exitCode).toBe(0)
    linkSync(blob("a"), blob("hard"))
    const measure = (cls: string) => {
      run(yaml(`  - { path: ~/clones, owner: x, cap_gib: 1, class: ${cls}, enforced_by: x }`))
      return status().rows[0].measured_gib * 1024 // MiB
    }
    expect(measure("data")).toBeCloseTo(12, 0)
    expect(measure("build")).toBeCloseTo(4, 0)
    // measure: clones gives a data row the build figure: the family counted once, not du's 12 MiB.
    expect(measure("data, measure: clones")).toBeCloseTo(4, 0)
    writeFileSync(blob("c"), Buffer.alloc(4 * 1024 * 1024, 2))
    expect(measure("build")).toBeCloseTo(8, 0)
    expect(measure("data, measure: clones")).toBeCloseTo(8, 0)
    expect(parseBudget(yaml(`  - { path: ~/clones, owner: x, cap_gib: 1, class: data, measure: shared, enforced_by: x }`)).errors.join()).toContain("must be private or clones")
    // a, b and hard are one family nothing else holds a copy of; only the rewritten c is unshared.
    expect(measure("cache, measure: private")).toBeCloseTo(4, 0)
  })

  test.skipIf(process.platform !== "darwin")("private_prefix counts a written clone by its unshared bytes only", () => {
    resetState()
    const dir = join(home, "guests")
    bytes(join(dir, "vms", "golden", "disk"), 4 * 1024 * 1024)
    mkdirSync(join(dir, "vms", "guestrun-1"))
    const clone = join(dir, "vms", "guestrun-1", "disk")
    expect(Bun.spawnSync(["cp", "-c", join(dir, "vms", "golden", "disk"), clone]).exitCode).toBe(0)
    // one written block gives the clone its own clone id while it still shares the rest
    const fd = openSync(clone, "r+")
    writeSync(fd, Buffer.alloc(4096, 2), 0, 4096, 0)
    closeSync(fd)
    const measure = (extra: string) => {
      run(yaml(`  - { path: ~/guests, owner: x, cap_gib: 1, class: build${extra}, enforced_by: x }`))
      return status().rows[0].measured_gib * 1024 // MiB
    }
    expect(measure("")).toBeCloseTo(8, 0)
    expect(measure(", private_prefix: vms/guestrun-")).toBeCloseTo(4, 0)
    expect(parseBudget(yaml(`  - { path: ~/guests, owner: x, cap_gib: 1, class: data, private_prefix: vms/, enforced_by: x }`)).errors.join()).toContain("clone-counting")
  })

  test("a table that over-commits the volume fails the run", () => {
    resetState()
    const { rc, out } = run(yaml(row("~/fine", "other", 95)))
    expect(rc).toBe(1)
    expect(out).toContain("OVER-COMMITTED")
    expect(status().commit.over_committed).toBe(true)
  })
})

describe("the user TMPDIR", () => {
  test("is measured each run, reported, and signalled over tmpdir_cap_gib", () => {
    resetState()
    const dir = join(tmp, "user-tmpdir")
    bytes(join(dir, "instruments-trace.ktrace"), 2 * 1024 * 1024)
    const budget = yaml(row("~/fine", "other", 5)).replace("rows:", "tmpdir_cap_gib: 0.001\nrows:")
    const { rc, out } = run(budget, { DISK_BUDGET_TMPDIR: dir })
    expect(rc).toBe(0)
    expect(out).toContain("disk-budget: user TMPDIR " + dir + " ")
    expect(status().tmpdir.path).toBe(dir)
    expect(status().tmpdir.measured_gib).toBeGreaterThan(0)
    expect(status().tmpdir.signal).toBe("filed")
    expect(logged().some((c) => c.includes("--repo dotfiles") && c.includes("user TMPDIR " + dir))).toBe(true)
    expect(JSON.parse(readFileSync(join(tmp, "state", "state.json"), "utf8")).filed["tmpdir:" + dir]).toBeDefined()
  })
  test("without tmpdir_cap_gib it is reported, not signalled", () => {
    resetState()
    const dir = join(tmp, "user-tmpdir")
    bytes(join(dir, "scratch"), 1024)
    const { rc, out } = run(yaml(row("~/fine", "other", 5)), { DISK_BUDGET_TMPDIR: dir })
    expect(rc).toBe(0)
    expect(out).toContain("disk-budget: user TMPDIR " + dir + " ")
    expect(out).toContain("GiB (du -xk")
    expect(status().tmpdir.signal).toBeNull()
    expect(logged().some((c) => c.includes("user TMPDIR"))).toBe(false)
  })
})

describe("a walked row that holds the user TMPDIR", () => {
  const rowDir = () => join(tmp, "var")
  const privateRow = () => yaml(`  - { path: ${rowDir()}, owner: other, cap_gib: 5, class: cache, measure: private, enforced_by: the app }`)
  const measuredMib = () => status().rows[0].measured_gib * 1024

  beforeAll(() => {
    bytes(join(rowDir(), "log", "system.log"), 2 * 1048576)
    bytes(join(rowDir(), "folders", "T", "scratch"), 4 * 1048576)
    // getconf names the TMPDIR through a symlink (/var/folders/…), the row through its target (/private/var).
    symlinkSync(join(rowDir(), "folders"), join(tmp, "folders-link"))
  })

  test("counts it once, from its du figure", () => {
    resetState()
    expect(run(privateRow(), { DISK_BUDGET_TMPDIR: join(tmp, "folders-link", "T") }).rc).toBe(0)
    expect(status().tmpdir.measured_gib * 1024).toBeCloseTo(4, 0)
    expect(measuredMib()).toBeCloseTo(6, 0)
  })

  test("has no figure when du of the TMPDIR has none", () => {
    resetState()
    const bin = join(tmp, "no-du")
    mkdirSync(bin, { recursive: true })
    writeFileSync(join(bin, "du"), "#!/bin/sh\nexit 1\n")
    chmodSync(join(bin, "du"), 0o755)
    run(privateRow(), { DISK_BUDGET_TMPDIR: join(rowDir(), "folders", "T"), PATH: bin + ":" + (process.env.PATH ?? "") })
    expect(status().rows[0]).toMatchObject({ measured_gib: null, unmeasured_runs: 1 })
  })
})

describe("an unmeasured row", () => {
  // du prints nothing and fails: the row has no figure this run, as a stalled walk leaves it.
  const stubBin = () => join(tmp, "stub-bin")
  const stubbed = () => ({ PATH: stubBin() + ":" + (process.env.PATH ?? "") })
  const stalled = () => join(tmp, "stalled")
  const budget = () => yaml(row(stalled(), "stallrepo", 5))
  const filedTo = (repo: string) => logged().filter((l) => l.includes("--repo " + repo)).length

  beforeAll(() => {
    mkdirSync(stubBin(), { recursive: true })
    writeFileSync(join(stubBin(), "du"), "#!/bin/sh\nexit 1\n")
    chmodSync(join(stubBin(), "du"), 0o755)
    mkdirSync(stalled(), { recursive: true })
  })

  test("three runs in a row without a figure file one signal on the owner; a fourth files none", () => {
    resetState()
    mkdirSync(join(tmp, "state"), { recursive: true })
    writeFileSync(join(tmp, "state", "state.json"), JSON.stringify({ filed: {} }))
    run(budget(), stubbed())
    run(budget(), stubbed())
    expect(filedTo("stallrepo")).toBe(0)
    run(budget(), stubbed())
    expect(filedTo("stallrepo")).toBe(1)
    run(budget(), stubbed())
    expect(filedTo("stallrepo")).toBe(1)
    expect(status().rows[0]).toMatchObject({ measured_gib: null, signal: "open", unmeasured_runs: 4 })
  })

  test("is measured before the table's other rows, and the status file keeps the table's order", () => {
    resetState()
    const first = join(tmp, "seen-first")
    const missed = join(tmp, "missed-before")
    for (const dir of [first, missed]) mkdirSync(dir, { recursive: true })
    mkdirSync(join(tmp, "state"), { recursive: true })
    writeFileSync(join(tmp, "state", "state.json"), JSON.stringify({ filed: {}, unmeasured: { [missed]: 2 } }))
    const { out } = run(yaml(row(first, "x", 5) + "\n" + row(missed, "y", 5)))
    expect(out.indexOf("ok   " + missed)).toBeLessThan(out.indexOf("ok   " + first))
    expect(status().rows.map((r: { path: string }) => r.path)).toEqual([first, missed])
  })

  test("a measurement clears the count and the signal's record", () => {
    run(budget())
    const state = JSON.parse(readFileSync(join(tmp, "state", "state.json"), "utf8"))
    expect(state.unmeasured?.[stalled()] ?? 0).toBe(0)
    expect(state.filed["unmeasured:" + stalled()]).toBeUndefined()
    expect(status().rows[0].measured_gib).not.toBeNull()
  })
})

describe("the owner's signal", () => {
  test("a repo the factory keeps for nobody (no_project) gets the signal on dotfiles, owner named", () => {
    resetState()
    bytes(join(home, "dropme", "blob"), 2 * 1024 * 1024)
    const { rc } = run(yaml(row("~/dropme", "dropped-repo", 0.001)))
    expect(rc).toBe(0)
    const sent = logged()
    expect(sent.some((l) => l.includes("--repo dropped-repo"))).toBe(true)
    expect(sent.some((l) => l.includes("--repo dotfiles") && l.includes("Owner repo dropped-repo is no factory project"))).toBe(true)
    expect(status().rows[0].signal).toBe("filed")
  })
})

describe("a factory that cannot be started", () => {
  test("is a counted failure, and the run still writes its state", () => {
    resetState()
    bytes(join(home, "nofactory", "blob"), 2 * 1024 * 1024)
    const { rc } = run(yaml(row("~/nofactory", "ownerrepo", 0.001)), { DISK_BUDGET_FACTORY: join(tmp, "no-such-factory") })
    expect(rc).toBe(1)
    expect(status().failures).toBeGreaterThan(0)
    expect(status().rows[0]).toMatchObject({ over: true, signal: null })
  })
})
