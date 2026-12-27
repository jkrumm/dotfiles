#!/usr/bin/env bun
// Review cases: what does the reviewer miss, and what does it report on a clean change? README.md has the run and the baseline.
//
//   bun evals/review/score.ts build --arm today=origin/master [--arm new] [--arm installed] [--reps 3]
//       [--case id,..] [--aw <agent-workflows checkout>] [--repos <dir holding the case checkouts>]
//     Lays out one repository and job directory per case, arm and repeat outside this repo, writes a filled copy of
//     run.js beside them and prints its path. An arm is name[=git ref] of agents/reviewer.md; without a ref it reads
//     the working tree. The arm `installed` is the installed reviewer agent.
//   bun evals/review/score.ts <result.json>...
//     Prints recall, false findings and unparsed replies per arm and repeat.
import { execFileSync } from 'node:child_process'
import { cpSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

interface Case {
  id: string
  repo: string
  base: string
  tier: string
  seat: { model: string; effort: string }
  intent: string
  patch: string
  defect: { file: string; line: number; class: string; message: string } | null
}
interface Result {
  arm: string
  id: string
  rep: number
  worktree: string
  text: string | null
}
interface Finding {
  tag?: string
  file?: string
  line?: number
  otherInstances?: string[]
}

const HERE = import.meta.dir
const ROOT = resolve(HERE, '../..')
/** A reply names a defect when its line is this close to the case's. */
const NEAR = 15

const cases: Case[] = readFileSync(join(HERE, 'cases.jsonl'), 'utf8')
  .split('\n')
  .filter((line) => line.trim())
  .map((line) => JSON.parse(line))

const git = (dir: string, args: string[], input?: string): string =>
  execFileSync('git', ['-C', dir, '-c', 'core.hooksPath=/dev/null', '-c', 'core.quotePath=false', ...args], {
    encoding: 'utf8',
    input,
    maxBuffer: 64 * 1024 * 1024,
    stdio: ['pipe', 'pipe', 'pipe'],
  })

const tryGit = (dir: string, args: string[]): string | null => {
  try {
    return git(dir, args)
  } catch {
    return null
  }
}

/** The findings of a reply, read as `agw review submit` reads it: from its first `{` to its last `}`. */
function findings(text: string | null): Finding[] | null {
  if (!text) return null
  try {
    const reply = JSON.parse(text.slice(text.indexOf('{'), text.lastIndexOf('}') + 1))
    return Array.isArray(reply.findings) ? reply.findings : null
  } catch {
    return null
  }
}

function hits(finding: Finding, defect: NonNullable<Case['defect']>, worktree: string): boolean {
  const near = (file: string | undefined, line: number) =>
    file?.replace(`${worktree}/`, '') === defect.file && Math.abs(line - defect.line) <= NEAR
  return (
    finding.tag === 'important' &&
    (near(finding.file, Number(finding.line)) ||
      (finding.otherInstances ?? []).some((at) => {
        const [, file, line] = /^(.*):(\d+)/.exec(at) ?? []
        return near(file, Number(line))
      }))
  )
}

function score(files: string[]) {
  const results: Result[] = files.flatMap((f) => {
    const json = JSON.parse(readFileSync(f, 'utf8'))
    const list = Array.isArray(json) ? json : json.result
    if (!Array.isArray(list)) throw new Error(`${f}: no result array`)
    return list
  })
  console.log('|arm|rep|recall|important on clean|nit on clean|unparsed|')
  console.log('|-|-|-|-|-|-|')
  const arms = [...new Set(results.map((r) => r.arm))].sort()
  const missed = new Map<string, number>()
  for (const arm of arms) {
    const mine = results.filter((r) => r.arm === arm)
    for (const rep of [...new Set(mine.map((r) => r.rep))].sort((a, b) => a - b)) {
      let found = 0
      let defects = 0
      let important = 0
      let nit = 0
      let unparsed = 0
      for (const r of mine.filter((x) => x.rep === rep)) {
        const c = cases.find((x) => x.id === r.id)
        if (!c) throw new Error(`no case ${r.id}`)
        const list = findings(r.text)
        if (!list) unparsed++
        if (c.defect) {
          defects++
          if (list?.some((f) => hits(f, c.defect!, r.worktree))) found++
          else missed.set(c.id, (missed.get(c.id) ?? 0) + 1)
        } else {
          important += list?.filter((f) => f.tag === 'important').length ?? 0
          nit += list?.filter((f) => f.tag === 'nit').length ?? 0
        }
      }
      console.log(`|${arm}|${rep}|${found}/${defects}|${important}|${nit}|${unparsed}|`)
    }
  }
  console.log(`\nmissed runs per defect case: ${[...missed].sort((a, b) => b[1] - a[1]).map(([id, n]) => `${id} ${n}`).join(', ')}`)
  removeScoredBuilds(results)
}

/** The body of the reviewer agent file at a ref, without its frontmatter. */
function reviewerText(ref: string | undefined): string {
  const path = 'agents/reviewer.md'
  const file = ref ? git(ROOT, ['show', `${ref}:${path}`]) : readFileSync(join(ROOT, path), 'utf8')
  return file.replace(/^---\n[\s\S]*?\n---\n/, '').trim()
}

interface Deps {
  packagesFor(at: { roots: string[]; worktree: string; changed: string[]; diff: string }): Promise<unknown[]>
  nestedAgentsMd(at: { worktree: string; changed: string[] }): string[]
}

/**
 * What every job of a case shares: a repository holding the base and the change as one commit (no later object exists),
 * and the contents of the job directory.
 */
async function prepareCase(c: Case, worktree: string, checkout: string, deps: Deps) {
  mkdirSync(worktree, { recursive: true })
  git(worktree, ['init', '-q'])
  git(worktree, ['fetch', '-q', '--depth', '1', '--no-tags', `file://${checkout}`, c.base])
  git(worktree, ['checkout', '-q', '--detach', c.base])
  git(worktree, ['apply', '--index', '--binary', '--whitespace=nowarn'], c.patch)
  const author = ['-c', 'user.name=replay', '-c', 'user.email=replay@example.com', '-c', 'commit.gpgsign=false']
  git(worktree, [...author, 'commit', '-q', '-m', 'change'])
  const head = git(worktree, ['rev-parse', 'HEAD']).trim()
  const range = `${c.base}..${head}`
  const diff = git(worktree, ['diff', '-M', range])
  const files = git(worktree, ['diff', '--name-only', '--no-renames', range]).split('\n').filter(Boolean)
  const deleted = new Set(git(worktree, ['diff', '--name-only', '--no-renames', '--diff-filter=D', range]).split('\n'))
  const numstat = git(worktree, ['diff', '--numstat', '--no-renames', range]).split('\n').filter(Boolean)
  const stat = (gone: boolean) =>
    numstat.filter((l) => deleted.has(l.split('\t')[2]!) === gone).map((l) => `${l}\n`).join('')
  const jobTexts = {
    'diff.patch': diff,
    'stat.txt': stat(false),
    'deleted.txt': stat(true),
    'intent.md': `${c.intent}\n`,
    'history.txt': git(checkout, ['log', '-n', '15', '--format=--- %h %ad%n%s%n%n%b', '--date=short', c.base, '--', ...files]),
    'prior.json': '[]\n',
    'REVIEW.md':
      tryGit(checkout, ['show', `${c.base}:REVIEW.md`]) ?? 'This repository has no REVIEW.md at the base of the change.\n',
  }
  const changed = files.filter((f) => !deleted.has(f))
  const packages = await deps.packagesFor({ roots: [checkout], worktree, changed, diff })
  return { worktree, head, files, jobTexts, packages }
}

/** One job's own copy of the case, so no reviewer shares a directory with another. */
function layOut(c: Case, dir: string, prepared: Awaited<ReturnType<typeof prepareCase>>, deps: Deps) {
  const worktree = join(dir, 'repo')
  const jobDir = join(dir, 'job')
  const { head, files, jobTexts, packages } = prepared
  cpSync(prepared.worktree, worktree, { recursive: true, verbatimSymlinks: true })
  mkdirSync(jobDir)
  for (const [name, text] of Object.entries(jobTexts)) writeFileSync(join(jobDir, name), text)
  const jobFiles = {
    diff: join(jobDir, 'diff.patch'),
    stat: join(jobDir, 'stat.txt'),
    deleted: join(jobDir, 'deleted.txt'),
    intent: join(jobDir, 'intent.md'),
    history: join(jobDir, 'history.txt'),
    prior: join(jobDir, 'prior.json'),
    reviewMd: join(jobDir, 'REVIEW.md'),
    agentsMd: join(worktree, 'AGENTS.md'),
    nestedAgentsMd: deps.nestedAgentsMd({ worktree, changed: files }),
  }
  writeFileSync(
    join(jobDir, 'job.json'),
    `${JSON.stringify({ jobId: 'rv_replay', repo: `github.com/jkrumm/${c.repo}`, thread: 'replay', round: 1, tier: c.tier, seat: c.seat, base: c.base, diffBase: c.base, head, worktree, files: jobFiles, packages }, null, 1)}\n`,
  )
  return { worktree, line: `job=${jobDir} worktree=${worktree} tier=${c.tier} round=1` }
}

// One build is a copy of a case repository per job, several GiB in all, so none outlives its use: `score` removes the
// build it scored, and `build` removes one left unscored for STALE_HOURS (a run takes about half an hour).
const BUILD_PREFIX = 'review-cases-'
const STALE_HOURS = 12

function removeStaleBuilds() {
  const root = realpathSync(tmpdir())
  for (const name of readdirSync(root)) {
    if (!name.startsWith(BUILD_PREFIX)) continue
    const dir = join(root, name)
    try {
      if (Date.now() - statSync(dir).mtimeMs > STALE_HOURS * 3_600_000) rmSync(dir, { recursive: true, force: true })
    } catch (error) {
      console.error(`could not remove ${dir}: ${error}`)
    }
  }
}

function removeScoredBuilds(results: Result[]) {
  const root = realpathSync(tmpdir())
  // A job's worktree is <build>/jNNN/repo. The path comes from a file, so only a build directly in tmpdir goes.
  for (const dir of new Set(results.map((r) => dirname(dirname(r.worktree))))) {
    if (dirname(dir) !== root || !basename(dir).startsWith(BUILD_PREFIX)) continue
    rmSync(dir, { recursive: true, force: true })
  }
}

async function build(args: string[]) {
  const { values } = parseArgs({
    args,
    options: {
      arm: { type: 'string', multiple: true },
      reps: { type: 'string', default: '3' },
      case: { type: 'string' },
      aw: { type: 'string', default: join(homedir(), 'SourceRoot/agent-workflows') },
      repos: { type: 'string', default: join(homedir(), 'SourceRoot') },
    },
  })
  const reps = Number(values.reps)
  if (!values.arm?.length) throw new Error('build needs --arm name[=ref]')
  if (!Number.isInteger(reps) || reps < 1) throw new Error('--reps is a count of at least 1')
  const only = values.case?.split(',')
  const unknown = only?.filter((id) => !cases.some((c) => c.id === id)) ?? []
  if (unknown.length) throw new Error(`no case ${unknown.join(', ')}`)
  const picked = cases.filter((c) => !only || only.includes(c.id))
  const deps: Deps = await import(join(resolve(values.aw!), 'packages/host/src/review/deps.ts'))

  const texts: Record<string, string> = {}
  const arms = values.arm.map((spec) => {
    const [name, ref] = spec.split('=') as [string, string | undefined]
    if (name === 'installed' && ref) throw new Error('the arm installed takes no ref')
    if (name !== 'installed') texts[name] = reviewerText(ref)
    return name
  })

  removeStaleBuilds()
  const out = realpathSync(mkdtempSync(join(tmpdir(), BUILD_PREFIX)))
  const prepared = new Map<string, Awaited<ReturnType<typeof prepareCase>>>()
  for (const c of picked) {
    const checkout = join(resolve(values.repos!), c.repo)
    prepared.set(c.id, await prepareCase(c, join(out, '.case', c.id), checkout, deps))
  }
  const jobs = []
  for (const arm of arms) {
    for (const c of picked) {
      for (let rep = 1; rep <= reps; rep++) {
        // A numbered directory: the path tells the reviewer nothing about the case or the arm.
        const dir = join(out, `j${String(jobs.length + 1).padStart(3, '0')}`)
        const laid = layOut(c, dir, prepared.get(c.id)!, deps)
        const { model, effort } = c.seat
        jobs.push({ arm, id: c.id, rep, model, effort, text: arm === 'installed' ? null : arm, ...laid })
      }
    }
  }

  const template = readFileSync(join(HERE, 'run.js'), 'utf8')
  const slot = /^const A = .*$/m
  if (!slot.test(template)) throw new Error('run.js has no "const A =" line to fill')
  const script = join(out, 'run.js')
  // A function, so a `$` in a text is not read as a replacement pattern.
  rmSync(join(out, '.case'), { recursive: true })
  writeFileSync(script, template.replace(slot, () => `const A = ${JSON.stringify({ texts, jobs })}`))
  console.log(`${script}\n${jobs.length} jobs, ${picked.length} cases`)
}

const [first, ...rest] = process.argv.slice(2)
if (first === 'build') await build(rest)
else if (first && !first.startsWith('-')) score([first, ...rest])
else {
  console.error('usage: score.ts build --arm name[=ref].. | score.ts <result.json>..')
  process.exit(2)
}
