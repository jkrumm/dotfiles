#!/usr/bin/env bun
// agent-history — nightly packs of settled agent transcripts on the HomeLab disk (docs/storage.md §Agent history).
//
// Inputs: ~/.claude/projects/**/*.jsonl, ~/.local/share/factory/archive/**/*.jsonl.zst (untouched for 24 h) and, once,
// the one-off copy in ~/.local/state/transcript-archive (read only, never deleted). Work is left out: project dirs under
// IuRoot, every session or factory attempt with a cwd there, and an archived file with no readable cwd. Each file is
// slimmed and redacted line by line, packed per source and day into tar.zst, copied with `hl copy --immutable`, and
// entered in the ledger (path and size) only once the remote size matches.
//
// Environment (tests): AGENT_HISTORY_STATE_DIR (default ~/.local/state/agent-history), AGENT_HISTORY_HL (default hl),
// AGENT_HISTORY_REMOTE (default homelab:hdd/inbox/agent-history). HOME is read as is.
import { spawnSync } from "node:child_process"
import {
  chmodSync,
  closeSync,
  createReadStream,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
  writeSync,
} from "node:fs"
import { dirname, join } from "node:path"
import type { Readable } from "node:stream"
import { createZstdDecompress } from "node:zlib"
import { collect } from "./skill-loads.ts"

const MIN_AGE_MS = 24 * 3600 * 1000
const SECRET = "[SECRET]"

// ---- redaction -------------------------------------------------------------

const PRIVATE_KEY =
  /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----(?:[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|[A-Za-z0-9+/=\s\\]*)/g

const KEY_PREFIX =
  /(?:(?<![A-Za-z0-9])|(?<=\x1b\[[0-9;]*m)|(?<=\\[nrtbf]))(?:sk-[A-Za-z0-9_-]{16,}|(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{12,}|whsec_[A-Za-z0-9]{16,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_.-]{16,}|xox[abeoprs]-[A-Za-z0-9-]{10,}|tvly-[A-Za-z0-9_-]{16,}|(?:AKIA|ASIA)[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|ya29\.[A-Za-z0-9_-]{20,}|npm_[A-Za-z0-9]{30,}|hf_[A-Za-z0-9]{30,}|ops_eyJ[A-Za-z0-9_=-]{16,}|AGE-SECRET-KEY-1[A-Z0-9]{20,}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{4,}(?:\.[A-Za-z0-9_-]*)?)/g

const URL_PASSWORD = /(:\/\/[^\s:/@"'\\]*:)(?!\[SECRET\])[^\s@"'\\/]+@/g

const AUTH_HEADER = /\b(bearer|basic)(\s+)([A-Za-z0-9._~+/=-]{12,})/gi
const PLAIN_WORDS = /^[A-Za-z]?[a-z]+(?:[-./][a-z]+)*\.?$/

// A key, then an assignment or comparison (a type annotation may stand before the `=`) or a --flag and a space, then
// the value: quoted (with any depth of JSON escaping) or bare, up to the next space or quote.
// An annotation is a built-in type name before `=`, or any name with a space before `=` (`: Token = "x"`), so that
// `password: Tr0ub4dor=horse` stays one value.
const IDENT = String.raw`[A-Za-z_][\w.<>\[\]]*`
const TYPE = String.raw`(?:string|str|number|boolean|bytes|unknown|any|null|undefined)`
const keyValue = (key: string, flags: string) =>
  new RegExp(
    String.raw`(${key}(?:\\*["'])?\]?(?:[ \t]*(?:\??:[ \t]*(?:${TYPE}(?:[ \t]*\|[ \t]*${TYPE})*[ \t]*|${IDENT}(?:[ \t]*\|[ \t]*${IDENT})*[ \t]+)=(?![=>])|===|==|!==|!=|=>|:=|=|:)[ \t]*|(?<=--[A-Za-z-]{0,40})[ \t]+))(?:(\\*)(["'\x60])((?:(?!\2\3)(?:\\.|[^\\])){1,500})(\2\3)|([^\s"'\x60]+)|(\\*)(["'\x60])(?!\7\8)([^\n]+))`,
    flags,
  )
// Any case: a key ending in password, passwd, secret, token or an api/access/secret/private/auth key. Upper case only:
// an env name ending in _KEY (a lower-case `cache_key` or `threadKey` is no secret).
const KEY_VALUES = [keyValue("(?:password|passwd|secret|token|(?:api|access|secret|private|auth)[_-]?key)", "gi"), keyValue("(?<=[A-Z0-9])_KEY", "g")]

// Not a secret: a variable reference or config path, a placeholder, an op:// ref, a type name, a number, an already
// masked value. Each form has to be the whole value: everything else is masked, code such as `getToken()` included.
const NOT_A_VALUE =
  /^(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|\$|<[^>]*>|(?:env|process|this|deps|config|opts)\.[A-Za-z0-9_.]+|op:\/\/.*|\[SECRET\]|await|new|string|number|boolean|null|undefined|true|false|-?\d+(?:\.\d+)?)$/

// Punctuation that closes the statement around a bare value, not part of it when judging what it is.
const TRAILING = /[),;.\]}]+$/
const notAValue = (v: string) => NOT_A_VALUE.test(v) || NOT_A_VALUE.test(v.replace(TRAILING, "")) || /^[([{]*$/.test(v.replace(TRAILING, ""))

const maskValue = (m: string, head: string, esc: string, quote: string | undefined, quoted: string, close: string, bare: string | undefined, openEsc: string, openQuote: string) => {
  if (quote !== undefined) return NOT_A_VALUE.test(quoted) ? m : `${head}${esc}${quote}${SECRET}${close}`
  // An opening quote with no closing one (truncated output): mask to the end of the line.
  if (bare === undefined) return `${head}${openEsc}${openQuote}${SECRET}`
  if (notAValue(bare)) return m
  return `${head}${SECRET}`
}

export function redactString(s: string): string {
  const out = s
    .replace(PRIVATE_KEY, SECRET)
    .replace(KEY_PREFIX, SECRET)
    .replace(URL_PASSWORD, `$1${SECRET}@`)
    .replace(AUTH_HEADER, (m, scheme, space, value) => (PLAIN_WORDS.test(value) ? m : `${scheme}${space}${SECRET}`))
  return KEY_VALUES.reduce((text, re) => text.replace(re, maskValue), out)
}

const SECRET_KEY = /(?:password|passwd|secret|token|(?:api|access|secret|private|auth)[_-]?key)$/i
const ENV_KEY = /[A-Z0-9]_KEY$/

export function redact(value: unknown, key = ""): unknown {
  if (typeof value === "string") {
    if (value && (SECRET_KEY.test(key) || ENV_KEY.test(key)) && !NOT_A_VALUE.test(value)) return SECRET
    return redactString(value)
  }
  if (Array.isArray(value)) return value.map((v) => redact(v, key))
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {}
    for (const [k, v] of Object.entries(value)) out[k] = redact(v, k)
    return out
  }
  return value
}

// ---- slimming --------------------------------------------------------------

const DROP_TYPE = /^(?:api-request|data-flow|file-history|call-started)/
const KEPT_RESULT = ["exitMeaning", "returnCodeInterpretation", "evalId", "backgroundTaskId", "interrupted", "status", "agentId"]

/** The slimmed, redacted line, or null when it is dropped (a type we do not keep, or not JSON). */
export function slimLine(line: string): { out: string | null; cwd?: string; bad?: boolean } {
  let j: any
  try {
    j = JSON.parse(line) // any: a transcript line has no fixed shape
  } catch {
    return { out: null, bad: true }
  }
  if (!j || typeof j !== "object") return { out: null, bad: true }
  const cwd = typeof j.cwd === "string" ? j.cwd : undefined
  if (typeof j.type === "string" && DROP_TYPE.test(j.type)) return { out: null, cwd }
  delete j.rendered
  if ("toolUseResult" in j) {
    const r = j.toolUseResult
    if (r && typeof r === "object" && !Array.isArray(r))
      j.toolUseResult = Object.fromEntries(KEPT_RESULT.filter((k) => k in r).map((k) => [k, r[k]]))
    else delete j.toolUseResult
  }
  return { out: JSON.stringify(redact(j)), cwd }
}

async function* lines(path: string): AsyncGenerator<string> {
  let stream: Readable = createReadStream(path)
  if (path.endsWith(".zst")) {
    const z = createZstdDecompress()
    stream.on("error", (e) => z.destroy(e))
    stream = stream.pipe(z)
  }
  stream.setEncoding("utf8")
  let rest = ""
  for await (const chunk of stream) {
    const parts = (chunk as string).split("\n")
    if (parts.length === 1) {
      rest += parts[0]
      continue
    }
    parts[0] = rest + parts[0]
    rest = parts.pop()!
    yield* parts
  }
  if (rest) yield rest
}

export const isWork = (cwd: string) => /(?:^|\/)IuRoot(?:\/|$)/.test(cwd)

interface Slimmed {
  raw: number
  kept: number
  bad: number
  cwd: boolean
  work: boolean
}

export async function slimFile(src: string, dst: string): Promise<Slimmed> {
  const s: Slimmed = { raw: 0, kept: 0, bad: 0, cwd: false, work: false }
  mkdirSync(dirname(dst), { recursive: true, mode: 0o700 })
  const fd = openSync(dst, "w", 0o600)
  let buf = ""
  try {
    for await (const line of lines(src)) {
      s.raw += Buffer.byteLength(line) + 1
      if (!line.trim()) continue
      const r = slimLine(line)
      if (r.bad) s.bad++
      if (r.cwd !== undefined) {
        s.cwd = true
        if (isWork(r.cwd)) {
          s.work = true
          break
        }
      }
      if (r.out === null) continue
      buf += r.out + "\n"
      s.kept += Buffer.byteLength(r.out) + 1
      if (buf.length > 1 << 20) {
        writeSync(fd, buf)
        buf = ""
      }
    }
    writeSync(fd, buf)
  } finally {
    closeSync(fd)
  }
  return s
}

// ---- inputs ----------------------------------------------------------------

type Source = "interactive" | "factory" | "snapshot"

interface Input {
  source: Source
  rel: string // path below the source root, as packed (no .zst)
  path: string
  size: number
  mtimeMs: number
}

function walk(root: string, suffix: string, rel = ""): string[] {
  let entries
  try {
    entries = readdirSync(join(root, rel), { withFileTypes: true })
  } catch (e: any) {
    if (e?.code === "ENOENT") return []
    throw e
  }
  return entries.flatMap((d) => {
    const r = rel ? `${rel}/${d.name}` : d.name
    if (d.isDirectory()) return walk(root, suffix, r)
    return d.isFile() && d.name.endsWith(suffix) ? [r] : []
  })
}

function inputs(source: Source, root: string, suffix: string): Input[] {
  return walk(root, suffix).flatMap((file) => {
    const st = statSync(join(root, file), { throwIfNoEntry: false })
    if (!st) return [] // deleted since the walk
    return [{ source, rel: file.replace(/\.zst$/, ""), path: join(root, file), size: st.size, mtimeMs: st.mtimeMs }]
  })
}

/** The unit left out as a whole: a factory attempt, or a session with its subagents. */
export function unitOf(f: { source: Source; rel: string }): string {
  const parts = f.rel.split("/")
  if (f.source === "factory") return `factory/${parts.slice(0, 2).join("/")}`
  return `${f.source}/${parts[0]}/${(parts[1] ?? "").replace(/\.jsonl$/, "")}`
}

const keyOf = (f: Input) => `${f.source}/${f.rel}`

// ---- ledger ----------------------------------------------------------------

interface Ledger {
  files: Record<string, number> // packed: key -> size at packing
  skipped: Record<string, { size: number; why: "work" | "no-cwd" }>
  snapshots: Record<string, number>
}

function readLedger(path: string): Ledger {
  if (!existsSync(path)) return { files: {}, skipped: {}, snapshots: {} }
  return JSON.parse(readFileSync(path, "utf8")) as Ledger
}

function writeLedger(path: string, l: Ledger) {
  writeFileSync(`${path}.tmp`, JSON.stringify(l), { mode: 0o600 })
  renameSync(`${path}.tmp`, path)
}

// ---- the run ---------------------------------------------------------------

function sh(cmd: string, args: string[], env: Record<string, string> = {}): string {
  const r = spawnSync(cmd, args, { encoding: "utf8", maxBuffer: 1 << 26, env: { ...process.env, ...env } })
  if (r.status !== 0) throw new Error(`${cmd} ${args.slice(0, 2).join(" ")} failed (${r.status ?? r.signal}): ${(r.stderr || r.error?.message || "").slice(-600)}`)
  return r.stdout
}

const day = (ms: number) => {
  const d = new Date(ms)
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`
}

interface Totals {
  files: number
  raw: number
  slim: number
  packed: number
  packs: number
}

export async function run(now = Date.now()): Promise<number> {
  process.umask(0o077)
  const home = process.env.HOME!
  const state = process.env.AGENT_HISTORY_STATE_DIR ?? join(home, ".local", "state", "agent-history")
  const hl = process.env.AGENT_HISTORY_HL ?? "hl"
  const remote = process.env.AGENT_HISTORY_REMOTE ?? "homelab:hdd/inbox/agent-history"
  const work = join(state, "work")
  mkdirSync(state, { recursive: true, mode: 0o700 })
  chmodSync(state, 0o700)
  // The skill count is a side record: a failure is logged and the packing goes on.
  try {
    await collect({ state, home, now })
  } catch (e) {
    console.log(`skill-loads failed: ${e instanceof Error ? e.message : e}`)
  }
  rmSync(work, { recursive: true, force: true })
  mkdirSync(work, { mode: 0o700 })

  const ledgerPath = join(state, "ledger.json")
  const ledger = readLedger(ledgerPath)
  const stamp = new Date(now).toISOString().replace(/[-:.]/g, "")
  const totals = new Map<Source, Totals>()
  const left = { work: 0, noCwd: 0, badLines: 0, young: 0 }

  const projects = join(home, ".claude", "projects")
  const all = [
    ...inputs("interactive", projects, ".jsonl"),
    ...inputs("factory", join(home, ".local", "share", "factory", "archive"), ".jsonl.zst"),
  ]

  // The one-off copy: unpacked once, its sessions that are gone from disk are inputs like any other.
  const snapshotDir = join(home, ".local", "state", "transcript-archive")
  const snapshots = existsSync(snapshotDir) ? readdirSync(snapshotDir).filter((n) => n.endsWith(".tar.zst")) : []
  const opened: Record<string, number> = {}
  for (const name of snapshots) {
    const archive = join(snapshotDir, name)
    const size = statSync(archive).size
    if (ledger.snapshots[name] === size) continue
    opened[name] = size
    const tarPath = join(work, "snapshot.tar")
    const out = join(work, "snapshot")
    mkdirSync(out, { recursive: true })
    sh("zstd", ["-q", "-d", "--long=27", "-f", archive, "-o", tarPath])
    sh("tar", ["-xf", tarPath, "-C", out, "--include=*.jsonl", "--exclude=*IuRoot*"])
    rmSync(tarPath)
  }
  if (Object.keys(opened).length) {
    const root = join(work, "snapshot", "projects")
    // No projects/ dir is a layout this run cannot read, never an empty snapshot.
    if (!existsSync(root)) throw new Error("the one-off copy holds no projects/ directory")
    all.push(...inputs("snapshot", root, ".jsonl").filter((f) => !existsSync(join(projects, f.rel))))
  }

  const due: Input[] = []
  for (const f of all) {
    const key = keyOf(f)
    if (ledger.files[key] === f.size || ledger.skipped[key]?.size === f.size) continue
    // The project dir name is the cwd with "/" as "-": work is left out unread.
    if (f.source !== "factory" && /-IuRoot(?:-|$)/.test(f.rel.split("/")[0]!)) {
      left.work++
      continue
    }
    if (f.source !== "snapshot" && now - f.mtimeMs < MIN_AGE_MS) {
      left.young++
      continue
    }
    due.push(f)
  }

  const siblings = new Map<string, Input[]>()
  for (const f of all) {
    const u = unitOf(f)
    if (!siblings.has(u)) siblings.set(u, [])
    siblings.get(u)!.push(f)
  }
  const workUnit = new Map<string, boolean>()
  // Whether any file of the unit, packed before or not yet settled too, names a cwd under IuRoot.
  const unitIsWork = async (unit: string): Promise<boolean> => {
    let known = workUnit.get(unit)
    if (known !== undefined) return known
    known = false
    for (const f of siblings.get(unit)!) {
      for await (const line of lines(f.path)) {
        if (!line.includes("IuRoot")) continue
        const cwd = slimLine(line).cwd
        if (cwd !== undefined && isWork(cwd)) known = true
        if (known) break
      }
      if (known) break
    }
    workUnit.set(unit, known)
    return known
  }

  const groups = new Map<string, Input[]>()
  for (const f of due) {
    const g = `${f.source}|${day(f.mtimeMs)}`
    if (!groups.has(g)) groups.set(g, [])
    groups.get(g)!.push(f)
  }

  for (const [group, files] of [...groups].sort(([a], [b]) => a.localeCompare(b))) {
    const [source, date] = group.split("|") as [Source, string]
    const stage = join(work, "stage")
    rmSync(stage, { recursive: true, force: true })
    mkdirSync(stage)
    const packed: { key: string; size: number; rel: string }[] = []
    const sum = totals.get(source) ?? { files: 0, raw: 0, slim: 0, packed: 0, packs: 0 }
    totals.set(source, sum)

    for (const f of files) {
      const key = keyOf(f)
      const rel = `${source}/${f.rel}`
      const dst = join(stage, rel)
      let s: Slimmed
      try {
        if (await unitIsWork(unitOf(f))) {
          left.work++
          ledger.skipped[key] = { size: f.size, why: "work" }
          continue
        }
        s = await slimFile(f.path, dst)
      } catch (e: any) {
        if (e?.code !== "ENOENT") throw e
        continue // deleted during the run
      }
      if (s.work || (source === "factory" && !s.cwd)) {
        rmSync(dst)
        if (s.work) left.work++
        else left.noCwd++
        ledger.skipped[key] = { size: f.size, why: s.work ? "work" : "no-cwd" }
        continue
      }
      left.badLines += s.bad
      utimesSync(dst, f.mtimeMs / 1000, f.mtimeMs / 1000)
      sum.files++
      sum.raw += s.raw
      sum.slim += s.kept
      packed.push({ key, size: f.size, rel })
    }

    if (packed.length) {
      const list = join(work, "list")
      const tarPath = join(work, "pack.tar")
      const name = `${source}-${date}-${stamp}.tar.zst`
      const pack = join(work, name)
      writeFileSync(list, packed.map((p) => p.rel).join("\n") + "\n")
      sh("tar", ["--no-xattrs", "-cf", tarPath, "-C", stage, "-T", list], { COPYFILE_DISABLE: "1" })
      sh("zstd", ["-q", "-10", "--long=27", "-f", tarPath, "-o", pack])
      rmSync(tarPath)
      const dir = `${remote}/${date.slice(0, 4)}/${date.slice(5, 7)}`
      sh(hl, ["copy", "--immutable", pack, dir])
      const size = statSync(pack).size
      const listed = JSON.parse(sh(hl, ["lsjson", `${dir}/${name}`])) as { Size: number }[]
      if (listed[0]?.Size !== size) throw new Error(`${name}: remote size ${listed[0]?.Size} is not ${size}`)
      for (const p of packed) ledger.files[p.key] = p.size
      sum.packed += size
      sum.packs++
      rmSync(pack)
      console.log(`packed ${name}: ${packed.length} files, ${size} bytes`)
    }
    writeLedger(ledgerPath, ledger)
  }

  Object.assign(ledger.snapshots, opened)
  writeLedger(ledgerPath, ledger)
  rmSync(work, { recursive: true, force: true })

  for (const [source, t] of totals) console.log(`total ${source}: files=${t.files} raw=${t.raw} slim=${t.slim} packed=${t.packed} packs=${t.packs}`)
  const cpu = process.cpuUsage()
  console.log(
    `left out: work=${left.work} no-cwd=${left.noCwd} unsettled=${left.young} unparsable-lines=${left.badLines}; cpu=${((cpu.user + cpu.system) / 1e6).toFixed(0)}s (without zstd and tar)`,
  )
  return 0
}

if (import.meta.main) process.exit(await run())
