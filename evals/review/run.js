export const meta = {
  name: 'review-cases',
  description: 'Replay known defects and clean changes through the reviewer text and return the raw replies',
  phases: [{ title: 'Review', detail: 'one reviewer per case, arm and repeat' }],
}
const A = typeof args === 'string' ? JSON.parse(args) : args
const out = await parallel(A.jobs.map((j) => () => {
  const prompt = j.text === null ? j.line : 'Your instructions are below. You have no shell here: use no Bash and spawn no agent; at tier deep skip Verify and keep your findings.\n\n<instructions>\n' + A.texts[j.text] + '\n</instructions>\n\n' + j.line
  return agent(prompt, { label: j.arm + ' ' + j.id + ' ' + j.rep, phase: 'Review', model: j.model, effort: j.effort, agentType: j.text === null ? 'reviewer' : 'Explore' }).then((text) => ({ arm: j.arm, id: j.id, rep: j.rep, worktree: j.worktree, text }))
}))
return out.filter(Boolean)
