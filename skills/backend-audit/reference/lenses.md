# The lenses

One discovery agent takes one slice of a server and one or more lenses. Each lens says what it asks, where to start and
which searches raise leads. A lead says where to read; it is never a finding by itself. Zero findings under a lens is a
valid result: say what was examined.

The installed package is the reference for what a server may leave to it: `node_modules/basalt-server/AGENTS.md` and the
documents it names, at the server's installed version. Effect's API moved between 3 and 4: judge a call against
`node_modules/effect` or the package's `src/effect/EFFECT.md`, never from memory.

## 1. Structure

Asks: what can be deleted or merged with behaviour kept. Which module only passes through. Which invariant or policy is
implemented twice (the same rule, not similar syntax). Which rollout is finished and still shipped: flags, shadow modes,
dual paths, legacy routes. Which setting does nothing set. Where a change to one feature touches files that hold no decision.

Start: the fallow counts in the snapshot, the composition root, the files changed most often
(`git log --since=30.days --name-only --format= | sort | uniq -c | sort -rn | head -30`).

Leads: files over 600 lines; an export with one caller; `legacy|deprecated|shadow|compat|TODO|FIXME`; an environment name
that is read and set in no deployment template.

Not a finding: an abstraction that is missing "for consistency", a test seam, a security boundary.

## 2. Effect

Asks, in a server with Effect: is one runtime built at boot, or are runtimes and layers built per request or per module.
Does every I/O sit in a service that has a fake layer. Are expected failures tagged errors in the error channel, and
defects left to the one sink. Where is the error channel erased: `orDie`, a catch-all that returns a default, a run in the
middle of a program, an ignore. Are fan-outs bounded, forks scoped, retries a `Schedule` with a bound on calls that are
safe to repeat, time limits only on calls with a known bound. Is a transaction body free of outbound HTTP. Can a request
abort or a timeout interrupt a transaction, and what does the connection hold afterwards. Which unstable modules are
used, and are they allowed by name. Which hand-written piece (retry loop, pool, cache, queue, rate limit, breaker, cron
loop, semaphore) has an Effect or package equivalent.

Asks, in a server without Effect: which I/O is hand-written, and how large is the move of `MIGRATING.md` step 11.

Leads: `Effect\.run(Promise|Sync|Fork)` outside the entry and the edge; `ManagedRuntime\.make|Layer\.(build|launch)`
outside boot; `orDie|catchAll|catchCause|Effect\.ignore|orElseSucceed`; `Effect\.(forEach|all)\(` with no `concurrency`;
`forkDaemon|forkDetach|Effect\.fork\b`; `Effect\.sleep` in a loop; `Effect\.promise\(`; `allowedUnstableApis`; rules
switched off in the Effect lint config and inline disables, counted by rule.

## 3. Errors and resilience

Asks: follow each failure class from the boundary to the HTTP or job outcome. Does the caller get a problem document
with the right status. Does the operator get exactly one report that holds the cause. What is swallowed, reported twice
or turned into a success-shaped default. Which outbound call has no time limit. Where do retries stack in two layers.
What does the server answer while the database or a dependency is away or slow. What does a drain do to requests, jobs
and sockets under way. Is a retried write or job safe to repeat. Does a failed boot end in one line and a code.

Leads: an empty `catch`; `\.catch\(\(\) =>`; `console\.(error|warn)` in source; `process\.(on|exit)`; a literal 500;
`throw new Error\(` in a handler; every `onError`.

## 4. Telemetry

Asks: for each top flow of the snapshot (server operations, jobs, socket actions), can an operator see that it started,
how it ended, how long it took and why it failed, and get from a log line to its trace. Compare what the code emits with
what arrived: a missing `service.version` or `deployment.environment.name`, old convention names, spans that repeat a
request one to one, span names or metric labels without a bound (ids, raw URLs), error spans with no `error.type`, logs
with an empty body or no trace id, logs that restate a span. Where does context stop: an inbound `traceparent`, an
outbound call, a job, a queue, a socket action, browser to server, CLI to server. Which signal does nothing read (no
tile, no alert, no loop). Which failure would nobody see: a job that stopped running, an exporter that fails, a queue
that ages. Do metrics for the product's own events exist. Do alert thresholds fit the observed values. Which three
sources make the most volume. What does the server write itself that the package owns. Does an attribute carry a
secret or personal data.

Start: the snapshot folder; the installed package's `src/telemetry/SIGNALS.md` and `TRACES.md`; live reads through
`agw hdx query` (read-only tools; durations are nanoseconds; filter server spans with `SpanKind = 'Server'`).

Leads: `@opentelemetry/` imports outside the entry; `getTracer|startActiveSpan|startSpan`; `console\.log`;
`setAttribute\(` with an id; `ignorePaths|shouldTrace`.

## 5. API contract and efficiency

Asks: per route, an input schema, one response schema per status it answers, errors as problem documents, a committed
contract that the gate compares. Do the callers (web app, CLI, other servers, agents) use a client derived from the
contract, or hand-typed shapes and casts. Where is one shape declared twice. Where does outside JSON enter unvalidated.
Efficiency: calls a client makes in sequence that one answer could carry, lists without a page, large bodies, polling
where a stream exists, how many requests one page view or one CLI verb makes (a trace waterfall shows it).

Leads: `as unknown as|as any|: any\b|@ts-expect-error|@ts-ignore`, counted by folder; `\.json\(\)\) as`; `JSON\.parse\(`;
a route with no `response`; `t\.Any\(|t\.Unknown\(`.

## 6. Data and performance

Asks: for the ten operations with the most total time and the ten with the worst p95 in the snapshot, where does the
time go (`clickstack_trace_top_time_consuming_operations`, one slow trace as a waterfall). Queries per request, a query
in a loop, awaits in sequence that are independent, a transaction held across I/O, pool size against concurrent use,
jobs that run into request load, cold caches, large JSON built in one piece, CPU work on the event loop
(`basalt.event_loop.lag`), boot time. Rank a rare slow operation and a cheap frequent one by total time.

Rules: no `EXPLAIN ANALYZE` and no write against a live database; a query plan is a proposed measurement on a copy.
Source code says nothing about how often a path runs: take frequency from the snapshot or mark it not measured.

Leads: `for .*await` and `\.map\(async` around a query; `findMany|select\(\)` with no limit; `setInterval`.

## 7. Tests and CI

Asks: the wall time of the gate and of each step, from records (the packet's red steps, `factory read test-failures`,
`gh run list`), never from a run. The slowest files, what runs in series, what starts a database or a process per file.
For the ten behaviours that must hold (a refused request, each write path, the drain, an outage, a migration): which test
fails on a realistic mutation of it. Tests that assert an implementation detail, module mocks where a fake layer
belongs, sleeps where a clock or `until` belongs, snapshots without meaning, the same case twice, an end-to-end test of
what a unit test proves. Is the test kit used or rebuilt. CI: jobs that repeat a step, caches unused, steps per merge.

Leads: `mock\.module|jest\.mock|vi\.mock|spyOn`; `Bun\.sleep|setTimeout` in tests; `\.skip|\.todo`; `globalThis\.fetch =`.

## 8. Agent and CLI surface

For a repo that gives agents or people a CLI or an API. Asks: what an agent sees first (help, schema index,
`AGENTS.md`, skill), in bytes, and whether the five most common tasks work without reading source. Are the verbs derived
from the API contract or written twice. Formats, exit codes, an error as one line with the next step, caps and paging
said in the output, a dry run on writes, how the token is found. Compare with the sibling CLIs: which conventions differ,
and which piece (argument parser, output formatter, HTTP client, token lookup, help builder, schema verb) exists in more
than one repo.

## 9. Package uptake

Asks: the installed `basalt-server` and `basalt-config` versions against the latest, and what holds a bump. Each doctor
finding and each `basaltServer.doctor.allow` with its reason: still true. Strict flags on and off. Rules switched off in
the server's lint config, with the count each would report. What the server writes itself that the package exports. What
this server wrote that a second server also wrote: name both paths. Friction: a comment, patch or wrapper that works
around a package default, document or error message.

Leads: `rg -n "basalt" -g '!node_modules'` in comments; `patchedDependencies`; `doctor` in `package.json`; a local file
named like a package export (`lifecycle`, `bearer`, `problem`, `telemetry`, `sse`, `tokens`, `process`).
