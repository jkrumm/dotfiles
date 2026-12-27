#!/usr/bin/env bun

/**
 * Tests for the iu-model-guard hook. A false allow is the 2026-10-22 leak (Opus on
 * IU through a hand-rolled runner); a false block wedges every metered
 * session, or — worse — every Max session.
 */

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { mkdtempSync } from "node:fs";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { isMetered, isPremium, mainModel, modelFromArgv, resolveAlias, transcriptModel } from "./iu-model-guard";

const IU = { ANTHROPIC_BASE_URL: "https://gateway.example.com/anthropic" };

describe("isMetered", () => {
  test("unset or blank (`c`) is Max", () => {
    expect(isMetered({})).toBe(false);
    expect(isMetered({ ANTHROPIC_BASE_URL: "" })).toBe(false);
  });

  test("first-party Anthropic is not the IU endpoint", () => {
    expect(isMetered({ ANTHROPIC_BASE_URL: "https://api.anthropic.com" })).toBe(false);
  });

  test("any other base URL is metered", () => {
    expect(isMetered(IU)).toBe(true);
  });
});

describe("modelFromArgv", () => {
  test("space and equals forms", () => {
    expect(modelFromArgv("claude -p --model opus --no-session-persistence")).toBe("opus");
    expect(modelFromArgv("claude --model=claude-sonnet-5[1m]")).toBe("claude-sonnet-5[1m]");
  });

  test("first --model wins over one inside a later positional prompt", () => {
    expect(modelFromArgv("claude -p --model sonnet why did --model opus cost so much")).toBe("sonnet");
  });

  test("no flag", () => {
    expect(modelFromArgv("claude -p --output-format json")).toBeUndefined();
  });
});

describe("resolveAlias", () => {
  test("bare opus on a hand-rolled runner stays opus", () => {
    expect(resolveAlias("opus", IU)).toBe("opus");
  });

  test("`ca` pins every tier, so opus resolves to its Sonnet", () => {
    expect(resolveAlias("opus", { ...IU, ANTHROPIC_DEFAULT_OPUS_MODEL: "claude-sonnet-5[1m]" })).toBe(
      "claude-sonnet-5[1m]"
    );
  });

  test("full ids pass through", () => {
    expect(resolveAlias("DeepSeek-V4-Flash", IU)).toBe("DeepSeek-V4-Flash");
  });
});

describe("mainModel + isPremium — the block decision", () => {
  test("the incident: claude -p --model opus on IU", () => {
    expect(isPremium(mainModel({ env: IU, argv: "claude -p --model opus" }))).toBe(true);
  });

  test("argv wins over ANTHROPIC_MODEL and settings", () => {
    const env = { ...IU, ANTHROPIC_MODEL: "claude-opus-5-5" };
    expect(mainModel({ env, argv: "claude --model sonnet", fromSettings: "fable" })).toBe("sonnet");
  });

  test("a blanked ANTHROPIC_MODEL falls through to settings", () => {
    expect(mainModel({ env: { ...IU, ANTHROPIC_MODEL: "" }, argv: "claude -p", fromSettings: "fable" })).toBe("fable");
  });

  test("settings default fable with no flag is caught", () => {
    expect(isPremium(mainModel({ env: IU, argv: "claude -p", fromSettings: "fable" }))).toBe(true);
  });

  test("cdf, ca and unresolvable are allowed", () => {
    expect(isPremium(mainModel({ env: IU, argv: "claude --model DeepSeek-V4-Flash" }))).toBe(false);
    expect(isPremium(mainModel({ env: IU, argv: "claude --model claude-sonnet-5[1m]" }))).toBe(false);
    expect(isPremium(mainModel({ env: IU, argv: "claude -p" }))).toBe(false);
  });
});

describe("transcriptModel — the mid-session /model signal", () => {
  test("last assistant turn wins", async () => {
    const dir = await mkdtemp(join(tmpdir(), "iu-guard-"));
    const path = join(dir, "t.jsonl");
    const turn = (model: string) => JSON.stringify({ type: "assistant", message: { model } });
    await writeFile(path, [turn("claude-sonnet-5"), JSON.stringify({ type: "user" }), turn("claude-opus-5-5")].join("\n"));
    expect(transcriptModel(path)).toBe("claude-opus-5-5");
    await rm(dir, { recursive: true });
  });

  test("missing transcript is unresolved, not a throw", () => {
    expect(transcriptModel("/nonexistent/t.jsonl")).toBeUndefined();
    expect(transcriptModel(undefined)).toBeUndefined();
  });
});

describe("the hook process", () => {
  const HOOK = `${import.meta.dir}/iu-model-guard.ts`;
  // A HOME without settings.json and a PID that is no process: only env and stdin decide.
  const home = mkdtempSync(join(tmpdir(), "iu-guard-home-"));
  const run = (stdin: string, env: Record<string, string>) =>
    Bun.spawnSync([HOOK], {
      stdin: Buffer.from(stdin),
      stdout: "pipe",
      stderr: "pipe",
      env: { PATH: process.env.PATH!, HOME: home, CLAUDE_PID: "999999999", ...env },
    });
  const prompt = JSON.stringify({ hook_event_name: "UserPromptSubmit" });
  const worker = (model: string) => JSON.stringify({ hook_event_name: "PreToolUse", tool_name: "Agent", tool_input: { model } });

  test("a premium main model on a metered endpoint blocks the prompt", () => {
    const out = JSON.parse(run(prompt, { ...IU, ANTHROPIC_MODEL: "claude-opus-5-5" }).stdout.toString());
    expect(out.decision).toBe("block");
    expect(out.reason).toContain("claude-opus-5-5 on a metered endpoint is blocked");
  });

  test("a premium worker on a metered endpoint is denied", () => {
    const out = JSON.parse(run(worker("opus"), IU).stdout.toString()).hookSpecificOutput;
    expect(out.permissionDecision).toBe("deny");
    expect(out.permissionDecisionReason).toContain("A opus worker on a metered endpoint is blocked");
  });

  test("silent: Max, a cheap model, a cheap worker and a broken payload", () => {
    const quiet: [string, Record<string, string>][] = [
      [prompt, { ANTHROPIC_MODEL: "claude-opus-5-5" }],
      [worker("opus"), {}],
      [prompt, { ...IU, ANTHROPIC_MODEL: "claude-sonnet-5" }],
      [worker("sonnet"), IU],
      ["not json", IU],
    ];
    for (const [stdin, env] of quiet) {
      const r = run(stdin, env);
      expect([r.exitCode, r.stdout.toString()]).toEqual([0, ""]);
    }
  });
});
