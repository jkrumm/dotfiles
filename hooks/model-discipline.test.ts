#!/usr/bin/env bun

/**
 * Tests for the model-discipline PreToolUse hook.
 *
 * The two failure directions are not symmetric. A false allow lets a Fable
 * worker or a Fable/Opus fork through — the exact leak Round 2 of the estate
 * audit probed and found. A false block wedges every legitimate `Agent` call
 * (Sonnet workers, justified `model: opus`) in the estate. Both are covered.
 */

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { callerModel, isFable, isFableOrOpus } from "./model-discipline";

describe("isFable — the worker-model check", () => {
  test("bare alias", () => {
    expect(isFable("fable")).toBe(true);
  });

  test("full id, case-insensitive", () => {
    expect(isFable("claude-Fable-5-1")).toBe(true);
  });

  test("sonnet is not fable", () => {
    expect(isFable("claude-sonnet-5")).toBe(false);
  });

  test("undefined (no model override) is not fable", () => {
    expect(isFable(undefined)).toBe(false);
  });
});

describe("isFableOrOpus — the fork-origin check", () => {
  test("fable and opus both match", () => {
    expect(isFableOrOpus("fable")).toBe(true);
    expect(isFableOrOpus("claude-opus-5[1m]")).toBe(true);
  });

  test("sonnet does not match", () => {
    expect(isFableOrOpus("claude-sonnet-5")).toBe(false);
  });
});

describe("callerModel — reads the last assistant turn from the transcript", () => {
  let dir: string;

  test("last assistant model wins over an earlier one", async () => {
    dir = await mkdtemp(join(tmpdir(), "model-discipline-"));
    const path = join(dir, "session.jsonl");
    const lines = [
      JSON.stringify({ type: "assistant", message: { model: "claude-opus-5" } }),
      JSON.stringify({ type: "user", message: { content: "go on" } }),
      JSON.stringify({ type: "assistant", message: { model: "claude-fable-5-1" } }),
    ];
    await writeFile(path, lines.join("\n"));
    expect(await callerModel(path)).toBe("claude-fable-5-1");
    await rm(dir, { recursive: true, force: true });
  });

  test("missing file fails open (undefined, not a throw)", async () => {
    expect(await callerModel("/nonexistent/path/session.jsonl")).toBeUndefined();
  });

  test("undefined path fails open", async () => {
    expect(await callerModel(undefined)).toBeUndefined();
  });

  test("malformed lines are skipped, not fatal", async () => {
    dir = await mkdtemp(join(tmpdir(), "model-discipline-"));
    const path = join(dir, "session.jsonl");
    const lines = [
      "not json at all",
      JSON.stringify({ type: "assistant", message: { model: "claude-sonnet-5" } }),
      "",
    ];
    await writeFile(path, lines.join("\n"));
    expect(await callerModel(path)).toBe("claude-sonnet-5");
    await rm(dir, { recursive: true, force: true });
  });
});

describe("the hook process", () => {
  const HOOK = `${import.meta.dir}/model-discipline.ts`;
  const run = (stdin: string) => Bun.spawnSync([HOOK], { stdin: Buffer.from(stdin), stdout: "pipe", stderr: "pipe" });
  const agent = (tool_input: object, extra: object = {}) => JSON.stringify({ tool_name: "Agent", tool_input, ...extra });
  const denial = (r: ReturnType<typeof run>) => JSON.parse(r.stdout.toString()).hookSpecificOutput;

  async function transcript(model: string): Promise<string> {
    const path = join(await mkdtemp(join(tmpdir(), "model-discipline-")), "session.jsonl");
    await writeFile(path, JSON.stringify({ type: "assistant", message: { model } }));
    return path;
  }

  test("a Fable worker is denied", () => {
    const out = denial(run(agent({ model: "claude-fable-5-1" })));
    expect(out.permissionDecision).toBe("deny");
    expect(out.permissionDecisionReason).toContain("A worker on Fable is blocked");
  });

  test.each(["claude-fable-5-1", "claude-opus-5-5"])("a fork from %s is denied", async (model) => {
    const out = denial(run(agent({ subagent_type: "fork" }, { transcript_path: await transcript(model) })));
    expect(out.permissionDecision).toBe("deny");
    expect(out.permissionDecisionReason).toContain(`A fork from ${model} is blocked`);
  });

  test("silent: a Sonnet worker, a fork from Sonnet, another tool and a broken payload", async () => {
    const quiet = [
      agent({ model: "sonnet" }),
      agent({ subagent_type: "fork" }, { transcript_path: await transcript("claude-sonnet-5") }),
      JSON.stringify({ tool_name: "Bash", tool_input: { model: "fable" } }),
      "not json",
    ];
    for (const stdin of quiet) {
      const r = run(stdin);
      expect([r.exitCode, r.stdout.toString()]).toEqual([0, ""]);
    }
  });
});
