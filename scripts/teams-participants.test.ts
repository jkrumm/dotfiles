// The reader of Teams' cache. The .log fixture is a real Chromium IndexedDB write of made-up records (the format Teams'
// WebView2 writes); the table file is built here, since Chromium writes one only past megabytes.
import { afterAll, expect, test } from "bun:test"
import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { teamsCalls } from "./teams-participants.ts"

const FIXTURE = join(import.meta.dir, "fixtures/teams-cache")
const DAY = [Date.parse("2026-12-14T00:00:00Z"), Date.parse("2026-12-15T00:00:00Z")] as const
const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))
const temp = () => {
  const root = mkdtempSync(join(tmpdir(), "teams-"))
  roots.push(root)
  return root
}

const CALLS = [
  { start: "2026-12-14T09:20:00.000Z", end: "2026-12-14T09:30:00.000Z", people: ["Example, Jörg"] },
  // A name of its own, a name from the cached profile (two-byte string), an XML entity; the bot identity is left out.
  { start: "2026-12-14T12:00:46.000Z", end: "2026-12-14T13:05:42.000Z", people: ["Example, Jörg", "Zoë Łukasz", "Ada Sample & Co"] },
  // Named by a record large enough to be stored compressed.
  { start: "2026-12-14T15:55:00.000Z", end: "2026-12-14T16:00:00.000Z", people: ["Big Value"] },
]

test("the ended calls of a window, from the origin's folder and from a storage bucket", () => {
  expect(teamsCalls(FIXTURE, ...DAY)).toEqual(CALLS)
  expect(teamsCalls(FIXTURE, Date.parse("2026-12-14T12:30:00Z"), Date.parse("2026-12-14T13:00:00Z"))).toEqual([CALLS[1]!])
  const root = temp()
  const bucket = join(root, "WV2Profile_test/WebStorage/19/IndexedDB")
  mkdirSync(bucket, { recursive: true })
  cpSync(join(FIXTURE, "WV2Profile_test/IndexedDB/https_teams.microsoft.com_0.indexeddb.leveldb"), join(bucket, "indexeddb.leveldb"), { recursive: true })
  expect(teamsCalls(root, ...DAY)).toEqual(CALLS)
})

/** A V8 one-byte string and object, as an IndexedDB value: enough to hold one message. */
const str = (s: string) => Buffer.concat([Buffer.from([0x22, s.length]), Buffer.from(s, "latin1")])
function value(message: Record<string, string>): Buffer {
  const fields = Object.entries(message).flatMap(([k, v]) => [str(k), str(v)])
  return Buffer.concat([Buffer.from([0x01, 0xff, 0x15, 0xff, 0x0f, 0x6f]), ...fields, Buffer.from([0x7b, Object.keys(message).length])])
}
/** One block entry list with a single restart point; no shared key prefixes. */
function block(entries: [Buffer, Buffer][]): Buffer {
  const body = entries.map(([k, v]) => Buffer.concat([Buffer.from([0, k.length, ...varint(v.length)]), k, v]))
  return Buffer.concat([...body, Buffer.from([0, 0, 0, 0, 1, 0, 0, 0])])
}
function varint(n: number): number[] {
  return n < 128 ? [n] : [(n & 127) | 128, ...varint(n >>> 7)]
}
/** A snappy stream of one literal. */
const snappy = (b: Buffer) => Buffer.concat([Buffer.from([...varint(b.length), 0xf4, (b.length - 1) & 255, (b.length - 1) >>> 8]), b])

test("a call in a compressed table file is read", () => {
  const data = block([[Buffer.from("k"), value({ messageType: "Event/Call", composeTime: "2026-12-14T10:00:00Z", content: '<ended/><partlist><part identity="8:orgid:1"><displayName>Table, Tess</displayName><duration>60</duration></part></partlist>' })]])
  const packed = snappy(data)
  const trailer = (type: number) => Buffer.from([type, 0, 0, 0, 0])
  const index = block([[Buffer.from("k"), Buffer.from([...varint(0), ...varint(packed.length)])]])
  const handles = Buffer.alloc(40)
  Buffer.from([0, 0, ...varint(packed.length + 5), ...varint(index.length)]).copy(handles)
  const file = Buffer.concat([packed, trailer(1), index, trailer(0), handles, Buffer.alloc(8)])
  const root = temp()
  const dir = join(root, "WV2Profile_test/IndexedDB/https_teams.cloud.microsoft_0.indexeddb.leveldb")
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "000005.ldb"), file)
  expect(teamsCalls(root, ...DAY)).toEqual([{ start: "2026-12-14T09:59:00.000Z", end: "2026-12-14T10:00:00.000Z", people: ["Table, Tess"] }])
})

test("no Teams cache is an error, never an empty answer", () => {
  expect(() => teamsCalls(temp(), ...DAY)).toThrow("no Teams cache under")
})
