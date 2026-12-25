#!/usr/bin/env bun
// doctor-signals.ts — the daily run of `make doctor` on the mini: one factory signal per FAIL (com.jkrumm.doctor under jobrun,
// docs/ops-signals.md). The doctor stays read-only; this wraps it. Files, never pages; warnings and info lines file nothing.
//
// The title `Doctor: <section>: <subject>` is stable per check (<section> is the DOCTOR_SECTIONS key), so a FAIL that stands
// joins its open Issue. The owner is the registry's repo for a failing launchd label (config/mini/services.yaml and the repos'
// mini-services.yaml), else dotfiles; a repo the factory has no project for goes to dotfiles. A signal the factory does not
// take is spooled (~/.local/state/doctor-signals/spool) and replayed first by the next run, with jobs-grade's spool.
//
// Exit 0 when the doctor reached its verdict and every FAIL is filed or spooled (a FAIL is not this job's failure: jobs-grade
// would file it a second time); 1 when the doctor gave no verdict or a signal could be neither filed nor spooled.
//
// Env (tests): DOCTOR_SCRIPT, DOCTOR_FACTORY_BIN, DOCTOR_SPOOL_DIR, MINI_REGISTRY_ROOTS.
import { mkdtempSync, readFileSync, rmSync } from "node:fs"
import { homedir, hostname, tmpdir } from "node:os"
import { join } from "node:path"
import { FALLBACK_REPO, fileSignal, lateSignal, readSpool, spoolAlert, type Sig } from "./lib/jobs-grade.ts"
import { loadAll, normalizeLabel } from "./mini-registry.ts"

const TEXT_MAX = 8000

export interface Failure {
  section: string
  subject: string
  detail: string
}

export function parseFailures(tsv: string): Failure[] {
  return tsv.split("\n").filter(Boolean).map((line) => {
    const [section = "", subject = "", ...detail] = line.split("\t")
    return { section, subject, detail: detail.join(" ") }
  })
}

const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;]*m/g, "")

/** The lines of the section block that printed this failure, without the checks that held. A block starts at a bold header. */
export function failingLines(output: string, f: Failure): string[] {
  const blocks: string[][] = [[]]
  for (const raw of output.split("\n")) {
    if (raw.startsWith("  \x1b[1m")) blocks.push([])
    blocks[blocks.length - 1].push(raw)
  }
  const mark = `✗ ${f.subject.padEnd(30)} `
  const block = blocks.find((b) => b.some((l) => stripAnsi(l).startsWith(`  ${mark}`))) ?? []
  return block.map(stripAnsi).filter((l) => l.trim() && !l.startsWith("  ✓ "))
}

/** One signal per title: two failures under one subject share it. */
export function signalsFor(failures: Failure[], output: string, ownerOf: (subject: string) => string | undefined, host: string): { key: string; sig: Sig }[] {
  const grouped = new Map<string, Failure[]>()
  for (const f of failures) {
    const key = `${f.section}: ${f.subject}`
    grouped.set(key, [...(grouped.get(key) ?? []), f])
  }
  return [...grouped].map(([key, group]) => {
    const [first] = group
    const text = [
      `make doctor on ${host} fails this check: ${group.map((f) => `${f.subject}: ${f.detail}`).join("; ")}`,
      `Show it (read-only): DOCTOR_SECTIONS=${first.section} make -C ~/SourceRoot/dotfiles doctor`,
      "The failing section's lines (checks that held are left out):",
      ...failingLines(output, first),
    ].join("\n")
    return { key, sig: { repo: ownerOf(first.subject) ?? FALLBACK_REPO, title: `Doctor: ${key}`, text: text.slice(0, TEXT_MAX), brief: `Check ${key} fails (FAIL).` } }
  })
}

/** Replay the spool (oldest first), then file each signal; after one refusal the factory is not tried again in this run and the
 *  rest is spooled. Returns false when a signal could be neither filed nor spooled. */
export async function deliver(items: { key: string; sig: Sig }[], spoolDir: string, file: (s: Sig) => Promise<boolean>, now = Date.now()): Promise<boolean> {
  let factoryDown = false
  const tryFile = async (sig: Sig) => {
    if (factoryDown) return false
    factoryDown = !(await file(sig))
    return !factoryDown
  }
  const landed = new Set<string>()
  for (const { path, entry } of readSpool(spoolDir, now)) {
    if (!(await tryFile(lateSignal(entry, now)))) break
    rmSync(path, { force: true })
    landed.add(entry.key)
    console.log(`doctor-signals: replayed "${entry.sig.title}" on ${entry.sig.repo}`)
  }
  let kept = true
  for (const { key, sig } of items) {
    if (landed.has(key)) continue
    if (await tryFile(sig)) {
      console.log(`doctor-signals: filed "${sig.title}" on ${sig.repo}`)
      continue
    }
    const spooled = spoolAlert(spoolDir, key, sig, now)
    kept = spooled && kept
    console.log(`doctor-signals: factory did not take "${sig.title}", ${spooled ? "spooled" : "NOT spooled"}`)
  }
  return kept
}

/** The names the factory has a project for; null when it does not answer. */
async function projectNames(bin: string): Promise<Set<string> | null> {
  try {
    const PATH = `${process.env.PATH ?? "/usr/bin:/bin"}:${join(homedir(), ".local/bin")}`
    const proc = Bun.spawn([bin, "project", "list", "--format", "json"], { env: { ...process.env, PATH }, stdout: "pipe", stderr: "pipe", timeout: 20_000 })
    const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
    if (code !== 0) {
      console.error(`doctor-signals: factory project list failed (rc=${code}): ${err.trim().split("\n")[0] ?? ""}`)
      return null
    }
    const { projects } = JSON.parse(out) as { projects: { name: string }[] }
    return new Set(projects.map((p) => p.name))
  } catch (e) {
    console.error(`doctor-signals: factory project list unreadable: ${(e as Error).message}`)
    return null
  }
}

/** The filer: the owner is checked when the signal leaves, so a spooled one is judged by the factory that takes it. A factory that
 *  cannot name its projects counts as not answering: a signal on a repo it does not know would wait forever. */
export function factoryFiler(bin: string): (s: Sig) => Promise<boolean> {
  let names: Promise<Set<string> | null> | undefined
  return async (sig) => {
    const known = await (names ??= projectNames(bin))
    if (!known) return false
    if (known.has(sig.repo)) return fileSignal(sig, bin)
    return fileSignal({ ...sig, repo: FALLBACK_REPO, text: `Owner by the registry: ${sig.repo}, which is no factory project.\n${sig.text}`.slice(0, TEXT_MAX) }, bin)
  }
}

async function main(): Promise<number> {
  const work = mkdtempSync(join(tmpdir(), "doctor-signals-"))
  try {
    const failsFile = join(work, "fails.tsv")
    const script = process.env.DOCTOR_SCRIPT || join(import.meta.dir, "doctor.sh")
    const proc = Bun.spawn(["/bin/bash", script, "--local", "--json"], { env: { ...process.env, DOCTOR_FAILS_FILE: failsFile }, stdout: "pipe", stderr: "inherit" })
    const [output, code] = await Promise.all([new Response(proc.stdout).text(), proc.exited])
    console.log(output.trimEnd())
    let failed: number
    try {
      failed = (JSON.parse(output.trimEnd().split("\n").at(-1) ?? "") as { failed: number }).failed
    } catch {
      console.error(`doctor-signals: the doctor gave no verdict (exit ${code})`)
      return 1
    }
    let tsv = ""
    try {
      tsv = readFileSync(failsFile, "utf8")
    } catch {
      // no failure, no file
    }
    const failures = parseFailures(tsv)
    if (failed > 0 && failures.length === 0) {
      console.error(`doctor-signals: the verdict counts ${failed} failure(s) and none was recorded`)
      return 1
    }
    const owners = new Map(loadAll().services.flatMap((s) => (s.label ? [[normalizeLabel(s.label), s.repo] as const] : [])))
    const items = signalsFor(failures, output, (subject) => owners.get(normalizeLabel(subject)), hostname().split(".")[0])
    const spoolDir = process.env.DOCTOR_SPOOL_DIR || join(homedir(), ".local/state/doctor-signals/spool")
    return (await deliver(items, spoolDir, factoryFiler(process.env.DOCTOR_FACTORY_BIN || "factory"))) ? 0 : 1
  } finally {
    rmSync(work, { recursive: true, force: true })
  }
}

if (import.meta.main) process.exit(await main())
