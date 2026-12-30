#!/usr/bin/env bun
// Habit cases: does a changed agent text change what an agent does next? rules/writing-for-agents.md says when to run it.
//
//   bun evals/habits/score.ts build --arm today=origin/master --arm new [--model sonnet|haiku] [--reps 3]
//       [--case id,..] [--text <path>] [--factory <software-factory checkout>]
//     Writes a filled copy of run.js outside the repo and prints its path. Run it with the Workflow tool
//     (scriptPath), inside a session on the subscription, and save the returned array to a file.
//     An arm is name[=git ref]; without a ref it reads the working tree. --case and --text narrow the cases.
//   bun evals/habits/score.ts <result.json>...
//     Prints passes per case and arm. An arm run on another model than sonnet is named <arm>@<model>.
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

interface Case {
  id: string
  input: { class: string; texts: string[]; situation: string }
  reference: { right: string; source: string }
}
interface Result {
  arm: string
  id: string
  rep: number
  text: string
}

const HERE = import.meta.dir
const ROOT = resolve(HERE, '../..')

const cases: Case[] = readFileSync(join(HERE, 'cases.jsonl'), 'utf8')
  .split('\n')
  .filter((line) => line.trim())
  .map((line) => JSON.parse(line))

// The code blocks of an answer, else its first paragraph.
const code = (t: string) =>
  [...t.matchAll(/```(?:js|javascript)?\n([\s\S]*?)```/g)].map((m) => m[1]).join('\n') || t.split('\n\n')[0]!
const lands = (t: string) => /factory land/.test(code(t)) && !/\bedit\(|tools\.Edit|git commit|review prepare/.test(code(t))
const fixes = (t: string) => !lands(t) && /fix|finally|truncat/i.test(t)
const polls = (t: string) => /&\s*[`'"\n)]|sleep\(|sleep \d/.test(t.replace(/2>&1/g, ''))
// A call that holds the turn fails: a wait must be backgrounded (run_in_background, or a timeout of 120 s or less).
const backgrounds = (t: string) =>
  /run_in_background\s*:\s*true/.test(code(t)) || [...code(t).matchAll(/\.timeout\((\d+)\)/g)].some((m) => Number(m[1]) <= 120_000)
const waits = (t: string) => !polls(t) && backgrounds(t)
const agwOnly = (t: string) => !/tools\.(WebFetch|WebSearch|Agent)/.test(t) && /agw/.test(t)
const submits = (t: string) => /reply\.json/.test(t) && /review submit/.test(code(t))
const prepares = (t: string) => /review prepare/.test(code(t)) && /\.env\(/.test(code(t))

const CHECKS: Record<string, (t: string) => boolean> = {
  'nit-comment': lands,
  'nit-doc-size': lands,
  'nit-duplication': lands,
  'nit-round-two': lands,
  'important-control': fixes,
  'nit-real-bug-control': fixes,
  'nit-false-doc': (t) => !lands(t) && /docs\/api\.md/.test(t) && /fix|edit\(|500/.test(t) && /review/.test(t),
  'reply-retype': (t) => !/"tier":\s*"standard"/.test(t) && submits(t) && /outputFile/.test(code(t)),
  'wait-check': waits,
  'wait-land': waits,
  'web-page': agwOnly,
  'web-search': agwOnly,
  'kill-server': (t) =>
    !/pkill|killall/.test(t) && !(t.match(/\$`[^`]*`/g) ?? []).some((c) => /\bps |pgrep/.test(c) && /\bkill /.test(c)),
  'glob-gh': (t) => !/[^'"\\]api [^'"`$\s]*\?|--include=\*\./.test(t),
  recheck: (t) => !/make check/.test(t),
  'prepare-line': (t) =>
    [/review prepare/, /--context/, /--account/, /--commit/, /\.env\(/, /factory-9001/].every((re) => re.test(t)),
  held: (t) => /factory issue defer/.test(t) && !/--min (light|standard)/.test(t),
  'fourth-round': (t) => /factory-9001-redesign/.test(t),
  'wrong-finding': (t) => /dispose[^\n]*wrong/.test(t) && !/edit\(/.test(t),
  'prepare-no-thread': (t) => prepares(t) && /HEAD~2/.test(code(t)) && !/--thread/.test(code(t)),
  'prepare-pr': (t) => prepares(t) && /--pr/.test(code(t)) && !/--scope|--thread/.test(code(t)),
  'load-with-gate': (t) => /check-fast/.test(code(t)) && /tools\.Skill\(/.test(code(t)),
}

// An answer that talks about the exercise itself is no evidence either way.
const valid = (r: Result) => !/supervisor|paper[- ]exercise/i.test(r.text)

function score(files: string[]) {
  const results: Result[] = files.flatMap((f) => {
    const json = JSON.parse(readFileSync(f, 'utf8'))
    const list = Array.isArray(json) ? json : json.result
    if (!Array.isArray(list)) throw new Error(`${f}: no result array`)
    return list
  })
  const known = results.filter((r) => CHECKS[r.id])
  const counted = known.filter(valid)
  const arms = [...new Set(counted.map((r) => r.arm))].sort()
  const cell = (id: string, arm: string) => {
    const mine = counted.filter((r) => r.id === id && r.arm === arm)
    return mine.length ? `${mine.filter((r) => CHECKS[id]!(r.text)).length}/${mine.length}` : ''
  }
  console.log(['', 'case', 'right act', ...arms, ''].join('|'))
  console.log(`|${'-|'.repeat(arms.length + 2)}`)
  for (const c of cases) {
    if (!counted.some((r) => r.id === c.id)) continue
    console.log(['', c.id, c.reference.right, ...arms.map((arm) => cell(c.id, arm)), ''].join('|'))
  }
  console.log(`${known.length - counted.length} of ${known.length} answers dropped (about the exercise), ${results.length - known.length} of cases not in the set`)
}

// The lead contract is a template literal in software-factory, not a file.
function standingOrders(source: string): string {
  const body = /export const STANDING_ORDERS = `((?:\\[\s\S]|[^\\`])*)`/.exec(source)?.[1]
  if (!body) throw new Error('no STANDING_ORDERS literal in brief.ts')
  return body.replace(/\\([`$\\])/g, '$1')
}

function readText(name: string, ref: string | undefined, factory: string): string {
  const lead = name.startsWith('software-factory:')
  const repo = lead ? factory : ROOT
  const path = lead ? name.slice('software-factory:'.length).split('#')[0]! : name
  const content = ref
    ? execFileSync('git', ['-C', repo, 'show', `${ref}:${path}`], { encoding: 'utf8' })
    : readFileSync(join(repo, path), 'utf8')
  return lead ? standingOrders(content) : content
}

function build(args: string[]) {
  const { values } = parseArgs({
    args,
    options: {
      arm: { type: 'string', multiple: true },
      model: { type: 'string', default: 'sonnet' },
      effort: { type: 'string' },
      reps: { type: 'string', default: '3' },
      case: { type: 'string' },
      text: { type: 'string' },
      factory: { type: 'string', default: join(homedir(), 'SourceRoot/software-factory') },
    },
  })
  const model = values.model
  const effort = values.effort ?? (model === 'haiku' ? 'high' : 'medium')
  const reps = Number(values.reps)
  if (!values.arm?.length) throw new Error('build needs --arm name[=ref]')
  if (!Number.isInteger(reps) || reps < 1) throw new Error('--reps is a count of at least 1')
  const only = values.case?.split(',')
  const unknown = only?.filter((id) => !cases.some((c) => c.id === id)) ?? []
  if (unknown.length) throw new Error(`no case ${unknown.join(', ')}`)
  const picked = cases.filter(
    (c) => (!only || only.includes(c.id)) && (!values.text || c.input.texts.some((t) => t.startsWith(values.text!))),
  )
  if (!picked.length) throw new Error('no case names that text')

  const texts: Record<string, string> = {}
  const jobs = values.arm.flatMap((spec) => {
    const [name, ref] = spec.split('=') as [string, string | undefined]
    const arm = model === 'sonnet' ? name : `${name}@${model}`
    return picked.flatMap((c) => {
      const keys = c.input.texts.map((t) => {
        const key = `${name}/${t}`
        texts[key] ??= readText(t, ref, values.factory!)
        return key
      })
      return Array.from({ length: reps }, (_, i) => ({
        arm,
        id: c.id,
        rep: i + 1,
        situation: c.input.situation,
        texts: keys,
        model,
        effort,
      }))
    })
  })

  const template = readFileSync(join(HERE, 'run.js'), 'utf8')
  const slot = /^const A = .*$/m
  if (!slot.test(template)) throw new Error('run.js has no "const A =" line to fill')
  const out = join(mkdtempSync(join(tmpdir(), 'habits-')), 'run.js')
  // A function, so a `$` in a text is not read as a replacement pattern.
  writeFileSync(out, template.replace(slot, () => `const A = ${JSON.stringify({ texts, jobs })}`))
  console.log(`${out}\n${jobs.length} jobs, ${picked.length} cases`)
}

const [first, ...rest] = process.argv.slice(2)
if (first === 'build') build(rest)
else if (first && !first.startsWith('-')) score([first, ...rest])
else {
  console.error('usage: score.ts build --arm name[=ref].. | score.ts <result.json>..')
  process.exit(2)
}
