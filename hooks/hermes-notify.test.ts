import { afterAll, beforeEach, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { buildNotice, notify, type Deps } from "./hermes-notify"

const root = mkdtempSync(join(tmpdir(), "hermes-notify-"))
afterAll(() => rmSync(root, { recursive: true, force: true }))

const HERMES = { RD_STARTED_BY: "hermes", FACTORY_SESSION: "myrepo-w1" }
let n = 0
let stateDir: string
let posts: { url: string; init: RequestInit }[]
let clock: number
let status: number

function deps(): Deps {
  return {
    now: () => clock,
    stateDir,
    secret: async (ref) => (ref.endsWith("url") ? "http://iris.example" : "tok-example"),
    fetch: async (url, init) => {
      posts.push({ url, init })
      return new Response("{}", { status })
    },
  }
}

beforeEach(() => {
  stateDir = join(root, `state-${n++}`)
  posts = []
  clock = 1_000_000
  status = 200
})

test("no marker: no post", async () => {
  expect(await notify({ session_id: "s1", hook_event_name: "Stop" }, { FACTORY_SESSION: "x" }, deps())).toBe(false)
  expect(await notify({ session_id: "s1", hook_event_name: "Stop" }, { RD_STARTED_BY: "owner" }, deps())).toBe(false)
  expect(posts).toHaveLength(0)
})

test("Stop posts kind waits with the route's shape", async () => {
  expect(await notify({ session_id: "s1", hook_event_name: "Stop" }, HERMES, deps())).toBe(true)
  expect(posts).toHaveLength(1)
  const { url, init } = posts[0]
  expect(url).toBe("http://iris.example/v1/notify")
  expect(init.method).toBe("POST")
  expect(init.headers).toEqual({ authorization: "Bearer tok-example", "content-type": "application/json" })
  expect(JSON.parse(init.body as string)).toEqual({
    title: "myrepo-w1 waits for you",
    body: "The session waits for you.",
    key: "hermes:myrepo-w1:waits",
  })
})

test("Stop sends the last 200 characters of the final message", () => {
  const final = "x".repeat(300) + "END"
  const notice = buildNotice({ hook_event_name: "Stop", last_assistant_message: final }, HERMES)!
  expect(notice.body).toBe("x".repeat(197) + "END")
})

test("a final message ending in a question keeps the question", () => {
  const question = "Shall I continue with the migration?"
  const final = "Some long context. ".repeat(20) + question
  const notice = buildNotice({ hook_event_name: "Stop", last_assistant_message: final }, HERMES)!
  expect(notice.body.endsWith(question)).toBe(true)
  expect(Array.from(notice.body)).toHaveLength(200)
})

test("a surrogate pair at the tail cut is never split", () => {
  const notice = buildNotice({ hook_event_name: "Stop", last_assistant_message: "a" + "😀".repeat(201) }, HERMES)!
  expect(notice.body).toBe("😀".repeat(200))
})

test("Notification posts needs-you with the message cut to 200 characters", async () => {
  const message = "x".repeat(300)
  await notify({ session_id: "s1", hook_event_name: "Notification", message }, HERMES, deps())
  const body = JSON.parse(posts[0].init.body as string)
  expect(body.title).toBe("myrepo-w1 needs you")
  expect(body.body).toBe("x".repeat(200))
  expect(body.key).toBe("hermes:myrepo-w1:needs-you")
})

test("the payload carries nothing beyond title, body and key", () => {
  const notice = buildNotice(
    { session_id: "s1", hook_event_name: "Stop", message: "m", transcript_path: "/t" } as never,
    HERMES,
  )
  expect(Object.keys(notice!).sort()).toEqual(["body", "key", "title"])
})

test("a second Stop of the session within 120 s posts nothing; after 120 s it does", async () => {
  const stop = { session_id: "s1", hook_event_name: "Stop" }
  await notify(stop, HERMES, deps())
  clock += 119_000
  expect(await notify(stop, HERMES, deps())).toBe(false)
  expect(await notify({ session_id: "s2", hook_event_name: "Stop" }, HERMES, deps())).toBe(true)
  expect(await notify({ session_id: "s1", hook_event_name: "Notification", message: "m" }, HERMES, deps())).toBe(true)
  clock += 2_000
  expect(await notify(stop, HERMES, deps())).toBe(true)
  expect(posts).toHaveLength(4)
})

test("a rejected post throws and leaves no debounce stamp", async () => {
  status = 503
  await expect(notify({ session_id: "s1", hook_event_name: "Stop" }, HERMES, deps())).rejects.toThrow("503")
  expect(existsSync(stateDir) ? readdirSync(stateDir) : []).toEqual([])
})

test("unrelated events and a surrogate pair at the cut", async () => {
  expect(await notify({ session_id: "s1", hook_event_name: "SessionStart" }, HERMES, deps())).toBe(false)
  const emoji = "😀".repeat(150)
  const notice = buildNotice({ hook_event_name: "Notification", message: emoji }, HERMES)!
  expect(Array.from(notice.body)).toHaveLength(150)
  const long = buildNotice({ hook_event_name: "Notification", message: emoji + emoji }, HERMES)!
  expect(Array.from(long.body)).toHaveLength(200)
})

test("the hook process exits 0 when the secret read fails", () => {
  const fake = join(root, "secrets-run")
  writeFileSync(fake, "#!/bin/sh\necho nope >&2\nexit 1\n")
  chmodSync(fake, 0o755)
  const r = Bun.spawnSync(["bun", join(import.meta.dir, "hermes-notify.ts")], {
    env: { PATH: process.env.PATH ?? "", ...HERMES, SECRETS_RUN_BIN: fake, HERMES_NOTIFY_DIR: join(root, "proc") },
    stdin: new TextEncoder().encode(JSON.stringify({ session_id: "s1", hook_event_name: "Stop" })),
    stdout: "pipe", stderr: "pipe",
  })
  expect(r.exitCode).toBe(0)
  expect(r.stderr.toString()).toContain("hermes-notify hook error")
})

test("the hook process does nothing without the marker, even with a broken secrets-run", () => {
  const r = Bun.spawnSync(["bun", join(import.meta.dir, "hermes-notify.ts")], {
    env: { PATH: process.env.PATH ?? "", SECRETS_RUN_BIN: "/nonexistent" },
    stdin: new TextEncoder().encode("not json"),
    stdout: "pipe", stderr: "pipe",
  })
  expect(r.exitCode).toBe(0)
})
