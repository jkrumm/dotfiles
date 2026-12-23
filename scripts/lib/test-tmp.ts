import { afterAll } from "bun:test"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

// Call once at the top of a test file: every temp dir the file (and a child inheriting its env) makes lands in one dir
// that goes when the file's tests end. The user TMPDIR held 160k entries on 2026-12-23, a good part from test files.
export function scratchTmp(name: string): void {
  const before = process.env.TMPDIR
  const root = mkdtempSync(join(tmpdir(), `${name}-`))
  process.env.TMPDIR = root
  afterAll(() => {
    if (before === undefined) delete process.env.TMPDIR
    else process.env.TMPDIR = before
    rmSync(root, { recursive: true, force: true })
  })
}
