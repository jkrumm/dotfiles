#!/usr/bin/env bun

/**
 * bash-guard — the one PreToolUse hook of a Bash call. Runs the guards in order in this
 * process: the first deny wins with that guard's own message; test-slot, last, may rewrite
 * the command. A guard that throws blocks the call. A crash outside that (a bad import or
 * payload) exits non-zero, which `onFailure: "block"` turns into a block too.
 * Each guard keeps its own entry, for its tests and (herdr-core-guard) the Write|Edit hook.
 */
import { check as broadKill } from "./broad-kill-guard.ts";
import { check as dockerMakefile } from "./docker-makefile.ts";
import { check as herdrCore } from "./herdr-core-guard.ts";
import { check as launchdEnv } from "./launchd-env-guard.ts";
import { check as protectBranches } from "./protect-branches.ts";
import { check as reviewBypass } from "./review-bypass-guard.ts";
import { check as testSlot } from "./test-slot.ts";

export interface Payload {
  tool_name: string;
  tool_input?: { command?: string; [key: string]: unknown };
  cwd?: string;
  session_id?: string;
}

export type Guard = [name: string, check: (input: Payload) => string | null | Promise<string | null>];

export const GUARDS: Guard[] = [
  ["protect-branches", protectBranches],
  ["docker-makefile", dockerMakefile],
  ["broad-kill-guard", broadKill],
  ["review-bypass-guard", reviewBypass],
  ["herdr-core-guard", herdrCore],
  ["launchd-env-guard", launchdEnv],
];

const denial = (reason: string) => ({ hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: reason });

/** The `hookSpecificOutput` for a call, or null when it passes untouched. */
export async function judge(input: Payload, guards: Guard[] = GUARDS): Promise<Record<string, unknown> | null> {
  for (const [name, check] of guards) {
    try {
      const reason = await check(input);
      if (reason) return denial(reason);
    } catch (err) {
      return denial(`bash-guard: ${name} crashed — call blocked. Repair hooks/${name}.ts with the Edit tool. ${String(err).slice(0, 300)}`);
    }
  }
  return testSlot(input);
}

if (import.meta.main) {
  const output = await judge(JSON.parse(await Bun.stdin.text()));
  if (output) process.stdout.write(JSON.stringify({ hookSpecificOutput: output }));
}
