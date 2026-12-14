// teams-participants: who was in the Teams calls of a time window, from the new Teams' cache on this Mac.
//
// Runs on the MacBook. macwhisper-export sends this file over stdin to `hc exec ... bun run -`: the Herdr core holds the Full
// Disk Access Teams' container needs (docs/tcc.md), and the MacBook needs no checkout. So: no packages, only Bun and Node built-ins.
//
//   bun run scripts/teams-participants.ts <from> <to>    (ISO 8601)
//
// Prints [{start, end, people}] for the ended calls that overlap the window: the call's participant list, as display names,
// bots with a bot identity left out. Nothing else leaves the cache. A call Teams has not written as ended is not listed.
// Read only. TEAMS_CACHE replaces the EBWebView folder in tests.
import { existsSync, readdirSync, readFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

export interface TeamsCall {
  start: string
  end: string
  people: string[]
}

// ---- Snappy, LevelDB (the table and log files of an IndexedDB) ----
function varint(b: Buffer, p: number): [number, number] {
  let v = 0, s = 1
  for (;;) {
    const c = b[p++]
    if (c === undefined) throw new Error("varint past end")
    v += (c & 0x7f) * s
    if (c < 0x80) return [v, p]
    s *= 128
  }
}
function unsnappy(b: Buffer): Buffer {
  let [n, p] = varint(b, 0)
  if (n > 256 * 1024 * 1024) throw new Error("snappy too large")
  const o = Buffer.allocUnsafe(n)
  let w = 0
  while (p < b.length) {
    const tag = b[p++]!
    const kind = tag & 3
    let len = 0, off = 0
    if (kind === 0) {
      len = tag >> 2
      if (len >= 60) { const k = len - 59; len = b.readUIntLE(p, k); p += k }
      len += 1
      if (p + len > b.length || w + len > n) throw new Error("snappy literal")
      b.copy(o, w, p, p + len); p += len; w += len
      continue
    }
    if (kind === 1) { len = ((tag >> 2) & 7) + 4; off = ((tag >> 5) << 8) | b[p++]! }
    else if (kind === 2) { len = (tag >> 2) + 1; off = b.readUInt16LE(p); p += 2 }
    else { len = (tag >> 2) + 1; off = b.readUInt32LE(p); p += 4 }
    if (off === 0 || off > w || w + len > n) throw new Error("snappy copy")
    for (let i = 0; i < len; i++, w++) o[w] = o[w - off]!
  }
  if (w !== n) throw new Error("snappy short")
  return o
}
type Put = (value: Buffer) => void
function block(file: Buffer, off: number, size: number): Buffer {
  const raw = file.subarray(off, off + size)
  const type = file[off + size]
  return type === 1 ? unsnappy(raw) : type === 2 ? Buffer.from(Bun.zstdDecompressSync(raw)) : raw
}
function entries(b: Buffer, put: (key: Buffer, value: Buffer) => void): void {
  const end = b.length - 4 - 4 * b.readUInt32LE(b.length - 4)
  let p = 0, key = Buffer.alloc(0)
  while (p < end) {
    let shared, rest, len
    ;[shared, p] = varint(b, p); [rest, p] = varint(b, p); [len, p] = varint(b, p)
    key = Buffer.concat([key.subarray(0, shared), b.subarray(p, p + rest)]); p += rest
    put(key, b.subarray(p, p + len)); p += len
  }
}
function sstable(file: Buffer, put: Put): void {
  let p = file.length - 48
  let x
  ;[x, p] = varint(file, p); [x, p] = varint(file, p)
  let off, size
  ;[off, p] = varint(file, p); [size, p] = varint(file, p)
  entries(block(file, off, size), (_k, handle) => {
    const [o, q] = varint(handle, 0)
    const [s] = varint(handle, q)
    try { entries(block(file, o, s), (_key, v) => put(v)) } catch {} // a damaged block loses only its own records
  })
}
function wal(file: Buffer, put: Put): void {
  let parts: Buffer[] = []
  const batch = (b: Buffer) => {
    let p = 12
    while (p < b.length) {
      const op = b[p++]
      let n
      ;[n, p] = varint(b, p); p += n
      if (op === 1) { ;[n, p] = varint(b, p); put(b.subarray(p, p + n)); p += n }
    }
  }
  for (let start = 0; start < file.length; start += 32768) {
    let p = start
    const end = Math.min(start + 32768, file.length)
    while (p + 7 <= end) {
      const len = file.readUInt16LE(p + 4), type = file[p + 6]!
      if (type === 0 && len === 0) break
      parts.push(file.subarray(p + 7, p + 7 + len)); p += 7 + len
      if (type === 1 || type === 4) { try { batch(Buffer.concat(parts)) } catch {} parts = [] } // the last batch may be half written
    }
  }
}

// ---- V8 structured clone (the subset IndexedDB records use) ----
function deserialize(b: Buffer, p: number): unknown {
  const refs: unknown[] = []
  let q = p
  const num = () => { const [v, n] = varint(b, q); q = n; return v }
  const str = (enc: BufferEncoding) => { const n = num(); if (q + n > b.length) throw new Error("string past end"); const s = b.toString(enc, q, q + n); q += n; return s }
  const peek = () => { while (b[q] === 0) q++; return String.fromCharCode(b[q]!) }
  const value = (depth: number): unknown => {
    if (depth > 60) throw new Error("too deep")
    const t = peek(); q++
    switch (t) {
      case "?": num(); return value(depth)
      case "_": case "0": return null
      case "T": case "y": return true
      case "F": case "x": return false
      case "I": { const v = num(); return v % 2 ? -(v + 1) / 2 : v / 2 }
      case "U": return num()
      case "N": case "n": case "D": { const v = b.readDoubleLE(q); q += 8; return v }
      case "Z": { const n = num(); q += Math.floor(n / 2); return null }
      case '"': return str("latin1")
      case "c": return str("utf16le")
      case "S": return str("utf8")
      case "s": return value(depth + 1)
      case "^": return refs[num()]
      case "o": {
        const o: Record<string, unknown> = {}; refs.push(o)
        while (peek() !== "{") { const k = String(value(depth + 1)); o[k] = value(depth + 1) }
        q++; num(); return o
      }
      case "A": {
        const n = num(); if (n > 1e6) throw new Error("array"); const a: unknown[] = []; refs.push(a)
        for (let i = 0; i < n; i++) a.push(value(depth + 1))
        while (peek() !== "$") { value(depth + 1); value(depth + 1) }
        q++; num(); num(); return a
      }
      case "a": {
        const n = num(); if (n > 1e6) throw new Error("array"); const a: unknown[] = []; refs.push(a)
        while (peek() !== "@") { const k = value(depth + 1); a[Number(k)] = value(depth + 1) }
        q++; num(); num(); return a
      }
      case ";": {
        const o: Record<string, unknown> = {}; refs.push(o)
        while (peek() !== ":") { const k = String(value(depth + 1)); o[k] = value(depth + 1) }
        q++; num(); return o
      }
      case "'": {
        const a: unknown[] = []; refs.push(a)
        while (peek() !== ",") a.push(value(depth + 1))
        q++; num(); return a
      }
      default: throw new Error("tag " + t)
    }
  }
  return value(0)
}
/** An IndexedDB value or blob: unwrap Blink's compression, find the V8 header, decode. Undefined when it is no object. */
function record(v: Buffer, depth = 0): unknown {
  const wrapped = v.indexOf(Buffer.from([0xff, 0x11, 0x02]))
  if (wrapped >= 0 && wrapped < 16 && depth < 2) { try { return record(unsnappy(v.subarray(wrapped + 3)), depth + 1) } catch { return undefined } }
  const head = v.subarray(0, 48)
  for (let i = head.length - 3; i >= 0; i--) {
    if (head[i] !== 0xff || head[i + 1]! < 0x0d || head[i + 1]! > 0x14) continue
    let p = i + 2
    while (v[p] === 0) p++
    if (!"oaA;".includes(String.fromCharCode(v[p]!))) continue
    try { return deserialize(v, p) } catch { return undefined }
  }
  return undefined
}

// ---- the calls ----
const TIMES = ["originalArrivalTime", "originalarrivaltime", "clientArrivalTime", "composeTime", "composetime"]
function timeOf(message: Record<string, unknown>): number | null {
  for (const key of TIMES) {
    const v = message[key]
    const t = typeof v === "number" ? v : typeof v === "string" ? (/^\d{12,}$/.test(v) ? Number(v) : Date.parse(v)) : NaN
    if (t > 0) return t
  }
  return null
}
const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" }
const text = (xml: string) => xml.replace(/&(amp|lt|gt|quot|apos);/g, (_, e: string) => ENTITIES[e]!).trim()

interface Ended {
  end: number
  seconds: number
  parts: { identity: string; name: string }[]
}

/** Walks one record for ended-call messages and for the profiles that name an identity. */
function visit(value: unknown, names: Map<string, string>, calls: Map<number, Ended>, seen = new Set<unknown>()): void {
  if (!value || typeof value !== "object" || seen.has(value)) return
  seen.add(value)
  if (!Array.isArray(value)) {
    const o = value as Record<string, unknown>
    const identity = o.mri ?? o.id
    if (typeof identity === "string" && identity.startsWith("8:") && typeof o.displayName === "string") names.set(identity, o.displayName)
    for (const content of Object.values(o)) {
      // An ended call says so on the list (type="ended") or with an <ended/> element beside it.
      if (typeof content !== "string" || !content.includes("<partlist") || !/<partlist[^>]*type="ended"|<ended\b/.test(content)) continue
      const end = timeOf(o)
      if (end === null) continue
      const found = [...content.matchAll(/<part identity="([^"]*)"[^>]*>([\s\S]*?)<\/part>/g)].map((m) => ({
        identity: m[1]!,
        name: text(/<displayName>([^<]*)<\/displayName>/.exec(m[2]!)?.[1] ?? ""),
        seconds: Number(/<duration>(\d+)<\/duration>/.exec(m[2]!)?.[1]) || 0,
      }))
      // The cache holds older copies of a message beside the newest: the fullest list wins.
      if (found.length > (calls.get(end)?.parts.length ?? 0)) calls.set(end, { end, seconds: Math.max(...found.map((p) => p.seconds)), parts: found })
    }
  }
  for (const v of Object.values(value)) visit(v, names, calls, seen)
}

/**
 * The IndexedDB folders of the Teams web app, over every profile: the origin's own, and those of its storage buckets
 * (`WebStorage/<n>/IndexedDB`, whose folder names no origin). Throws when the cache cannot be listed.
 */
function cacheDirs(base: string): string[] {
  const under = (dir: string, name: RegExp) => (existsSync(dir) ? readdirSync(dir).filter((d) => name.test(d)).map((d) => join(dir, d)) : [])
  return readdirSync(base, { withFileTypes: true })
    .filter((p) => p.isDirectory() && p.name.startsWith("WV2Profile"))
    .flatMap((p) => [
      ...under(join(base, p.name, "IndexedDB"), /^https_teams\..*\.indexeddb\.(leveldb|blob)$/),
      ...under(join(base, p.name, "WebStorage"), /^\d+$/).flatMap((bucket) => under(join(bucket, "IndexedDB"), /^indexeddb\.(leveldb|blob)$/)),
    ])
}

export function teamsCalls(base: string, from: number, to: number): TeamsCall[] {
  const names = new Map<string, string>()
  const calls = new Map<number, Ended>()
  const take: Put = (v) => visit(record(v), names, calls)
  const dirs = cacheDirs(base)
  if (!dirs.length) throw new Error("no Teams cache under " + base)
  const walk = (dir: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name)
      try {
        if (entry.isDirectory()) walk(path)
        else if (/indexeddb\.blob(\/|$)/.test(dir)) take(readFileSync(path))
        else if (/\.(ldb|sst)$/.test(entry.name)) sstable(readFileSync(path), take)
        else if (/^\d+\.log$/.test(entry.name)) wal(readFileSync(path), take)
      } catch (error) {
        // Teams runs and compacts while this reads: a file or folder that went away or is half written is skipped.
        console.error(entry.name + ": " + (error as Error).message.slice(0, 120))
      }
    }
  }
  dirs.forEach(walk)
  return [...calls.values()]
    .filter((c) => c.end - c.seconds * 1000 < to && c.end > from)
    .sort((a, b) => a.end - b.end)
    .map((c) => ({
      start: new Date(c.end - c.seconds * 1000).toISOString(),
      end: new Date(c.end).toISOString(),
      people: [...new Set(c.parts.filter((p) => !p.identity.startsWith("28:")).map((p) => p.name || names.get(p.identity) || "").filter(Boolean))],
    }))
}

if (import.meta.main) {
  const [from, to] = process.argv.slice(2).map((a) => Date.parse(a))
  if (!from || !to) {
    console.error("usage: bun scripts/teams-participants.ts <from> <to>")
    process.exit(2)
  }
  const base = process.env.TEAMS_CACHE ?? join(homedir(), "Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView")
  try {
    console.log(JSON.stringify(teamsCalls(base, from, to)))
  } catch (error) {
    console.error((error as Error).message)
    process.exit(1)
  }
}
