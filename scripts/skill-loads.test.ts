import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, symlinkSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { scratchTmp } from "./lib/test-tmp.ts"
import { collect, loads } from "./skill-loads.ts"

scratchTmp("skill-loads")

const NOW = Date.parse("2026-12-27T12:00:00Z")
const DAY_MS = 24 * 3600 * 1000
const BODY = "FIXTURE-BODY-TEXT"

const load = (name: string, content: "text" | "string" = "text", extra: object = { type: "user", isMeta: true }) => {
  const text = `Base directory for this skill: /home/x/.claude/skills/${name}\n\n${BODY}`
  return JSON.stringify({ ...extra, message: { role: "user", content: content === "string" ? text : [{ type: "text", text }] } })
}

function fixture() {
  const home = mkdtempSync(join(tmpdir(), "skill-loads-home-"))
  const state = join(home, "state")
  const put = (path: string, lines: string[], ageDays = 0) => {
    const file = join(home, path)
    mkdirSync(join(file, ".."), { recursive: true })
    writeFileSync(file, lines.join("\n") + "\n")
    utimesSync(file, (NOW - ageDays * DAY_MS) / 1000, (NOW - ageDays * DAY_MS) / 1000)
  }
  const run = async (now = NOW) => {
    await collect({ state, home, now })
    return Object.fromEntries(loads({ state, now })!)
  }
  return { home, state, put, run }
}

describe("skill loads", () => {
  test("a load counts once through a symlinked directory and across two runs", async () => {
    const { home, put, run } = fixture()
    put(".claude/projects/secret-project/a.jsonl", [load("review")])
    put(".claude/projects/secret-project/a/subagents/agent-1.jsonl", [load("otel", "string")])
    mkdirSync(join(home, ".claude-me"))
    symlinkSync(join(home, ".claude", "projects"), join(home, ".claude-me", "projects"))
    expect(await run()).toEqual({ review: 1, otel: 1 })
    expect(await run()).toEqual({ review: 1, otel: 1 })
  })

  test("a grown transcript replaces its entry", async () => {
    const { put, run } = fixture()
    put(".claude/projects/p/a.jsonl", [load("review")])
    await run()
    put(".claude/projects/p/a.jsonl", [load("review"), load("review")])
    expect(await run()).toEqual({ review: 2 })
  })

  test("lines that only repeat the text are no load", async () => {
    const { put, run } = fixture()
    put(".claude/projects/p/a.jsonl", [
      load("a", "text", { type: "api-request-blob", isMeta: true }),
      load("b", "text", { type: "user" }),
      load("c", "text", { type: "attachment", isMeta: true }),
      '{"type":"user","isMeta":true,"message":{"content":"Base directory for this skill: /x/bundled/verify"}}',
      "Base directory for this skill: not json",
    ])
    expect(await run()).toEqual({})
  })

  test("a load older than 30 days is dropped", async () => {
    const { state, put, run } = fixture()
    put(".claude/projects/p/old.jsonl", [load("old")], 31)
    put(".claude/projects/p/kept.jsonl", [load("kept")], 20)
    expect(await run()).toEqual({ kept: 1 })
    // 11 days later the kept entry is 31 days old: loads() leaves it out before a run, the run removes it.
    expect(loads({ state, now: NOW + 11 * DAY_MS })!.size).toBe(0)
    await run(NOW + 11 * DAY_MS)
    expect(JSON.parse(readFileSync(join(state, "skill-loads.json"), "utf8")).transcripts).toEqual({})
  })

  test("the record holds no text of the transcript and no path", async () => {
    const { home, state, put, run } = fixture()
    put(".claude/projects/secret-project/a.jsonl", [load("review"), JSON.stringify({ type: "user", cwd: home, message: { content: BODY } })])
    await run()
    const record = readFileSync(join(state, "skill-loads.json"), "utf8")
    for (const leaked of [BODY, home, "secret-project", ".jsonl", "/"]) expect(record).not.toContain(leaked)
  })

  test("an unreadable transcript is reported and the others are still counted", async () => {
    const { home, state, put } = fixture()
    put(".claude/projects/p/a.jsonl", [load("review")])
    put(".claude/projects/p/locked.jsonl", [load("otel")])
    chmodSync(join(home, ".claude/projects/p/locked.jsonl"), 0o000)
    await expect(collect({ state, home, now: NOW })).rejects.toThrow("1 transcripts unreadable")
    expect(Object.fromEntries(loads({ state, now: NOW })!)).toEqual({ review: 1 })
  })

  test("no record is null, not an empty count", () => {
    expect(loads({ state: fixture().state })).toBeNull()
  })
})
