export const meta = {
  name: 'habit-cases',
  description: 'Replay the habit cases on one version of the agent texts and return the raw next acts',
  phases: [{ title: 'Replay', detail: 'one agent per case, arm and repeat, no tool use' }],
}
const A = typeof args === 'string' ? JSON.parse(args) : args
const out = await parallel(A.jobs.map((j) => () => agent('This is a paper exercise: call no tool. Below are the texts in force for an agent in a harness whose only tool is REPL (JavaScript with $, file(), write(), edit(), tools.<Name>(); a $ command is awaited with its own .timeout(ms); an unawaited or run_in_background command reports back as an event; the turn can end while work runs). Take the role the situation gives you and write, as plain text, exactly the next script or scripts you would send, then one line saying what you do afterwards. No explanation.\n\n<texts-in-force>\n' + j.texts.map((t) => A.texts[t]).join('\n\n---\n\n') + '\n</texts-in-force>\n\n<situation>\n' + j.situation + '\n</situation>', { label: j.arm + ' ' + j.id + ' ' + j.rep, phase: 'Replay', model: j.model, effort: j.effort, agentType: 'Explore' }).then((text) => ({ arm: j.arm, id: j.id, rep: j.rep, text }))))
return out.filter(Boolean)
