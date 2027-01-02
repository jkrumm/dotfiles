#!/usr/bin/env bun

/**
 * PreToolUse hook: put test runners and whole-project static checks through the factory's test slot.
 *
 * 2026-11-05/06: load reached 346 on 12 cores, largely from vitest and pytest runs in
 * sessions that never passed through `factory slot run`. The factory admits its own leads
 * under load; a session outside it (or an IuRoot `make check`) is unbounded. This hook
 * bounds them from the dotfiles side, for every Claude Code session on the machine.
 *
 * A Bash command that *invokes* a test runner in command position (vitest, jest, pytest,
 * `bun test`, `npm test`, `make check`, `go test`, ...; quoted text is data, see
 * docker-makefile.ts) is rewritten, not denied. So is a whole-project static check (2026-12-03: load
 * 50 to 296 from typechecks beside the slots): `tsc`/`tsgo` and a `typecheck`, `type-check`, `tsc`,
 * `check-*`, `pre`, `pre:static` or `lint-everything` package script, none of them naming a source file or watching,
 * and `make typecheck`/`static`. Whole-tree `eslint`, typed or through a `lint` or `lint:*` package script whose body runs it over the tree, takes that slot too; eslint on named source files does not. A package script whose body is only Bun's own static commands (`bun check --no-script`, `bun lint`, `bun fmt`, joined by `&&` or `;`) is left alone; a workspace run and any other body still queue. They book as "<repo> static". The rewrite:
 *
 *     factory slot run [--quick] --name <repo> -- env FACTORY_SLOT_ACTIVE=1 VITEST_MAX_WORKERS=<n> … sh -c '<command>'
 *
 * `--quick` is added when every test run in one wrapped run names its test files, five at most in that run: the
 * factory's one-place quick lane skips the full-suite line and stops a run after 2 min (exit 124). A suite, a
 * directory or filter, `make`, e2e and the compiled-language runners keep the line. The hook tells the agent how to
 * run one without `--quick`: a command that writes `factory slot run` itself is left alone.
 *
 * The slot waits on contention, so two runs started at once run one after the other
 * (as many at once as the server has slots, `FACTORY_SLOTS`). Worker caps (half the cores,
 * the figure `agw check` uses) apply to the wrapped run unless the caller set them.
 *
 * Left alone, so a check never takes a second slot while it holds one (two such runs would
 * each hold one and wait on the other until the 45-minute limit):
 *   - the session is already inside a slot (`FACTORY_SLOT_ACTIVE`);
 *   - the command already calls `factory slot run` or `agw check`, which takes its own slot (no other `agw` verb does);
 *   - the project's Makefile or package.json already says `slot run` or `agw check`
 *     (software-factory's `make test` and the like). The project is the directory the run
 *     executes in, make's `-C` and a package manager's `--cwd` or `--prefix` included; that directory also names the slot. This covers the
 *     repo's make targets and test runs, not a static command typed beside them, nor a typed
 *     `playwright test` over the whole suite, or a `bun test` that is more than a few files (no word at all, a
 *     directory among its words, more than five test files, or a word the shell expands; not one with a name pattern):
 *     those are always wrapped.
 *   - the make target's own recipe calls `basalt-apple-slot`, by name or through a variable: it takes the Apple slot on
 *     its own, and the other targets of the same Makefile are still wrapped.
 *   - the command itself sets `FACTORY_SLOT_ACTIVE` in front of the run.
 *
 * Fail open: no `factory` binary on PATH (the MacBook, CI) or an unparseable payload means
 * the command runs as written. A factory server that is down is handled by `factory slot run`
 * itself: it runs the command anyway with one line on stderr.
 *
 * A lead's typed `tsc`, `tsgo`, `oxlint`, `stylelint`, `vitest`, `bun lint`, `bun check` and a `make` target that runs
 * only those leave for the box, in a project that had box runs this week: one slot call for that stage, named
 * `<repo> <tool>`, never `--quick`; the rest of the line, its pipe and its redirections stay here. A project's own
 * slot does not cover a typed tool. Where Bun runs a package script of the name (`bun lint` without `--no-script`,
 * `bun run vitest`), the script itself must run box tools and nothing else. A watch, a fix, a path outside the tree or a stage that cannot be taken apart
 * runs as it would without this path.
 *
 * In a chain of `&&` / `;` / newline segments only the segment that runs a test takes the slot
 * (`vite build && factory slot run … -c 'bun test x'`); the build is not queued behind other tests,
 * and a `cd <dir>` segment stays outside so the session's cwd still follows it. A chain that cannot
 * be cut safely (`||`, `&`, subshells, heredocs, `for … do … done`, a segment that leaves shell state
 * such as `PORT=4000;` or `set -o pipefail;`) takes one slot whole.
 */

import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { cpus } from "node:os";
import { resolve } from "node:path";
import { makeInvocation, splitIntoCommands, splitWrappers, unwrapWrappers } from "./docker-makefile.ts";

interface HookInput {
  tool_name: string;
  tool_input?: { command?: string; [key: string]: unknown };
  cwd?: string;
}

/** Package runners whose next token is the program (`npx vitest`). */
const RUNNERS = new Set(["npx", "bunx", "pnpx"]);

const UV_VALUE_FLAGS = new Set(["--with", "--python", "-p", "--project", "--directory", "--extra", "--group", "--with-requirements", "--env-file"]);

const JS_TEST_BINARIES = new Set(["vitest", "jest", "pytest", "py.test", "mocha"]);

/** `npm|pnpm|yarn|bun run <script>`: a script that tests or checks. */
const TEST_SCRIPT = /^(test|tests|check|e2e)([-:_].+)?$/;
// One optional word prefix (`ui-check`, `api-test`): a monorepo/IuRoot Makefile scopes its gates by area, and the
// 2026-11-11 load-212 incident was three `make ui-check` (vitest, 12 workers each) running outside any slot.
const MAKE_TARGET = /^([a-z0-9]+[-_])?(check|test|tests|e2e)([-:_].+)?$/;
const STATIC_TARGET = /^(([a-z0-9]+[-_])?type-?check([-_].+)?|static)$/;
/** A package script that typechecks or checks the whole project (`check` alone is a test script). */
const STATIC_SCRIPT = /^(type-?check([-:_].+)?|check[-:_].+|tsc|pre|pre:static|lint-everything)$/;
/** A package script that lints: judged by its body (`lintScriptIsWholeTree`). */
const LINT_SCRIPT = /^lint([-:_].+)?$/;
/** `bun test` flags that take a required value as the next word (`--shard 1/3`), from `bun test --help`. Optional-value ones (`--bail`, `--changed`, `--parallel`, `--isolate`) are left out: the word after them is still read as a word of the run. */
const BUN_TEST_VALUE_FLAGS = ["--timeout", "--rerun-each", "--retry", "--seed", "--coverage-reporter", "--coverage-dir", "--test-name-pattern", "--reporter", "--reporter-outfile", "--reporter-junit-suites", "--max-concurrency", "--path-ignore-patterns", "--parallel-delay", "--files-from", "--shard", "--timings", "--environment", "--globals", "-t", "--test-name-pattern"];
const COMMON_VALUE_FLAGS = ["--cwd", "--dir", "-C", "--prefix", "--filter", "-F", "--workspace", "--env-file", "--loglevel", "--registry", "--userconfig"];
/** Package manager flags before the script name that take the next word, per manager: pnpm's `-w` and `-r` are boolean. */
const MANAGER_VALUE_FLAGS = new Map([
  ["bun", new Set([...COMMON_VALUE_FLAGS, "-r", "--preload", "--require", "--import", "-c", "--config", "--shell", "--elide-lines", "--tsconfig-override", "-d", "--define", "-l", "--loader", "--conditions", "--port", ...BUN_TEST_VALUE_FLAGS])],
  ["npm", new Set([...COMMON_VALUE_FLAGS, "-w", "--script-shell", "--cache"])],
  ["pnpm", new Set([...COMMON_VALUE_FLAGS, "--filter-prod", "--workspace-concurrency", "--reporter", "--test-pattern", "--changed-files-ignore-pattern", "--store-dir", "--state-dir"])],
  ["yarn", new Set(COMMON_VALUE_FLAGS)],
]);
/** Compiler calls that check nothing, or never end and would hold the slot. */
const TSC_NO_CHECK = new Set(["--watch", "-w", "--version", "-v", "--help", "-h", "--init", "--showConfig", "--all"]);
const SOURCE_FILE = /\.([cm]?[jt]sx?|vue|svelte|astro)$/;
function basename(token: string): string {
  return token.split("/").pop() ?? token;
}

export interface TestRun {
  runner: string;
  /** The words after the runner, for a unit runner that may take the quick lane; null for one that never does. */
  args: string[] | null;
  /** A static command, a whole browser suite or a whole `bun test` typed as is: a project that takes its own slot in its make targets does not cover it. */
  raw?: true;
  /** The words a typed `bun test` names that no flag claims, judged where it runs (`isLargeBunTest`). */
  words?: string[];
  /** eslint over the whole tree, typed: a static run. */
  eslint?: true;
  /** A `lint` or `lint:*` package script run: whole-tree only when its body runs eslint over the tree. */
  lintScript?: true;
}

/** `args` from the first word that is no flag: the command a package runner runs, with that command's own flags. */
const fromProgram = (args: string[]): string[] => {
  const at = args.findIndex((a) => !a.startsWith("-"));
  return at === -1 ? [] : args.slice(at);
};

/** A package script run: only a `test…` script may take the quick lane (`check` and `e2e` are whole gates). */
function scriptRun(runner: string, { script, rest }: ManagerCall): TestRun {
  const unit = /^(t|tests?([-:_].+)?)$/.test(script) && !script.includes("e2e");
  return { runner, args: unit ? rest : null };
}

/** Flags that pick tests by name: a run with one is a selection, never the whole suite. */
const BUN_NAME_PICKS = new Set(["-t", "--test-name-pattern", "--testNamePattern", "--only"]);
/**
 * A typed `bun test`: the whole suite when it names no test file, filter or name pattern (`raw`, as a whole
 * `playwright test`). Words it names that no flag claims are checked in needsSlot (`isLargeBunTest`).
 */
function bunTest(args: string[]): TestRun {
  const words: string[] = [];
  let byName = false;
  for (let i = 0; i < args.length; i++) {
    const word = args[i];
    if (word === "#") break;
    if (word.startsWith("-")) {
      if (BUN_NAME_PICKS.has(word.split("=")[0])) byName = true;
      if (MANAGER_VALUE_FLAGS.get("bun")?.has(word)) i++;
    } else words.push(word);
  }
  if (byName) return { runner: "bun test", args };
  return words.length === 0 ? { runner: "bun test", args, raw: true } : { runner: "bun test", args, words };
}

/** Does a static check name the source files it looks at? Then it is a small run and stays outside the slot. */
function namesSourceFile(words: string[]): boolean {
  for (let i = 0; i < words.length; i++) {
    const word = words[i];
    if (word === "#") break;
    if (word === "--outFile") i++;
    else if (!word.startsWith("-") && SOURCE_FILE.test(word)) return true;
  }
  return false;
}

interface ManagerCall {
  manager: string;
  /** The script or subcommand: the first word that is no flag, no flag's value and no `run`. */
  script: string;
  /** `run` stood before it. */
  ran: boolean;
  /** The words before the script. */
  flags: string[];
  /** The words after it. */
  rest: string[];
}

/** A package manager call read up to the script it names, or null for another program or a call that names none. */
function managerCall(tokens: string[]): ManagerCall | null {
  const manager = basename(tokens[0] ?? "");
  const valueFlags = MANAGER_VALUE_FLAGS.get(manager);
  if (!valueFlags) return null;
  const args = tokens.slice(1);
  let ran = false;
  for (let i = 0; i < args.length; i++) {
    const word = args[i];
    if (valueFlags.has(word)) i++;
    else if (word.startsWith("-")) continue;
    else if (!ran && (word === "run" || word === "run-script")) ran = true;
    else return { manager, script: word, ran, flags: args.slice(0, i), rest: args.slice(i + 1) };
  }
  return null;
}

/** The test run or static check a package manager call is, else null. npm needs `run` before a script; the others take the bare name. */
function managerRun(call: ManagerCall): TestRun | null {
  const { manager, script, ran, rest } = call;
  const bare = !ran && manager !== "npm";
  if ((ran || bare) && STATIC_SCRIPT.test(script)) {
    // A watcher never ends and would hold the slot; after an npm script `-w` names a workspace.
    const watches = script.includes("watch") || rest.includes("--watch") || (manager !== "npm" && rest.includes("-w"));
    return watches ? null : staticRun(rest);
  }
  if ((ran || (bare && manager !== "bun")) && LINT_SCRIPT.test(script) && !script.includes("watch")) {
    return { runner: "static", args: null, raw: true, lintScript: true };
  }
  if (bare && script === "eslint") return testRun(["eslint", ...rest]);
  if (ran && TEST_SCRIPT.test(script)) return scriptRun(`${manager} run ${script}`, call);
  if (manager === "bun") {
    if (ran) return testRun([script, ...rest]);
    if (script === "test") return bunTest(rest);
    return script === "x" ? testRun(fromProgram(rest)) : null;
  }
  if (ran) return null;
  if (script === "test" || script === "t") return scriptRun(`${manager} test`, call);
  if (script === "exec" || script === "dlx") return testRun(fromProgram(rest));
  return bare && TEST_SCRIPT.test(script) ? scriptRun(`${manager} ${script}`, call) : null;
}

/** Playwright flags whose value is the next word. */
const PLAYWRIGHT_VALUE_FLAGS = new Set([
  "-c", "--config", "--project", "--reporter", "-j", "--workers", "--retries", "--timeout", "--global-timeout",
  "--max-failures", "--output", "--trace", "--repeat-each", "--shard", "--tsconfig",
]);
/** Playwright flags that pick tests, or run none. */
const PLAYWRIGHT_PICKS = new Set(["-g", "--grep", "--last-failed", "--only-changed", "--test-list", "--list", "--ui", "--help", "-h"]);

/** Does a typed `playwright test` name no file and no title? Then it is every browser test there is. */
function isWholeSuite(words: string[]): boolean {
  for (let i = 0; i < words.length; i++) {
    const word = words[i];
    if (word === "#") break;
    if (PLAYWRIGHT_VALUE_FLAGS.has(word)) i++;
    else if (!word.startsWith("-") || PLAYWRIGHT_PICKS.has(flagName(word))) return false;
  }
  return true;
}

/** A whole-project static check, or null when this one names its files. */
function staticRun(words: string[]): TestRun | null {
  return namesSourceFile(words) ? null : { runner: "static", args: null, raw: true };
}

/** eslint's flags that take the next word as their value. */
const ESLINT_VALUE_FLAGS = new Set(["-c", "--config", "--ext", "-f", "--format", "-o", "--output-file", "--max-warnings", "--cache-location", "--rulesdir", "--plugin", "--parser", "--parser-options", "--resolve-plugins-relative-to", "--ignore-pattern", "--rule", "--env", "--global", "--report-unused-disable-directives-severity", "--cache-strategy", "--fix-type", "--concurrency", "--suppressions-location", "--suppress-rule", "--stdin-filename", "--ignore-path"]);
/** eslint calls that lint nothing or never end, as TSC_NO_CHECK does for tsc. */
const ESLINT_NO_CHECK = new Set(["--version", "-v", "--help", "-h", "--init", "--env-info", "--print-config", "--inspect-config"]);

/** Does eslint name only single source files, none by a glob or a directory? Then it is a small run and stays outside the slot. */
function eslintNamesOnlyFiles(args: string[]): boolean {
  let files = 0;
  for (let i = 0; i < args.length; i++) {
    const word = args[i];
    if (word === "#") break;
    if (word.startsWith("-")) {
      if (ESLINT_VALUE_FLAGS.has(word)) i++;
    } else if (SOURCE_FILE.test(word) && !/[*?[\]{}]/.test(word)) files++;
    else return false;
  }
  return files > 0;
}

/** A whole-tree eslint run (no path, a directory or a glob): a static run. */
function eslintRun(args: string[]): TestRun | null {
  if (args.some((a) => ESLINT_NO_CHECK.has(a))) return null;
  return eslintNamesOnlyFiles(args) ? null : { runner: "static", args: null, raw: true, eslint: true };
}

/** The test run or static check this simple command is, else null. */
function testRun(simple: string[]): TestRun | null {
  const { prefix, command: tokens } = splitWrappers(simple);
  if (tokens.length === 0) return null;
  // Already under a slot by its own word, or `command -v tsc`, which only looks the program up.
  if (prefix.some((t) => /^FACTORY_SLOT_ACTIVE=./.test(t))) return null;
  if (prefix.includes("command") && prefix.some((t) => t === "-v" || t === "-V")) return null;
  const name = basename(tokens[0]);
  const args = tokens.slice(1);
  const positional = args.filter((a) => !a.startsWith("-"));
  const gate = (runner: string): TestRun => ({ runner, args: null });

  if (JS_TEST_BINARIES.has(name)) return { runner: name, args: name === "vitest" && args[0] === "run" ? args.slice(1) : args };
  if (RUNNERS.has(name)) return testRun(fromProgram(args));
  if (name === "tsc" || name === "tsgo") return args.some((a) => TSC_NO_CHECK.has(a)) ? null : staticRun(args);
  if (name === "eslint") return eslintRun(args);
  const call = managerCall(tokens);
  if (call) return managerRun(call);

  switch (name) {
    case "playwright":
      if (positional[0] !== "test") return null;
      return isWholeSuite(args.slice(args.indexOf("test") + 1)) ? { ...gate("playwright"), raw: true } : gate("playwright");
    case "make":
    case "gmake": {
      // Every positional, not the first: `make -C dir check` and `make -j 4 test` carry flag values.
      const target = positional.find((a) => MAKE_TARGET.test(a));
      if (target) return gate(`make ${target}`);
      return makeInvocation(args).targets.some((a) => STATIC_TARGET.test(a)) ? gate("static") : null;
    }
    case "python":
    case "python3": {
      const m = args.indexOf("-m");
      const module = args[m + 1] ?? "";
      return m !== -1 && ["pytest", "unittest"].includes(module)
        ? { runner: `python -m ${module}`, args: args.slice(m + 2) }
        : null;
    }
    case "uv":
    case "poetry": {
      const run = args.indexOf("run");
      if (run === -1) return null;
      // Skip flags after `run`, and the value of the ones that take one (`uv run --with x pytest`).
      const rest = args.slice(run + 1);
      let k = 0;
      while (k < rest.length && rest[k].startsWith("-")) k += UV_VALUE_FLAGS.has(rest[k]) ? 2 : 1;
      return testRun(rest.slice(k));
    }
    case "cargo":
    case "go":
      return positional[0] === "test" ? gate(`${name} test`) : null;
    case "xcodebuild":
      return positional.some((a) => a === "test" || a === "test-without-building") ? gate("xcodebuild test") : null;
    default:
      return null;
  }
}

/** The runner name when this simple command is a test run or a static check, else null. */
export function testRunner(simple: string[]): string | null {
  return testRun(simple)?.runner ?? null;
}

/** At most this many named files across one wrapped command still count as "a few". */
const QUICK_MAX_FILES = 5;
/** One test file by its name: `x.test.ts`, `x.spec.tsx`, `test_x.py`, `x_test.py`. A glob or a variable names no count. */
const TEST_FILE = /^[^*?[\]{}$\0]*(\.(test|spec)\.[cm]?[jt]sx?|(?<=^|\/)test_[^/*?[\]{}$\0]*\.py|_test\.py)$/;
/**
 * Flags a quick run may carry: these, those whose value is the next word, and any `--flag=value`. Every other flag
 * keeps the line, since its next word may be no selection at all (`--ignore x.test.ts` runs all the rest).
 */
const TEST_BOOLEAN_FLAGS = new Set([
  "--", "-x", "-v", "-vv", "-q", "-s", "-u", "-i", "--bail", "--only", "--only-failures", "--lf", "--run", "--verbose",
  "--quiet", "--silent", "--coverage", "--no-coverage", "--update-snapshots", "--smol", "--isolate", "--ci",
  "--runInBand", "--runTestsByPath", "--no-cache", "--no-color", "--passWithNoTests", "--pass-with-no-tests",
]);
const TEST_VALUE_FLAGS = new Set([
  "-t", "--test-name-pattern", "--testNamePattern", "--timeout", "--testTimeout", "--reporter", "--reporter-outfile",
  "--preload", "-r", "-c", "--config", "--project", "--root", "--environment", "-k", "-m", "--tb", "--maxfail", "-n",
]);

/** How many test files these words name, or null when any word selects something else (a directory, a filter, none). */
function namedFiles(args: string[]): number | null {
  let files = 0;
  for (let i = 0; i < args.length; i++) {
    const word = args[i];
    if (word === "#") break;
    if (word.startsWith("-")) {
      if (word.startsWith("--watch")) return null;
      if (TEST_VALUE_FLAGS.has(word)) i++;
      else if (!TEST_BOOLEAN_FLAGS.has(word) && !/^--[^=]+=/.test(word)) return null;
    } else if (TEST_FILE.test(word.replace(/::.*$/, ""))) files++;
    else return null;
  }
  return files > 0 ? files : null;
}

/** Does every test run in `body` name its test files, a few in all? Then it takes the quick lane, not the line. */
export function isQuick(body: string, dir: string, env: Record<string, string | undefined>): boolean {
  let total = 0;
  for (const simple of splitIntoCommands(body)) {
    const run = testRun(simple);
    // A lint script that runs no eslint over the tree is no test run: it does not take the quick lane away.
    if (run?.lintScript && !lintScriptIsWholeTree(simple, dir, env)) continue;
    if (!run) {
      // A runner further in (`then make check`, `caffeinate bun test`) is one nobody judged: keep the line.
      if (simple.some((_, at) => at > 0 && testRun(simple.slice(at)) !== null)) return false;
      continue;
    }
    const files = run.args && namedFiles(run.args);
    if (!files) return false;
    total += files;
  }
  return total > 0 && total <= QUICK_MAX_FILES;
}

/** Commands that take their own slot, or are the slot: never wrap those. */
function takesOwnSlot(simple: string[]): boolean {
  const tokens = unwrapWrappers(simple);
  const name = basename(tokens[0] ?? "");
  return (name === "agw" && tokens[1] === "check") || (name === "factory" && tokens[1] === "slot");
}

/** Does the project's Makefile or package.json already take a slot itself (`slot run`, or `agw check`, which does)? */
function projectHasSlot(dir: string): boolean {
  for (const file of ["Makefile", "package.json"]) {
    try {
      if (readFileSync(`${dir}/${file}`, "utf8").match(/slot run|agw check/)) return true;
    } catch {
      // no such file: nothing to find
    }
  }
  return false;
}

/** A line without its shell or make comment; a `#` inside quotes stays. */
const withoutComment = (line: string): string =>
  line.replace(/("(?:\\.|[^"\\])*"|'[^']*')|(^|\s)#.*$/g, (_match, quoted?: string) => quoted ?? "");

const VARIABLE = /^ *(?:(?:export|override) +)*([\w.-]+) *(?::{1,3}|[?+])?=(.*)$/;
/** `define NAME … endef`: a variable whose value is the block's lines. */
const DEFINE = /^ *(?:(?:export|override) +)*define +([\w.-]+)[^\n]*\n([\s\S]*?)^ *endef\b/gm;
/** The variable a `$(NAME)`, `${NAME}`, `$(NAME:a=b)` or `$(call NAME,…)` reads. */
const REFERENCE = /\$[({](?:call +)?([\w.-]+)(?=[)}:,])/g;

/**
 * Does the recipe of `target` in this Makefile call `basalt-apple-slot`, by name or through a variable that holds it
 * (`APPLE_SLOT := bunx … basalt-apple-slot`)? Such a target takes the Apple slot itself, so a second slot around it
 * would hold one while it waits on the first. Only the target's own rules are read, and any mention outside a comment
 * counts (an `echo` of the name too): a wrong "yes" runs one test unbounded, a wrong "no" hangs it until it is killed.
 */
function recipeTakesAppleSlot(makefile: string, target: string): boolean {
  const lines = makefile.replace(/\\\n/g, " ").split("\n");
  const holders = new Set<string>();
  const mentions = (text: string): boolean =>
    /\bbasalt-apple-slot\b/.test(text) || [...text.matchAll(REFERENCE)].some(([, name]) => holders.has(name));
  const assigned = lines.flatMap((line) => {
    const match = VARIABLE.exec(withoutComment(line));
    return match ? [[match[1], match[2]]] : [];
  });
  const defined = [...lines.join("\n").matchAll(DEFINE)].map(([, name, body]) => [name, body.split("\n").map(withoutComment).join("\n")]);
  const variables = [...assigned, ...defined];
  // a variable may name one defined further down
  for (let size = -1; size !== holders.size; ) {
    size = holders.size;
    for (const [name, value] of variables) if (mentions(value)) holders.add(name);
  }
  return lines.some((rule, at) => {
    if (!/^[^\t#=]*:(?!=)/.test(rule) || !rule.split(":")[0].trim().split(/\s+/).includes(target)) return false;
    const recipe = [rule.slice(rule.indexOf(":") + 1), ...recipeLines(lines, at).tabs];
    return recipe.some((line) => mentions(withoutComment(line.trim().replace(/^[@+-]+/, ""))));
  });
}

/** Does `target`'s recipe in `dir` take the Apple slot itself? */
function takesAppleSlot(target: string, dir: string): boolean {
  if (!existsSync(`${dir}/Makefile`)) return false;
  return recipeTakesAppleSlot(readFileSync(`${dir}/Makefile`, "utf8"), target);
}

/**
 * Is this `make` call one whose every test or static target takes the Apple slot itself? Only those targets are named:
 * the call runs the others too, so one that does not keeps the whole run wrapped.
 */
function appleSlotRun(simple: string[], dir: string): boolean {
  const [program = "", ...args] = splitWrappers(simple).command;
  if (!["make", "gmake"].includes(basename(program))) return false;
  const named = makeInvocation(args).targets.filter((t) => MAKE_TARGET.test(t) || STATIC_TARGET.test(t));
  return named.length > 0 && named.every((t) => takesAppleSlot(t, dir));
}

// ── The box path: a lead's typed tools run where the project's warm box is ───

/** The tools a lead types by hand that a warm box runs. `bun lint` and `bun check` are named apart from a step `check`. */
const BOX_BINARIES = new Set(["tsc", "tsgo", "oxlint", "stylelint", "vitest"]);
const BUN_BOX_COMMANDS = new Set(["lint", "check"]);
/** Wrappers that feed the tool from this line, or act on this machine. */
const LOCAL_WRAPPERS = new Set(["command", "xargs", "sudo", "doas", "nohup", "caffeinate"]);
/** Reaches something only this machine has. */
const MINI_WORDS = /localhost|127\.0\.0\.1|op:\/\//;

/** Is this simple command one of those tools, run once and writing no source? Its step's word, else null. */
function boxTool(simple: string[]): string | null {
  const { prefix, command: tokens } = splitWrappers(simple);
  if (prefix.some((t) => /^FACTORY_SLOT_ACTIVE=./.test(t) || LOCAL_WRAPPERS.has(basename(t)))) return null;
  const [program = "", ...args] = tokens;
  const name = basename(program);
  if (name === "bun" && BUN_BOX_COMMANDS.has(args[0] ?? "")) return runsOnce(args) ? `bun-${args[0]}` : null;
  if (name === "bun" && (args[0] === "x" || args[0] === "run")) return boxTool(args.slice(1));
  if (name === "bun" && BOX_BINARIES.has(args[0] ?? "")) return boxTool(args);
  if (RUNNERS.has(name)) return boxTool(fromProgram(args));
  if (name === "pnpm" && args[0] === "exec") return boxTool(args.slice(1));
  if (!BOX_BINARIES.has(name) || !runsOnce(args)) return null;
  if ((name === "tsc" || name === "tsgo") && args.some((a) => TSC_NO_CHECK.has(a))) return null;
  if (name === "vitest" && ["watch", "dev"].includes(args[0] ?? "")) return null;
  return name;
}

/**
 * The package script Bun runs in place of the program these words name (`bun lint`, `bun run vitest`), or null for
 * Bun's own command and for a name the package does not declare.
 */
function scriptInPlace(simple: string[], dir: string, env: Record<string, string | undefined>): string | null {
  const call = managerCall(splitWrappers(simple).command);
  if (!call || call.manager !== "bun") return null;
  const { script, ran, flags, rest } = call;
  if (!ran && (script === "x" || (BUN_BOX_COMMANDS.has(script) && [...flags, ...rest].includes("--no-script")))) return null;
  const packageDir = packageDirOf(call, dir, env);
  return packageDir === null ? null : packageScriptBody(packageDir, script);
}

/** Neither watching, fixing nor only asking the tool about itself. */
function runsOnce(args: string[]): boolean {
  return !args.some((a) => /^(-w|-u|-b)$/.test(a) || /^--(watch|fix|write|update|build|outDir|declarationDir|ui$|version|help)/.test(a));
}

/** The checkout or worktree holding `dir`, or null outside one. */
function treeRoot(dir: string): string | null {
  for (let at = resolve(dir); ; at = resolve(at, "..")) {
    if (existsSync(`${at}/.git`)) return at;
    if (at === resolve(at, "..")) return null;
  }
}

/** Does every path these words name lie in the tree? Only the worktree travels to a box. */
function staysInTree(words: string[], dir: string, root: string): boolean {
  return words.every((word) => {
    const value = word.slice(word.indexOf("=") + 1);
    if (value.startsWith("~")) return false;
    if (!value.startsWith("/") && !value.split("/").includes("..")) return true;
    const full = resolve(dir, value);
    return full === "/dev/null" || full === root || full.startsWith(`${root}/`);
  });
}

/** Does this recipe line only run a box tool, or print? */
function boxRecipeLine(line: string, dir: string, root: string): boolean {
  if (/[$`|<>]/.test(line) || MINI_WORDS.test(line)) return false;
  return splitIntoCommands(line).every(
    (simple) => simple[0] === "echo" || (boxTool(simple) !== null && staysInTree(simple, dir, root)),
  );
}

/**
 * The tab lines under the rule at `at`, read as make reads them: past blank, comment and conditional lines, so the lines of
 * every branch are there. `conditional` says there was one, and make may or may not take its lines.
 */
function recipeLines(lines: string[], at: number): { tabs: string[]; conditional: boolean } {
  const tabs: string[] = [];
  let conditional = false;
  for (let i = at + 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.startsWith("\t")) tabs.push(line);
    else if (/^\s*(ifn?(def|eq)|else|endif)(?=\s|$)/.test(line)) conditional = true;
    // these end the recipe: the tab lines after a `define` are its body
    else if (/^\s*(include|define)(?=\s|$)/.test(line)) return { tabs, conditional: true };
    else if (line.trim() !== "" && !line.trim().startsWith("#")) break;
  }
  return { tabs, conditional };
}

/**
 * Does `make <target>` in `dir` run box tools and nothing else? Read off the Makefile, prerequisites included: a
 * target that also builds, deploys or calls a script stays where it is.
 */
function targetRunsOnlyTools(makefile: string, target: string, dir: string, root: string, seen = new Set<string>()): boolean {
  seen.add(target);
  const lines = makefile.replace(/\\\n/g, " ").split("\n");
  const rules = lines.filter((l) => /^[^\t#=]*:(?!=)/.test(l) && l.split(":")[0].trim().split(/\s+/).includes(target));
  // a second rule of the name adds to it: read neither rather than half
  if (rules.length !== 1) return false;
  const at = lines.indexOf(rules[0]);
  const [head, ...inline] = lines[at].slice(lines[at].indexOf(":") + 1).split("#")[0].split(";");
  const body = recipeLines(lines, at);
  if (body.conditional) return false;
  const recipe = [...inline, ...body.tabs];
  const commands = recipe.map((l) => l.trim().replace(/^[@+-]+/, "")).filter((l) => l !== "" && !l.startsWith("#"));
  const needs = head.trim().split(/\s+/).filter(Boolean);
  if (commands.length + needs.length === 0) return false;
  return (
    commands.every((l) => boxRecipeLine(l, dir, root)) &&
    needs.every((n) => seen.has(n) || targetRunsOnlyTools(makefile, n, dir, root, seen))
  );
}

/** The make targets step, for a call of one target whose recipe is box tools only. */
function boxMake(simple: string[], dir: string, root: string): { dir: string; word: string } | null {
  const [program = "", ...args] = splitWrappers(simple).command;
  if (!["make", "gmake"].includes(basename(program))) return null;
  if (args.some((a) => a.includes("=") || /^(-f|--file|--makefile|-n|--dry-run)/.test(a))) return null;
  const { targets } = makeInvocation(args);
  const target = runDir(simple, dir, {});
  if (targets.length !== 1 || projectHasSlot(target)) return null;
  let makefile: string;
  try {
    makefile = readFileSync(`${target}/Makefile`, "utf8");
  } catch {
    return null; // no Makefile to read: nothing says what the target runs
  }
  return targetRunsOnlyTools(makefile, targets[0], target, root) ? { dir: target, word: `make ${targets[0]}` } : null;
}

/** Redirections and nothing else: what may stay behind the slot call. */
const REDIRECTS = /^(\s*(\d*>>?(&\d|\s*[^\s<>|&;'"$`]+)|&>>?\s*[^\s<>|&;'"$`]+|\d*<\s*[^\s<>|&;'"$`]+))*\s*$/;

/** A segment cut at its pipes, each stage with the index its redirections start at; null when a quote stays open. */
function pipeStages(text: string): { text: string; redirect: number }[] | null {
  const stages: { text: string; redirect: number }[] = [];
  let start = 0;
  let redirect = -1;
  let quote = "";
  for (let i = 0; i <= text.length; i++) {
    const c = text[i];
    if (quote) {
      if (c === "\\" && quote === '"') i++;
      else if (c === quote) quote = "";
      else if (c === undefined) return null;
    } else if (c === "\\") i++;
    else if (c === "'" || c === '"') quote = c;
    else if (c === undefined || c === "|") {
      const stage = text.slice(start, i);
      stages.push({ text: stage, redirect: redirect === -1 ? stage.length : redirect - start });
      start = i + 1;
      redirect = -1;
    } else if (redirect === -1 && (c === ">" || c === "<" || (c === "&" && text[i + 1] === ">"))) {
      // the descriptor in `2>&1` belongs to the redirection
      let at = i;
      while (/\d/.test(text[at - 1] ?? "")) at--;
      redirect = /\s/.test(text[at - 1] ?? " ") ? at : i;
    }
  }
  return stages;
}

interface BoxOpts {
  env: Record<string, string | undefined>;
  cores: number;
  boxProjects: () => ReadonlySet<string>;
}

/**
 * The segment with its one box tool stage put into a slot that may leave the mini, or null when it holds none, or
 * cannot be taken apart. The rest of the pipe and the redirections stay here: a box returns no ignored log file.
 * No `--quick`: the quick lane is the mini only.
 */
function boxSegment(body: string, dir: string, opts: BoxOpts): { command: string; runner: string } | null {
  if (!opts.env.FACTORY_SESSION?.startsWith("lead-")) return null;
  // a substitution runs on this line and hides pipes of its own from the split
  const stages = /\$\(|`/.test(body) ? null : pipeStages(body);
  if (!stages) return null;
  let found: { at: number; dir: string; root: string; word: string; inner: string; rest: string } | null = null;
  for (const [at, stage] of stages.entries()) {
    const inner = stage.text.slice(0, stage.redirect).trim();
    const rest = stage.text.slice(stage.redirect);
    const simples = splitIntoCommands(inner);
    if (simples.length !== 1) continue;
    const root = treeRoot(dir);
    if (!root) return null;
    // a script of that name can do anything: it goes only where it runs box tools and nothing else
    const script = scriptInPlace(simples[0], dir, opts.env);
    if (script !== null && !boxRecipeLine(script, dir, root)) continue;
    const tool = boxTool(simples[0]);
    const hit = tool ? { dir, word: tool } : boxMake(simples[0], dir, root);
    if (!hit) continue;
    // two tools in one pipe would hold one slot each and wait on the other
    if (found || /[$`]/.test(inner) || MINI_WORDS.test(inner) || !REDIRECTS.test(rest)) return null;
    if (!staysInTree(simples[0], dir, root)) return null;
    found = { at, inner, rest, root, ...hit };
  }
  if (!found || !opts.boxProjects().has(repoName(found.root))) return null;
  const { at, inner, rest, word } = found;
  // the project is the checkout, not the subdirectory the tool runs in
  const wrapped = slotWrap(inner, { dir: found.root, runner: word, quick: false, cores: opts.cores });
  const lead = stages[at].text.match(/^\s*/)?.[0] ?? "";
  const space = stages[at].text.match(/\s*$/)?.[0] ?? "";
  const tail = rest.trim() ? ` ${rest.trim()}${space}` : space;
  const command = stages.map((s, i) => (i === at ? `${lead}${wrapped}${tail}` : s.text)).join("|");
  return { command, runner: word };
}

const BOX_CACHE_MS = 60 * 60_000;

/**
 * The projects whose steps ran in a warm box in the last week: what the step hosts admit and box. The answer is kept
 * for an hour. A read that fails is not kept and boxes nothing, so the command runs as it did without this path.
 */
export function readBoxProjects(env: Record<string, string | undefined>): ReadonlySet<string> {
  const dir = `${env.XDG_CACHE_HOME ?? `${env.HOME}/.cache`}/test-slot`;
  const cache = `${dir}/box-projects.json`;
  try {
    if (Date.now() - statSync(cache).mtimeMs < BOX_CACHE_MS) return new Set(JSON.parse(readFileSync(cache, "utf8")));
  } catch {
    // no cache yet, or an unreadable one: ask the factory
  }
  try {
    const read = Bun.spawnSync(["factory", "read", "machine-use", "--format", "json"], {
      env,
      timeout: 3000,
      stdout: "pipe",
      stderr: "ignore",
    });
    if (read.exitCode !== 0) return new Set();
    const answer: { machines: { boxRuns: { project: string }[] }[] } = JSON.parse(read.stdout.toString());
    const projects = [...new Set(answer.machines.flatMap((m) => m.boxRuns.map((r) => r.project)))];
    mkdirSync(dir, { recursive: true });
    writeFileSync(cache, JSON.stringify(projects));
    return new Set(projects);
  } catch {
    // an answer of another shape or an unwritable cache: a throw here would drop the whole rewrite
    return new Set();
  }
}

/** `cd <dir> && rest` with a plain directory word: the part that must stay outside the wrapper. */
const LEADING_CD = /^cd\s+((?:"[^"$`\\]+"|'[^']+'|[\w@%+=:,./~-]+))\s*&&\s*([\s\S]+)$/;

/** A list of plain `cd`s that `;` or a newline closes: only such a list surely moves the shell for what follows. */
const CLOSED_CD_LIST = /^cd[ \t]+(?:"[^"$`\\]+"|'[^']+'|[\w@%+=:,./~-]+)(?:\s*&&\s*cd[ \t]+(?:"[^"$`\\]+"|'[^']+'|[\w@%+=:,./~-]+))*[ \t]*[;\n]\s*/;
const CD_WORD = /cd[ \t]+("[^"]+"|'[^']+'|[^\s;&]+)/g;

/** The directory the closed `cd` lists that open `body` lead to from `dir`; `dir` when a later command moves again. */
function afterLeadingCds(body: string, dir: string, env: Record<string, string | undefined>): string {
  let rest = body;
  let moved = dir;
  for (let list = CLOSED_CD_LIST.exec(rest); list; list = CLOSED_CD_LIST.exec(rest)) {
    for (const [, word] of list[0].matchAll(CD_WORD)) moved = resolveDir(word, moved, env);
    rest = rest.slice(list[0].length);
  }
  const movesAgain = splitIntoCommands(rest).some((tokens) => ["cd", "pushd", "popd"].includes(unwrapWrappers(tokens)[0]));
  return movesAgain ? dir : moved;
}

function shQuote(text: string): string {
  return `'${text.replace(/'/g, `'\\''`)}'`;
}

function repoName(cwd: string): string {
  const main = cwd.replace(/\/\.claude\/worktrees\/.*$/, "");
  return basename(main) || "session";
}

export interface Rewrite {
  command: string;
  runner: string;
  /** At least one wrapped run took the quick lane. */
  quick: boolean;
}

/** What the agent is told with a quick rewrite: it never sees the rewritten command, only the slot's exit 124. */
export const QUICK_NOTE =
  "test-slot: this run of named test files took the quick lane (--quick, stopped after 2 min, exit 124). " +
  "To run it without --quick, write the slot yourself around the whole command: `factory slot run -- sh -c '<command>'`.";

/**
 * The wrapped command, or null when the command is left as written.
 * `cores` and `which` are parameters so tests do not depend on the machine.
 */
export function rewrite(
  command: string,
  opts: {
    cwd: string;
    env: Record<string, string | undefined>;
    cores: number;
    hasFactory: boolean;
    boxProjects?: () => ReadonlySet<string>;
  },
): Rewrite | null {
  if (!opts.hasFactory || opts.env.FACTORY_SLOT_ACTIVE) return null;
  const box: BoxOpts = { env: opts.env, cores: opts.cores, boxProjects: opts.boxProjects ?? (() => new Set()) };

  const simples = splitIntoCommands(command);
  if (simples.some(takesOwnSlot)) return null;

  const segments = splitChain(command);
  if (segments) {
    const cut = rewriteSegments(segments, opts.cwd, box);
    if (cut || segments.length > 1) return cut;
  }
  if (!simples.some((simple) => testRunner(simple) !== null)) return null;

  // One segment, or a chain that cannot be split safely: the whole command takes the slot.
  let prefix = "";
  let body = command.trim();
  let dir = opts.cwd;
  const cd = LEADING_CD.exec(body);
  if (cd) {
    prefix = `cd ${cd[1]} && `;
    body = cd[2];
    dir = resolveDir(cd[1], opts.cwd, opts.env);
  }
  const inDir = afterLeadingCds(body, dir, opts.env);
  const run = needsSlot(body, inDir, opts.env);
  if (!run) return null;
  // A chain that cannot be split and holds an Apple-slot run stays whole: a slot around it would be held while that run waits for the Apple slot.
  if (splitIntoCommands(body).some((simple) => appleSlotRun(simple, runDir(simple, inDir, opts.env)))) return null;
  const quick = isQuick(body, inDir, opts.env);
  return { command: prefix + slotWrap(body, { ...run, quick, cores: opts.cores }), runner: run.runner, quick };
}

/** Where `cd <word>` leads from `base`; `cd -` is unknown, so the directory stays. */
function resolveDir(word: string, base: string, env: Record<string, string | undefined>): string {
  const target = word.replace(/^["']|["']$/g, "");
  if (target === "-") return base;
  return resolve(base, target.startsWith("~") ? (env.HOME ?? "") + target.slice(1) : target);
}

/**
 * The directory one test run executes in: a package manager's `--cwd` or `--prefix` moves it from `dir`, and so
 * does make's `-C` / `--directory`, each one relative to the last (GNU make's order). Other runners run where the segment's directory says.
 */
function runDir(simple: string[], dir: string, env: Record<string, string | undefined>): string {
  const tokens = unwrapWrappers(simple);
  const call = managerCall(tokens);
  if (call) return packageDirOf(call, dir, env) ?? dir;
  const [program = "", ...args] = tokens;
  if (!["make", "gmake"].includes(basename(program))) return dir;
  const directories = makeInvocation(args).directories;
  // A value the shell expands at run time names no path here (\0 is the tokenizer's stand-in for `$(…)`).
  if (directories.some((value) => /[$`\0]/.test(value))) return dir;
  return directories.reduce((from, value) => resolveDir(value, from, env), dir);
}

/** Is this path a directory now? A path that does not exist is not one. */
function isDirectory(path: string): boolean {
  try {
    return statSync(path).isDirectory();
  } catch {
    return false;
  }
}

/** A word the shell expands at run time, so it names no count (\0 is the tokenizer's stand-in for `$(…)`). */
const SHELL_EXPANSION = /[$`\0*?[{]/;

/**
 * Is a typed `bun test` with these words more than a few files: over QUICK_MAX_FILES test files, any directory, or a
 * word the shell expands? A name filter counts as neither.
 */
function isLargeBunTest(words: string[], dir: string): boolean {
  if (words.filter((word) => TEST_FILE.test(word)).length > QUICK_MAX_FILES) return true;
  return words.some((word) => {
    const path = resolve(dir, word);
    return isDirectory(path) || (SHELL_EXPANSION.test(word) && !existsSync(path));
  });
}

/**
 * Where the first run in `body` that takes no slot of its own executes, with its runner; null when
 * every run takes its own. A slot run nested in the wrapper reuses its slot, so wrapping a mix is safe.
 */
function needsSlot(body: string, dir: string, env: Record<string, string | undefined>): { dir: string; runner: string } | null {
  for (const simple of splitIntoCommands(body)) {
    const run = testRun(simple);
    if (!run) continue;
    if (run.lintScript && !lintScriptIsWholeTree(simple, dir, env)) continue;
    if (run.raw && isBunStaticScript(simple, dir, env)) continue;
    const target = runDir(simple, dir, env);
    if (appleSlotRun(simple, target)) continue;
    const large = run.raw || (run.words !== undefined && isLargeBunTest(run.words, target));
    if (large || !existsSync(target) || !projectHasSlot(target)) return { dir: target, runner: run.runner };
  }
  return null;
}

/** Package manager flags that move the run into another directory (the value is the next word). */
const PACKAGE_DIR_FLAGS = new Set(["--cwd", "--dir", "-C", "--prefix"]);
/** Package manager flags that run the script in several packages: a workspace run keeps the queue. */
const WORKSPACE_FLAGS = new Set(["--filter", "-F", "--workspace", "--workspaces", "-ws", "-r", "--recursive"]);
/** One of Bun's own static commands, with flags only after it: `bun check --no-script`, `bun fmt --no-script --check`. */
const BUN_STATIC_COMMAND = /^bun (check|lint|fmt)(\s+--?[\w-]+)*$/;

/** Every `&&`, `;` or newline part is one of Bun's static commands: no pipe, redirect, background or other command. */
function onlyBunStaticCommands(body: string): boolean {
  return body.split(/&&|;|\n/).every((part) => BUN_STATIC_COMMAND.test(part.trim()));
}

/** The flag a word names: `--cwd` for `--cwd=apps/api`, the word itself otherwise. */
const flagName = (word: string): string => word.split("=")[0];

/** The words that can move the run: those before the script, and after it, up to `--`, for npm and `bun test`, which read their own flags there too. */
function directoryWords({ manager, script, ran, flags, rest }: ManagerCall): string[] {
  if (manager !== "npm" && !(manager === "bun" && script === "test" && !ran)) return flags;
  const dashes = rest.indexOf("--");
  return [...flags, ...(dashes === -1 ? rest : rest.slice(0, dashes))];
}

/**
 * The directory the package manager run executes in: the one `--cwd dir` or `--cwd=dir` names, else the segment's.
 * Null when the value cannot be read here (a shell variable, or a flag with no value).
 */
function packageDirOf(call: ManagerCall, dir: string, env: Record<string, string | undefined>): string | null {
  const args = directoryWords(call);
  const at = args.findIndex((a) => PACKAGE_DIR_FLAGS.has(flagName(a)));
  if (at === -1) return dir;
  const value = args[at].includes("=") ? args[at].slice(args[at].indexOf("=") + 1) : args[at + 1];
  if (!value || /[$`\0]/.test(value)) return null;
  return resolveDir(value, dir, env);
}

/** The `scripts` entry of the package.json in `dir`, or null when there is none to read. */
function packageScriptBody(dir: string, script: string): string | null {
  try {
    const manifest: { scripts?: Record<string, unknown> } = JSON.parse(readFileSync(`${dir}/package.json`, "utf8"));
    const body = manifest.scripts?.[script];
    return typeof body === "string" ? body : null;
  } catch {
    return null; // no package.json, or one that is not JSON: nothing says the script is cheap
  }
}

/**
 * Is this package-script run a script whose body is only Bun's static commands (`"typecheck": "bun check --no-script"`)?
 * Such a run costs less than the slot's admission, so it stays outside. A workspace run, any other body, or a script
 * the package does not have keeps the queue.
 */
function isBunStaticScript(simple: string[], dir: string, env: Record<string, string | undefined>): boolean {
  const call = managerCall(unwrapWrappers(simple));
  if (!call || !STATIC_SCRIPT.test(call.script)) return false;
  const words = [...call.flags, ...call.rest];
  if (words.some((a) => WORKSPACE_FLAGS.has(flagName(a)) || (call.manager === "npm" && a === "-w"))) return false;
  const packageDir = packageDirOf(call, dir, env);
  if (packageDir === null) return false;
  const body = packageScriptBody(packageDir, call.script);
  return body !== null && onlyBunStaticCommands(body);
}

/**
 * Does the package script a lead runs to lint (`npm run lint`, `bun run lint:src`) run eslint over the whole tree?
 * Its body is read: one part that is a whole-tree eslint run is enough. A workspace run, or a `--cwd` this hook cannot
 * read, keeps the queue; a script the package does not declare runs nothing and stays outside.
 */
function lintScriptIsWholeTree(simple: string[], dir: string, env: Record<string, string | undefined>): boolean {
  const call = managerCall(unwrapWrappers(simple));
  if (!call) return true;
  const words = [...call.flags, ...call.rest];
  if (words.some((a) => WORKSPACE_FLAGS.has(flagName(a)) || (call.manager === "npm" && a === "-w"))) return true;
  const packageDir = packageDirOf(call, dir, env);
  if (packageDir === null) return true;
  const body = packageScriptBody(packageDir, call.script);
  return body !== null && splitIntoCommands(body).some((part) => testRun(part)?.eslint === true);
}

function slotWrap(body: string, { dir, runner, quick, cores }: { dir: string; runner: string; quick: boolean; cores: number }): string {
  const workers = Math.max(1, Math.floor(cores / 2));
  const caps = [
    `"VITEST_MAX_WORKERS=\${VITEST_MAX_WORKERS:-${workers}}"`,
    `"PYTEST_XDIST_AUTO_NUM_WORKERS=\${PYTEST_XDIST_AUTO_NUM_WORKERS:-${workers}}"`,
  ].join(" ");
  const shell = '"${SHELL:-/bin/sh}"';
  return (
    `factory slot run ${quick ? "--quick " : ""}--name ${shQuote(`${repoName(dir)} ${runner}`)} -- ` +
    `env FACTORY_SLOT_ACTIVE=1 ${caps} ${shell} -c ${shQuote(body)}`
  );
}

interface Segment {
  text: string;
  /** The separator that follows it (`&&`, `;` or a newline), with its surrounding whitespace. */
  sep: string;
}

/** Shell keywords that open or continue a compound command: a chain containing one is not split at `;`. */
const COMPOUND_WORDS = new Set(["if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "select", "function", "!", "}"]);

/** Builtins that leave state for the segments after them, which a separate `sh -c` would not see. */
const STATE_WORDS = new Set(["set", "shopt", "source", ".", "unset", "alias", "declare", "local", "typeset", "read", "shift", "trap", "umask", "ulimit", "eval", "pushd", "popd"]);
/** Does the segment hold a command made only of variable assignments (`PORT=4000`, `A="x y"`, `V=$(cmd)`)? Those are not exported. */
function hasBareAssignment(text: string): boolean {
  return splitIntoCommands(text).some((tokens) => tokens.length > 0 && tokens.every((t) => /^[A-Za-z_][A-Za-z0-9_]*=/.test(t)));
}

/**
 * The command cut at its top-level `&&`, `;` and newlines, or null when that is not provably safe:
 * `||` (precedence: `a && b || c` is not `a && (b || c)`), `&`, subshells and groups, heredocs,
 * comments, compound commands (`for … ; do … ; done`), segments that leave shell state behind
 * (`PORT=4000;`, `set -o pipefail;`) and unbalanced quotes. A pipe stays inside
 * its segment. Quotes, `$(…)` and backticks hide their separators.
 */
export function splitChain(command: string): Segment[] | null {
  const segments: Segment[] = [];
  let start = 0;
  let i = 0;
  const n = command.length;

  const cut = (end: number, sepEnd: number): void => {
    const text = command.slice(start, end);
    if (text.trim()) segments.push({ text, sep: command.slice(end, sepEnd) });
    else if (segments.length > 0) segments[segments.length - 1].sep += command.slice(end, sepEnd);
    start = sepEnd;
    i = sepEnd;
  };
  /** Index just past the `close` matching an opener already consumed, or -1. */
  const skipNested = (from: number, open: string, close: string): number => {
    let depth = 1;
    for (let j = from; j < n; j++) {
      const c = command[j];
      if (c === "\\") j++;
      else if (c === "'" && close !== "`") {
        const e = command.indexOf("'", j + 1);
        if (e === -1) return -1;
        j = e;
      } else if (c === open && open !== close) depth++;
      else if (c === close && --depth === 0) return j + 1;
    }
    return -1;
  };

  while (i < n) {
    const c = command[i];
    const prev = i > 0 ? command[i - 1] : " ";
    if (c === "\\") {
      i += 2;
    } else if (c === "'") {
      const e = command.indexOf("'", i + 1);
      if (e === -1) return null;
      i = e + 1;
    } else if (c === '"') {
      let j = i + 1;
      while (j < n && command[j] !== '"') {
        if (command[j] === "\\") j += 2;
        else if (command[j] === "$" && command[j + 1] === "(") {
          j = skipNested(j + 2, "(", ")");
          if (j === -1) return null;
        } else if (command[j] === "`") {
          j = skipNested(j + 1, "`", "`");
          if (j === -1) return null;
        } else j++;
      }
      if (j >= n) return null;
      i = j + 1;
    } else if (c === "$" && command[i + 1] === "(") {
      i = skipNested(i + 2, "(", ")");
      if (i === -1) return null;
    } else if (c === "`") {
      i = skipNested(i + 1, "`", "`");
      if (i === -1) return null;
    } else if (c === "&" && command[i + 1] === "&") {
      cut(i, i + 2);
    } else if (c === ";" && command[i + 1] !== ";") {
      cut(i, i + 1);
    } else if (c === "\n") {
      cut(i, i + 1);
    } else if (c === "|" && command[i + 1] === "|") {
      return null;
    } else if (c === "&") {
      // `2>&1`, `>&2`, `&>file` are redirections; anything else backgrounds.
      if (prev !== ">" && prev !== "<" && command[i + 1] !== ">") return null;
      i++;
    } else if (c === "(" || c === ")" || c === ";") {
      return null;
    } else if (c === "<" && command[i + 1] === "<" && command[i + 2] !== "<") {
      return null;
    } else if (c === "#" && /\s/.test(prev)) {
      return null;
    } else {
      i++;
    }
  }
  cut(n, n);

  for (const { text } of segments) {
    const first = text.trim().split(/\s+/)[0];
    if (COMPOUND_WORDS.has(first) || STATE_WORDS.has(first) || /^\{/.test(first) || hasBareAssignment(text)) return null;
  }
  return segments;
}

/** `cd <plain word>` alone: it moves the directory the later segments are judged in. */
const CD_ONLY = /^cd\s+((?:"[^"$`\\]+"|'[^']+'|[\w@%+=:,./~-]+))$/;

/** A chain of `&&`/`;` segments: each test segment takes its own slot, the rest run as written. */
function rewriteSegments(segments: Segment[], cwd: string, opts: BoxOpts): Rewrite | null {
  let dir = cwd;
  let first: string | null = null;
  let anyQuick = false;
  const parts: string[] = [];
  for (const { text, sep } of segments) {
    const lead = text.match(/^\s*/)?.[0] ?? "";
    const trail = text.match(/\s*$/)?.[0] ?? "";
    const body = text.trim();
    const cd = CD_ONLY.exec(body);
    if (cd) dir = resolveDir(cd[1], dir, opts.env);
    const boxed = boxSegment(body, dir, opts);
    if (boxed) {
      first ??= boxed.runner;
      parts.push(lead + boxed.command + trail + sep);
      continue;
    }
    // a lone segment is judged whole below, its leading `cd` kept outside
    const run = segments.length > 1 ? needsSlot(body, dir, opts.env) : null;
    if (!run) {
      parts.push(text + sep);
      continue;
    }
    first ??= run.runner;
    const quick = isQuick(body, dir, opts.env);
    anyQuick ||= quick;
    parts.push(lead + slotWrap(body, { ...run, quick, cores: opts.cores }) + trail + sep);
  }
  return first ? { command: parts.join(""), runner: first, quick: anyQuick } : null;
}

// ── Main ─────────────────────────────────────────────────────────────────────

/** The `hookSpecificOutput` that moves a test run into its slot, or null. Fails open: never block a command because the hook broke. */
export function check(input: HookInput): Record<string, unknown> | null {
  try {
    if (input.tool_name !== "Bash") return null;
    const result = rewrite(input.tool_input?.command ?? "", {
      cwd: input.cwd ?? process.cwd(),
      env: process.env,
      cores: cpus().length,
      hasFactory: Bun.which("factory") !== null,
      boxProjects: () => readBoxProjects(process.env),
    });
    if (!result) return null;
    return {
      hookEventName: "PreToolUse",
      updatedInput: { ...input.tool_input, command: result.command },
      ...(result.quick ? { additionalContext: QUICK_NOTE } : {}),
    };
  } catch {
    return null;
  }
}

if (import.meta.main) {
  try {
    const output = check(JSON.parse(await Bun.stdin.text()));
    if (output) process.stdout.write(JSON.stringify({ hookSpecificOutput: output }));
  } catch {
    // fail open: a bad payload
  }
  process.exit(0);
}
