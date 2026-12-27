// otlp-job — the OTLP/JSON bodies for one jobrun run and their sender (docs/background-jobs.md §Telemetry). No dependency.
// Names follow basalt-server's SIGNALS.md: span job.<label>, metrics basalt.job.runs and basalt.job.duration.
import { randomBytes } from "node:crypto"

/** The host agent's loopback receiver: no key, queued on disk (docs/host-agent.md). */
export const DEFAULT_ENDPOINT = "http://127.0.0.1:4417"
const SEND_TIMEOUT_MS = 1500
/** As basalt-server's packages/server/src/job.ts, so both fill the same histogram. */
export const DURATION_BOUNDARIES = [10, 50, 100, 500, 1000, 5000, 10_000, 30_000, 60_000, 300_000, 900_000, 3_600_000]

export interface JobRun {
  label: string
  owner: string
  /** the code jobrun exits with */
  rc: number
  /** the run failed: the caller's rule, not derived from rc here */
  failed: boolean
  timedOut: boolean
  hostOverloaded: boolean
  started: number
  finished: number
  /** the dotfiles checkout's HEAD */
  version: string | null
}

type Attribute = { key: string; value: { stringValue: string } | { intValue: string } | { boolValue: boolean } }

const str = (key: string, v: string): Attribute => ({ key, value: { stringValue: v } })
const int = (key: string, v: number): Attribute => ({ key, value: { intValue: String(v) } })
const bool = (key: string, v: boolean): Attribute => ({ key, value: { boolValue: v } })
const nanos = (ms: number) => `${Math.round(ms)}000000`
const SCOPE = { name: "jobrun" }
const DELTA = 1

function resource(run: JobRun) {
  return {
    attributes: [
      str("service.name", "jobrun"),
      str("service.namespace", "dotfiles"),
      ...(run.version ? [str("service.version", run.version.slice(0, 7))] : []),
      str("deployment.environment.name", "prod"),
    ],
  }
}

export function traceBody(run: JobRun) {
  const span = {
    traceId: randomBytes(16).toString("hex"),
    spanId: randomBytes(8).toString("hex"),
    name: `job.${run.label}`,
    kind: 1, // internal
    startTimeUnixNano: nanos(run.started),
    endTimeUnixNano: nanos(run.finished),
    attributes: [
      str("job", run.label), str("job.owner", run.owner), int("job.rc", run.rc), bool("job.timed_out", run.timedOut), bool("job.host_overloaded", run.hostOverloaded),
      // error.type classes a failed run (telemetry lint error-class); a run that did not fail has none
      ...(run.failed ? [str("error.type", run.timedOut ? "timeout" : `rc ${run.rc}`)] : []),
    ],
    status: run.failed ? { code: 2, message: `rc ${run.rc}` } : { code: 1 },
  }
  return { resourceSpans: [{ resource: resource(run), scopeSpans: [{ scope: SCOPE, spans: [span] }] }] }
}

export function metricsBody(run: JobRun) {
  const times = { startTimeUnixNano: nanos(run.started), timeUnixNano: nanos(run.finished) }
  const ms = run.finished - run.started
  const bucket = DURATION_BOUNDARIES.findIndex((b) => ms <= b)
  const bucketCounts = Array.from({ length: DURATION_BOUNDARIES.length + 1 }, () => "0")
  bucketCounts[bucket < 0 ? DURATION_BOUNDARIES.length : bucket] = "1"
  const metrics = [
    {
      name: "basalt.job.runs",
      sum: {
        aggregationTemporality: DELTA,
        isMonotonic: true,
        dataPoints: [{ ...times, asInt: "1", attributes: [str("job", run.label), str("outcome", run.failed ? "error" : "ok")] }],
      },
    },
    {
      name: "basalt.job.duration",
      unit: "ms",
      histogram: {
        aggregationTemporality: DELTA,
        dataPoints: [{ ...times, count: "1", sum: ms, bucketCounts, explicitBounds: DURATION_BOUNDARIES, attributes: [str("job", run.label)] }],
      },
    },
  ]
  return { resourceMetrics: [{ resource: resource(run), scopeMetrics: [{ scope: SCOPE, metrics }] }] }
}

/** JOBRUN_OTLP_ENDPOINT: unset is the loopback agent; "off", "" and anything not an http URL disable telemetry. */
export function otlpEndpoint(value: string | undefined): string | null {
  const v = value ?? DEFAULT_ENDPOINT
  return /^https?:\/\/./.test(v) ? v.replace(/\/+$/, "") : null
}

/** Posts both bodies side by side. Never throws; a failure is at most one stderr line. */
export async function sendJobRun(endpoint: string, run: JobRun): Promise<void> {
  const post = async (path: string, body: unknown) => {
    const res = await fetch(`${endpoint}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal: AbortSignal.timeout(SEND_TIMEOUT_MS) })
    if (!res.ok) throw new Error(`${path} HTTP ${res.status}`)
  }
  try {
    const sent = await Promise.allSettled([post("/v1/traces", traceBody(run)), post("/v1/metrics", metricsBody(run))])
    const lost = sent.find((s) => s.status === "rejected")
    if (lost) throw lost.reason
  } catch (e) {
    console.error(`jobrun: telemetry: ${String((e as Error)?.message ?? e).split("\n")[0]}`)
  }
}
