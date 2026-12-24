import { afterAll, beforeEach, describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { check, defaultBase, events, readPin, type Config, type FetchText } from "./ui-sdk-watch.ts"
import { scratchTmp } from "./lib/test-tmp.ts"

scratchTmp("ui-sdk")

const REGISTRY = "https://registry.test/@ui-sdk/react"
const SHADCN = "https://shadcn.test/config.ts"

const shadcnWithBase = (base: string) =>
  ["import type { Config } from \"./types\"", "", "export const DEFAULT_CONFIG: Config = {", "  style: \"new-york\",", `  base: "${base}",`, "  rsc: true,", "}", ""].join("\n")

let dir: string
let config: Config
let factoryLog: string
let refuseFlag: string
let latest: string
let shadcn: string

const fetchText: FetchText = async (url) => {
  if (url === REGISTRY) return JSON.stringify({ "dist-tags": { latest } })
  if (url === SHADCN) return shadcn
  throw new Error(`unexpected url ${url}`)
}

// Each factory call is a block: "CALL", then its arguments one per line.
function signalCalls(): { repo: string; title: string }[] {
  if (!existsSync(factoryLog)) return []
  return readFileSync(factoryLog, "utf8")
    .split("CALL\n")
    .filter(Boolean)
    .map((block) => {
      const args = block.split("\n")
      return { repo: args[args.indexOf("--repo") + 1]!, title: args[args.indexOf("--title") + 1]! }
    })
}

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "ui-sdk-watch-"))
  factoryLog = join(dir, "calls.log")
  refuseFlag = join(dir, "refuse")
  const factory = join(dir, "factory")
  writeFileSync(
    factory,
    ["#!/bin/bash", `{ printf 'CALL\\n'; for a in "$@"; do printf '%s\\n' "$a"; done; } >> "${factoryLog}"`, `if [ -e "${refuseFlag}" ]; then echo refused >&2; exit 2; fi`, "exit 0", ""].join("\n"),
  )
  chmodSync(factory, 0o755)
  latest = "0.1.0-beta.25"
  shadcn = shadcnWithBase("base")
  config = {
    stateDir: join(dir, "state"),
    factory,
    packageJson: join(dir, "package.json"),
    registryUrl: REGISTRY,
    shadcnUrl: SHADCN,
    now: new Date("2026-12-21T06:30:00Z"),
  }
})

afterAll(() => {
  if (dir) rmSync(dir, { recursive: true, force: true })
})

const baseline = async () => expect(await check(config, fetchText)).toBe(0)
const writePkg = (deps: Record<string, string>) => writeFileSync(config.packageJson, JSON.stringify({ dependencies: deps }))

describe("the first run", () => {
  test("records the baseline and files nothing, even when a trigger already holds", async () => {
    latest = "1.0.0"
    shadcn = shadcnWithBase("ui-sdk")
    await baseline()
    expect(signalCalls()).toEqual([])
    expect(existsSync(join(config.stateDir, "state.json"))).toBe(true)
  })

  test("a trigger that already holds at the baseline files on the next run", async () => {
    latest = "1.0.0"
    await baseline()
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls().map((c) => c.title)).toEqual(["UI SDK 1.0 trigger: latest is 1.0.0"])
  })
})

describe("the watch", () => {
  test("no change files nothing", async () => {
    await baseline()
    await check(config, fetchText)
    expect(signalCalls()).toEqual([])
  })

  test("latest losing its prerelease part is the 1.0 trigger", async () => {
    await baseline()
    latest = "1.0.0"
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls()).toEqual([{ repo: "basalt-ui", title: "UI SDK 1.0 trigger: latest is 1.0.0" }])
  })

  test("shadcn's default base becoming ui-sdk is the shadcn trigger", async () => {
    await baseline()
    shadcn = shadcnWithBase("ui-sdk")
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls()).toEqual([{ repo: "basalt-ui", title: "shadcn default trigger: DEFAULT_CONFIG base is ui-sdk" }])
  })

  test("a moved tag is signalled once a pin exists", async () => {
    writePkg({ "@ui-sdk/react": "0.1.0-beta.25" })
    await baseline()
    latest = "0.1.0-beta.26"
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls()).toEqual([{ repo: "basalt-ui", title: "UI SDK moved from 0.1.0-beta.25 to 0.1.0-beta.26" }])
  })

  test("no pin, so a moved tag files nothing during the beta", async () => {
    await baseline()
    latest = "0.1.0-beta.26"
    await check(config, fetchText)
    expect(signalCalls()).toEqual([])
  })

  test("a range in package.json is no pin", async () => {
    writePkg({ "@ui-sdk/react": "^0.1.0-beta.25" })
    await baseline()
    latest = "0.1.0-beta.26"
    await check(config, fetchText)
    expect(signalCalls()).toEqual([])
  })

  test("the same event seen twice files once", async () => {
    await baseline()
    latest = "1.0.0"
    await check(config, fetchText)
    await check(config, fetchText)
    expect(signalCalls().map((c) => c.title)).toEqual(["UI SDK 1.0 trigger: latest is 1.0.0"])
  })

  test("a shape that moved fails the run and files nothing", async () => {
    await baseline()
    shadcn = "export const config = { base: \"ui-sdk\" }\n"
    await expect(check(config, fetchText)).rejects.toThrow(/DEFAULT_CONFIG/)
    expect(signalCalls()).toEqual([])
  })

  test("a refused signal fails the run, and the next run files it", async () => {
    await baseline()
    latest = "1.0.0"
    writeFileSync(refuseFlag, "")
    expect(await check(config, fetchText)).toBe(1)
    rmSync(refuseFlag)
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls().length).toBe(2)
    expect(await check(config, fetchText)).toBe(0)
    expect(signalCalls().length).toBe(2)
  })
})

describe("the readers", () => {
  test("defaultBase reads the DEFAULT_CONFIG object's base", () => {
    expect(defaultBase(shadcnWithBase("ui-sdk"))).toBe("ui-sdk")
  })

  test("defaultBase throws without DEFAULT_CONFIG or without a base in it", () => {
    expect(() => defaultBase("export const x = {}\n")).toThrow(/no DEFAULT_CONFIG/)
    expect(() => defaultBase("export const DEFAULT_CONFIG = {\n  style: 1,\n}\n")).toThrow(/no string base/)
  })

  test("readPin takes an exact version and nothing else", () => {
    writePkg({ "@ui-sdk/react": "0.1.0-beta.25" })
    expect(readPin(config.packageJson)).toBe("0.1.0-beta.25")
    writePkg({ "@ui-sdk/react": "~0.1.0" })
    expect(readPin(config.packageJson)).toBeNull()
    expect(readPin(join(dir, "absent.json"))).toBeNull()
  })

  test("events holds the three triggers that apply", () => {
    const titles = events({ latest: "1.0.0", base: "ui-sdk", pin: "0.1.0-beta.25" }).map((e) => e.title)
    expect(titles).toEqual([
      "UI SDK 1.0 trigger: latest is 1.0.0",
      "shadcn default trigger: DEFAULT_CONFIG base is ui-sdk",
      "UI SDK moved from 0.1.0-beta.25 to 1.0.0",
    ])
    expect(events({ latest: "0.1.0-beta.25", base: "base", pin: null })).toEqual([])
  })
})
