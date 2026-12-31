import { afterEach, beforeEach, describe, expect, setDefaultTimeout, spyOn, test } from "bun:test"
import { spawnSync } from "node:child_process"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { sync, verify, type Config } from "./presence-sync.ts"


// Every sync spawns git and two bun scripts; niced beside the rest of `make check` that passes bun's 5 s.
setDefaultTimeout(60_000)

let dir: string
let cfg: Config
let lines: string[]
let log: ReturnType<typeof spyOn>
let err: ReturnType<typeof spyOn>

const project = (id: string, extra: Record<string, unknown> = {}) => ({
  id,
  title: `Title ${id}`,
  line: `Line of ${id}.`,
  site: `https://${id}.test`,
  packages: [] as { registry: string; name: string }[],
  topics: ["bun"],
  figures: [{ label: "users", url: "https://x.test/s", path: "a", floor: 1, value: 10 as number | null, text: "10" as string | null }],
  repo: `https://github.com/o/${id}`,
  release: null as string | null,
  ...extra,
})

const SUBJECT = "chore(registry): refresh projects.json"
const git = (cwd: string, ...args: string[]) => {
  const r = spawnSync("git", ["-C", cwd, ...args], { encoding: "utf8" })
  if (r.status !== 0) throw new Error(r.stderr)
  return r.stdout.trim()
}
const file = (name: string, text: string) => writeFileSync(join(dir, name), text)
const answer = (list: unknown[]) => file("list.json", JSON.stringify(list))
const siteList = () => JSON.parse(readFileSync(join(cfg.siteDir, "src/data/registry/projects.json"), "utf8"))
const figuresAt = (hoursAgo: number) => JSON.stringify({ generatedAt: new Date(Date.now() - hoursAgo * 3_600_000).toISOString() }) + "\n"
const subjects = () => git(join(dir, "origin.git"), "log", "--format=%s", "master").split("\n")
const commits = () => Number(git(join(dir, "origin.git"), "rev-list", "--count", "master"))
const edits = () => (existsSync(join(dir, "edits.log")) ? readFileSync(join(dir, "edits.log"), "utf8").trim().split("\n") : [])
function script(name: string, body: string): string {
  const path = join(dir, name)
  writeFileSync(path, `#!/bin/bash\n${body}\n`)
  chmodSync(path, 0o755)
  return path
}

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "presence-sync-"))
  const factory = script(
    "factory",
    [
      `if [ "$1" = signal ]; then [ ! -e "${dir}/signal-down" ] || exit 1; printf '%s\\0' "$@" >> "${dir}/signals.log"; exit; fi`,
      `if [ "$2" = schema ]; then cat "${dir}/schema.json" 2>/dev/null || echo '{"type":"array"}'; else cat "${dir}/list.json"; fi`,
    ].join("\n"),
  )
  // view answers view-<repo>.json (an empty About without one) and fails for the repo named in the file "broken".
  const gh = script(
    "gh",
    [
      `if [ "$1" = api ]; then cat "${dir}/readme.md"; exit; fi`,
      `name=\${3#o/}`,
      `[ -e "${dir}/broken" ] && [ "$name" = "$(cat "${dir}/broken")" ] && { echo "HTTP 404" >&2; exit 1; }`,
      `[ -e "${dir}/flaky" ] && [ ! -e "${dir}/flaky.seen" ] && [ "$name" = "$(cat "${dir}/flaky")" ] && { touch "${dir}/flaky.seen"; echo "dial tcp 140.82.121.6:443: i/o timeout" >&2; exit 1; }`,
      `if [ "$2" = view ]; then cat "${dir}/view-$name.json" 2>/dev/null || echo '{"description":"","homepageUrl":"","repositoryTopics":null}'; exit; fi`,
      `echo "$*" >> "${dir}/edits.log"`,
    ].join("\n"),
  )
  const origin = join(dir, "origin.git")
  const site = join(dir, "site")
  spawnSync("git", ["init", "--quiet", "--bare", "-b", "master", origin])
  spawnSync("git", ["clone", "--quiet", origin, site])
  for (const [key, value] of [["user.name", "t"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]]) git(site, "config", key!, value!)
  mkdirSync(join(site, "src/data/registry"), { recursive: true })
  writeFileSync(join(site, "src/data/registry/projects.json"), "[]\n")
  // The site's registry test: it accepts a schema that names no key "why".
  mkdirSync(join(site, "scripts"))
  writeFileSync(
    join(site, "scripts/registry.test.ts"),
    [
      'import { expect, test } from "bun:test"',
      'import { existsSync, readFileSync } from "node:fs"',
      'const path = "src/data/registry/projects.schema.json"',
      'const schema = existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {}',
      'test("strict", () => expect(Object.keys(schema.items?.properties ?? {})).not.toContain("why"))',
    ].join("\n"),
  )
  git(site, "add", "-A")
  git(site, "commit", "--quiet", "-m", "init")
  git(site, "push", "--quiet", "-u", "origin", "master")
  // The site's two refresh scripts run <name>.sh from the test dir; without one they change nothing.
  const refresh = (name: string) => `[ ! -e '${dir}/${name}.sh' ] || . '${dir}/${name}.sh'`
  writeFileSync(join(site, "package.json"), JSON.stringify({ scripts: { figures: refresh("figures"), activity: refresh("activity") } }))
  writeFileSync(join(site, "src/data/figures.json"), figuresAt(0))
  writeFileSync(join(site, "src/data/token-activity.json"), "{}\n")
  git(site, "add", "-A")
  git(site, "commit", "--quiet", "-m", "figures")
  git(site, "push", "--quiet")
  cfg = { siteDir: site, factory, gh, siteUrl: "site", profileRepo: "o/o", npmUrl: "npm" }
  lines = []
  log = spyOn(console, "log").mockImplementation((line: string) => void lines.push(line))
  err = spyOn(console, "error").mockImplementation((line: string) => void lines.push(line))
})

afterEach(() => {
  log.mockRestore()
  err.mockRestore()
  rmSync(dir, { recursive: true, force: true })
})

describe("sync", () => {
  test("an empty list writes and sets nothing", () => {
    answer([])
    expect(sync(cfg)).toBe(0)
    expect(lines).toEqual(["presence-sync: nothing shown yet"])
    expect([commits(), edits()]).toEqual([2, []])
  })

  test("writes, pushes and edits, then commits nothing when unchanged", () => {
    answer([project("a")])
    expect(sync(cfg)).toBe(0)
    expect(commits()).toBe(3)
    expect(edits()).toEqual(["repo edit o/a --description Line of a. --homepage https://a.test --add-topic bun"])
    file("view-a.json", JSON.stringify({ description: "Line of a.", homepageUrl: "https://a.test", repositoryTopics: [{ name: "bun" }] }))
    expect(sync(cfg)).toBe(0)
    expect([commits(), edits().length]).toEqual([3, 1])
    expect(lines.at(-1)).toBe("presence-sync: 1 projects, 0 repos edited")
  })

  test("removes a topic the record lacks and keeps the homepage of a project without a site", () => {
    answer([project("a", { site: null })])
    file("view-a.json", JSON.stringify({ description: "Line of a.", homepageUrl: "https://kept.test", repositoryTopics: [{ name: "bun" }, { name: "old" }] }))
    sync(cfg)
    expect(edits()).toEqual(["repo edit o/a --remove-topic old"])
  })

  test("keeps the last known figure and npm release", () => {
    const npm = [{ registry: "npm", name: "a" }]
    answer([project("a", { packages: npm, release: "1.0.0" })])
    sync(cfg)
    answer([project("a", { packages: npm, figures: [{ ...project("a").figures[0], value: null, text: null }] })])
    sync(cfg)
    expect(siteList()[0].figures[0]).toMatchObject({ value: 10, text: "10" })
    expect(siteList()[0].release).toBe("1.0.0")
    expect(commits()).toBe(3)
  })

  test("a schema the site's test refuses pushes nothing and files one signal naming the new keys", () => {
    answer([project("a")])
    file("schema.json", JSON.stringify({ type: "array", items: { properties: { why: {}, figures: { items: { properties: { floor: {} } } } } } }))
    file("figures.sh", "echo '{}' > src/data/figures.json")
    // Uncommitted work that would pass the test is not what CI sees.
    writeFileSync(join(cfg.siteDir, "scripts/registry.test.ts"), 'import { test } from "bun:test"\ntest("lax", () => {})\n')
    expect(sync(cfg)).toBe(0)
    expect(commits()).toBe(2)
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("M scripts/registry.test.ts")
    const sent = readFileSync(join(dir, "signals.log"), "utf8").split("\0")
    expect(sent.filter((word) => word === "signal")).toHaveLength(1)
    expect(sent[sent.indexOf("--repo") + 1]).toBe("jkrumm.com")
    expect(sent[sent.indexOf("--title") + 1]).toBe("The site refuses the generated registry: new keys why, figures, figures[].floor")
    // The About of the repos is no push to the site.
    expect(edits()).toHaveLength(1)
  })

  test("a refusal that cannot be filed fails the run and pushes nothing", () => {
    answer([project("a")])
    file("schema.json", JSON.stringify({ type: "array", items: { properties: { why: {} } } }))
    file("signal-down", "")
    expect(() => sync(cfg)).toThrow("signal file")
    expect(commits()).toBe(2)
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("")
  })

  test("a registry test that fails without the new files too files nothing and fails the run", () => {
    answer([project("a")])
    writeFileSync(join(cfg.siteDir, "scripts/registry.test.ts"), 'import "a-package-that-is-not-installed"\n')
    git(cfg.siteDir, "commit", "--quiet", "-am", "broken test")
    git(cfg.siteDir, "push", "--quiet")
    expect(() => sync(cfg)).toThrow("without the new files too")
    expect(commits()).toBe(3)
    expect(existsSync(join(dir, "signals.log"))).toBe(false)
  })

  test("refuses off master, on modified files and over someone else's unpushed commit", () => {
    answer([project("a")])
    git(cfg.siteDir, "checkout", "--quiet", "-b", "other")
    expect(() => sync(cfg)).toThrow("not master")
    git(cfg.siteDir, "checkout", "--quiet", "master")
    writeFileSync(join(cfg.siteDir, "src/data/registry/projects.json"), "[ ]\n")
    expect(() => sync(cfg)).toThrow("modified registry or figures files")
    git(cfg.siteDir, "checkout", "--quiet", "--", ".")
    git(cfg.siteDir, "commit", "--quiet", "--allow-empty", "-m", "wip")
    expect(() => sync(cfg)).toThrow("not this job's")
    expect([commits(), edits()]).toEqual([2, []])
  })

  test("leaves unrelated uncommitted work in place, and restores the files when the commit fails", () => {
    answer([project("a")])
    writeFileSync(join(cfg.siteDir, "page.txt"), "v1\n")
    git(cfg.siteDir, "add", "page.txt")
    git(cfg.siteDir, "commit", "--quiet", "-m", SUBJECT)
    writeFileSync(join(cfg.siteDir, "page.txt"), "wip\n")
    expect(sync(cfg)).toBe(0)
    expect(readFileSync(join(cfg.siteDir, "page.txt"), "utf8")).toBe("wip\n")
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("M page.txt")

    answer([project("a", { line: "new" })])
    writeFileSync(join(cfg.siteDir, ".git/hooks/pre-commit"), "#!/bin/sh\nexit 1\n")
    chmodSync(join(cfg.siteDir, ".git/hooks/pre-commit"), 0o755)
    expect(() => sync(cfg)).toThrow("git")
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("M page.txt")
  })

  test("a failed first commit leaves no new file behind", () => {
    answer([project("a")])
    writeFileSync(join(cfg.siteDir, ".git/hooks/pre-commit"), "#!/bin/sh\nexit 1\n")
    chmodSync(join(cfg.siteDir, ".git/hooks/pre-commit"), 0o755)
    expect(() => sync(cfg)).toThrow("git")
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("")
  })

  test("commits a refreshed figures file apart from the registry, in one push", () => {
    answer([project("a")])
    file("figures.sh", "echo '{\"n\":1}' > src/data/figures.json")
    expect(sync(cfg)).toBe(0)
    expect(subjects().slice(0, 2)).toEqual(["chore(figures): refresh the home page's numbers", SUBJECT])
    expect(git(cfg.siteDir, "show", "--name-only", "--format=", "HEAD")).toBe("src/data/figures.json")
    expect(commits()).toBe(4)
    expect(sync(cfg)).toBe(0)
    expect(commits()).toBe(4)
  })

  test("a failing figures script keeps its file and the other commits, and fails the run", () => {
    answer([project("a")])
    file("figures.sh", "echo broken > src/data/figures.json; echo 'no gh' >&2; exit 3")
    file("activity.sh", "echo '{\"n\":1}' > src/data/token-activity.json")
    const before = readFileSync(join(cfg.siteDir, "src/data/figures.json"), "utf8")
    expect(sync(cfg)).toBe(1)
    expect(readFileSync(join(cfg.siteDir, "src/data/figures.json"), "utf8")).toBe(before)
    expect(subjects().slice(0, 2)).toEqual(["chore(figures): refresh the home page's numbers", SUBJECT])
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("")
    expect(edits()).toHaveLength(1)
    expect(lines.at(-1)).toStartWith("presence-sync: figures: ")
    expect(lines.at(-1)).toContain("no gh")
  })

  test("refreshed figures are not pushed over someone else's commit", () => {
    answer([project("a")])
    sync(cfg)
    git(cfg.siteDir, "commit", "--quiet", "--allow-empty", "-m", "wip")
    file("figures.sh", "echo '{\"n\":1}' > src/data/figures.json")
    expect(() => sync(cfg)).toThrow("not this job's")
    expect(git(cfg.siteDir, "status", "--porcelain")).toBe("")
  })

  test("one failing repo does not stop the rest and fails the run", () => {
    answer([project("a"), project("b")])
    file("broken", "a")
    expect(sync(cfg)).toBe(1)
    expect(edits()).toEqual([expect.stringContaining("repo edit o/b")])
    expect(lines.at(-1)).toBe("presence-sync: 2 projects, 1 repos edited")
  })

  test("a GitHub connection that drops once is retried, and the repo still gets its About", () => {
    answer([project("a")])
    file("flaky", "a")
    expect(sync(cfg)).toBe(0)
    expect(existsSync(join(dir, "flaky.seen"))).toBe(true)
    expect(edits()).toEqual(["repo edit o/a --description Line of a. --homepage https://a.test --add-topic bun"])
  })
})

describe("verify", () => {
  const entry = project("a", { packages: [{ registry: "npm", name: "a" }] })
  const served = (value: unknown) => async (url: string) =>
    url === "site" ? JSON.stringify(value) : JSON.stringify({ "dist-tags": { latest: "1" }, versions: { "1": { description: entry.line } } })

  beforeEach(() => {
    answer([entry])
    file("view-a.json", JSON.stringify({ description: entry.line, homepageUrl: entry.site, repositoryTopics: [{ name: "bun" }] }))
    file("readme.md", `| ${entry.title} | ${entry.line} |`)
  })

  test("every surface ok, whatever the numbers and the release say", async () => {
    const moved = { ...entry, release: "9", figures: [{ ...entry.figures[0], value: 99, text: "99" }] }
    expect(await verify(cfg, served([moved]))).toBe(0)
    expect(lines).toEqual(["github a: ok", "site a: ok", "profile a: ok", "npm a: ok", "figures: 0"])
    expect([commits(), edits()]).toEqual([2, []])
  })

  test("figures older than 48 hours differ", async () => {
    writeFileSync(join(cfg.siteDir, "src/data/figures.json"), figuresAt(50))
    expect(await verify(cfg, served([entry]))).toBe(1)
    expect(lines.at(-1)).toBe("figures: 50 differs: older than 48 hours")
  })

  test("names each difference", async () => {
    file("readme.md", "nothing")
    file("view-a.json", JSON.stringify({ description: "old", homepageUrl: entry.site, repositoryTopics: [] }))
    expect(await verify(cfg, served([{ ...entry, line: "old" }, project("gone")]))).toBe(1)
    expect(lines).toEqual([
      "github a: differs: description, topics",
      "site a: differs: line",
      "profile a: differs: title missing, line missing",
      "npm a: ok",
      "site gone: differs: served but not in the list",
      "figures: 0",
    ])
  })
})
