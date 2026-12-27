import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { BUDGET, alwaysTotal, collectOwn, run } from "./context-load.ts"
import { scratchTmp } from "./lib/test-tmp.ts"

scratchTmp("context-load")

// This host's load record never decides a case.
const STATE = mkdtempSync(join(tmpdir(), "context-load-state-"))
process.env.AGENT_HISTORY_STATE_DIR = STATE

const SCRIPT = join(import.meta.dir, "context-load.ts")
const REAL_ROOT = join(import.meta.dir, "..")

function fixture(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), "context-load-"))
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(join(root, path, ".."), { recursive: true })
    writeFileSync(join(root, path), text)
  }
  return root
}

const skill = (description: string, body = "body\n") => `---\nname: s\ndescription: ${description}\n---\n${body}`
const BASE = {
  "config/global.CLAUDE.md": "# global\n",
  "rules/small.md": "# small\n",
  "skills/s/SKILL.md": skill("short"),
}
const AGENT = "---\nname: a\ndescription: does — things\n---\nbody\n"

describe("--check", () => {
  test("passes on a fixture within every budget", () => {
    const { code, err } = run(["--check", "--root", fixture(BASE)])
    expect(code).toBe(0)
    expect(err).toBe("")
  })

  test("an always-on rule of 2,001 bytes fails, 2,000 passes", () => {
    const at = run(["--check", "--root", fixture({ ...BASE, "rules/big.md": "x".repeat(BUDGET.alwaysRule) })])
    expect(at.code).toBe(0)
    const over = run(["--check", "--root", fixture({ ...BASE, "rules/big.md": "x".repeat(BUDGET.alwaysRule + 1) })])
    expect(over.code).toBe(1)
    expect(over.err).toContain("rules/big.md: 2001 bytes over 2000")
  })

  test("a global CLAUDE.md of 5,001 bytes fails, 5,000 passes", () => {
    const at = run(["--check", "--root", fixture({ ...BASE, "config/global.CLAUDE.md": "x".repeat(BUDGET.globalClaudeMd) })])
    expect(at.code).toBe(0)
    const over = run(["--check", "--root", fixture({ ...BASE, "config/global.CLAUDE.md": "x".repeat(BUDGET.globalClaudeMd + 1) })])
    expect(over.code).toBe(1)
    expect(over.err).toContain("config/global.CLAUDE.md: 5001 bytes over 5000")
  })

  test("a skill description of 601 characters fails, 600 passes", () => {
    const at = run(["--check", "--root", fixture({ ...BASE, "skills/s/SKILL.md": skill("d".repeat(BUDGET.skillDescription)) })])
    expect(at.code).toBe(0)
    const over = run(["--check", "--root", fixture({ ...BASE, "skills/s/SKILL.md": skill("d".repeat(BUDGET.skillDescription + 1)) })])
    expect(over.code).toBe(1)
    expect(over.err).toContain("skills/s/SKILL.md: 601 characters over 600")
  })

  test("description and when_to_use count together, in characters not bytes", () => {
    const wide = "—".repeat(300)
    const text = `---\nname: s\ndescription: ${wide}\nwhen_to_use: ${wide}\n---\nbody\n`
    const rows = collectOwn(fixture({ ...BASE, "skills/s/SKILL.md": text })).filter((r) => r.kind === "skill-description")
    expect(rows[0]?.bytes).toBe(601)
  })

  test("an unquoted colon in a description does not break the reader", () => {
    const text = "---\nname: s\ndescription: Find things: fast, and: more\n---\nbody\n"
    const rows = collectOwn(fixture({ ...BASE, "skills/s/SKILL.md": text })).filter((r) => r.kind === "skill-description")
    expect(rows[0]?.bytes).toBe("Find things: fast, and: more".length)
  })

  test("a rule with paths: is on-reach, over 8,000 only warns", () => {
    const rule = `---\npaths: ["**/*.ts"]\n---\n${"x".repeat(BUDGET.pathsRule)}`
    const { code, err } = run(["--check", "--root", fixture({ ...BASE, "rules/lazy.md": rule })])
    expect(code).toBe(0)
    expect(err).toContain("warning: rules/lazy.md")
  })

  test("an over-budget skill body and this repo's root AGENTS.md only warn", () => {
    const files = { ...BASE, "skills/s/SKILL.md": skill("short", "x".repeat(BUDGET.skillBody + 1)), "AGENTS.md": "x".repeat(BUDGET.agentsMdRoot + 1) }
    const { code, err } = run(["--check", "--root", fixture(files)])
    expect(code).toBe(0)
    expect(err).toContain("warning: skills/s/SKILL.md")
    expect(err).toContain("warning: AGENTS.md")
  })
})

describe("table", () => {
  test("rows are bytes<TAB>budget<TAB>kind<TAB>path, skills add their loads, and the total is the always-loaded sum", () => {
    const lines = run(["--root", fixture({ ...BASE, "agents/a.md": AGENT })]).out.trim().split("\n")
    for (const l of lines) expect(l.split("\t")).toHaveLength(l.includes("\tskill-description\t") ? 5 : 4)
    expect(lines.find((l) => l.includes("\tagent-description\t"))).toBe("13\t-\tagent-description\tagents/a.md")
    const expected = "# global\n".length + "# small\n".length + "short".length + "does — things".length
    expect(lines.find((l) => l.includes("always-loaded-total"))?.split("\t")[0]).toBe(String(expected))
  })

  test("the always-loaded total of this repo equals wc -c of its global file and always-on rules plus its description characters", () => {
    const rules = readdirSync(join(REAL_ROOT, "rules")).filter((f) => f.endsWith(".md"))
    const alwaysRules = rules.filter((f) => !/^---\n[\s\S]*?^paths:/m.test(readFileSync(join(REAL_ROOT, "rules", f), "utf8").split("\n---\n")[0]!))
    const wc = (p: string) => Number(Bun.spawnSync(["wc", "-c", join(REAL_ROOT, p)]).stdout.toString().trim().split(/\s+/)[0])
    const fileSum = wc("config/global.CLAUDE.md") + alwaysRules.reduce((sum, f) => sum + wc(`rules/${f}`), 0)
    const descriptions = collectOwn(REAL_ROOT).filter((r) => r.kind === "skill-description" || r.kind === "agent-description").reduce((sum, r) => sum + r.bytes, 0)
    expect(collectOwn(REAL_ROOT).filter((r) => r.kind === "agent-description")).toHaveLength(readdirSync(join(REAL_ROOT, "agents")).filter((f) => f.endsWith(".md")).length)
    expect(alwaysTotal(collectOwn(REAL_ROOT))).toBe(fileSum + descriptions)
  })

  test("--json carries the same rows", () => {
    const { out } = run(["--json", "--root", fixture(BASE)])
    const parsed = JSON.parse(out) as { own: { kind: string }[]; total: number }
    expect(parsed.own.map((r) => r.kind)).toEqual(["global-claude-md", "rule-always", "skill-description", "skill-body"])
    expect(parsed.total).toBe(9 + 8 + 5)
  })
})

describe("skill loads column", () => {
  const column = () => {
    const root = fixture({ ...BASE, "skills/unused/SKILL.md": skill("short") })
    const rows = run(["--root", root]).out.split("\n").map((l) => l.split("\t"))
    return rows.filter((c) => c[2] === "skill-description").map((c) => c[4])
  }

  test("a missing record shows -, a record its count and 0 for a skill with none", () => {
    expect(column()).toEqual(["-", "-"])
    const today = new Date().toLocaleDateString("sv")
    writeFileSync(join(STATE, "skill-loads.json"), JSON.stringify({ transcripts: { h: { day: today, counts: { s: 3 } } } }))
    expect(column()).toEqual(["3", "0"])
    rmSync(join(STATE, "skill-loads.json"))
  })
})

describe("--repos", () => {
  test("lists each repo's root and nested AGENTS.md, largest first", () => {
    const dir = mkdtempSync(join(tmpdir(), "context-load-repos-"))
    const git = (cwd: string, ...args: string[]) => Bun.spawnSync(["git", "-C", cwd, ...args])
    for (const [name, files] of Object.entries({ a: { "AGENTS.md": "x".repeat(10), "web/AGENTS.md": "y".repeat(30) }, b: { "AGENTS.md": "z".repeat(20) } })) {
      const repo = join(dir, name)
      mkdirSync(repo)
      git(repo, "init", "-q")
      for (const [path, text] of Object.entries(files)) {
        mkdirSync(join(repo, path, ".."), { recursive: true })
        writeFileSync(join(repo, path), text)
      }
      git(repo, "add", "-A")
    }
    mkdirSync(join(dir, "not-a-repo"))
    writeFileSync(join(dir, "not-a-repo/AGENTS.md"), "ignored")

    const { out } = run(["--root", fixture(BASE), "--repos", dir])
    const rows = out.trim().split("\n").map((l) => l.split("\t")).filter((c) => c[2]?.startsWith("agents-md"))
    expect(rows.map((c) => [c[0], c[2], c[3]])).toEqual([
      ["30", "agents-md-nested", "a/web/AGENTS.md"],
      ["20", "agents-md-root", "b/AGENTS.md"],
      ["10", "agents-md-root", "a/AGENTS.md"],
    ])
  })
})

describe("cli", () => {
  test("exits 1 and names the text when over budget; reads files only", () => {
    const root = fixture({ ...BASE, "rules/big.md": "x".repeat(2001) })
    const proc = Bun.spawnSync(["bun", SCRIPT, "--check", "--root", root])
    expect(proc.exitCode).toBe(1)
    expect(proc.stderr.toString()).toContain("over budget: rules/big.md")  })
})
