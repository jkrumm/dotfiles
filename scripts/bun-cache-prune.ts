#!/usr/bin/env bun
// Prune bun's install cache without splitting APFS clone families (disk-sweep.sh step pkg-caches, docs/disk.md §The bun cache).
//
//   bun-cache-prune.ts <cache-dir> [--dry-run]
//
// An entry (`name@version@@@n`) goes when no file in it shares blocks with another file, so no installed tree holds a clone of
// it and removing it frees all of it. An entry any tree still clones costs next to nothing and stays: removing it made the next
// install download a second copy beside the first. An entry that arrived less than an hour ago stays: its install may not have
// cloned it yet. What cannot be told (no getattrlist, so not macOS; a failing call) counts as shared.
// Env: DISK_SWEEP_BUN_GRACE_MIN (default 60).
import { existsSync, lstatSync, mkdirSync, readdirSync, renameSync, rmSync, unlinkSync } from "node:fs"
import { join } from "node:path"
import { openCloneInfo } from "./lib/clone-size.ts"

const [cache, ...flags] = process.argv.slice(2)
if (!cache) {
  console.error("usage: bun-cache-prune.ts <cache-dir> [--dry-run]")
  process.exit(64)
}
const dryRun = flags.includes("--dry-run")
const graceMs = Number(process.env.DISK_SWEEP_BUN_GRACE_MIN ?? 60) * 60_000
const cloneInfo = openCloneInfo()
const isEntry = (name: string) => name.includes("@@@")

// Entries sit at the top level, scoped ones one level down in `@scope/`.
function entries(dir: string, depth = 0): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    if (!e.isDirectory()) return []
    const path = join(dir, e.name)
    if (isEntry(e.name)) return [path]
    return depth === 0 && e.name.startsWith("@") ? entries(path, 1) : []
  })
}

// The bytes removing the entry frees, or null when another file shares any of them.
function unsharedBytes(dir: string): number | null {
  let bytes = 0
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, e.name)
    if (e.isDirectory()) {
      const below = unsharedBytes(path)
      if (below === null) return null
      bytes += below
      continue
    }
    const stat = lstatSync(path)
    const allocated = stat.blocks * 512
    if (!stat.isFile() || allocated === 0) continue
    const info = cloneInfo(path)
    if (!info || stat.nlink > 1 || info.private < allocated) return null
    bytes += allocated
  }
  return bytes
}

// bun indexes each package as `name/version@@@n`, a symlink to its entry.
function dropDanglingLinks(dir: string) {
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, e.name)
    if (e.isSymbolicLink() && !existsSync(path)) unlinkSync(path)
    else if (e.isDirectory() && !isEntry(e.name)) dropDanglingLinks(path)
  }
}

// An entry is renamed aside before it is removed, so an install never finds half of one under its cache name. What a failed
// run left there is cleared by the next. Each entry gets its own name inside, so a leftover never blocks a later rename.
const aside = `${cache}.sweep-aside`
const failed: string[] = []
const clearAside = () => {
  try {
    rmSync(aside, { recursive: true, force: true })
  } catch (e) {
    failed.push(`${aside}: ${(e as Error).message}`)
  }
}
if (!dryRun) clearAside()

const all = entries(cache)
let removed = 0
let freed = 0
for (const [index, entry] of all.entries()) {
  try {
    const stat = lstatSync(entry)
    if (Date.now() - Math.max(stat.mtimeMs, stat.ctimeMs) < graceMs) continue
    const bytes = unsharedBytes(entry)
    if (bytes === null) continue
    if (!dryRun) {
      mkdirSync(aside, { recursive: true })
      const gone = join(aside, `${process.pid}-${index}`)
      renameSync(entry, gone)
      rmSync(gone, { recursive: true, force: true })
    }
    removed++
    freed += bytes
  } catch (e) {
    failed.push(`${entry}: ${(e as Error).message}`)
  }
}
if (!dryRun) {
  clearAside()
  dropDanglingLinks(cache)
}

for (const f of failed) console.error(f)
console.log(`bun cache ${dryRun ? "would prune" : "pruned"} ${removed} of ${all.length} entries nothing clones (${Math.round(freed / 2 ** 20)} MB)`)
process.exit(failed.length ? 1 : 0)
