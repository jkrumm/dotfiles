export const meta = {
  name: 'sweep-tenx',
  description: 'Hunt one app for runtime wins of ten times or more: six entrances, a second reader per hunter, then a second and perhaps a third round',
  phases: [
    { title: 'Round 1' }, { title: 'Round 2', detail: 'told what round 1 found' }, { title: 'Round 3', detail: 'only after a round 2 with a confirmed win of high value' },
  ],
}
const A = typeof args === 'string' ? JSON.parse(args) : args
const WIN = { type: 'object', properties: {
  title: { type: 'string' }, where: { type: 'array', items: { type: 'string' }, description: 'file:line, every location that matters' },
  mechanism: { type: 'string', description: 'why it costs this much today, at most 100 words' },
  before: { type: 'string', description: 'measured figure, unit, window' }, measured_by: { type: 'string', description: 'the exact command or file that gives the figure' },
  target: { type: 'string', description: 'figure after, and the arithmetic behind it' }, factor: { type: 'number' },
  share: { type: 'string', description: 'share of the whole: of the server\'s database time, of the page load, of a day' },
  change: { type: 'string', description: 'smallest change that gives it, files, and what must not change' },
  grows: { type: 'string', description: 'how it behaves with ten times the data, a slow network, an old device, or empty' },
  against: { type: 'string', description: 'strongest counter-evidence you found' },
  value: { type: 'string', enum: ['high', 'medium', 'low'] }, risk: { type: 'string', enum: ['high', 'medium', 'low'] }, near: { type: 'boolean' }, corrects: { type: 'string' },
}, required: ['title', 'where', 'mechanism', 'before', 'measured_by', 'target', 'factor', 'share', 'change', 'against', 'value', 'risk'] }
const FOUND = { type: 'object', properties: { looked_at: { type: 'string', description: 'what you measured and followed, at most 150 words, with the figures that rule things out' }, not_measured: { type: 'array', items: { type: 'string' } }, wins: { type: 'array', items: WIN } }, required: ['looked_at', 'wins'] }
const JUDGED = { type: 'object', properties: { file: { type: 'string' }, wins: { type: 'array', items: { type: 'object', properties: {
  title: { type: 'string' }, verdict: { type: 'string', enum: ['confirmed', 'plausible', 'refuted'] }, value: { type: 'string', enum: ['high', 'medium', 'low'] }, line: { type: 'string', description: 'one line: before, target, corrected factor, file:line' } }, required: ['title', 'verdict', 'value', 'line'] } } }, required: ['file', 'wins'] }
const ENTRANCES = [
  ['cold', 'Cold start: from process start, first CLI call or first visit with empty caches until it is useful. What runs, loads, reads or waits before that, and what of it is needed.'],
  ['screen', 'The first screen on a slow phone (or, for a tool without a phone screen, the first useful output on a slow, loaded machine): bytes, requests, waterfalls, main-thread work, what is drawn before what is needed.'],
  ['request', 'The most used request or call: follow it from the caller through every layer to the store and back. How often is it asked, by whom, what of the answer is used, what does each layer add.'],
  ['store', 'The largest store and its growth: tables, files, caches, logs, spans. What is written that nobody reads, written again unchanged, kept without end, read whole for one line. Give growth a day.'],
  ['background', 'Background work over one day: every timer, loop, job, poll, watcher and stream. Runs a day times cost a run, against how often something had changed.'],
  ['repeat', 'What is computed again although nothing changed: the same query, fold, render, parse, fetch, spawn or upload with the same input. Count the repeats, then find the one place that would keep the answer or carry the change.'],
]
const head = (a) => 'App ' + a.name + ', repo tree to read: ' + a.path + ' (commit ' + a.sha + '). First read ' + A.dir + '/agent-brief.md in full: it binds you. <app> in its paths is "' + a.name + '". '
const known = (list) => '\n\nThese wins were already found in this app. They are impressive, but none of them is the one that was found. Do not report them again, nor a variation of them. Keep hunting:\n' + list.map((l) => '- ' + l).join('\n')
const find = (a, e, r, list) => agent(head(a) + 'You are the hunter "' + e[0] + '". Entrance: ' + e[1] + ' Hints for this app (from the lead, to check, not to believe): ' + a.hints + (list.length ? known(list) : '') + '\nStart at your entrance and follow the largest figure wherever it goes. Return at most four wins, the largest first.', { label: a.name + ' r' + r + ' ' + e[0], phase: 'Round ' + r, schema: FOUND, model: 'opus', effort: 'medium' })
const judge = (a, e, r, f) => agent(head(a) + 'You are the second reader of hunter "' + e[0] + '", round ' + r + '. For each win below: compute the figure again yourself from the source it names (another query or file where you can), open the cited lines and their callers, and look for the reason why it is not true: a counter from a release long gone, a mean that hides two cases, wall time that is waiting and not work, a cost that is already shared or cached, a caller that needs the fresh answer, a recorded decision, a known row that holds it already, a target that forgets a part. Agreement is not evidence: say what you computed. Verdict confirmed (figure reproduced within 30 percent and the change gives the factor on a cost that matters), plausible (one of the two is open: say what would settle it) or refuted. Correct figures, factor and value; high value means that a person or the machine feels it: minutes of CPU or database time a day, a wait of seconds in daily use, gigabytes, or a growth that will break. Then write ' + A.dir + '/' + a.name + '/r' + r + '-' + e[0] + '.json with the Write tool, the only file you write: {"hunter","round","looked_at","not_measured","wins":[each win with all its fields, corrected, plus "verdict","recomputed","checked","must_respect","first_step"]}, the refuted ones too. Return the short form.\nHunter result:\n' + JSON.stringify(f), { label: a.name + ' r' + r + ' judge ' + e[0], phase: 'Round ' + r, schema: JUDGED, model: 'opus', effort: 'medium' })
const round = async (a, r, list) => {
  const skip = ((a.skip || {})[r]) || [], ready = ((a.ready || {})[r]) || {}
  const todo = ENTRANCES.filter((e) => !skip.includes(e[0]))
  const res = await pipeline(todo, (e) => ready[e[0]] || find(a, e, r, list), (f, e) => !f ? null : f.wins.length ? judge(a, e, r, f) : { file: '', wins: [], empty: e[0] + ': ' + f.looked_at })
  const failed = todo.filter((e, i) => !res[i]).map((e) => e[0])
  const wins = res.filter(Boolean).flatMap((x) => x.wins)
  const n = (v) => wins.filter((w) => w.verdict === v).length
  log(a.name + ' round ' + r + ': ' + n('confirmed') + ' confirmed, ' + n('plausible') + ' plausible, ' + n('refuted') + ' refuted' + (failed.length ? ', failed ' + failed.join(' ') : ''))
  return { round: r, wins, failed, empty: res.filter((x) => x && x.empty).map((x) => x.empty) }
}
const out = {}
await Promise.all(A.apps.map(async (a) => {
  const rounds = []
  const lines = () => (a.known || []).concat(rounds.flatMap((x) => x.wins).filter((w) => w.verdict !== 'refuted').map((w) => w.title + ': ' + w.line))
  for (const r of a.rounds || [1, 2]) rounds.push(await round(a, r, lines()))
  out[a.name] = rounds
}))
return out
