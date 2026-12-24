import { expect, setDefaultTimeout, test } from "bun:test"
import { readFileSync } from "node:fs"
import { join } from "node:path"
setDefaultTimeout(30_000)

// bun's 5 s per-test default turns a loaded host into a red run. No bunfig key or preload sets it for a lone
// `bun test <file>`, so each file sets its own; a limit only has to tell a hang from a slow run.
const root = join(import.meta.dir, "..")
const dirs = ["config", "hooks", "kuma-door", "mini-apps", "scripts", "skills/lenses"]

test("every bun test file raises the default timeout", () => {
  const files = dirs.flatMap((d) => [...new Bun.Glob("**/*.test.{ts,js}").scanSync({ cwd: join(root, d) })].map((f) => join(d, f)))
  expect(files.length).toBeGreaterThan(40)
  expect(files.filter((f) => !/^setDefaultTimeout\(\d/m.test(readFileSync(join(root, f), "utf8")))).toEqual([])
})
