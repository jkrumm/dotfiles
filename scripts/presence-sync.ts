#!/usr/bin/env bun
// presence-sync: the daily job that carries `factory about list` to every surface that repeats it (plan row presence-job).
//
//   presence-sync            write the list and its schema into jkrumm.com's src/data/registry/ (commit and push only on a
//                            change), refresh the home page's numbers (`bun run figures` and `activity` there, one commit of
//                            their own, same push), then set each shown repo's GitHub description, homepage and topics where
//                            they differ
//
// A changed list or schema is first tried against the site's own registry test, on a clone of what would be pushed. A
// refusal pushes nothing to jkrumm.com and files one signal for it (the title is stable, so a repeat joins its Issue).
//   presence-sync --verify   write nothing; one "<surface> <id>: ok|differs: <what>" line per surface and project,
//                            exit 1 on a difference. Surfaces: GitHub About, jkrumm.com/projects.json, the profile
//                            README, npm's latest description. Also "figures: <age in hours>", a difference past 48.
//
// An empty list writes and sets nothing. jkrumm.com deploys on push, so the run refuses a checkout that is off master, has
// one of the four files it writes modified, or holds someone else's unpushed commit when there is something to push. A
// failing script leaves its file as it was, lets the rest run and fails the job at the end.
//
// Environment (tests): PRESENCE_SYNC_SITE_DIR (default ~/SourceRoot/jkrumm.com), PRESENCE_SYNC_FACTORY, PRESENCE_SYNC_GH,
// PRESENCE_SYNC_SITE_URL, PRESENCE_SYNC_PROFILE_REPO, PRESENCE_SYNC_NPM_URL.
import { spawnSync } from "node:child_process"
import { existsSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const REGISTRY_DIR = "src/data/registry"
const LIST_FILE = `${REGISTRY_DIR}/projects.json`
const SCHEMA_FILE = `${REGISTRY_DIR}/projects.schema.json`
const SUBJECT = "chore(registry): refresh projects.json"
const REGISTRY_TEST = "scripts/registry.test.ts"
const FIGURES = [
  { script: "figures", file: "src/data/figures.json" },
  { script: "activity", file: "src/data/token-activity.json" },
]
const FIGURE_FILES = FIGURES.map((f) => f.file)
const FIGURES_SUBJECT = "chore(figures): refresh the home page's numbers"
const FIGURES_MAX_AGE_H = 48

export interface Figure {
  label: string
  url: string
  path: string
  floor: number
  value: number | null
  text: string | null
}
export interface Project {
  id: string
  title: string
  line: string
  site: string | null
  packages: { registry: string; name: string }[]
  topics: string[]
  figures: Figure[]
  repo: string | null
  release: string | null
}
export interface Config {
  siteDir: string
  factory: string
  gh: string
  siteUrl: string
  profileRepo: string
  npmUrl: string
}
export type FetchText = (url: string) => Promise<string>

function run(cmd: string, args: string[], cwd?: string, timeout = 120_000): string {
  const r = spawnSync(cmd, args, { cwd, encoding: "utf8", timeout, maxBuffer: 16 * 1024 * 1024 })
  if (r.status !== 0) {
    const why = (r.stderr || r.stdout || r.error?.message || `exit ${r.status}`).trim().slice(-300)
    throw new Error(`${[cmd.split("/").pop(), ...args.slice(0, 3)].join(" ")}: ${why}`)
  }
  if (r.stderr) process.stderr.write(r.stderr)
  return r.stdout
}

// GitHub's API sometimes drops a connection for a moment. A dropped connection is retried twice before it counts as a
// failed repo; a refusal such as a 404 is not retried.
const DROPPED = /dial tcp|timed out|connection reset|EOF|HTTP 5\d\d/
function gh(cfg: Config, args: string[]): string {
  for (let attempt = 1; ; attempt++) {
    try {
      return run(cfg.gh, args)
    } catch (error) {
      if (attempt === 3 || !DROPPED.test((error as Error).message)) throw error
      Bun.sleepSync(3_000 * attempt)
    }
  }
}

function readList(cfg: Config): Project[] {
  const list = JSON.parse(run(cfg.factory, ["about", "list", "--format", "json", "--figures"]))
  if (!Array.isArray(list)) throw new Error("factory about list did not answer a JSON array")
  return list
}

// A figure that could not be read, and a release npm did not answer, keep what the published list last held.
export function keepKnown(list: Project[], published: Project[]): Project[] {
  const before = new Map(published.map((p) => [p.id, p]))
  return list.map((project) => {
    const old = before.get(project.id)
    if (!old) return project
    const figures = project.figures.map((figure) => {
      if (figure.value !== null) return figure
      const last = old.figures.find((f) => f.label === figure.label && f.url === figure.url && f.path === figure.path)
      return last ? { ...figure, value: last.value, text: last.text } : figure
    })
    const keepRelease = project.release === null && project.packages.some((p) => p.registry === "npm")
    return { ...project, figures, release: keepRelease ? old.release : project.release }
  })
}

// Runs the site's two refresh scripts and returns why each failed one did. A failed script's file is put back.
function refreshFigures(cfg: Config): string[] {
  const failures: string[] = []
  for (const { script, file } of FIGURES) {
    try {
      process.stdout.write(run(process.execPath, ["run", script], cfg.siteDir, 240_000))
    } catch (error) {
      run("git", ["-C", cfg.siteDir, "restore", "--", file])
      failures.push((error as Error).message.replace(/\s*\n\s*/g, " | "))
    }
  }
  return failures
}

// The key paths a JSON Schema names, as `figures[].why`.
function schemaKeys(node: any, at = ""): string[] {
  const own = Object.entries(node?.properties ?? {}).flatMap(([key, child]) => [at + key, ...schemaKeys(child, `${at}${key}.`)])
  return node?.items ? [...own, ...schemaKeys(node.items, at && `${at.slice(0, -1)}[].`)] : own
}

// The end of the site's registry test output when it refuses the two files, else null. It runs on a clone of HEAD, so
// uncommitted work in the checkout (a zod that already knows a new key) cannot let through what CI would refuse. A test
// that also fails on the clone without the files says nothing about them (a missing package, a red master): that throws.
function siteRefusal(cfg: Config, files: (readonly [string, string])[]): string | null {
  const clone = mkdtempSync(join(tmpdir(), "presence-sync-site-"))
  try {
    run("git", ["clone", "--quiet", "--shared", cfg.siteDir, clone])
    const modules = join(cfg.siteDir, "node_modules")
    if (existsSync(modules)) symlinkSync(modules, join(clone, "node_modules"))
    const test = () => {
      const r = spawnSync(process.execPath, ["test", `./${REGISTRY_TEST}`], { cwd: clone, encoding: "utf8", timeout: 120_000 })
      if (r.status === null) throw new Error(`bun test ${REGISTRY_TEST}: ${r.error?.message ?? r.signal}`)
      return { passed: r.status === 0, output: `${r.stdout}${r.stderr}`.trim().slice(-2000) }
    }
    for (const [file, text] of files) writeFileSync(join(clone, file), text)
    const tried = test()
    if (tried.passed) return null
    run("git", ["-C", clone, "reset", "--quiet", "--hard"])
    run("git", ["-C", clone, "clean", "--quiet", "--force", "--", ...files.map(([file]) => file)])
    const control = test()
    if (!control.passed) throw new Error(`bun test ${REGISTRY_TEST} fails without the new files too: ${control.output.slice(-300)}`)
    return tried.output
  } finally {
    rmSync(clone, { recursive: true, force: true })
  }
}

// One signal for jkrumm.com. The factory knows a repeat by repo and title, so the title names the difference only.
function fileRefusal(cfg: Config, oldSchema: string, newSchema: string, output: string): string {
  const [before, after] = [oldSchema, newSchema].map((text) => schemaKeys(JSON.parse(text || "{}")))
  const added = after!.filter((key) => !before!.includes(key))
  const removed = before!.filter((key) => !after!.includes(key))
  const difference =
    [added.length ? `new keys ${added.join(", ")}` : "", removed.length ? `removed keys ${removed.join(", ")}` : ""]
      .filter(Boolean)
      .join("; ") || "no key added or removed"
  const title = `The site refuses the generated registry: ${difference}`.slice(0, 512)
  const text = [
    `why: The presence job (dotfiles scripts/presence-sync) pushed nothing: ${REGISTRY_TEST} fails on the registry it generated, so the site's figures and project list stay as they are until this is fixed.`,
    `what: ${SCHEMA_FILE} and ${LIST_FILE} as \`factory about schema\` and \`factory about list --figures\` print them now; difference: ${difference}.`,
    "change: Make src/data/registry/schema.ts follow the new schema key by key, and scripts/fixtures/registry.json with it.",
    `acceptance: bun test ${REGISTRY_TEST} passes with the two generated files, and the next presence-sync run pushes them.`,
    "decided: The site keeps its strict zod that follows the schema (AGENTS.md, Generated registry).",
    "not: Loosening the zod or hand-editing the generated files.",
    "",
    "test output:",
    output,
  ].join("\n")
  run(cfg.factory, ["signal", "file", "--from", "agent:dotfiles", "--repo", "jkrumm.com", "--title", title, "--text", text])
  return difference
}

// Writes and commits the two registry files and the two figures files, then pushes both commits at once.
export function publish(cfg: Config, list: Project[]): string[] {
  const git = (...args: string[]) => run("git", ["-C", cfg.siteDir, ...args])
  const branch = git("rev-parse", "--abbrev-ref", "HEAD").trim()
  if (branch !== "master") throw new Error(`${cfg.siteDir} is on ${branch}, not master`)
  const dirty = git("status", "--porcelain", "--", LIST_FILE, SCHEMA_FILE, ...FIGURE_FILES).trim()
  if (dirty) throw new Error(`${cfg.siteDir} has modified registry or figures files: ${dirty.replace(/\n/g, ", ")}`)
  try {
    // Someone's uncommitted work elsewhere in the checkout is set aside and put back, not a reason to stop.
    git("pull", "--rebase", "--autostash", "--quiet")
  } catch (error) {
    spawnSync("git", ["-C", cfg.siteDir, "rebase", "--abort"])
    throw error
  }
  // A conflict while putting it back exits 0.
  if (git("ls-files", "--unmerged").trim()) throw new Error(`${cfg.siteDir}: uncommitted work conflicts with the pull; it is in git stash`)

  const listPath = join(cfg.siteDir, LIST_FILE)
  const schemaPath = join(cfg.siteDir, SCHEMA_FILE)
  const read = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "")
  const published: Project[] = JSON.parse(read(listPath) || "[]")
  const schema = run(cfg.factory, ["about", "schema"]).trimEnd() + "\n"
  JSON.parse(schema)
  const next = JSON.stringify(keepKnown(list, published), null, 2) + "\n"
  const changed = next !== read(listPath) || schema !== read(schemaPath)

  const ahead = git("log", "--format=%s", "@{upstream}..HEAD").split("\n").filter(Boolean)
  const foreign = ahead.some((subject) => subject !== SUBJECT && subject !== FIGURES_SUBJECT)
  const refuseForeign = () => {
    if (foreign) throw new Error(`${cfg.siteDir} holds unpushed commits that are not this job's; a push would deploy them`)
  }
  if (changed) {
    refuseForeign()
    const output = siteRefusal(cfg, [[LIST_FILE, next], [SCHEMA_FILE, schema]])
    if (output !== null) {
      const difference = fileRefusal(cfg, read(schemaPath), schema, output)
      console.error(`presence-sync: jkrumm.com refuses the registry (${difference}); nothing pushed, signal filed`)
      return []
    }
    const previous = [listPath, schemaPath].map((path) => [path, existsSync(path) ? read(path) : null] as const)
    try {
      writeFileSync(listPath, next)
      writeFileSync(schemaPath, schema)
      git("add", "--", LIST_FILE, SCHEMA_FILE)
      git("commit", "--quiet", "-m", SUBJECT, "--", LIST_FILE, SCHEMA_FILE)
    } catch (error) {
      // Left modified, the two files would make every later run refuse the checkout.
      git("reset", "--quiet", "--", LIST_FILE, SCHEMA_FILE)
      for (const [path, before] of previous) {
        if (before === null) rmSync(path, { force: true })
        else writeFileSync(path, before)
      }
      throw error
    }
  }
  const failures = refreshFigures(cfg)
  const refreshed = git("status", "--porcelain", "--", ...FIGURE_FILES).trim() !== ""
  if (refreshed) {
    try {
      refuseForeign()
      git("commit", "--quiet", "-m", FIGURES_SUBJECT, "--", ...FIGURE_FILES)
    } catch (error) {
      git("restore", "--staged", "--worktree", "--", ...FIGURE_FILES)
      throw error
    }
  }
  // Also the commits of an earlier run whose push failed.
  if (!foreign && (changed || refreshed || ahead.length > 0)) {
    git("push", "--quiet")
    console.log("presence-sync: pushed to jkrumm.com")
  }
  return failures
}

interface About {
  slug: string
  description: string
  homepage: string
  topics: string[]
}

function readAbout(cfg: Config, repo: string, call: (args: string[]) => string = (args) => run(cfg.gh, args)): About {
  const slug = new URL(repo).pathname.replace(/^\/|\.git$|\/$/g, "")
  const view = JSON.parse(call(["repo", "view", slug, "--json", "description,homepageUrl,repositoryTopics"]))
  const topics: { name: string }[] = view.repositoryTopics ?? []
  return { slug, description: view.description ?? "", homepage: view.homepageUrl ?? "", topics: topics.map((t) => t.name) }
}

// What the repo's About holds apart from the record, as `gh repo edit` flags. A project without a site keeps its homepage.
function aboutDiff(project: Project, about: About): { what: string[]; flags: string[] } {
  const what: string[] = []
  const flags: string[] = []
  if (about.description !== project.line) {
    what.push("description")
    flags.push("--description", project.line)
  }
  if (project.site && about.homepage !== project.site) {
    what.push("homepage")
    flags.push("--homepage", project.site)
  }
  const add = project.topics.filter((t) => !about.topics.includes(t))
  const remove = about.topics.filter((t) => !project.topics.includes(t))
  if (add.length || remove.length) {
    what.push("topics")
    if (add.length) flags.push("--add-topic", add.join(","))
    if (remove.length) flags.push("--remove-topic", remove.join(","))
  }
  return { what, flags }
}

export function sync(cfg: Config): number {
  const list = readList(cfg)
  if (list.length === 0) {
    console.log("presence-sync: nothing shown yet")
    return 0
  }
  const figureFailures = publish(cfg, list)
  let edited = 0
  let failed = 0
  for (const project of list) {
    if (!project.repo) continue
    try {
      const about = readAbout(cfg, project.repo, (args) => gh(cfg, args))
      const { what, flags } = aboutDiff(project, about)
      if (!flags.length) continue
      gh(cfg, ["repo", "edit", about.slug, ...flags])
      edited++
      console.log(`presence-sync: ${project.id}: set ${what.join(", ")}`)
    } catch (error) {
      failed++
      console.error(`presence-sync: ${project.id}: ${(error as Error).message}`)
    }
  }
  console.log(`presence-sync: ${list.length} projects, ${edited} repos edited`)
  for (const reason of figureFailures) console.error(`presence-sync: figures: ${reason}`)
  return failed || figureFailures.length ? 1 : 0
}

// The site serves the list as committed, so only the numbers that move between two runs may differ.
function comparable(project: Project) {
  const { release: _, figures, ...rest } = project
  return { ...rest, figures: figures.map(({ value: _v, text: _t, ...figure }) => figure) }
}

export async function verify(cfg: Config, fetchText: FetchText): Promise<number> {
  const list = readList(cfg)
  if (list.length === 0) {
    console.log("presence-sync: nothing shown yet")
    return 0
  }
  let differs = 0
  const report = (surface: string, id: string, what: string) => {
    if (what) differs++
    console.log(`${surface} ${id}: ${what ? `differs: ${what}` : "ok"}`)
  }
  // A surface that cannot be read is a difference, not the end of the run.
  const attempt = async (surface: string, id: string, check: () => Promise<string> | string) => {
    try {
      report(surface, id, await check())
    } catch (error) {
      report(surface, id, (error as Error).message)
    }
  }
  const once = <T>(load: () => Promise<T>) => {
    let value: Promise<T> | undefined
    return () => (value ??= load())
  }
  const site = once(async () => new Map((JSON.parse(await fetchText(cfg.siteUrl)) as Project[]).map((p) => [p.id, p])))
  const readme = once(async () => run(cfg.gh, ["api", `repos/${cfg.profileRepo}/readme`, "-H", "Accept: application/vnd.github.raw"]))

  for (const project of list) {
    const { id, repo } = project
    if (repo) await attempt("github", id, () => aboutDiff(project, readAbout(cfg, repo)).what.join(", "))
    await attempt("site", id, async () => {
      const served = (await site()).get(id)
      if (!served) return "not served"
      const want: Record<string, unknown> = comparable(project)
      const got: Record<string, unknown> = comparable(served)
      const keys = [...new Set([...Object.keys(want), ...Object.keys(got)])]
      return keys.filter((key) => !Bun.deepEquals(want[key], got[key])).join(", ")
    })
    await attempt("profile", id, async () => {
      const text = await readme()
      return (["title", "line"] as const).filter((key) => !text.includes(project[key])).map((key) => `${key} missing`).join(", ")
    })
    const npm = project.packages.find((p) => p.registry === "npm")
    if (npm)
      await attempt("npm", id, async () => {
        const doc = JSON.parse(await fetchText(`${cfg.npmUrl}/${npm.name}`))
        return doc.versions?.[doc["dist-tags"]?.latest]?.description === project.line ? "" : "description"
      })
  }
  try {
    for (const id of (await site()).keys()) if (!list.some((p) => p.id === id)) report("site", id, "served but not in the list")
  } catch {
    // Already reported per project.
  }
  try {
    const { generatedAt } = JSON.parse(readFileSync(join(cfg.siteDir, FIGURE_FILES[0]!), "utf8"))
    const hours = Math.floor((Date.now() - Date.parse(generatedAt)) / 3_600_000)
    if (Number.isNaN(hours)) throw new Error("figures.json has no generatedAt")
    const stale = hours >= FIGURES_MAX_AGE_H
    if (stale) differs++
    console.log(`figures: ${hours}${stale ? ` differs: older than ${FIGURES_MAX_AGE_H} hours` : ""}`)
  } catch (error) {
    differs++
    console.log(`figures: differs: ${(error as Error).message}`)
  }
  return differs ? 1 : 0
}

if (import.meta.main) {
  const env = process.env
  const cfg: Config = {
    siteDir: env.PRESENCE_SYNC_SITE_DIR ?? join(env.HOME ?? "", "SourceRoot", "jkrumm.com"),
    factory: env.PRESENCE_SYNC_FACTORY ?? "factory",
    gh: env.PRESENCE_SYNC_GH ?? "gh",
    siteUrl: env.PRESENCE_SYNC_SITE_URL ?? "https://jkrumm.com/projects.json",
    profileRepo: env.PRESENCE_SYNC_PROFILE_REPO ?? "jkrumm/jkrumm",
    npmUrl: env.PRESENCE_SYNC_NPM_URL ?? "https://registry.npmjs.org",
  }
  const fetchText: FetchText = async (url) => {
    const response = await fetch(url, { signal: AbortSignal.timeout(30_000), headers: { "User-Agent": "presence-sync" } })
    if (!response.ok) throw new Error(`${url} answered ${response.status}`)
    return response.text()
  }
  const args = process.argv.slice(2)
  if (args.length > 1 || (args[0] !== undefined && args[0] !== "--verify")) {
    console.error("usage: presence-sync [--verify]")
    process.exit(2)
  }
  try {
    process.exit(args[0] ? await verify(cfg, fetchText) : sync(cfg))
  } catch (error) {
    console.error(`presence-sync: ${(error as Error).message}`)
    process.exit(1)
  }
}
