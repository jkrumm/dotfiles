#!/usr/bin/env bun

/** Tests for the Bash dispatcher. The guards' own process tests also run through it (`make hooks-test`). */

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { GUARDS, type Guard, judge } from "./bash-guard";

const HOOK = `${import.meta.dir}/bash-guard.ts`;
const bash = (command: string) => ({ tool_name: "Bash", tool_input: { command } });

describe("judge", () => {
  test("runs the guards in the order they held in the settings", () => {
    expect(GUARDS.map(([name]) => name)).toEqual([
      "protect-branches",
      "docker-makefile",
      "broad-kill-guard",
      "review-bypass-guard",
      "herdr-core-guard",
      "launchd-env-guard",
    ]);
  });

  test("the first deny wins with its own message and later guards do not run", async () => {
    const seen: string[] = [];
    const guard = (name: string, reason: string | null): Guard => [name, () => (seen.push(name), reason)];
    const out = await judge(bash("ls"), [guard("a", null), guard("b", "b says no"), guard("c", "c says no")]);
    expect(out).toMatchObject({ permissionDecision: "deny", permissionDecisionReason: "b says no" });
    expect(seen).toEqual(["a", "b"]);
  });

  test("a guard that throws blocks and names itself", async () => {
    const broken: Guard = [
      "broken-guard",
      () => {
        throw new Error("boom");
      },
    ];
    const out = await judge(bash("ls"), [broken]);
    expect(out?.permissionDecision).toBe("deny");
    expect(out?.permissionDecisionReason).toMatch(/broken-guard crashed — call blocked.*boom/);
  });

  test("a command two guards deny answers with the first one's message", async () => {
    const out = await judge(bash("pkill -f x; hc server restart"));
    expect(out?.permissionDecisionReason).toMatch(/full command line/);
  });

  test("an allowed command passes untouched", async () => {
    expect(await judge(bash("ls -la"))).toBeNull();
  });
});

describe("hook process", () => {
  const run = (stdin: string) => Bun.spawnSync([HOOK], { stdin: Buffer.from(stdin), stdout: "pipe", stderr: "pipe" });

  test("is executable and answers in the PreToolUse shape", () => {
    const r = run(JSON.stringify(bash("launchctl setenv A b")));
    expect(r.exitCode).toBe(0);
    expect(JSON.parse(r.stdout.toString()).hookSpecificOutput).toMatchObject({ hookEventName: "PreToolUse", permissionDecision: "deny" });
  });

  test("a payload it cannot read exits non-zero, which onFailure blocks", () => {
    expect(run("not json").exitCode).not.toBe(0);
  });

  test("the settings template runs it as the only Bash hook, blocking on failure", async () => {
    const settings = await Bun.file(`${import.meta.dir}/../config/settings.template.json`).json();
    const hooks = settings.hooks.PreToolUse.filter((g: { matcher: string }) => g.matcher === "Bash").flatMap((g: { hooks: unknown[] }) => g.hooks);
    expect(hooks).toEqual([{ type: "command", command: "~/.claude/hooks/bash-guard.ts", onFailure: "block" }]);
  });
});
