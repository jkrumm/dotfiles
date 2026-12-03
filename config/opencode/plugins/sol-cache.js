// Prompt-cache workaround for gpt-6.2-sol through the IU endpoint (measured 2026-12-03, Issue 4530).
//
// OpenCode 2.0.32 sends the system prompt as the Responses `instructions` field. For gpt-6.2-sol the upstream never
// caches that field: a 17K-token request reads only the 2.4K-token tool block from cache, every turn, so each message
// bills the whole system prompt (~15K tokens) at the uncached rate. The same text sent as the first `developer` input
// item caches in full. Terra, Luna and the older Sol ids cache `instructions` fine, so only the ids in MODELS move.
//
// The `context` hook runs per request and its changes are not stored in the session: this one empties `system` (OpenCode
// then omits `instructions`) and puts its text, joined as OpenCode joins it, in a leading system message (sent as a
// `developer` item). Delete the id from MODELS when `docs/opencode.md` §Prompt cache says the upstream caches it again.
const MODELS = new Set(["gpt-6.2-sol"]);

export function moveSystemIntoMessages(event) {
  const id = event.model?.id ?? event.model;
  if (!MODELS.has(id)) return false;
  if (!Array.isArray(event.system) || event.system.length === 0 || !Array.isArray(event.messages)) return false;
  const text = event.system.map((part) => part.text).join("\n");
  event.system.splice(0, event.system.length);
  event.messages.unshift({ role: "system", content: [{ type: "text", text }] });
  return true;
}

export default {
  id: "sol-cache",
  async setup(ctx) {
    await ctx.session.hook("context", moveSystemIntoMessages);
  },
};
