// Hermetic: the real doctor.sh runs one section (claude_accounts, against a stub verify) and a stub `factory` logs its calls.
import { afterAll, beforeEach, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { signalsFor } from "./doctor-signals.ts"

const SCRIPT = join(import.meta.dir, "doctor-signals.ts")
// Each run() spawns bun and the real doctor.sh, synchronously, and a test makes up to two runs: the budget is per test and wide
// enough for two spawns on a host at load 36-52, where the 30 s budget went red.
const spawnTest = (name: string, body: () => void) => test(name, body, 120_000)
const roots: string[] = []
afterAll(() => roots.forEach((r) => rmSync(r, { recursive: true, force: true })))

let tmp = ""
const calls = () => (existsSync(join(tmp, "calls")) ? readFileSync(join(tmp, "calls"), "utf8").split("\n").filter(Boolean) : [])
const spool = () => (existsSync(join(tmp, "spool")) ? readdirSync(join(tmp, "spool")) : [])

const verify = (body: string) => writeFileSync(join(tmp, "dot/scripts/claude-accounts-verify.sh"), `#!/bin/bash\n${body}\n`)
const failing = () => verify('echo "FAIL  auth/iu   broken"; exit 1')
const healthy = () => verify('echo "0 FAIL, 0 WARN"')

beforeEach(() => {
  tmp = mkdtempSync(join(tmpdir(), "doctor-signals-test-"))
  roots.push(tmp)
  mkdirSync(join(tmp, "dot/scripts/lib"), { recursive: true })
  mkdirSync(join(tmp, "cfg/secrets"), { recursive: true })
  writeFileSync(join(tmp, "cfg/secrets/backend"), "cache")
  writeFileSync(join(tmp, "dot/scripts/lib/core-up.sh"), "core_up() { return 1; }\n")
  // `signal file` is logged as one line: the title and the repo. REFUSE=1 refuses it.
  writeFileSync(join(tmp, "factory"), `#!/bin/bash
if [ "$1 $2" = "project list" ]; then echo '{"projects":[{"name":"dotfiles"},{"name":"argo"}]}'; exit 0; fi
repo=""; title=""
while [ $# -gt 0 ]; do case "$1" in --repo) repo=$2 ;; --title) title=$2 ;; esac; shift; done
echo "$repo|$title" >> "${tmp}/calls"
[ "\${REFUSE:-0}" = 0 ]
`.replaceAll("\${tmp}", tmp))
  chmodSync(join(tmp, "factory"), 0o755)
})

const run = (env: Record<string, string> = {}) =>
  Bun.spawnSync(["bun", SCRIPT], {
    env: {
      ...process.env, XDG_CONFIG_HOME: join(tmp, "cfg"), DOTFILES_DIR: join(tmp, "dot"), HC_TERMINAL_ID: "x",
      DOCTOR_SECTIONS: "claude_accounts", DOCTOR_FACTORY_BIN: join(tmp, "factory"), DOCTOR_SPOOL_DIR: join(tmp, "spool"), ...env,
    },
  })

describe("doctor-signals", () => {
  spawnTest("one FAIL files once, titled by section and subject", () => {
    failing()
    expect(run().exitCode).toBe(0)
    expect(calls()).toEqual(["dotfiles|Doctor: claude_accounts: claude accounts"])
    expect(spool()).toEqual([])
  })

  spawnTest("no FAIL calls nothing", () => {
    healthy()
    expect(run().exitCode).toBe(0)
    expect(calls()).toEqual([])
  })

  spawnTest("a refused call leaves one spool file that the next run replays", () => {
    failing()
    expect(run({ REFUSE: "1" }).exitCode).toBe(0)
    expect(spool()).toHaveLength(1)
    healthy()
    rmSync(join(tmp, "calls"))
    expect(run().exitCode).toBe(0)
    expect(calls()).toEqual(["dotfiles|Doctor: claude_accounts: claude accounts"])
    expect(spool()).toEqual([])
  })

  spawnTest("a FAIL that still stands at the replay is filed once", () => {
    failing()
    run({ REFUSE: "1" })
    rmSync(join(tmp, "calls"))
    run()
    expect(calls()).toHaveLength(1)
    expect(spool()).toEqual([])
  })

  spawnTest("a doctor with no verdict fails the job", () => {
    writeFileSync(join(tmp, "broken.sh"), "echo crashed\n")
    expect(run({ DOCTOR_SCRIPT: join(tmp, "broken.sh") }).exitCode).toBe(1)
    expect(calls()).toEqual([])
  })

  test("the owner is the registry's repo, and the text carries the failing lines without the checks that held", () => {
    const output = "  \x1b[1mLaunchAgents\x1b[0m\n  \x1b[32m✓\x1b[0m com.jkrumm.ok  \n  \x1b[31m✗\x1b[0m com.jkrumm.argo                program missing: /x\n"
    const [{ sig }] = signalsFor([{ section: "launchagents", subject: "com.jkrumm.argo", detail: "program missing: /x" }], output, () => "argo", "mini")
    expect(sig.repo).toBe("argo")
    expect(sig.title).toBe("Doctor: launchagents: com.jkrumm.argo")
    expect(sig.text).toContain("DOCTOR_SECTIONS=launchagents make")
    expect(sig.text).toContain("✗ com.jkrumm.argo")
    expect(sig.text).not.toContain("com.jkrumm.ok")
    expect(sig.brief).toBe("Check launchagents: com.jkrumm.argo fails (FAIL).")
  })
})
