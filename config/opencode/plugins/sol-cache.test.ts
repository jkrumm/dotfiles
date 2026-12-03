import { describe, expect, test } from "bun:test";
import plugin, { moveSystemIntoMessages } from "./sol-cache.js";

const request = (model: unknown) => ({
  model,
  system: [
    { type: "text", text: "You are an agent." },
    { type: "text", text: "# Your Model" },
  ],
  messages: [{ role: "user", content: [{ type: "text", text: "hi" }] }],
});

describe("sol-cache", () => {
  test("registers on the context hook", async () => {
    const hooks: Record<string, unknown> = {};
    await plugin.setup({ session: { hook: async (name: string, cb: unknown) => void (hooks[name] = cb) } } as never);
    expect(Object.keys(hooks)).toEqual(["context"]);
    expect(hooks.context).toBe(moveSystemIntoMessages);
  });

  test("gpt-6.2-sol: system moves to a leading system message, joined as OpenCode joins it", () => {
    const event = request({ id: "gpt-6.2-sol" });
    expect(moveSystemIntoMessages(event)).toBe(true);
    expect(event.system).toEqual([]);
    expect(event.messages).toEqual([
      { role: "system", content: [{ type: "text", text: "You are an agent.\n# Your Model" }] },
      { role: "user", content: [{ type: "text", text: "hi" }] },
    ]);
  });

  test("a bare model id string works too", () => {
    expect(moveSystemIntoMessages(request("gpt-6.2-sol"))).toBe(true);
  });

  test("other models are untouched", () => {
    for (const id of ["gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-luna", "claude-haiku-5-5"]) {
      const event = request({ id });
      expect(moveSystemIntoMessages(event)).toBe(false);
      expect(event.system).toHaveLength(2);
      expect(event.messages).toHaveLength(1);
    }
  });

  test("an empty system is left alone", () => {
    const event = { ...request({ id: "gpt-6.2-sol" }), system: [] };
    expect(moveSystemIntoMessages(event)).toBe(false);
    expect(event.messages).toHaveLength(1);
  });
});
