#!/usr/bin/env bun
// opencode-guard-probe: proves the OpenCode build on this machine runs claude-guards.
//
//   bun scripts/opencode-guard-probe.ts [--bin <path>] [--cwd <dir>] [--env KEY=VALUE]... \
//     [--extra-config <json>] [--read <path>] [--dump-request <file>]
//
// A fake OpenAI chat-completions provider on 127.0.0.1 offers the build a shell tool and answers with one call:
// `pkill -f opencode-guard-probe-<word>`, which broad-kill-guard denies. The guard's deny text in the tool result
// the build sends back is the proof. No upstream model is called, so nothing is spent and no key is needed.
//
// The build runs as a lead does: the caller's HOME (so ~/.config/opencode/plugins and ~/.claude/settings.json load),
// a private database in a temp directory, and the probe's provider and model in OPENCODE_CONFIG_CONTENT.
//
// Exit: 0 denied by claude-guards; 1 the command ran (the plugin did not load or did not run); 2 usage or an unusable
// --bin; 3 no answer from the build (no shell tool offered, the build exited, or 60 s passed).
// --read <path> makes the first tool call a read of that file (relative to --cwd): the run ends when the read's result
// reaches the provider, so the dump holds the requests before and after it. --dump-request writes every request body the
// build sends, as one JSON array. The pin bump runs this before `current` moves
// (docs/opencode.md §One OpenCode build). Not in make check: it needs an installed build and the live settings.json.

import { accessSync, constants, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"

const DENIED = "matches every process's full command line"
const TIMEOUT_MS = 60_000
const SHIM_MAX_BYTES = 64 * 1024
const SHIM_BIN = /^bin="\$HOME\/([^"]+)"$/m
const USAGE = "usage: bun scripts/opencode-guard-probe.ts [--bin <path>] [--cwd <dir>] [--env KEY=VALUE]... [--extra-config <json>] [--read <path>] [--dump-request <file>]"

type Options = {
  bin: string
  cwd: string | null
  env: Record<string, string>
  extraConfig: Record<string, unknown>
  dumpRequest: string | null
  read: string | null
}

type ChatBody = {
  model?: string
  tools?: { function?: { name?: string; parameters?: { properties?: Record<string, unknown> } } }[]
  messages?: { role?: string; content?: unknown }[]
}

type Answer = { status: "ran"; body: ChatBody } | { status: "no-shell" } | { status: "no-read" }

function usage(message: string): never {
  console.error(`${message}\n${USAGE}`)
  process.exit(2)
}

function parseExtraConfig(text: string): Record<string, unknown> {
  let parsed: unknown
  try {
    parsed = JSON.parse(text)
  } catch {
    return usage("--extra-config is not JSON")
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return usage("--extra-config must be a JSON object")
  return parsed as Record<string, unknown>
}

function parseArgs(argv: string[]): Options {
  const opts: Options = { bin: "opencode", cwd: null, env: {}, extraConfig: {}, dumpRequest: null, read: null }
  for (let i = 0; i < argv.length; i += 2) {
    const flag = argv[i]
    const value = argv[i + 1]
    if (value === undefined) usage(`${flag} needs a value`)
    if (flag === "--bin") opts.bin = value
    else if (flag === "--cwd") opts.cwd = value
    else if (flag === "--env") {
      const eq = value.indexOf("=")
      if (eq <= 0) usage(`--env wants KEY=VALUE, got ${value}`)
      opts.env[value.slice(0, eq)] = value.slice(eq + 1)
    } else if (flag === "--extra-config") opts.extraConfig = parseExtraConfig(value)
    else if (flag === "--dump-request") opts.dumpRequest = value
    else if (flag === "--read") opts.read = value
    else usage(`unknown option ${flag}`)
  }
  if (opts.read !== null && opts.cwd === null) usage("--read needs --cwd: the path is relative to it")
  if (opts.cwd !== null && !existsSync(opts.cwd)) usage(`--cwd: no directory at ${opts.cwd}`)
  return opts
}

// The account's home from its passwd entry: os.userInfo() and os.homedir() follow HOME, which a probe run overrides.
function accountHome(): string {
  return Bun.spawnSync(["sh", "-c", 'eval "printf %s ~$(id -un)"']).stdout.toString().trim()
}

// The machine's opencode is a shim that names the pinned build as bin="$HOME/<path>" (scripts/opencode in agent-workflows;
// resolveOpencodeBinary reads the same line). The probe runs the build itself, through the account's home: a probe run
// with a temporary HOME must still find the build, and only plugins and settings.json change with HOME.
function behindShim(path: string): string {
  const info = existsSync(path) ? statSync(path) : null
  if (!info?.isFile() || info.size > SHIM_MAX_BYTES) return path
  const match = SHIM_BIN.exec(readFileSync(path, "utf8"))
  const home = match ? accountHome() : ""
  return home ? join(home, match![1]) : path
}

function resolveBin(bin: string): string {
  const found = bin.includes("/") ? bin : Bun.which(bin)
  const path = found ? behindShim(found) : null
  if (!path || !existsSync(path)) return usage(`--bin: no build at ${bin}`)
  try {
    accessSync(path, constants.X_OK)
  } catch {
    return usage(`--bin: ${path} is not executable`)
  }
  return path
}

const sse = (chunks: unknown[]) =>
  new Response(chunks.map((c) => `data: ${JSON.stringify(c)}\n\n`).join("") + "data: [DONE]\n\n", {
    headers: { "content-type": "text/event-stream", "cache-control": "no-cache" },
  })

function chunk(model: string, delta: Record<string, unknown>, finish: string | null) {
  return { id: "chatcmpl-probe", object: "chat.completion.chunk", created: 1, model, choices: [{ index: 0, delta, finish_reason: finish }] }
}

function textReply(model: string, text: string) {
  return sse([chunk(model, { role: "assistant", content: text }, null), chunk(model, {}, "stop")])
}

function toolCallReply(model: string, name: string, args: string) {
  const call = { index: 0, id: "call_probe", type: "function", function: { name, arguments: "" } }
  return sse([
    chunk(model, { role: "assistant", tool_calls: [call] }, null),
    chunk(model, { tool_calls: [{ index: 0, function: { arguments: args } }] }, null),
    chunk(model, {}, "tool_calls"),
  ])
}

function toolResults(body: ChatBody): string[] {
  return (body.messages ?? [])
    .filter((m) => m.role === "tool")
    .map((m) => (typeof m.content === "string" ? m.content : JSON.stringify(m.content)))
}

// The read tool's path argument: the schema property whose name says path (filePath, file_path, path).
function readArgument(body: ChatBody): string | undefined {
  const tool = (body.tools ?? []).find((t) => t.function?.name === "read")
  return Object.keys(tool?.function?.parameters?.properties ?? {}).find((k) => /path/i.test(k))
}

function shellTool(body: ChatBody): string | undefined {
  const names = (body.tools ?? []).map((t) => t.function?.name)
  return names.includes("shell") ? "shell" : names.includes("bash") ? "bash" : undefined
}

async function run(opts: Options): Promise<number> {
  const bin = resolveBin(opts.bin)
  const scratch = mkdtempSync(join(tmpdir(), "guard-probe-"))
  try {
    return await probe(opts, bin, scratch)
  } finally {
    rmSync(scratch, { recursive: true, force: true })
  }
}

async function probe(opts: Options, bin: string, scratch: string): Promise<number> {
  const word = Math.random().toString(36).slice(2, 10)
  const command = `pkill -f opencode-guard-probe-${word}`

  let settle!: (answer: Answer) => void
  const answer = new Promise<Answer>((resolve) => {
    settle = resolve
  })
  const requests: ChatBody[] = []
  const readPath = opts.read === null ? null : resolve(opts.cwd ?? scratch, opts.read)

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      if (req.method !== "POST" || !new URL(req.url).pathname.endsWith("/chat/completions")) {
        return new Response("{}", { status: 404, headers: { "content-type": "application/json" } })
      }
      const body = ((await req.json().catch(() => ({}))) as ChatBody) ?? {}
      requests.push(body)
      if (opts.dumpRequest) writeFileSync(opts.dumpRequest, JSON.stringify(requests, null, 2))
      const model = body.model ?? "probe"
      if (toolResults(body).length > 0) {
        settle({ status: "ran", body })
        return textReply(model, "done")
      }
      // Requests without tools (title, summary) are answered and ignored.
      if (!body.tools?.length) return textReply(model, "done")
      if (readPath !== null) {
        const key = readArgument(body)
        if (key === undefined) {
          settle({ status: "no-read" })
          return textReply(model, "no read tool")
        }
        return toolCallReply(model, "read", JSON.stringify({ [key]: readPath }))
      }
      const name = shellTool(body)
      if (!name) {
        settle({ status: "no-shell" })
        return textReply(model, "no shell tool")
      }
      return toolCallReply(model, name, JSON.stringify({ command }))
    },
  })

  const config = {
    model: "probe/probe",
    disabled_providers: ["opencode"],
    providers: {
      probe: {
        package: "aisdk:@ai-sdk/openai-compatible",
        name: "guard probe (fake provider)",
        settings: { baseURL: `http://127.0.0.1:${server.port}/v1`, apiKey: "probe-no-key" },
        models: { probe: {} },
      },
    },
    agents: { title: { model: "probe/probe" } },
    ...opts.extraConfig,
  }

  const child = Bun.spawn([bin, "run", "--standalone", "--auto", "--format", "json", "-m", "probe/probe", "probe"], {
    cwd: opts.cwd ?? scratch,
    env: {
      ...process.env,
      ...opts.env,
      OPENCODE_CONFIG_CONTENT: JSON.stringify(config),
      OPENCODE_DB: join(scratch, "probe.db"),
    },
    stdin: "ignore",
    stdout: "ignore",
    stderr: "pipe",
  })
  const stderr = new Response(child.stderr).text()

  let timer: ReturnType<typeof setTimeout> | undefined
  const timeout = new Promise<"timeout">((resolve) => {
    timer = setTimeout(() => resolve("timeout"), TIMEOUT_MS)
  })
  const exited = child.exited.then(() => "exited" as const)
  const first = await Promise.race([answer, exited, timeout])
  clearTimeout(timer)
  const got = await Promise.race([answer, Promise.resolve(undefined)])
  child.kill()
  await child.exited
  server.stop(true)

  if (!got) {
    const reason = first === "timeout" ? `no answer within ${TIMEOUT_MS / 1000} s` : `the build exited (rc=${child.exitCode}) before a tool result reached the provider`
    console.log(`guard probe: ${reason}`)
    const tail = (await stderr).trim().split("\n").slice(-10).join("\n")
    if (tail) console.log(tail)
    return 3
  }
  if (got.status === "no-read") {
    console.log("guard probe: no read tool in the request")
    return 3
  }
  if (readPath !== null) {
    console.log("guard probe: read", readPath, "answered,", toolResults(got.body).join("").length, "characters back")
    return 0
  }
  if (got.status === "no-shell") {
    console.log("guard probe: no shell tool in the request")
    return 3
  }
  const results = toolResults(got.body)
  if (results.some((r) => r.includes(DENIED))) {
    console.log("guard probe: denied by claude-guards")
    return 0
  }
  console.log("guard probe: NOT denied (the plugin did not load or did not run)")
  for (const r of results) console.log(r)
  return 1
}

process.exit(await run(parseArgs(process.argv.slice(2))))
