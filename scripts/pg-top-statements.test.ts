import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { userInfo } from "node:os"
import { join } from "node:path"
import { type Entry, clean, readBaseline, snapshotOf, topStatements } from "./pg-top-statements.ts"

const entry = (o: Partial<Entry>): Entry => ({ db: "appdb", userid: "10", queryid: "1", toplevel: true, since: "2026-01-01T00:00:00.000Z", calls: 1, total_ms: 1, query: "SELECT $1", ...o })

describe("clean", () => {
  test("keeps a normalized statement, drops comments, literals and numbers that were not replaced", () => {
    expect(clean('SELECT "Col 1", t1.x\n  FROM t1 WHERE a = $1 AND b = $12')).toBe('SELECT "Col 1", t1.x FROM t1 WHERE a = $1 AND b = $12')
    const out = clean("ALTER ROLE r PASSWORD 'hunter2' -- token abc123\n/* user=bob */ SELECT E'a\\'b', $q$s3cret$q$, 4711, 0x1F, 'it''s'")
    expect(out).toBe("ALTER ROLE r PASSWORD ? SELECT ?, ?, ?, ?, ?")
  })
  test("an unterminated literal or comment takes the rest with it", () => {
    expect(clean("SELECT 'hunter2")).toBe("SELECT ?")
    expect(clean("SELECT 1 /* hunter2")).toBe("SELECT ?")
  })
  test("cuts at 200 characters", () => {
    expect(clean(`SELECT ${"a, ".repeat(200)}b`)).toHaveLength(200)
  })
})

describe("topStatements", () => {
  test("subtracts the baseline, sums one query id over roles, keeps the top three of each declared database", () => {
    const old = [entry({ calls: 10, total_ms: 1000 })]
    const now = [
      entry({ calls: 12, total_ms: 1010 }),
      entry({ userid: "11", calls: 1, total_ms: 5 }),
      entry({ queryid: "2", total_ms: 50 }),
      entry({ queryid: "3", total_ms: 40 }),
      entry({ queryid: "4", total_ms: 30 }),
      entry({ db: "scratch_test", queryid: "9", total_ms: 9999 }),
    ]
    const top = topStatements(now, snapshotOf(old, new Date()), ["appdb"])
    expect(top.map((s) => [s.queryid, s.calls, s.total_ms])).toEqual([["2", 1, 50], ["3", 1, 40], ["4", 1, 30]])
    expect(topStatements(now, snapshotOf(old, new Date()), ["appdb"], 9).find((s) => s.queryid === "1")).toMatchObject({ calls: 3, total_ms: 15, mean_ms: 5 })
  })
  test("an entry reset since the snapshot counts in full, an unchanged one not at all", () => {
    const base = snapshotOf([entry({ calls: 10, total_ms: 1000 }), entry({ queryid: "2", calls: 3, total_ms: 3 })], new Date())
    const top = topStatements([entry({ since: "2026-02-01T00:00:00.000Z", calls: 2, total_ms: 20 }), entry({ queryid: "2", calls: 3, total_ms: 3 })], base, ["appdb"])
    expect(top.map((s) => [s.queryid, s.calls, s.total_ms])).toEqual([["1", 2, 20]])
  })
})

const PG_BIN = "/opt/homebrew/opt/postgresql@18/bin"
const SCRIPT = join(import.meta.dir, "pg-top-statements.ts")
const DAY = 24 * 3600 * 1000

describe.skipIf(!existsSync(join(PG_BIN, "initdb")))("against a scratch cluster", () => {
  // short: a unix socket path is limited to about 100 bytes
  let dir = ""
  const sh = (cmd: string[]) => {
    const p = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe" })
    return { code: p.exitCode, out: p.stdout.toString(), err: p.stderr.toString() }
  }
  const must = (cmd: string[]) => {
    const r = sh(cmd)
    if (r.code !== 0) throw new Error(`${cmd.join(" ")}: ${r.err}`)
    return r.out
  }
  const psql = (db: string, sql: string) => must([join(PG_BIN, "psql"), "-h", dir, "-p", "5499", "-d", db, "-v", "ON_ERROR_STOP=1", "-Atc", sql])
  const finder = (...extra: string[]) => sh(["bun", SCRIPT, "--config", join(dir, "cluster.yaml"), "--socket-dir", dir, "--port", "5499", "--state-dir", join(dir, "state"), ...extra])

  beforeAll(() => {
    dir = mkdtempSync("/tmp/pgts-")
    writeFileSync(
      join(dir, "cluster.yaml"),
      `server: { service: postgresql@18, data_dir: ${dir}/data, superuser: ${userInfo().username}, address: { port: "5499" }, settings: {}, hba: [], ident: [] }
roles: {}
databases:
  postgres: { owner: ${userInfo().username}, locale: { provider: libc, locale: C } }
  appdb: { owner: ${userInfo().username}, locale: { provider: libc, locale: C } }
`,
    )
    must([join(PG_BIN, "initdb"), "-D", join(dir, "data"), "-E", "UTF8", "--locale=C", "-A", "trust"])
    must([join(PG_BIN, "pg_ctl"), "-D", join(dir, "data"), "-l", join(dir, "server.log"), "-w", "-o", `-p 5499 -k ${dir} -c listen_addresses='' -c shared_preload_libraries=pg_stat_statements -c pg_stat_statements.track_utility=off`, "start"])
    psql("postgres", "CREATE DATABASE appdb")
    psql("postgres", "CREATE EXTENSION pg_stat_statements")
    psql("appdb", "CREATE TABLE t (id int, secret text)")
    psql("appdb", "INSERT INTO t VALUES (4711, 'hunter2')")
    for (let i = 0; i < 5; i++) psql("appdb", `SELECT * FROM t WHERE secret = 'hunter2' AND id = 4711 /* hunter2 */ LIMIT ${i}`)
    psql("appdb", "SELECT count(*) FROM t")
    psql("appdb", "SELECT max(id) FROM t")
    psql("appdb", "SELECT min(id) FROM t")
  }, 60_000)

  afterAll(() => {
    if (!dir) return
    sh([join(PG_BIN, "pg_ctl"), "-D", join(dir, "data"), "-m", "immediate", "stop"])
    rmSync(dir, { recursive: true, force: true })
  })

  test("prints at most three lines per database with no value in any, and keeps a snapshot without text", () => {
    const r = finder()
    expect(r.code).toBe(0)
    expect(r.err).toContain("window: since the counters started")
    const lines = r.out.trim().split("\n").map((l) => l.split("\t"))
    expect(lines.filter((l) => l[0] === "appdb")).toHaveLength(3)
    expect(lines.filter((l) => l[0] === "postgres").length).toBeLessThanOrEqual(3)
    for (const l of lines) {
      expect(l).toHaveLength(6)
      expect(l[1]).toMatch(/^-?\d+$/)
      expect(l[5].length).toBeLessThanOrEqual(200)
    }
    expect(r.out).not.toContain("hunter2")
    expect(r.out).not.toContain("4711")
    const files = readdirSync(join(dir, "state"))
    expect(files).toHaveLength(1)
    expect(readFileSync(join(dir, "state", files[0]), "utf8")).not.toContain("SELECT")
  })

  test("subtracts the copy a week old and drops what is older", () => {
    const state = join(dir, "state")
    const today = readdirSync(state)[0]
    const snapshot = JSON.parse(readFileSync(join(state, today), "utf8"))
    const aged = (days: number) => ({ ...snapshot, taken_at: new Date(Date.now() - days * DAY).toISOString() })
    writeFileSync(join(state, "2000-01-08.json"), JSON.stringify(aged(7)))
    writeFileSync(join(state, "2000-01-01.json"), JSON.stringify(aged(14)))
    rmSync(join(state, today))
    // the newest by name that is old enough is the baseline
    expect(readBaseline(state, new Date()).stale).toEqual(["2000-01-01.json"])
    psql("appdb", "SELECT sum(id) FROM t")
    const r = finder()
    expect(r.code).toBe(0)
    expect(r.err).toContain("window: since the snapshot of")
    const app = r.out.split("\n").filter((l) => l.startsWith("appdb\t"))
    expect(app).toHaveLength(1)
    expect(app[0]).toContain("sum(id)")
    expect(readdirSync(state).sort()).toEqual(["2000-01-08.json", today])
  })

  test("a state dir that cannot be written is a warning, not exit 2", () => {
    const r = sh(["bun", SCRIPT, "--config", join(dir, "cluster.yaml"), "--socket-dir", dir, "--port", "5499", "--state-dir", join(dir, "cluster.yaml")])
    expect(r.code).toBe(0)
    expect(r.out).toContain("appdb\t")
    expect(r.err).toContain("warning: no snapshot kept")
  })

  test("exits 2 when the server cannot be read", () => {
    const r = sh(["bun", SCRIPT, "--config", join(dir, "cluster.yaml"), "--socket-dir", join(dir, "nowhere"), "--state-dir", join(dir, "state")])
    expect(r.code).toBe(2)
    expect(r.out).toBe("")
  })
})
