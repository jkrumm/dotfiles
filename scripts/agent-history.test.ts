import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test"
import { spawnSync } from "node:child_process"
import { appendFileSync, chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import { zstdCompressSync } from "node:zlib"
import { redactString } from "./agent-history.ts"

setDefaultTimeout(60_000)

const SCRIPT = join(import.meta.dir, "agent-history.ts")
const dir = mkdtempSync(join(tmpdir(), "agent-history-"))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

// Assembled at runtime so no scanner reads a fixture as a real key.
const x = (n: string) => `Zq9${n}`.repeat(5)
const secrets = {
  anthropic: `sk-ant-api03-${x("A")}`,
  github: `ghp_${x("B")}`,
  aws: `AKIA${"ABCD1234".repeat(2)}`,
  jwt: `eyJ${x("C")}.eyJ${x("D")}.${x("E")}`,
  pem: `-----BEGIN OPENSSH PRIVATE KEY-----\n${x("F")}\n-----END OPENSSH PRIVATE KEY-----`,
  url: x("G"),
  bearer: x("H"),
  basic: Buffer.from(`user:${x("I")}`).toString("base64"),
  env: x("J"),
  camel: x("K"),
  json: x("L"),
  escaped: x("M"),
  field: x("N"),
  flag: x("O"),
  spaced: `correct horse ${x("P")}`,
  result: x("Q"),
  apiKey: x("R"),
  hmac: x("S"),
  paren: `Xk9m(${x("T")}`,
  letters: "batterystaplebattery",
  call: x("Z"),
  dotted: x("AA"),
  after: x("AB"),
  equals: x("AC"),
  custom: x("AH"),
  ansi: `ghp_${x("AD")}`,
  escapedNewline: `sk-ant-api03-${x("AE")}`,
  truncated: x("AF"),
  multiline: x("AG"),
  amp: x("U"),
  walrus: x("V"),
  typed: x("W"),
  tick: x("X"),
  compare: x("Y"),
}
const texts = [
  `a ${secrets.anthropic} and ${secrets.github} and ${secrets.aws} and ${secrets.jwt}`,
  secrets.pem,
  `postgres://app:${secrets.url}@db.example.com/x`,
  `Authorization: Bearer ${secrets.bearer}\nAuthorization: Basic ${secrets.basic}`,
  `export API_TOKEN=${secrets.env}\nclientSecret: '${secrets.camel}'`,
  JSON.stringify({ password: secrets.json }),
  `tool output: ${JSON.stringify(JSON.stringify({ access_token: secrets.escaped }))}`,
  `login --password ${secrets.flag}`,
  `DB_PASSWORD="${secrets.spaced}"`,
  `AWS_SECRET_ACCESS_KEY=${secrets.apiKey}`,
  `ORIGIN_HMAC_KEY=${secrets.hmac}`,
  `DB_PASSWORD=${secrets.paren}`,
  `DB_PASSWORD=correcthorse(${secrets.letters}`,
  `DB_PASSWORD=hunter()${secrets.call}`,
  `password: ${secrets.equals}=horse`,
  `const token: Token = "${secrets.custom}";`,
  `\x1b[32m${secrets.ansi}`,
  `line one\\n${secrets.escapedNewline}`,
  `API_TOKEN="${secrets.truncated}`,
  `API_TOKEN="first line\n${secrets.multiline}"`,
  `API_SECRET=Xy.Zw(${secrets.dotted}`,
  `API_TOKEN=sk-ant-api03-${"q".repeat(20)}.${secrets.after}`,
  `API_SECRET=abcd1234&${secrets.amp}`,
  `password := "${secrets.walrus}"`,
  `const password: string = "${secrets.typed}"`,
  `token: \`${secrets.tick}\``,
  `if (password === "${secrets.compare}") {}`,
]

const usage = { input_tokens: 11, output_tokens: 22, cache_read_input_tokens: 33 }
const line = (o: Record<string, unknown>) => JSON.stringify(o) + "\n"
const session = (cwd: string, extra = "") =>
  line({ type: "user", cwd, message: { content: extra || "hello" } }) +
  line({ type: "assistant", cwd, message: { usage, content: texts.map((text) => ({ type: "text", text })) } })

const home = join(dir, "home")
const state = join(dir, "state")
const remote = join(dir, "remote")
const old = new Date(Date.now() - 3 * 86400_000)
function put(rel: string, content: string | Uint8Array, mtime: Date = old) {
  const path = join(home, rel)
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, content)
  utimesSync(path, mtime, mtime)
  return path
}

const projects = ".claude/projects"
const main = put(
  `${projects}/-Users-x-SourceRoot-a/s1.jsonl`,
  session("/Users/x/SourceRoot/a") +
    line({ type: "api-request", body: "DROPPED" }) +
    line({ type: "api-request-blob", body: "DROPPED" }) +
    line({ type: "data-flow", body: "DROPPED" }) +
    line({ type: "file-history-snapshot", body: "DROPPED" }) +
    line({ type: "attachment", rendered: "DROPPED", attachment: { type: "x" } }) +
    line({ type: "user", toolUseResult: { stdout: "DROPPED", status: "completed", apiKey: secrets.field } }) +
    line({ type: "user", toolUseResult: "DROPPED" }) +
    line({ type: "user", message: { content: "x" }, auth: { apiToken: secrets.field } }) +
    "half a li",
)
put(`${projects}/-Users-x-SourceRoot-a/s1/subagents/agent-1.jsonl`, session("/Users/x/SourceRoot/a", `RESULT_SECRET=${secrets.result}`))
put(`${projects}/-Users-x-SourceRoot-a/fresh.jsonl`, session("/Users/x/SourceRoot/a", "FRESH"), new Date())
put(`${projects}/-Users-x-IuRoot-work/w.jsonl`, session("/Users/x/IuRoot/work", "WORKDIR"))
put(`${projects}/-Users-x-SourceRoot-b/moved.jsonl`, session("/Users/x/SourceRoot/b", "MOVED") + line({ type: "user", cwd: "/Users/x/IuRoot/y" }))
const archive = ".local/share/factory/archive"
const zst = (s: string) => zstdCompressSync(Buffer.from(s))
put(`${archive}/1/1/lead.jsonl.zst`, zst(session("/Users/x/SourceRoot/a", "LEAD")))
put(`${archive}/2/1/lead.jsonl.zst`, zst(session("/Users/x/SourceRoot/a", "IUATTEMPT")))
put(`${archive}/2/1/lead/subagents/agent.jsonl.zst`, zst(session("/Users/x/IuRoot/z")))
put(`${archive}/3/1/export.jsonl.zst`, zst(line({ type: "message", text: "NOCWD" })))

// The one-off copy: one session that is gone from disk, one still there, one of a work repo.
const snap = join(dir, "snap")
for (const [rel, content] of [
  ["projects/-Users-x-SourceRoot-a/gone.jsonl", session("/Users/x/SourceRoot/a", "GONE")],
  ["projects/-Users-x-SourceRoot-a/s1.jsonl", session("/Users/x/SourceRoot/a", "STALECOPY")],
  ["projects/-Users-x-IuRoot-work/old.jsonl", session("/Users/x/IuRoot/work", "OLDWORK")],
] as const) {
  mkdirSync(dirname(join(snap, rel)), { recursive: true })
  writeFileSync(join(snap, rel), content)
}
const snapshot = join(home, ".local/state/transcript-archive/2026-01-01-projects.tar.zst")
mkdirSync(dirname(snapshot), { recursive: true })
const tar = spawnSync("tar", ["-cf", join(dir, "snap.tar"), "-C", snap, "projects"])
if (tar.status !== 0) throw new Error("tar")
writeFileSync(snapshot, zstdCompressSync(readFileSync(join(dir, "snap.tar"))))

// `hl` stand-in: copy into a directory, list with the size.
const hl = join(dir, "hl")
writeFileSync(
  hl,
  `#!/usr/bin/env bash
set -eu
case "$1" in
copy) [ -z "\${HL_FAIL:-}" ] || exit 1; mkdir -p "$4"; cp "$3" "$4/" ;;
lsjson) printf '[{"Size":%s}]\\n' "$(wc -c <"$2" | tr -d ' ')" ;;
esac
`,
)
chmodSync(hl, 0o755)

function run(env: Record<string, string> = {}) {
  const r = spawnSync(process.execPath, [SCRIPT], {
    encoding: "utf8",
    env: { ...process.env, HOME: home, AGENT_HISTORY_STATE_DIR: state, AGENT_HISTORY_HL: hl, AGENT_HISTORY_REMOTE: remote, ...env },
  })
  return { code: r.status, out: r.stdout + r.stderr }
}

const walk = (d: string): string[] =>
  readdirSync(d, { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? walk(join(d, e.name)) : [join(d, e.name)]))

let n = 0
function unpack(packs: string[]) {
  const out = join(dir, `unpacked-${n++}`)
  mkdirSync(out)
  for (const p of packs) {
    const r = spawnSync("bash", ["-c", 'set -o pipefail; zstd -q -d --long=27 -c "$1" | tar -xf - -C "$2"', "-", p, out])
    if (r.status !== 0) throw new Error(String(r.stderr))
  }
  return walk(out).map((path) => ({ rel: path.slice(out.length + 1), text: readFileSync(path, "utf8") }))
}

describe("agent-history", () => {
  let packs: string[] = []

  test("a failed copy enters nothing in the ledger", () => {
    const r = run({ HL_FAIL: "1" })
    expect(r.code).not.toBe(0)
    expect(() => readFileSync(join(state, "ledger.json"))).toThrow()
  })

  test("packs settled sessions, leaves work out and no secret in", () => {
    const r = run()
    expect(r.out).toContain("no-cwd=1")
    expect(r.code).toBe(0)
    packs = walk(remote)
    expect(packs.every((p) => /\/\d{4}\/\d{2}\/(interactive|factory|snapshot)-\d{4}-\d{2}-\d{2}-\d{8}T\d{9}Z\.tar\.zst$/.test(p))).toBe(true)
    const files = unpack(packs)
    expect(files.map((f) => f.rel).sort()).toEqual([
      "factory/1/1/lead.jsonl",
      "interactive/-Users-x-SourceRoot-a/s1.jsonl",
      "interactive/-Users-x-SourceRoot-a/s1/subagents/agent-1.jsonl",
      "snapshot/-Users-x-SourceRoot-a/gone.jsonl",
    ])
    const all = files.map((f) => f.text).join("")
    for (const [name, secret] of Object.entries(secrets)) {
      const tail = secret.split("\n").find((l) => l.includes("Zq9")) ?? secret
      expect({ name, found: all.includes(tail) }).toEqual({ name, found: false })
    }
    for (const gone of ["DROPPED", "half a li", "FRESH", "WORKDIR", "MOVED", "IUATTEMPT", "NOCWD", "STALECOPY", "OLDWORK"])
      expect(all).not.toContain(gone)
    for (const f of files) for (const l of f.text.trim().split("\n")) JSON.parse(l)
    const s1 = files.find((f) => f.rel.endsWith("/s1.jsonl"))!.text
    expect(s1).toContain('"status":"completed"')
    expect(s1).toContain(JSON.stringify(usage))
    expect(statSync(state).mode & 0o777).toBe(0o700)
    expect(readFileSync(snapshot).length).toBeGreaterThan(0)
  })

  test("packs each file once and a grown one again, overwriting no pack", () => {
    expect(run().code).toBe(0)
    expect(walk(remote)).toEqual(packs)
    appendFileSync(main, "\n" + line({ type: "user", message: { content: "GROWN" } }))
    utimesSync(main, old, old)
    expect(run().code).toBe(0)
    const added = walk(remote).filter((p) => !packs.includes(p))
    expect(added).toHaveLength(1)
    expect(unpack(added).map((f) => f.rel)).toEqual(["interactive/-Users-x-SourceRoot-a/s1.jsonl"])
  })

  test("redaction leaves token counts and code alone", () => {
    for (const s of ["input_tokens: 4096", "a basic configuration", "TOKEN=$TOKEN", "apiKey: env.OPENAI_API_KEY", "cache_key: bun-linux-x64", "threadKey=abc123", "const token = await readToken()", "TOKEN=$TOKEN;", 'password: ""', "{ token: string; secrets: [] }", "apiKey: deps.config.OPENAI_API_KEY,", "max_token: 100", "read src/skill-frontmatter.test.ts"])
      expect(redactString(s)).toBe(s)
  })
})
