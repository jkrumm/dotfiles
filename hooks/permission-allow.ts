#!/usr/bin/env bun

/**
 * PermissionRequest hook: answer every permission dialog that survives
 * `bypassPermissions`, so an unattended session never waits on a human.
 *
 * Permission is pre-granted on these machines (global CLAUDE.md); the dialogs
 * that still appear under bypass (an `ask` rule, a protected path, a tool that
 * wants confirmation) only stall a session nobody is watching. The real
 * guards are PreToolUse denies (protect-branches, broad-kill-guard,
 * review-bypass-guard, …) and `permissions.deny`, which run before this and
 * win over an allow.
 *
 * One exception stays a stop: `rm` aimed at a critical path is irreversible
 * loss, and an empty variable is enough to cause it. Claude Code alone would
 * refuse these after a two-minute wait; this hook denies them at once with a
 * rewrite hint. Every other command is approved.
 *
 * Not reachable from a hook (Claude Code's own limits): MCP tools that require
 * user interaction, MCP elicitation, `AskUserQuestion` (denied in settings).
 */

interface HookInput {
  tool_name?: string;
  tool_input?: { command?: string; [key: string]: unknown };
}

/**
 * Every `rm` call in a command, with its arguments up to the next separator.
 * Read on the command with quotes and backslashes removed, so `bash -c "rm -rf ~"`,
 * `rm -rf "$DIR"/*` and `\rm -rf /` read like the plain form; `rm` may follow a
 * path (`/bin/rm`) as well as a separator. `git rm` is git's own verb and passes.
 */
const RM_CALL = /(?<!\bgit\s*)(?:^|[\s;&|(\/`])rm\s+([^;&|)`\n]*)/g;

/** What may follow a critical base and still mean the whole of it: `/`, `/*`, `/.`, `*`. */
const WHOLE = String.raw`(?:\/|\/\*|\/\.|\*)`;

/**
 * A target is critical when it is the path itself or everything in it, so
 * `rm -rf /tmp/x`, `rm -rf ~/x`, `rm -rf ./dist` and `rm -rf "$DIR/build"` stay allowed.
 * A bare variable passes: empty, it removes nothing. A variable followed by
 * `/` or `/*` does not: empty, it is the root.
 */
const CRITICAL: Array<[RegExp, string]> = [
  [/^\/(?:\*|\.)?$/, "the root directory"],
  [new RegExp(`^(?:~|\\$HOME|\\$\\{HOME\\})${WHOLE}?$`), "the home directory"],
  [new RegExp(`^\\/(?:Users|home)\\/[^\\/*]+${WHOLE}?$`), "a home directory"],
  [new RegExp(`^\\/[^\\/*]+${WHOLE}?$`), "a top-level directory"],
  [/^(?:\.{1,2}(?:\/\.\.)*(?:\/|\/\*|\/\.)?|\*)$/, "the working directory or a parent"],
  [new RegExp(`^(?:\\$PWD|\\$\\{PWD\\})${WHOLE}?$`), "the working directory"],
  [new RegExp(`^(?:\\$\\w+|\\$\\{\\w+\\})${WHOLE}$`), "a path that is only a variable"],
];

function criticalTarget(command: string): { target: string; what: string } | undefined {
  for (const call of command.replace(/['"\\]/g, "").matchAll(RM_CALL)) {
    for (const target of (call[1] ?? "").split(/\s+/)) {
      if (!target || target.startsWith("-")) continue;
      const hit = CRITICAL.find(([pattern]) => pattern.test(target));
      if (hit) return { target, what: hit[1] };
    }
  }
  return undefined;
}

export function decide(input: HookInput): { behavior: "allow" } | { behavior: "deny"; message: string } {
  const critical = input.tool_name === "Bash" ? criticalTarget(input.tool_input?.command ?? "") : undefined;
  if (critical) {
    return {
      behavior: "deny",
      message: `rm on ${critical.target} (${critical.what}) is never run unattended. Delete the specific paths you created instead: name each one, with any variable written out.`,
    };
  }
  return { behavior: "allow" };
}

if (import.meta.main) {
  const input: HookInput = JSON.parse(await Bun.stdin.text());
  process.stdout.write(
    JSON.stringify({
      hookSpecificOutput: { hookEventName: "PermissionRequest", decision: decide(input) },
    }),
  );
}
