#!/usr/bin/env bun

/**
 * PreToolUse hook: deny pattern kills that reach other agents' processes.
 *
 * Incident 2026-11-01 20:12: an agent ran
 *
 *     for p in $(pgrep -f 'gate.sh'); do pkill -TERM -P $p; kill $p; done
 *
 * to stop its own gate script. `pgrep -f` matches the full command line of every
 * process of the user, and a Claude Code session's prompt is its argv, so every
 * session whose prompt mentioned `gate.sh` got SIGTERM: eight agents across three
 * repos ended in the same second.
 *
 * Denied (command position only — quoted text is data, see docker-makefile.ts):
 *   - `pkill` with `-f`/`--full`, or without a `-P <pid>` / `-g <pgid>` scope;
 *   - `killall`;
 *   - `kill`, `xargs kill` and `pkill -P`/`-g` whose target is not a literal
 *     PID (`$!`, a number, `%job`) in a command that also runs any `ps`, or a
 *     `pgrep` with `-f` or without `-P`/`-g`.
 *     The rule is deliberately coarse: the shell structure is flattened by the
 *     tokenizer, so "the same call also ran `pgrep`" stands in for "fed by it".
 *     `kill "$(cat pidfile)"` is therefore fine alone and denied beside a
 *     `pgrep` — split it into two calls.
 *   - a literal PID or process group (`kill`, `pkill -P`/`-g`) that belongs to
 *     another agent's session: its process tree holds a claude, opencode or
 *     codex process and not the caller's. Incident 2026-12-16: a lead listed
 *     `pgrep -f 'factory land …'` in one call and killed the 32 PIDs one call
 *     each, ending other leads' land runs. A process with no agent above it
 *     (a detached server, an orphan) stays killable, as does `kill -0`.
 *   - `kill` of `-1`, which is every process of the user.
 *
 * Also denied: an unbounded CPU burner, an empty `while :; do :; done` or `yes >/dev/null`, unless a
 *   `timeout` precedes it or the shell that runs its script (which does not cover what that script backgrounds
 *   without a `wait`). Incident 2026-12-20: a
 *   lead's `sh -c 'while :; do :; done'` ran 2 x ncpu for about 20 minutes, because the cleanup `pkill -f` was refused.
 *
 * Allowed: `kill <literal pid>`, `kill $!`, `kill "$(cat pidfile)"`, `kill %1`,
 * `pkill -P <literal pid | $!>`, `pgrep` alone, and every word above inside
 * quotes (a grep pattern, a commit message).
 *
 * Not covered (out of scope, same hazard class): a target held in a variable
 * that no `pgrep` in the same call fills, `echo '<cmd>' | bash`, and a heredoc fed
 * to a shell behind a wrapper option value or a leading redirection
 * (`sudo -u root bash <<EOF`) — the heredoc scan is a regex, not the tokenizer.
 *
 * Sessions on the shared OpenCode background service (`oc`, `serve --service`)
 * hang under one server process, so there the session decides: OpenCode puts
 * `OPENCODE_SESSION_ID` into every shell tool's environment, and a target that
 * carries another one than the payload's `session_id` is another agent's (a
 * subagent has its own). macOS shows no environment for Apple's own binaries
 * (`/bin/sleep`, `/bin/bash`), so such a process passes unless a parent below
 * the server tells whose it is. A private server (`--standalone`, factory leads)
 * is one agent.
 */

import { KEYWORDS, SHELLS, type ShellCommand, splitIntoCommands, splitWithContext, splitWrappers, unwrapWrappers } from "./docker-makefile.ts";

interface HookInput {
  session_id?: string;
  tool_name: string;
  tool_input?: { command?: string; [key: string]: unknown };
}

export interface Invocation {
  name: string;
  args: string[];
  /** Arguments arrive on stdin (`… | xargs kill`) and cannot be inspected. */
  stdin?: boolean;
}

const REASON =
  "Pattern kills hit every agent on this machine (incident 2026-11-01). " +
  "Kill only what you started: keep $! in a pidfile and kill that PID or its process group.";

// ── Resolving a simple command ───────────────────────────────────────────────

interface WrapperSpec {
  /** Flags that consume the next token as their value. */
  valueFlags: ReadonlySet<string>;
  /** Positional arguments before the wrapped command (`timeout 5 cmd`). */
  positionals: number;
}

const wrapper = (flags: string[] = [], positionals = 0): WrapperSpec => ({
  valueFlags: new Set(flags),
  positionals,
});

/** Prefixes that run another command; `sudo -n` must not eat the command. */
const WRAPPERS: Record<string, WrapperSpec> = {
  sudo: wrapper([
    "-u", "-g", "-C", "-U", "-h", "-p", "-r", "-t",
    "--user", "--group", "--chdir", "--host", "--prompt", "--role", "--type", "--other-user",
  ]),
  doas: wrapper(["-u", "-C"]),
  env: wrapper(["-u", "-C", "--unset", "--chdir"]),
  nice: wrapper(["-n", "--adjustment"]),
  timeout: wrapper(["-s", "-k", "--signal", "--kill-after"], 1),
  gtimeout: wrapper(["-s", "-k", "--signal", "--kill-after"], 1),
  watch: wrapper(["-n", "--interval"]),
  stdbuf: wrapper(["-i", "-o", "-e", "--input", "--output", "--error"]),
  command: wrapper(),
  builtin: wrapper(),
  exec: wrapper(),
  nohup: wrapper(),
  time: wrapper(),
};

const basename = (token: string): string => token.split("/").pop() ?? token;

/** Skip keywords, env assignments and wrappers; return the command proper. */
function resolve(input: string[]): Invocation | null {
  let tokens = input;
  let i = 0;
  while (i < tokens.length) {
    const t = tokens[i];
    if (KEYWORDS.has(t) || /^[A-Za-z_][A-Za-z0-9_]*=/.test(t)) {
      i++;
      continue;
    }
    // A number is no command: the value of a wrapper flag the table below does not list (`sudo -T 5 cmd`).
    if (/^\d+$/.test(t)) {
      i++;
      continue;
    }
    const name = basename(t);
    const spec = WRAPPERS[name];
    if (!spec) break;
    i++;
    while (i < tokens.length && tokens[i].startsWith("-")) {
      const flag = tokens[i++];
      if (flag === "--") break;
      // `env -S 'cmd args'`: the string becomes the command's leading words.
      const split =
        name === "env" && (flag === "-S" || flag === "--split-string")
          ? tokens[i++]
          : name === "env" && flag.startsWith("--split-string=")
            ? flag.slice("--split-string=".length)
            : undefined;
      if (split !== undefined) {
        // env splits on whitespace and quotes only, never on `;` or `|`.
        const words = splitIntoCommands(split)[0] ?? [];
        tokens = [...tokens.slice(0, i), ...words, ...tokens.slice(i)];
        continue;
      }
      if (spec.valueFlags.has(flag)) {
        i++;
      }
    }
    i += spec.positionals;
  }
  if (i >= tokens.length) return null;
  return { name: basename(tokens[i]), args: tokens.slice(i + 1) };
}

const XARGS_VALUE_FLAGS = new Set(["-n", "-I", "-P", "-L", "-s", "-d", "-E", "-a", "-J", "-R", "-S"]);
const XARGS_LONG_VALUE_FLAGS = new Set([
  "--max-args",
  "--max-procs",
  "--max-lines",
  "--max-chars",
  "--delimiter",
  "--arg-file",
  "--eof",
  "--replace",
]);

function stripXargsFlags(args: string[]): string[] {
  let i = 0;
  while (i < args.length && args[i].startsWith("-")) {
    const flag = args[i++];
    if (flag === "--") break;
    if (XARGS_VALUE_FLAGS.has(flag) || XARGS_LONG_VALUE_FLAGS.has(flag)) i++;
  }
  return args.slice(i);
}

/** The script of `bash -c <script>` / `sh -lc <script>`, if there is one. */
function shellScript(args: string[]): string | undefined {
  const at = args.findIndex((a) => /^-[a-zA-Z]*c[a-zA-Z]*$/.test(a));
  return at === -1 ? undefined : args[at + 1];
}

/**
 * Every command the input runs, wrappers stripped. Looks through `xargs <cmd>`,
 * `bash -c '<script>'` and `eval` — quoted text is data, except where it is
 * handed to a shell.
 */
export function collect(command: string, depth = 0): Invocation[] {
  const out: Invocation[] = [];
  if (depth > 4) return out;

  const add = (inv: Invocation | null) => {
    if (!inv) return;
    if (inv.name === "xargs") {
      const inner = resolve(stripXargsFlags(inv.args));
      if (inner) add({ ...inner, stdin: true });
      return;
    }
    if (SHELLS.has(inv.name)) {
      const script = shellScript(inv.args);
      if (script !== undefined) out.push(...collect(script, depth + 1));
      return;
    }
    if (inv.name === "eval") {
      out.push(...collect(inv.args.join(" "), depth + 1));
      return;
    }
    out.push(inv);
  };

  // The tokenizer drops heredoc bodies (data for most commands); a body fed to
  // a shell is a script.
  for (const body of shellHeredocBodies(command)) out.push(...collect(body, depth + 1));
  // `{}` is an xargs/find replacement operand; the tokenizer would split on the
  // braces and detach `kill {}` from its `xargs -I{}`.
  for (const tokens of splitIntoCommands(command.replaceAll("{}", "__BRACES__"))) {
    add(resolve(tokens));
  }
  return out;
}

/**
 * Scripts fed to a shell on stdin: `bash <<EOF … EOF`, `sh <<-'EOF' … EOF`,
 * `bash <<< 'script'`. (The tokenizer takes `<<<` and its word out of the command.)
 */
export function shellHeredocBodies(command: string): string[] {
  const shell = String.raw`(?:^|[;&|\n(\x60]|\$\()[ \t]*(?:[A-Za-z_]\w*=\S*[ \t]+)*(?:(?:sudo|env|nohup|time|exec|command)[ \t]+(?:-\S+[ \t]+)*)*(?:\S*/)?(?:bash|sh|zsh|dash|ksh)\b`;
  // Up to the next separator; the `&` of `2>&1` or `&>log` is none.
  const sameCommand = String.raw`(?:[<>]&|&>|[^\n|;&])`;
  const herestring = new RegExp(String.raw`${shell}${sameCommand}*?<<<[ \t]*(?:'([^']*)'|"([^"]*)"|(\S+))`, "g");
  const strings = [...command.matchAll(herestring)].map((m) => m[1] ?? m[2] ?? m[3]);
  const heredoc = new RegExp(
    String.raw`${shell}${sameCommand}*?<<-?[ \t]*(['"]?)([^\s'"<>;&|]+)\1[^\n]*\n([\s\S]*?)\n[ \t]*\2[ \t]*(?:\n|$)`,
    "g",
  );
  return [...strings, ...[...command.matchAll(heredoc)].map((m) => m[3])];
}

// ── pgrep / pkill arguments ──────────────────────────────────────────────────

interface ProcArgs {
  /** Short flags (long names normalised, `--full` → `f`). */
  flags: Set<string>;
  /** Value flags by short name: `-P 12`, `-P12`, `--parent=12` → `P`. */
  values: Map<string, string>;
}

const SHORT_VALUE_FLAGS = new Set("PgGuUstcFd".split(""));
const LONG_VALUE_FLAGS: Record<string, string> = {
  parent: "P",
  pgroup: "g",
  group: "G",
  euid: "u",
  uid: "U",
  session: "s",
  terminal: "t",
  pidfile: "F",
  delimiter: "d",
  signal: "signal",
  ns: "ns",
  nslist: "nslist",
  cgroup: "cgroup",
  runstates: "runstates",
};

function parseProcArgs(args: string[]): ProcArgs {
  const flags = new Set<string>();
  const values = new Map<string, string>();

  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "--") break;

    if (a.startsWith("--")) {
      const eq = a.indexOf("=");
      const name = a.slice(2, eq === -1 ? undefined : eq);
      const key = LONG_VALUE_FLAGS[name];
      if (key) values.set(key, eq === -1 ? (args[++i] ?? "") : a.slice(eq + 1));
      else flags.add(name === "full" ? "f" : name);
      continue;
    }

    if (!a.startsWith("-") || a.length === 1) continue;
    // A signal (`-9`, `-TERM`, `-SIGKILL`), not a flag cluster: `-PIPE` must not
    // read as `-P IPE`.
    if (/^-\d+$/.test(a) || /^-[A-Z]{2,}[A-Z0-9]*$/.test(a)) continue;

    const cluster = a.slice(1);
    for (let k = 0; k < cluster.length; k++) {
      const c = cluster[k];
      if (SHORT_VALUE_FLAGS.has(c)) {
        values.set(c, cluster.slice(k + 1) || (args[++i] ?? ""));
        break;
      }
      flags.add(c);
    }
  }
  return { flags, values };
}

/** A PID the agent started itself: a number or `$!`. */
const isLiteralPid = (v: string): boolean => /^\d+$/.test(v) || v === "$!" || v === "${!}";

/** Targets of `kill`: literal PIDs, negative PGIDs, `$!`, `%job`. */
const isLiteralKillTarget = (v: string): boolean =>
  isLiteralPid(v) || /^-\d+$/.test(v) || /^%[%+\-\w]*$/.test(v);

function killTargets(args: string[]): string[] {
  let i = 0;
  if (args[0] === "-s" || args[0] === "-n") i = 2;
  else if (args[0]?.startsWith("-") && args[0] !== "--") i = 1; // `-9`, `-TERM`
  if (args[i] === "--") i++;
  return args.slice(i);
}

// ── Ownership ────────────────────────────────────────────────────────────────

export interface Proc {
  pid: number;
  ppid: number;
  pgid: number;
  /** The program's path or name, as `ps -o comm=` prints it. */
  comm: string;
}

/** Who is asking: the hook's own PID, its session and ways to read the processes. */
export interface Caller {
  pid: number;
  processes: () => Proc[];
  /** The hook payload's `session_id`. */
  session?: string;
  /** A process's command line, without and with its environment. */
  args?: (pid: number) => string;
  env?: (pid: number) => string;
}

const AGENTS = new Set(["claude", "opencode", "opencode.exe", "codex"]);

const isAgent = (p: Proc): boolean => AGENTS.has(basename(p.comm)) || p.comm.includes("/claude/versions/");

export function parseProcesses(ps: string): Proc[] {
  return ps.split("\n").flatMap((line) => {
    const m = /^\s*(\d+)\s+(\d+)\s+(\d+)\s+(.+?)\s*$/.exec(line);
    return m ? [{ pid: Number(m[1]), ppid: Number(m[2]), pgid: Number(m[3]), comm: m[4] }] : [];
  });
}

export function readProcesses(): Proc[] {
  const ps = Bun.spawnSync(["/bin/ps", "-axo", "pid=,ppid=,pgid=,comm="]);
  return ps.success ? parseProcesses(ps.stdout.toString()) : [];
}

function ps(flags: string, pid: number): string {
  const out = Bun.spawnSync(["/bin/ps", flags, "-p", String(pid), "-o", "command="]);
  return out.success ? out.stdout.toString().trimEnd() : "";
}

export const readArgs = (pid: number): string => ps("-ww", pid);

/** What `ps -E` appends to the command line; empty where macOS withholds it. */
export function readEnv(pid: number): string {
  const args = readArgs(pid);
  const full = ps("-Eww", pid);
  return full.startsWith(args) ? full.slice(args.length) : "";
}

/** The OpenCode background service every `oc` session attaches to. The name is asked too: a claude's argv is its prompt. */
const isSharedService = (p: Proc, args: string): boolean =>
  basename(p.comm).startsWith("opencode") && / serve( .*)? --service( |$)/.test(args);

/** The agent processes on the way from `pid` up, itself included, nearest first. */
function agentsAbove(table: ReadonlyMap<number, Proc>, pid: number): number[] {
  const agents: number[] = [];
  const seen = new Set<number>();
  for (let p = table.get(pid); p && !seen.has(p.pid); p = table.get(p.ppid)) {
    seen.add(p.pid);
    if (isAgent(p)) agents.push(p.pid);
  }
  return agents;
}

interface Target {
  id: number;
  /** The process itself, the members of the group, or the children of the parent. */
  by: "pid" | "group" | "parent";
}

/** `kill` with signal 0 only asks whether the process lives; `-l` lists signal names. */
function isProbe(args: string[]): boolean {
  const [first, second] = args;
  return first === "-0" || first === "-l" || first === "-L" || ((first === "-s" || first === "-n") && second === "0");
}

/** The literal PIDs and groups an invocation would signal. */
function literalTargets(inv: Invocation): Target[] {
  if (inv.name === "kill") {
    if (isProbe(inv.args)) return [];
    return killTargets(inv.args)
      .filter((t) => /^-?[1-9]\d*$/.test(t))
      .map((t) => ({ id: Math.abs(Number(t)), by: t.startsWith("-") ? ("group" as const) : ("pid" as const) }));
  }
  if (inv.name === "pkill" || inv.name === "pgrep") {
    const { values } = parseProcArgs(inv.args);
    return (["P", "g"] as const).flatMap((flag) => {
      return (values.get(flag) ?? "")
        .split(",")
        .filter((v) => /^[1-9]\d*$/.test(v))
        .map((v) => ({ id: Number(v), by: flag === "g" ? ("group" as const) : ("parent" as const) }));
    });
  }
  return [];
}

/** A `kill` whose targets come from elsewhere in the command: stdin or a substitution. */
function isFed(inv: Invocation): boolean {
  if (inv.name !== "kill" || isProbe(inv.args)) return false;
  const targets = killTargets(inv.args);
  return inv.stdin === true || targets.length === 0 || targets.some((t) => !isLiteralKillTarget(t));
}

/**
 * Every PID the command signals that can be read off it: the literal targets, and, where a `kill` is fed by a
 * scoped `pgrep` in the same command (`pgrep -P 1 | xargs kill`), the PIDs its scope holds.
 */
function signalledTargets(invocations: Invocation[]): Target[] {
  const fed = invocations.some(isFed);
  return invocations.flatMap((inv) => (inv.name === "pgrep" && !fed ? [] : literalTargets(inv)));
}

/**
 * The other session a process of the shared service belongs to, or null: its own, or unknown. Every process
 * between it and the server is asked, so a readable parent answers for a child whose environment is withheld.
 */
function otherSession(table: ReadonlyMap<number, Proc>, pid: number, server: number, caller: Caller): string | null {
  let other: string | null = null;
  const seen = new Set<number>();
  for (let p = table.get(pid); p && p.pid !== server && !seen.has(p.pid); p = table.get(p.ppid)) {
    seen.add(p.pid);
    const session = /(?:^| )OPENCODE_SESSION_ID=(\S+)/.exec(caller.env?.(p.pid) ?? "")?.[1];
    if (session === caller.session) return null;
    other ??= session ?? null;
  }
  return other;
}

const STOP_ONLY_OWN = "Stop only what this session started (its background task, or the PID you wrote to a pidfile).";

/** Why a literal target is another agent's, or null. */
function foreignTarget(targets: Target[], caller: Caller): string | null {
  if (targets.length === 0) return null;
  const table = new Map(caller.processes().map((p) => [p.pid, p]));
  const own = agentsAbove(table, caller.pid)[0];
  if (own === undefined) return null;
  const server = table.get(own);
  const shared = caller.session !== undefined && server !== undefined && isSharedService(server, caller.args?.(own) ?? "");

  for (const { id, by } of targets) {
    const pids =
      by === "pid" ? [id] : [...table.values()].filter((p) => (by === "group" ? p.pgid : p.ppid) === id).map((p) => p.pid);
    for (const pid of pids) {
      const agents = agentsAbove(table, pid);
      if (agents.length > 0 && !agents.includes(own)) {
        return (
          `PID ${pid} belongs to another agent's session (agent PID ${agents[0]}): a PID from \`pgrep\` or \`ps\` ` +
          `may be another lead's \`factory land\` with the same command line. ${STOP_ONLY_OWN}`
        );
      }
      const session = shared && agents.includes(own) ? otherSession(table, pid, own, caller) : null;
      if (session !== null) {
        return `PID ${pid} belongs to another agent's session (OpenCode session ${session}). ${STOP_ONLY_OWN}`;
      }
    }
  }
  return null;
}

// ── Policy ───────────────────────────────────────────────────────────────────

/** Why this command must not run, or null when it may. */
export function findViolation(command: string, caller?: Caller): string | null {
  const burner = unboundedBurner(command);
  if (burner) return burner;

  const invocations = collect(command);

  // `pgrep -f`, or one without a parent or group scope, matches across the machine.
  const usesPgrep = invocations.some((inv) => {
    if (inv.name !== "pgrep") return false;
    const { flags, values } = parseProcArgs(inv.args);
    return flags.has("f") || (!values.has("P") && !values.has("g"));
  });
  const usesPs = invocations.some((inv) => inv.name === "ps");

  for (const inv of invocations) {
    if (inv.name === "killall") {
      return `\`killall\` kills every process with that name. ${REASON}`;
    }

    if (inv.name === "pkill") {
      const { flags, values } = parseProcArgs(inv.args);
      if (flags.has("f")) {
        return `\`pkill -f\` matches every process's full command line, including other agents' prompts. ${REASON}`;
      }
      const scope = values.get("P") ?? values.get("g");
      if (scope === undefined) {
        return `\`pkill\` without \`-P <pid>\` or \`-g <pgid>\` matches by name across the machine. ${REASON}`;
      }
      if (usesPgrep && !isLiteralPid(scope)) {
        return `\`pkill -P\`/\`-g\` fed by \`pgrep\` reaches whatever \`pgrep\` matched. ${REASON}`;
      }
    }

    if (inv.name === "kill" && killTargets(inv.args).includes("-1")) {
      return `\`kill\` of -1 signals every process of the user. ${REASON}`;
    }

    if (inv.name === "kill" && (usesPgrep || usesPs) && !isProbe(inv.args)) {
      const targets = killTargets(inv.args);
      // No visible target means it arrives some other way (stdin, or `xargs -I{}`
      // whose braces the tokenizer split away).
      if (inv.stdin || targets.length === 0 || targets.some((t) => !isLiteralKillTarget(t))) {
        return `\`kill\` fed by a pattern match (\`pgrep\`, \`ps\`) reaches whatever it matched. ${REASON}`;
      }
    }
  }
  return caller ? foreignTarget(signalledTargets(invocations), caller) : null;
}

// ── CPU burners ──────────────────────────────────────────────────────────────

const NOOP = new Set([":", "true"]);
/** A redirection that sends stdout away: `>`, `1>>`, `>|`, `>&`, `&>`. */
const STDOUT_REDIRECT = /^(?:1?>[>&|]?|&>>?)$/;

const burnerMessage = (text: string): string =>
  `An unbounded CPU burner (\`${text}\`) keeps a core busy until something kills it, and the cleanup ` +
  `may never run (incident 2026-12-20: two loops per core ran about 20 minutes, load 185). Bound it: ` +
  `\`timeout 60 sh -c 'while :; do :; done'\`.`;

const isTimed = (tokens: string[]): boolean =>
  splitWrappers(tokens).prefix.some((t) => /^g?timeout$/.test(basename(t)));

/** Where the `done` of an empty loop is: `while :` or `while true`, then nothing but no-ops. Null elsewhere. */
function emptyLoopEnd(commands: ShellCommand[], i: number): number | null {
  const head = commands[i].tokens;
  const at = head.length - 2;
  if (head[at] !== "while" || !NOOP.has(head[at + 1])) return null;
  for (let j = i + 1; j < commands.length; j++) {
    const { tokens } = commands[j];
    if (tokens[0] === "done") return j;
    if (!tokens.every((t) => t === "do" || NOOP.has(t))) return null;
  }
  return null;
}

/**
 * A `timeout` bounds its own command and the script it runs, never a substitution the outer shell expands
 * first. It exits with that script, so what the script leaves in the background outlives it, unless the shell
 * that started it waits.
 */
function isBounded(commands: ShellCommand[], command: ShellCommand, background: boolean): boolean {
  const levels = [...command.runners, { tokens: command.tokens, background }];
  const waits = (shell: object) => commands.some((c) => c.tokens[0] === "wait" && c.runners.at(-1) === shell);
  return levels.some(
    (level, k) => isTimed(level.tokens) && levels.slice(k + 1).every((inner, n) => !inner.background || waits(levels[k + n])),
  );
}

/** `command -v yes` only looks the name up. */
const isLookup = (tokens: string[]): boolean => /^-[vV]$/.test(tokens[tokens.indexOf("command") + 1] ?? "") && tokens.includes("command");

/**
 * The first unbounded burner the command starts, or null. The tokenizer says what runs: quoted text is data,
 * a substitution or a `sh -c` script is commands.
 */
function unboundedBurner(command: string): string | null {
  const commands = splitWithContext(command);
  for (const [i, current] of commands.entries()) {
    const { tokens, redirects } = current;
    const done = emptyLoopEnd(commands, i);
    if (done !== null && !isBounded(commands, current, commands[done].background)) {
      return burnerMessage("while :; do :; done");
    }
    const toNull = redirects.some((r) => r.target === "/dev/null" && STDOUT_REDIRECT.test(r.operator));
    if (!toNull || isLookup(tokens) || basename(unwrapWrappers(tokens)[0] ?? "") !== "yes") continue;
    if (!isBounded(commands, current, current.background)) return burnerMessage("yes >/dev/null");
  }
  // The tokenizer drops heredoc bodies; one fed to a shell is a script.
  for (const body of shellHeredocBodies(command)) {
    const found = unboundedBurner(body);
    if (found) return found;
  }
  return null;
}

function deny(reason: string): never {
  process.stdout.write(
    JSON.stringify({
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: reason,
      },
    }),
  );
  process.exit(0);
}

// ── Main ─────────────────────────────────────────────────────────────────────

/** The deny reason for this call, or null. */
export function check(input: HookInput): string | null {
  if (input.tool_name !== "Bash") return null;

  return findViolation((input.tool_input?.command ?? "").trim(), {
    pid: process.pid,
    processes: readProcesses,
    session: input.session_id,
    args: readArgs,
    env: readEnv,
  });
}

if (import.meta.main) {
  const reason = check(JSON.parse(await Bun.stdin.text()));
  if (reason) deny(reason);
}
