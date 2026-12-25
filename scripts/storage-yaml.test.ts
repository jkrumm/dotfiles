import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { readFileSync } from "node:fs"
import { join } from "node:path"

// docs/storage.yaml is the storage map that docs/storage.md points at. This pins its shape, so a row cannot
// drift into prose or a host name without the suite going red.
const FILE = join(import.meta.dir, "..", "docs", "storage.yaml")

type Row = Record<string, unknown>
type Map = { disks: Row[]; classes: Row[]; copies: Row[] }

const map = Bun.YAML.parse(readFileSync(FILE, "utf8")) as Map

// Every string in the file, nested or not.
function strings(value: unknown): string[] {
  if (typeof value === "string") return [value]
  if (Array.isArray(value)) return value.flatMap(strings)
  if (value && typeof value === "object") return Object.values(value).flatMap(strings)
  return []
}

// A dot-separated host name: labels joined by dots, ending in a top-level or private suffix.
const IPV4 = /\b\d{1,3}(\.\d{1,3}){3}\b/
const HOST_NAME = /\b[a-z0-9-]+(\.[a-z0-9-]+)*\.(com|net|org|io|dev|app|lan|local|home|arpa|test|internal)\b/i

describe("docs/storage.yaml", () => {
  test("declares the four disks, the twelve classes and the three copy jobs", () => {
    expect(map.disks.map((d) => d.id)).toEqual(["SSD", "HDD", "EXT", "B2"])
    expect(map.classes).toHaveLength(12)
    expect(map.copies).toHaveLength(3)
  })

  test("every class home is a share path, the EXT volume, or a library", () => {
    for (const row of map.classes) {
      const home = String(row.home)
      expect(home === "" ? "empty home" : home).toMatch(/^((SSD|HDD|EXT)(\/|$)|.*library)/)
    }
  })

  test("no string names a host, a domain or an address", () => {
    for (const text of strings(map)) {
      expect({ text, host: HOST_NAME.test(text) || IPV4.test(text) }).toEqual({ text, host: false })
    }
  })
})
