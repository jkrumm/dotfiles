// --config and a container-managed declaration (server.managed: container): the rules in-process, the
// converge and the ssh forward against a scratch cluster with stub `ssh` and `secrets-run` commands.
// docs/postgres.md §A second server.
import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { type State, converge, loadDecl } from "./pg-cluster.ts"

const TOOL = join(import.meta.dir, "pg-cluster.ts")
const PG = "/opt/homebrew/opt/postgresql@18/bin"
const ENV = { HOME: "/home/u", USER: "u" }
const SECRETS: Record<string, string> = { "op://v/pg/user": "remote_su", "op://v/pg/password": "su-password-1", "op://v/app/pw": "app-password-1" }
const resolve = (ref: string) => SECRETS[ref]

const CONTAINER = `
vars:
  SUPERUSER: op://v/pg/user
server:
  managed: container
  superuser: \${SUPERUSER}
  password: op://v/pg/password
  restart: make restart-the-container
  tunnel: { ssh: remotehost, address: print-address }
  settings: { max_connections: "42", work_mem: 8MB }
roles:
  app: { password: op://v/app/pw, connection_limit: 7 }
  app_ro: { password: none }
databases:
  appdb:
    owner: \${SUPERUSER}
    locale: { provider: libc, locale: C }
    privileges: { app: [CONNECT, CREATE], app_ro: [CONNECT] }
    role_settings: { app: { search_path: app, statement_timeout: 30s } }
    extensions: { pgcrypto: { schema: app } }
    schemas:
      app: { owner: "\${SUPERUSER}", privileges: { app: [USAGE, CREATE], app_ro: [USAGE] } }
    default_privileges:
      - { for: "\${SUPERUSER}", schema: app, on: tables, to: app, grant: [SELECT] }
`

const load = (text: string) => loadDecl(text, ENV, resolve, "other.yaml")
const bare = (): State => ({ roles: {}, databases: {}, auto_conf: {}, running: { max_connections: "100", work_mem: "4MB" }, postmaster: ["max_connections"], restart_pending: [] })
const opts = { address: false, schemas: true, hbaPath: "", identPath: "", hbaNow: "", identNow: "" }

describe("a container declaration", () => {
  test("fills vars from their refs and needs none of the host-managed keys", () => {
    const d = load(CONTAINER)
    expect(d.server.superuser).toBe("remote_su")
    expect(d.databases.appdb.schemas!.app.owner).toBe("remote_su")
    expect(d.server.address).toEqual({})
  })
  test("rejects host-only keys, a missing restart command or password, and a bad ssh alias", () => {
    const add = (line: string) => CONTAINER.replace("  managed: container\n", `  managed: container\n  ${line}\n`)
    for (const k of ["service: x", "data_dir: /d", "address: { port: \"1\" }", "hba: []", "ident: []"]) expect(() => load(add(k))).toThrow("not for a container server")
    expect(() => load(CONTAINER.replace("work_mem: 8MB", "unix_socket_directories: /tmp"))).toThrow("unix_socket_directories: not for a container server")
    expect(() => load(CONTAINER.replace("  restart: make restart-the-container\n", ""))).toThrow("server.restart")
    expect(() => load(CONTAINER.replace("  password: op://v/pg/password\n", ""))).toThrow("server.password")
    expect(() => load(CONTAINER.replace("ssh: remotehost", "ssh: -oProxyCommand=x"))).toThrow("server.tunnel.ssh")
    expect(() => load(CONTAINER.replace("managed: container", "managed: kubernetes"))).toThrow("other.yaml")
    expect(() => load(CONTAINER.replace("  app_ro: { password: none }", "  app_ro: { password: none }\n  remote_su: { password: none }"))).toThrow("the superuser is not declared under roles")
  })
  test("a var that cannot be read fails with the ref, never the value", () => {
    expect(() => loadDecl(CONTAINER, ENV, () => undefined)).toThrow("vars.SUPERUSER: op://v/pg/user is not in the secrets cache")
    expect(() => loadDecl(CONTAINER, ENV, () => "bad: value")).toThrow("vars.SUPERUSER: op://v/pg/user is not a plain name")
  })
  test("plans no client-auth or address drift and names restart-only settings", () => {
    const p = converge(load(CONTAINER), bare(), { app: "app-password-1" }, opts)
    expect(p.files).toEqual([])
    expect(p.drift).toEqual([])
    expect(p.restart).toEqual(["max_connections"])
    expect(p.statements.map((s) => s.sql)).toContain("ALTER SYSTEM SET max_connections = '42'")
  })
})

describe.skipIf(!existsSync(`${PG}/initdb`))("against a scratch cluster", () => {
  // each test starts several processes; a loaded host must not turn that into a failure
  const SLOW = 180_000
  let dir = ""
  const file = (name: string, text: string, mode = 0o600) => {
    writeFileSync(join(dir, name), text)
    chmodSync(join(dir, name), mode)
    return join(dir, name)
  }
  const sh = (cmd: string[]) => {
    const p = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe" })
    if (p.exitCode !== 0) throw new Error(`${cmd.join(" ")}: ${p.stderr.toString()}${p.stdout.toString()}`)
  }
  const tool = async (...args: string[]) => {
    const env = { ...process.env, PATH: `${dir}:${process.env.PATH}`, STUB_DIR: dir }
    const p = Bun.spawn([process.execPath, TOOL, ...args], { env, stdout: "pipe", stderr: "pipe" })
    const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()])
    return { code: await p.exited, out, err }
  }
  const sshLog = () => readFileSync(join(dir, "ssh.log"), "utf8").trim().split("\n").map((l) => JSON.parse(l) as string[])

  beforeAll(() => {
    // /tmp: a unix socket path holds about 100 characters
    dir = mkdtempSync("/tmp/pgt-")
    sh([`${PG}/initdb`, "-D", join(dir, "data"), "-U", "boss", "-E", "UTF8", "--locale=C", "--auth=trust"])
    // the remote superuser must send its password, as over the container's network; boss stays on trust
    file("data/pg_hba.conf", "local all remote_su scram-sha-256\nlocal all all trust\n")
    sh([`${PG}/pg_ctl`, "-D", join(dir, "data"), "-l", join(dir, "log"), "-w", "-o", `-c listen_addresses='' -k ${dir} -p 5432`, "start"])
    sh([`${PG}/psql`, "-h", dir, "-p", "5432", "-U", "boss", "-d", "postgres", "-c", "CREATE ROLE remote_su SUPERUSER LOGIN PASSWORD 'su-password-1'"])
    file("secrets-run", `#!/bin/sh\ncase "$2" in\n${Object.entries(SECRETS).map(([k, v]) => `  ${k}) echo '${v}' ;;`).join("\n")}\n  *) exit 1 ;;\nesac\n`, 0o700)
    // ssh: without -L it answers the address command; with -L it forwards the local socket to the cluster
    file("ssh", `#!/usr/bin/env bun
const { appendFileSync } = require("node:fs")
const net = require("node:net")
const argv = process.argv.slice(2)
appendFileSync(process.env.STUB_DIR + "/ssh.log", JSON.stringify(argv) + "\\n")
const l = argv.indexOf("-L")
if (l < 0) {
  console.log(argv.at(-1) === "print-address" ? "container.internal" : "no such target here")
  process.exit(0)
}
const local = argv[l + 1].split(":")[0]
net.createServer((c) => { const up = net.connect(process.env.STUB_DIR + "/.s.PGSQL.5432"); c.pipe(up); up.pipe(c) }).listen(local, () => console.log("ready"))
process.stdin.on("end", () => process.exit(0)).resume()
`, 0o700)
    file("container.yaml", CONTAINER)
    file("host.yaml", `
server:
  service: scratch
  data_dir: ${join(dir, "data")}
  superuser: boss
  address: { port: "5432" }
  settings: {}
  hba: []
  ident: []
roles:
  hostapp: { password: none }
databases:
  hostdb: { owner: hostapp, locale: { provider: libc, locale: C } }
`)
  }, SLOW)

  afterAll(() => {
    if (!dir) return
    Bun.spawnSync([`${PG}/pg_ctl`, "-D", join(dir, "data"), "-m", "immediate", "stop"], { stdout: "ignore", stderr: "ignore" })
    rmSync(dir, { recursive: true, force: true })
  })

  test("--config converges another declaration", async () => {
    const args = ["--config", join(dir, "host.yaml"), "--socket-dir", dir, "--data-dir", join(dir, "data")]
    const applied = await tool("apply", ...args)
    expect(applied.err).toBe("")
    expect(applied.out).toContain("run [postgres] CREATE DATABASE hostdb OWNER hostapp")
    expect((await tool("plan", ...args)).out).toContain("plan: in sync")
  }, SLOW)

  test("a container declaration converges and reports the restart-only setting", async () => {
    const args = ["--config", join(dir, "container.yaml"), "--socket-dir", dir]
    const before = await tool("plan", ...args)
    expect(before.out).toContain("restart pending for: max_connections (restart the container: make restart-the-container)")
    const applied = await tool("apply", ...args)
    expect(applied.err).toBe("")
    expect(applied.code).toBe(0)
    expect(applied.out).toContain("restart pending for: max_connections (restart the container: make restart-the-container)")
    expect(applied.out).not.toContain("brew")
    expect(applied.out).not.toContain("pg_hba")
    expect(applied.out).not.toContain("app-password-1")
    const after = await tool("plan", ...args)
    expect(after.out).toContain("plan: in sync")
    expect(after.out).toContain("restart pending for: max_connections")
    const db = JSON.parse((await tool("snapshot", ...args, "--db", "appdb")).out).databases.appdb
    expect(db.privileges).toEqual({ app: ["CONNECT", "CREATE"], app_ro: ["CONNECT"] })
    expect(db.role_settings.app).toEqual({ search_path: "app", statement_timeout: "30s" })
    expect(db.schemas.app).toEqual({ owner: "remote_su", privileges: { app: ["CREATE", "USAGE"], app_ro: ["USAGE"] } })
    expect(db.extensions.pgcrypto.schema).toBe("app")
    expect(db.default_privileges).toEqual(["remote_su|app|r|app|SELECT"])
  }, SLOW)

  test("plan and snapshot go through the ssh forward, with no secret in argv and nothing left behind", async () => {
    const config = join(dir, "container.yaml")
    const planned = await tool("plan", "--config", config)
    expect(planned.err).toBe("")
    expect(planned.out).toContain("plan: in sync")
    const snap = await tool("snapshot", "--config", config, "--db", "appdb")
    expect(JSON.parse(snap.out).roles.app.connection_limit).toBe(7)
    const [lookup, forward] = sshLog()
    expect(lookup.slice(-3)).toEqual(["--", "remotehost", "print-address"])
    const spec = forward[forward.indexOf("-L") + 1]
    expect(spec).toMatch(/^\/tmp\/pg-cluster-[^/:]+\/\.s\.PGSQL\.5432:container\.internal:5432$/)
    expect(forward.slice(-3)).toEqual(["--", "remotehost", "echo ready; exec cat"])
    expect(JSON.stringify(sshLog())).not.toContain("password-1")
    expect(existsSync(dirname(spec.split(":")[0]))).toBe(false)
  }, SLOW)

  test("refuses what belongs to the host-managed server, and never falls back to a local socket", async () => {
    const config = join(dir, "container.yaml")
    expect((await tool("apply", "--config", config, "--address")).err).toContain("--address and --data-dir are for the host-managed server")
    expect((await tool("copy", "--config", config, "--db", "appdb")).err).toContain("copy is for the host-managed server")
    expect((await tool("plan", "--config", config, "--port", "5432")).err).toContain("--port goes with --socket-dir")
    file("no-tunnel.yaml", CONTAINER.replace(/^  tunnel:.*\n/m, ""))
    expect((await tool("plan", "--config", join(dir, "no-tunnel.yaml"))).err).toContain("needs server.tunnel in its declaration, or --socket-dir")
    file("bad-address.yaml", CONTAINER.replace("address: print-address", "address: print-nothing-useful"))
    const bad = await tool("plan", "--config", join(dir, "bad-address.yaml"))
    expect(bad.code).toBe(1)
    expect(bad.err).toContain("did not print one address")
  }, SLOW)
})
