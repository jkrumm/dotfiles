import { describe, expect, test, setDefaultTimeout } from "bun:test"
setDefaultTimeout(30_000)
import { DEFAULT_ENDPOINT, DURATION_BOUNDARIES, type JobRun, metricsBody, otlpEndpoint, traceBody } from "./otlp-job.ts"

const RUN: JobRun = { label: "com.jkrumm.x", owner: "dotfiles", rc: 0, failed: false, timedOut: false, hostOverloaded: false, started: 1000, finished: 1700, version: "0123456789abcdef" }
const span = (run: Partial<JobRun> = {}) => traceBody({ ...RUN, ...run }).resourceSpans[0].scopeSpans[0].spans[0]
const metrics = (run: Partial<JobRun> = {}) => metricsBody({ ...RUN, ...run }).resourceMetrics[0].scopeMetrics[0].metrics
const attrs = (list: { key: string; value: object }[]) => Object.fromEntries(list.map((a) => [a.key, Object.values(a.value)[0]]))

describe("traceBody", () => {
  test("one internal span named job.<label> with hex ids, times in nanoseconds and the job attributes", () => {
    const s = span()
    expect([s.name, s.kind, s.startTimeUnixNano, s.endTimeUnixNano]).toEqual(["job.com.jkrumm.x", 1, "1000000000", "1700000000"])
    expect(s.traceId).toMatch(/^[0-9a-f]{32}$/)
    expect(s.spanId).toMatch(/^[0-9a-f]{16}$/)
    expect(span().traceId).not.toBe(s.traceId)
    expect(attrs(s.attributes)).toEqual({ job: "com.jkrumm.x", "job.owner": "dotfiles", "job.rc": "0", "job.timed_out": false, "job.host_overloaded": false })
  })
  test("status follows the caller's verdict; the message names the rc", () => {
    expect(span().status).toEqual({ code: 1 })
    expect(span({ rc: 75 }).status).toEqual({ code: 1 })
    expect(span({ rc: 1, failed: true }).status).toEqual({ code: 2, message: "rc 1" })
    expect(span({ rc: 124, failed: true, timedOut: true }).status).toEqual({ code: 2, message: "rc 124" })
  })
  test("a failed run carries error.type (the class the telemetry lint groups by); a clean run has none", () => {
    const typeOf = (run: Partial<JobRun>) => attrs(span(run).attributes)["error.type"]
    expect(typeOf({})).toBeUndefined()
    expect(typeOf({ rc: 75 })).toBeUndefined()
    expect(typeOf({ rc: 1, failed: true })).toBe("rc 1")
    expect(typeOf({ rc: 124, failed: true, timedOut: true })).toBe("timeout")
  })
  test("resource: the service, the short sha, no host.name (the agent adds it)", () => {
    expect(attrs(traceBody(RUN).resourceSpans[0].resource.attributes)).toEqual({ "service.name": "jobrun", "service.namespace": "dotfiles", "service.version": "0123456", "deployment.environment.name": "prod" })
    expect(attrs(traceBody({ ...RUN, version: null }).resourceSpans[0].resource.attributes)).not.toHaveProperty("service.version")
  })
})

describe("metricsBody", () => {
  test("runs is a monotonic delta sum of 1 by job and outcome", () => {
    const [runs] = metrics({ failed: true })
    expect([runs.name, runs.sum?.aggregationTemporality, runs.sum?.isMonotonic, runs.sum?.dataPoints[0].asInt]).toEqual(["basalt.job.runs", 1, true, "1"])
    expect(attrs(runs.sum!.dataPoints[0].attributes)).toEqual({ job: "com.jkrumm.x", outcome: "error" })
    expect(attrs(metrics({ rc: 75 })[0].sum!.dataPoints[0].attributes).outcome).toBe("ok")
  })
  test("duration is a delta histogram in ms with one point in the bucket its bound closes", () => {
    const [, duration] = metrics()
    const p = duration.histogram!.dataPoints[0]
    expect([duration.name, duration.unit, duration.histogram?.aggregationTemporality, p.count, p.sum]).toEqual(["basalt.job.duration", "ms", 1, "1", 700])
    expect(p.explicitBounds).toEqual([10, 50, 100, 500, 1000, 5000, 10_000, 30_000, 60_000, 300_000, 900_000, 3_600_000])
    expect(attrs(p.attributes)).toEqual({ job: "com.jkrumm.x" })
    const at = (ms: number) => metrics({ finished: RUN.started + ms })[1].histogram!.dataPoints[0].bucketCounts.indexOf("1")
    expect(p.bucketCounts).toHaveLength(DURATION_BOUNDARIES.length + 1)
    expect([at(10), at(11), at(700), at(4_000_000)]).toEqual([0, 1, 4, DURATION_BOUNDARIES.length])
  })
})

describe("otlpEndpoint", () => {
  test("unset is the loopback agent; off, empty and non-http disable", () => {
    expect(otlpEndpoint(undefined)).toBe(DEFAULT_ENDPOINT)
    expect(otlpEndpoint("http://127.0.0.1:9/")).toBe("http://127.0.0.1:9")
    for (const v of ["off", "", "ftp://x", "127.0.0.1:4417"]) expect(otlpEndpoint(v), v).toBeNull()
  })
})
