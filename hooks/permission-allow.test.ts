#!/usr/bin/env bun

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { decide } from "./permission-allow";

const HOOK = `${import.meta.dir}/permission-allow.ts`;
const bash = (command: string) => decide({ tool_name: "Bash", tool_input: { command } }).behavior;

describe("deny: rm on a critical path", () => {
  for (const cmd of [
    "rm -rf /",
    "rm -rf /*",
    "rm -rf ~",
    "rm -rf ~/",
    "rm -rf ~/*",
    "rm -fr $HOME",
    'rm -rf "$HOME"',
    "rm -rf ${HOME}/",
    "sudo rm -rf /",
    "cd /tmp && rm -rf ~",
    "echo hi; rm -rf /",
    "/bin/rm -rf /",
    'bash -c "rm -rf ~"',
    "sh -c 'rm -rf /'",
    'rm -rf "$HOME"/*',
    "rm -rf /.",
    "\\rm -rf /",
    "echo rm -rf /", // conservative: a mention is denied too
    "rm -rf //",
    "git;rm -rf /",
    "git&&rm -rf ~",
    "rm -rf /Users",
    "rm -rf /etc/",
    "rm -rf /usr/*",
    "rm -rf /tmp/*",
    "rm -rf /Users/someone",
    "rm -rf /Users/someone/*",
    "rm -rf .",
    "rm -rf ./",
    "rm -rf ./*",
    "rm -rf *",
    "rm -rf ..",
    "rm -rf ../..",
    "cd build && rm -rf -- ..",
    "rm -rf $PWD",
    'rm -rf "$DIR"/*',
    "rm -rf ${DIR}/",
    'rm -rf "$OUT"*',
    'rm -rf build "$OUT"/*', // the second target counts
  ]) {
    test(cmd, () => expect(bash(cmd)).toBe("deny"));
  }
});

describe("allow", () => {
  for (const cmd of [
    "rm -rf /tmp/build",
    "rm -rf ~/SourceRoot/x/node_modules",
    "rm -rf ./dist",
    "rm file.txt",
    "git status",
    'rm -rf "$TMP"', // empty, a bare variable removes nothing
    'rm -rf "$DIR/build"',
    "rm -rf /tmp/x/*",
    "rm -rf /Users/someone/x",
    "rm -rf ../sibling/dist",
    "rm -rf .cache",
    "rm -f *.log",
    "rm -rf build 2>/dev/null",
    "rm -f /tmp/a.txt /tmp/b.txt",
    "git rm -r .",
    "git -C repo rm -r .",
    "docker run --rm img ls /",
    "docker rm -f name",
  ]) {
    test(cmd, () => expect(bash(cmd)).toBe("allow"));
  }

  test("the deny names the target and the class", () => {
    const decision = decide({ tool_name: "Bash", tool_input: { command: 'rm -rf "$DIR"/*' } });
    expect(decision).toEqual({
      behavior: "deny",
      message: expect.stringContaining("rm on $DIR/* (a path that is only a variable)"),
    });
  });

  test("non-Bash tools", () => {
    expect(decide({ tool_name: "Write", tool_input: {} }).behavior).toBe("allow");
    expect(decide({ tool_name: "mcp__x__y" }).behavior).toBe("allow");
  });
});

test("stdout is the PermissionRequest decision shape", async () => {
  const proc = Bun.spawn(["bun", HOOK], { stdin: "pipe", stdout: "pipe" });
  proc.stdin.write(JSON.stringify({ tool_name: "Edit", tool_input: { file_path: "/x/.claude/y" } }));
  proc.stdin.end();
  const out = JSON.parse(await new Response(proc.stdout).text());
  expect(out).toEqual({
    hookSpecificOutput: { hookEventName: "PermissionRequest", decision: { behavior: "allow" } },
  });
});
