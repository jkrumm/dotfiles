// What a tree keeps on the disk, with each APFS clone family counted once. du counts every clone in full, and bun installs on
// macOS with clonefile, so du reads a fresh node_modules (1.7 GiB in argo) as space the volume never spends.
//
// Per file: the private bytes (ATTR_CMNEXT_PRIVATESIZE, what deleting it would free) in full, plus its shared bytes once per
// clone id (ATTR_CMNEXT_CLONEID). A clone that was written to gets its own clone id, so blocks it still shares with the
// original are counted twice: the figure errs high, never low. Hardlinks count once, other volumes are skipped (du -x).
// With privateOnly the shared bytes are left out: what removing the tree would free. privatePrefix does that for the paths
// that start with it: throwaway clones of an original counted elsewhere in the same tree.
// Without getattrlist (not macOS) every file counts in full, as du does.
import { dlopen, FFIType } from "bun:ffi"
import { lstatSync, readdirSync, type Dirent, type Stats } from "node:fs"
import { join } from "node:path"

const ATTR_BIT_MAP_COUNT = 5
const ATTR_CMNEXT_PRIVATESIZE = 0x8
const ATTR_CMNEXT_CLONEID = 0x100
const FSOPT_NOFOLLOW = 0x1
const FSOPT_ATTR_CMN_EXTENDED = 0x20

type CloneInfo = (path: string) => { private: number; cloneId: bigint } | null

export function openCloneInfo(): CloneInfo {
  if (process.platform !== "darwin") return () => null
  const { symbols } = dlopen("/usr/lib/libSystem.B.dylib", {
    getattrlist: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.u64, FFIType.u32], returns: FFIType.i32 },
  })
  // struct attrlist: u16 bitmapcount, u16 reserved, then five u32 groups; the extended attributes sit in the last one.
  const request = new Uint8Array(24)
  const view = new DataView(request.buffer)
  view.setUint16(0, ATTR_BIT_MAP_COUNT, true)
  view.setUint32(20, ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID, true)
  // The reply: u32 length, off_t private size, u64 clone id.
  const reply = new Uint8Array(20)
  const out = new DataView(reply.buffer)
  // One path buffer for the whole walk, handed over as the array itself so it lives through the call (PATH_MAX is 1024).
  const name = Buffer.alloc(4096)
  return (path) => {
    const length = name.write(path)
    if (length >= name.length) return null
    name[length] = 0
    const rc = symbols.getattrlist(name, request, reply, BigInt(reply.length), FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)
    if (rc !== 0 || out.getUint32(0, true) < reply.length) return null
    return { private: Number(out.getBigInt64(4, true)), cloneId: out.getBigUint64(12, true) }
  }
}

let cloneInfo: CloneInfo | undefined

// KiB the tree at root keeps, or undefined when the deadline passes or root cannot be read. `exclude` is a directory below root
// that the caller measured itself: neither it nor anything in it is counted.
export function cloneAwareKib({ root, deadline, privateOnly = false, privatePrefix, exclude }: { root: string; deadline: number; privateOnly?: boolean; privatePrefix?: string; exclude?: string }): number | undefined {
  cloneInfo ??= openCloneInfo()
  const shared = new Map<bigint, number>() // clone id -> shared bytes already counted
  const links = new Set<number>()
  let bytes = 0

  const count = (path: string, stat: Stats) => {
    if (stat.nlink > 1 && !stat.isDirectory()) {
      if (links.has(stat.ino)) return
      links.add(stat.ino)
    }
    const allocated = stat.blocks * 512
    const info = stat.isFile() && allocated > 0 ? cloneInfo!(path) : null
    if (!info) {
      bytes += allocated
      return
    }
    const own = Math.min(info.private, allocated)
    if (privateOnly || (privatePrefix !== undefined && path.startsWith(privatePrefix))) {
      bytes += own
      return
    }
    const seen = shared.get(info.cloneId) ?? 0
    const kept = Math.max(seen, allocated - own)
    if (kept > 0) shared.set(info.cloneId, kept)
    bytes += own + kept - seen
  }

  let top: Stats
  try {
    top = lstatSync(root)
  } catch {
    return undefined
  }
  count(root, top)
  const dirs = top.isDirectory() ? [root] : []
  while (dirs.length) {
    if (Date.now() > deadline) return undefined
    const dir = dirs.pop()!
    let entries: Dirent[]
    try {
      entries = readdirSync(dir, { withFileTypes: true })
    } catch {
      if (dir === root) return undefined
      continue // unreadable (TCC) or gone: du skips it too
    }
    for (const entry of entries) {
      const path = join(dir, entry.name)
      if (path === exclude) continue
      let stat: Stats
      try {
        stat = lstatSync(path)
      } catch {
        continue // removed while the walk ran
      }
      if (stat.dev !== top.dev) continue
      count(path, stat)
      if (stat.isDirectory()) dirs.push(path)
    }
  }
  return Math.ceil(bytes / 1024)
}
