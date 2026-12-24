import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { existsSync, readdirSync, readFileSync } from "node:fs"
import { join } from "node:path"

const SKILLS = join(import.meta.dir, "..", "skills")
const skillDirs = readdirSync(SKILLS).filter((d) => existsSync(join(SKILLS, d, "SKILL.md")))

describe("skills/*/SKILL.md frontmatter is strict YAML", () => {
  test("the test sees every skill", () => {
    expect(skillDirs.length).toBeGreaterThan(20)
  })

  test.each(skillDirs)("%s", (dir) => {
    const text = readFileSync(join(SKILLS, dir, "SKILL.md"), "utf8")
    const m = text.match(/^---\n([\s\S]*?)\n---/)
    expect(m).not.toBeNull()
    const fm = Bun.YAML.parse(m![1]) as Record<string, unknown>
    expect(fm.name).toBe(dir)
    expect(typeof fm.description).toBe("string")
  })
})
