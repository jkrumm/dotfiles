export const meta = {
  name: 'sweep',
  description: 'Read every file of a repo, or hunt one question across it, and have a second agent try to refute each finding',
  phases: [
    { title: 'Find', detail: 'readers per slice or hunters per question' },
    { title: 'Refute', detail: 'a second agent tries to prove each finding wrong' },
  ],
}
// args: { repo, path, sha, out, mode: 'read' | 'hunt', slices?: [{id, lines, files}], hunters?: [{id, question, start}], known?: string }
const A = typeof args === 'string' ? JSON.parse(args) : args
const BRIEF = '@DIR@/brief.md'
const FINDINGS = {
  type: 'object',
  properties: {
    examined: { type: 'integer', description: 'files read in full' },
    not_examined: { type: 'array', items: { type: 'string' } },
    findings: { type: 'array', items: { type: 'object', properties: {
      kind: { type: 'string', description: 'catalogue letter A to Q' },
      title: { type: 'string' },
      where: { type: 'array', items: { type: 'string' }, description: 'file:line, every location' },
      claim: { type: 'string', description: 'the bare claim with its trigger and consequence, at most 80 words' },
      evidence: { type: 'string', description: 'measured (command, figure, window) or static inference' },
      change: { type: 'string', description: 'smallest safe change and what must not change' },
      lines_removed: { type: 'integer' },
      win: { type: 'string', enum: ['high', 'medium', 'low'] },
      risk: { type: 'string', enum: ['high', 'medium', 'low'] },
    }, required: ['kind', 'title', 'where', 'claim', 'evidence', 'change', 'win', 'risk'] } },
  },
  required: ['examined', 'findings'],
}
const VERDICT = {
  type: 'object',
  properties: {
    file: { type: 'string' }, confirmed: { type: 'integer' }, plausible: { type: 'integer' }, refuted: { type: 'integer' },
    top: { type: 'array', items: { type: 'string' }, description: 'at most three confirmed findings worth the most, one line each with file:line' },
  },
  required: ['file', 'confirmed', 'plausible', 'refuted', 'top'],
}
const common = 'Repo ' + A.repo + ' at ' + A.path + ', commit ' + A.sha + '. First read ' + BRIEF + ' (stance, host rules, catalogue): it binds you. Read-only: change nothing in the repo, run no build, install or test. Use the Read and Grep tools for files, not shell commands. '
const known = A.known ? ' Already found, do not report again; assume the largest win is not in this list: ' + A.known : ''
const findPrompt = (u) => A.mode === 'read'
  ? common + 'You are the reader of slice ' + u.id + '. Read every file below in full, source and test, no sampling, against catalogue A to F; report G to Q only when you trip over it. Before you report code as unneeded, search for its callers, including config, entry points, build scripts, dynamic loading and what other repos install. Report a repeated pattern once with all its locations.' + known + ' Files:\n' + u.files.join('\n')
  : common + 'You are hunter ' + u.id + '. Your question: ' + u.question + ' Start from: ' + (u.start || 'the entry points') + '. Follow the path wherever it goes in this repo. Measure from records before you claim; no number, no theory. Look for the strongest counter-evidence yourself and give it.' + known
const refutePrompt = (u, r) => common + 'You are the second reader. Try to prove each claim below wrong: open the cited lines and their callers, look for a guard upstream, a caller outside the imports (config, entry points, build scripts, dynamic loading, another repo under ~/SourceRoot that installs this one), a recorded decision in docs/, an open row or Issue, a test that caught a real regression in git log. Agreement is not evidence: say what you checked. Verdict per finding: confirmed, plausible or refuted. Correct a wrong line number, claim or win estimate. Then write ' + A.out + '/' + A.mode + '-' + u.id + '.json with the Write tool: {"unit","examined","not_examined","findings":[each finding with "verdict","checked","must_respect"]}, all findings, the refuted ones too. That file is the only thing you write. Finder result:\n' + JSON.stringify(r)
const units = A.mode === 'read' ? A.slices : A.hunters
log(A.repo + ' ' + A.mode + ': ' + units.length + ' units')
const res = await pipeline(units,
  (u) => agent(findPrompt(u), { label: A.mode + ' ' + u.id, phase: 'Find', schema: FINDINGS, model: 'opus', effort: 'medium' }),
  (r, u) => {
    if (!r) return { unit: u.id, failed: true }
    if (!r.findings.length) return { unit: u.id, examined: r.examined, not_examined: r.not_examined, confirmed: 0, plausible: 0, refuted: 0, top: [] }
    return agent(refutePrompt(u, r), { label: 'refute ' + u.id, phase: 'Refute', schema: VERDICT, model: 'opus', effort: 'medium' })
      .then((v) => v ? { unit: u.id, examined: r.examined, not_examined: r.not_examined, ...v } : { unit: u.id, failed: true, unjudged: r.findings })
  })
const done = res.map((r, i) => r || { unit: units[i].id, failed: true })
const failed = done.filter((r) => r.failed)
const sum = (k) => done.reduce((a, r) => a + (r[k] || 0), 0)
log(A.repo + ': confirmed ' + sum('confirmed') + ', plausible ' + sum('plausible') + ', refuted ' + sum('refuted') + ', failed units ' + failed.length)
return { confirmed: sum('confirmed'), plausible: sum('plausible'), refuted: sum('refuted'), failed, not_examined: done.flatMap((r) => r.not_examined || []), top: done.flatMap((r) => r.top || []) }
