#!/usr/bin/env bun

/**
 * PreToolUse hook: prefer Makefile targets over raw docker/docker-compose commands.
 *
 * When a Bash command *invokes* docker/docker-compose and the cwd has a Makefile,
 * denies the command and tells Claude to use `make` targets instead.
 *
 * If no Makefile exists in the project, the command is allowed through.
 *
 * Read-only docker commands (ps, logs, inspect, images) are always allowed —
 * they don't involve orchestration context that Makefiles encode.
 *
 * `docker exec` is also always allowed: it runs commands inside an
 * already-running container and carries no Compose orchestration context.
 *
 * `docker build --check` (and the `buildx` spelling) is allowed for the same
 * reason: it is BuildKit's Dockerfile *linter*, not a build — see
 * isLintOnlyBuild below.
 *
 * Docker's management form (`docker image inspect`) is classified on the verb,
 * not the object noun — see isReadOnlyManagement below.
 *
 * The matching is shell-aware on purpose. A plain regex over the command string
 * cannot tell an invocation from a mention, so it denied things like
 *
 *     grep -n 'foo\|docker-socket' Makefile
 *
 * where the `|` inside the quoted grep pattern looked like a pipe and
 * `docker-socket` looked like the docker binary. Quoted text is data: we
 * tokenize with quote/escape state and only inspect tokens in *command
 * position* (start of input, or after an unquoted `|`, `;`, `&`, `&&`, `||`,
 * newline, or subshell boundary). Command substitutions are parsed recursively,
 * so `$(docker compose up)` is still caught.
 */

import { readFileSync, statSync } from "node:fs";

interface HookInput {
  tool_name: string;
  tool_input?: { command?: string; [key: string]: unknown };
  cwd?: string;
}

/** Prefixes that wrap another command without changing what is being run. */
const WRAPPERS = new Set([
  "sudo",
  "doas",
  "env",
  "command",
  "nice",
  "nohup",
  "stdbuf",
  "time",
  "timeout",
  "gtimeout",
  "xargs",
  "watch",
  "exec",
]);

/**
 * Wrapper flags that consume the following token as their value, per wrapper.
 * Without the arity `sudo -u deploy docker …` read `deploy` as the wrapped
 * command and the docker call behind it escaped. Unknown flags stay one token.
 */
const WRAPPER_VALUE_FLAGS: Record<string, Set<string>> = {
  sudo: new Set(["-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U", "--user", "--group"]),
  doas: new Set(["-u", "-C"]),
  env: new Set(["-u", "-C", "--unset", "--chdir"]),
  nice: new Set(["-n", "--adjustment"]),
  stdbuf: new Set(["-i", "-o", "-e"]),
  timeout: new Set(["-k", "-s", "--kill-after", "--signal"]),
  gtimeout: new Set(["-k", "-s", "--kill-after", "--signal"]),
  xargs: new Set(["-I", "-n", "-P", "-d", "-L", "-s", "-E", "-a"]),
  watch: new Set(["-n", "--interval"]),
};

/** Wrappers whose first positional argument is a duration, not the command. */
const DURATION_WRAPPERS = new Set(["timeout", "gtimeout"]);

/**
 * Strip leading env assignments and wrapper commands (with their flags and flag
 * values) and return the tokens of the command they wrap.
 */
export function unwrapWrappers(tokens: string[]): string[] {
  return splitWrappers(tokens).command;
}

/**
 * The prefix (assignments, wrappers, their flags and values) and the command it wraps. Read the prefix here, never
 * by the length of the command: `env -S 'A=1 cmd x'` stands for more words than were typed.
 */
export function splitWrappers(input: string[]): { prefix: string[]; command: string[] } {
  const state: WrapperState = { wrapper: null, needsDuration: false };
  let tokens = input;
  let i = 0;
  while (i < tokens.length) {
    const split = state.wrapper === "env" ? envSplitString(tokens, i) : null;
    if (split) {
      tokens = [...tokens.slice(0, i), ...split.words, ...tokens.slice(i + split.width)];
      continue;
    }
    // A keyword before the command proper (`then docker …`) is no command: skip it like a wrapper.
    const skip = state.wrapper === null && KEYWORDS.has(tokens[i]) ? 1 : wrapperSkip(tokens[i], state);
    if (skip === 0) break;
    i += skip;
  }
  return { prefix: tokens.slice(0, i), command: tokens.slice(i) };
}

/** `env -S 'cmd args'`: the words the string stands for, and how many tokens the flag took. Null for any other token. */
function envSplitString(tokens: string[], i: number): { words: string[]; width: number } | null {
  const flag = tokens[i];
  // env splits on whitespace and quotes only, never on `;` or `|`.
  const wordsOf = (text: string) => splitIntoCommands(text)[0] ?? [];
  if (flag === "-S" || flag === "--split-string") return { words: wordsOf(tokens[i + 1] ?? ""), width: 2 };
  if (flag.startsWith("--split-string=")) return { words: wordsOf(flag.slice("--split-string=".length)), width: 1 };
  return null;
}

interface WrapperState {
  wrapper: string | null;
  needsDuration: boolean;
}

const ENV_ASSIGNMENT = /^[A-Za-z_][A-Za-z0-9_]*=/;

/** How many tokens the prefix at `t` occupies; 0 when `t` starts the wrapped command. */
function wrapperSkip(t: string, state: WrapperState): number {
  if (ENV_ASSIGNMENT.test(t)) return 1;
  if (state.wrapper !== null) {
    const skip = wrapperOperandSkip(t, state, state.wrapper);
    if (skip > 0) return skip;
  }
  return enterWrapper(t, state);
}

/** A flag (with its value, if the wrapper's flag takes one) or the duration operand. */
function wrapperOperandSkip(t: string, state: WrapperState, wrapper: string): number {
  if (t.startsWith("-")) return flagWidth(wrapper, t);
  if (!state.needsDuration) return 0;
  state.needsDuration = false;
  return 1;
}

function flagWidth(wrapper: string, flag: string): number {
  return WRAPPER_VALUE_FLAGS[wrapper]?.has(flag) ? 2 : 1;
}

function enterWrapper(t: string, state: WrapperState): number {
  const name = basename(t);
  if (!WRAPPERS.has(name)) return 0;
  state.wrapper = name;
  state.needsDuration = DURATION_WRAPPERS.has(name);
  return 1;
}

export const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh"]);
/** A cluster of a shell's short options (`-lc`, `+e`). */
const SHELL_OPTIONS = /^[-+][a-zA-Z]+$/;
/** Shell long options that take the next word. */
const SHELL_LONG_VALUE_FLAGS = new Set(["--rcfile", "--init-file"]);

/** Shell keywords a command can follow on the same line (`then bash -c …`). */
export const KEYWORDS = new Set(["if", "then", "elif", "else", "while", "until", "do", "!", "coproc"]);

/** The shell text a command executes: an `eval` body or a `-c` script (`-lc` clusters too). */
function nestedScript(command: string[]): string | undefined {
  const rest = unwrapWrappers(command);
  const name = basename(rest[0] ?? "");
  if (name === "eval") return rest.slice(1).join(" ");
  return SHELLS.has(name) ? shellCommandString(rest) : undefined;
}

/** With `-c` among its options, a shell runs its first operand; each `o` or `O` of a cluster takes a word before that. */
function shellCommandString(rest: string[]): string | undefined {
  let runsString = false;
  let i = 1;
  while (i < rest.length && /^[-+]/.test(rest[i])) {
    const option = rest[i++];
    if (option === "-" || option === "--") break;
    if (SHELL_LONG_VALUE_FLAGS.has(option)) i++;
    if (!SHELL_OPTIONS.test(option)) continue;
    if (option.includes("c")) runsString = true;
    i += option.match(/o/gi)?.length ?? 0;
  }
  return runsString ? rest[i] : undefined;
}

/**
 * Subcommands that need no Makefile orchestration: read-only inspection plus
 * `exec` (runs inside an already-running container, no Compose context).
 */
const READ_ONLY = new Set([
  "ps",
  "logs",
  "inspect",
  "images",
  "stats",
  "top",
  "port",
  "version",
  "info",
  "exec",
]);

/**
 * Nouns in docker's `docker <object> <verb>` management form. Every entry here
 * is a namespace, never an action — the token *after* it decides whether the
 * command reads or writes.
 */
const MANAGEMENT_OBJECTS = new Set([
  "image",
  "container",
  "volume",
  "network",
  "system",
  "builder",
  "buildx",
  "context",
  "node",
  "service",
  "secret",
  "config",
  "plugin",
  "stack",
  "swarm",
  "manifest",
  "trust",
  "checkpoint",
]);

/**
 * Verbs that only read, in the management form. Superset of READ_ONLY: `ls` and
 * friends exist only after an object, so they are not top-level subcommands.
 */
const READ_ONLY_VERBS = new Set([
  ...READ_ONLY,
  "ls",
  "list",
  "show",
  "history",
  "df",
  "du",
  "events",
]);

/** Global flags that consume the following token as their value. */
/**
 * The subset of VALUE_FLAGS whose value is a path into the project being
 * operated on — a compose file or a Dockerfile.
 */
const FILE_FLAGS = new Set(["-f", "--file"]);

const VALUE_FLAGS = new Set([
  "-H",
  "--host",
  "-f",
  "--file",
  "-c",
  "--context",
  "-p",
  "--project-name",
  "--project-directory",
  "--env-file",
  "--profile",
  "--log-level",
  "--tlscacert",
  "--tlscert",
  "--tlskey",
]);

/**
 * Split a shell command line into simple commands, each a list of tokens.
 *
 * Quote- and escape-aware. Text inside quotes becomes part of a token and is
 * never treated as a command or an operator. Command substitutions (`$(...)`
 * and backticks) are parsed recursively so commands nested in them are seen.
 */
/**
 * Index of the delimiter that closes a nested construct, or end of string. Inside `$(…)` the text is a
 * script, so a quoted `)` closes nothing: its quotes are skipped whole, as the tokenizer reads them.
 */
function findClosing(src: string, start: number, open: string, close: string): number {
  let depth = 1;
  let j = start;
  while (j < src.length) {
    const c = src[j];
    if (c === "\\") {
      j += 2;
      continue;
    }
    if (open === "(") {
      const past = quotedEnd(src, j);
      if (past !== null) {
        j = past;
        continue;
      }
    }
    if (open && c === open) depth++;
    else if (c === close) {
      depth--;
      if (depth === 0) return j;
    }
    j++;
  }
  return src.length;
}

/** Index just past the quoted string (`'…'`, `$'…'`, `"…"`) that starts at `i`, or null where none does. */
function quotedEnd(src: string, i: number): number | null {
  if (src[i] === "'") return quoteEnd(src, i + 1, "'") + 1;
  if (src[i] === "$" && src[i + 1] === "'") {
    let j = i + 2;
    while (j < src.length && src[j] !== "'") j += src[j] === "\\" ? 2 : 1;
    return j + 1;
  }
  if (src[i] !== '"') return null;
  let j = i + 1;
  while (j < src.length && src[j] !== '"') {
    const c = src[j];
    if (c === "\\") j += 2;
    else if (c === "$" && src[j + 1] === "(") j = findClosing(src, j + 2, "(", ")") + 1;
    else if (c === "`") j = findClosing(src, j + 1, "", "`") + 1;
    else j++;
  }
  return j + 1;
}

/**
 * Collect the scripts of the `$(...)` / backtick substitutions appearing anywhere in
 * src. Used for unquoted heredoc bodies, where the body is stdin data but
 * substitutions inside it still execute. A single quote is a literal character
 * there (bash does not quote in a heredoc body), so it hides nothing.
 */
/** Where the `${` expansion whose body starts at `from` closes: a quoted or substituted `}` closes nothing. */
function parameterEnd(src: string, from: number): number {
  let depth = 1;
  let j = from;
  while (j < src.length) {
    const c = src[j];
    if (c === "\\") j += 2;
    else if (c === "'") j = quoteEnd(src, j + 1, "'") + 1;
    else if (c === '"') j = doubleQuoteEnd(src, j + 1) + 1;
    else if (c === "`") j = findClosing(src, j + 1, "", "`") + 1;
    else if (c === "$" && src[j + 1] === "(") j = findClosing(src, j + 2, "(", ")") + 1;
    else if (c === "$" && src[j + 1] === "{") {
      depth++;
      j += 2;
    } else if (c === "}" && --depth === 0) return j;
    else j++;
  }
  return src.length;
}

/** The closing quote of the double-quoted text starting at `from`; a `$(…)` inside may hold quotes of its own. */
function doubleQuoteEnd(src: string, from: number): number {
  let j = from;
  while (j < src.length && src[j] !== '"') {
    if (src[j] === "\\") j += 2;
    else if (src[j] === "$" && src[j + 1] === "(") j = findClosing(src, j + 2, "(", ")") + 1;
    else j++;
  }
  return Math.min(j, src.length);
}

function collectSubstitutions(src: string, sink: string[]): void {
  let i = 0;
  while (i < src.length) {
    const c = src[i];
    if (c === "\\") {
      i += 2;
      continue;
    }
    if (c === "$" && src[i + 1] === "(") {
      const end = findClosing(src, i + 2, "(", ")");
      sink.push(substitutionScript(src, i, { start: i + 2, end }));
      i = end + 1;
      continue;
    }
    if (c === "`") {
      const end = findClosing(src, i + 1, "", "`");
      sink.push(src.slice(i + 1, end));
      i = end + 1;
      continue;
    }
    i++;
  }
}

export function splitIntoCommands(input: string): string[][] {
  return splitWithContext(input).map((command) => command.tokens);
}

/**
 * Every file the input redirects output to, wherever the redirection stands. The commands above hold no
 * redirections: their words are the command's own.
 */
export function redirectTargets(input: string): string[] {
  const splitter = new CommandSplitter(input);
  splitter.run();
  return splitter.redirects.filter(({ operator }) => operator.includes(">")).map(({ target }) => target);
}

export interface Redirect {
  /** With the descriptor typed before it: `>`, `2>>`, `&>`. */
  operator: string;
  target: string;
}

/** `>`, `>>`, `>|`, `>&`, `&>`, `&>>`, `<`, `<&`, `<>`, `<<<`. `<<` is the heredoc's. */
const REDIRECTION_OPERATOR = /^(?:&>>?|<<<|<>|<&|<|>>?[&|]?)/;

/** The operator that ended a command, or that started it (`sep`): how it is sequenced. */
export type Sequencing = "start" | "seq" | "and" | "or" | "pipe" | "bg" | "group" | "end";

/** One simple command and how the shell sequences it relative to its neighbours. */
export interface ShellCommand {
  tokens: string[];
  /** What precedes it: `;`/newline = seq, `&&` = and, `||` = or, `|` = pipe, `&` = bg. */
  sep: Sequencing;
  /** What follows it. A command followed by `|` or `&` runs in a subshell. */
  next: Sequencing;
  /** Inside a `( )` or `{ }` group. */
  grouped: boolean;
  /** Came out of a substitution, a heredoc body, or a `bash -c` / `eval` string. */
  nested: boolean;
  /** The command's own redirections; those of its group are not among them. */
  redirects: Redirect[];
  /** Followed by `&` in its own script; unlike `next`, kept for nested commands. */
  background: boolean;
  /** The commands whose `bash -c` / `eval` string holds this one, outermost first. A substitution has none of its own. */
  runners: ShellCommand[];
}

/**
 * Like `splitIntoCommands`, but keeps what the flat list throws away: the
 * operator on each side of a command, group membership, and whether it was
 * nested. A reader that follows shell state (a `cd`) needs these to tell a
 * command that certainly ran from one that may not have.
 */
export function splitWithContext(input: string): ShellCommand[] {
  return new CommandSplitter(input).run();
}

interface Span {
  start: number;
  end: number;
}

/** The `$(...)` or backtick substitution starting at `i`, or null. */
function substitutionSpan(src: string, i: number): Span | null {
  if (src[i] === "$" && src[i + 1] === "(") {
    return { start: i + 2, end: findClosing(src, i + 2, "(", ")") };
  }
  if (src[i] === "`") return { start: i + 1, end: findClosing(src, i + 1, "", "`") };
  return null;
}

/** The script of a substitution. `$((…))` keeps both parentheses, so it is read as arithmetic. */
function substitutionScript(src: string, i: number, { start, end }: Span): string {
  return src.startsWith("$((", i) ? src.slice(i + 1, end + 1) : src.slice(start, end);
}

/** Index of the next `quote` at or after `from`, or end of string. */
function quoteEnd(src: string, from: number, quote: string): number {
  const close = src.indexOf(quote, from);
  return close === -1 ? src.length : close;
}

const ANSI_C_ESCAPE = /\\(x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}|[0-7]{1,3}|[\s\S])/g;
const ANSI_C_LETTERS: Record<string, string> = { a: "\x07", b: "\b", e: "\x1b", E: "\x1b", f: "\f", n: "\n", r: "\r", t: "\t", v: "\v", "\\": "\\", "'": "'", '"': '"', "?": "?" };

/** What the body of a `$'…'` stands for. An escape the shell does not know stays as typed; a NUL is dropped. */
function decodeAnsiC(body: string): string {
  return body.replace(ANSI_C_ESCAPE, (typed, escape: string) => {
    const code = /^[xuU]./.test(escape) ? parseInt(escape.slice(1), 16) : /^[0-7]/.test(escape) ? parseInt(escape, 8) : null;
    if (code === null) return ANSI_C_LETTERS[escape] ?? typed;
    if (code === 0) return "";
    return code > 0x10ffff ? typed : String.fromCodePoint(code);
  });
}

/** `<<` heredoc opener; `<<<` is a herestring (a word), so it is excluded. */
function isHeredocStart(src: string, i: number): boolean {
  return src[i] === "<" && src[i + 1] === "<" && src[i + 2] !== "<";
}

interface HeredocHeader {
  word: string;
  /** Any part of the delimiter was quoted: the body has no substitution. */
  literal: boolean;
  /** `<<-` strips leading tabs from the terminator line. */
  dashed: boolean;
  /** Index just past the delimiter word. */
  end: number;
}

const DELIMITER_END = /[\s;&|<>()]/;

function skipBlanks(src: string, from: number): number {
  let j = from;
  while (src[j] === " " || src[j] === "\t") j++;
  return j;
}

function readHeredocHeader(src: string, opener: number): HeredocHeader {
  let j = opener + 2;
  const dashed = src[j] === "-";
  if (dashed) j++;
  const header: HeredocHeader = { word: "", literal: false, dashed, end: skipBlanks(src, j) };
  while (header.end < src.length && !DELIMITER_END.test(src[header.end])) {
    readDelimiterPart(src, header);
  }
  return header;
}

function readDelimiterPart(src: string, header: HeredocHeader): void {
  const c = src[header.end];
  // `<<$'EOF'`: the `$` belongs to the quote, not to the delimiter.
  if (c === "$" && (src[header.end + 1] === "'" || src[header.end + 1] === '"')) {
    header.end++;
    return;
  }
  if (c === "'" || c === '"') return readQuotedDelimiterPart(src, header, c);
  if (c === "\\") return readEscapedDelimiterPart(src, header);
  header.word += c;
  header.end++;
}

function readQuotedDelimiterPart(src: string, header: HeredocHeader, quote: string): void {
  const end = quoteEnd(src, header.end + 1, quote);
  header.literal = true;
  header.word += src.slice(header.end + 1, end);
  header.end = end + 1;
}

function readEscapedDelimiterPart(src: string, header: HeredocHeader): void {
  header.literal = true;
  if (header.end + 1 < src.length) header.word += src[header.end + 1];
  header.end += 2;
}

/** The body runs from `start` to a line equal to the delimiter. */
function readHeredocBody(src: string, start: number, header: HeredocHeader): { body: string; bodyEnd: number } {
  let pos = start;
  let body = "";
  while (pos <= src.length) {
    const newline = src.indexOf("\n", pos);
    const lineEnd = newline === -1 ? src.length : newline;
    const line = src.slice(pos, lineEnd);
    if (isHeredocTerminator(line, header)) return { body, bodyEnd: lineEnd };
    body += line + "\n";
    pos = lineEnd + 1;
  }
  return { body, bodyEnd: src.length };
}

function isHeredocTerminator(line: string, { word, dashed }: HeredocHeader): boolean {
  return (dashed ? line.replace(/^\t+/, "") : line) === word;
}

const OPERATOR_CHARS = new Set(["|", ";", "&", "\n"]);
/** Operators that double up (`&&`, `||`) and are consumed as one. */
const DOUBLED_OPERATORS = new Set(["|", "&"]);
const GROUP_CHARS = new Set(["(", ")", "{", "}"]);
const OPENING_GROUP_CHARS = new Set(["(", "{"]);
const CONTINUING = new Set<Sequencing>(["and", "or", "pipe"]);

function operatorSequencing(ch: string, doubled: boolean): Sequencing {
  if (ch === "|") return doubled ? "or" : "pipe";
  if (ch === "&") return doubled ? "and" : "bg";
  return "seq";
}
const BLANK_CHARS = new Set([" ", "\t", "\r"]);
/** A `#` after one of these starts a word, and so a comment (`${#x}` and `a#b` start none). */
const COMMENT_PRECEDERS = new Set([...BLANK_CHARS, ...OPERATOR_CHARS, "(", ")", "<", ">"]);

/**
 * Single-pass shell tokenizer. Each handler claims the character at the cursor
 * (returning true after consuming it) or declines; an unclaimed character is
 * plain token text.
 */
class CommandSplitter {
  private readonly commands: ShellCommand[] = [];
  private current: string[] = [];
  private sep: Sequencing = "start";
  private depth = 0;
  private token = "";
  private hasToken = false;
  private i = 0;
  /** Heredocs opened on the current line; their bodies follow its newline, in this order. */
  private pending: HeredocHeader[] = [];
  /** The redirection operator whose target is the next word. */
  private redirecting: string | null = null;
  readonly redirects: Redirect[] = [];
  private currentRedirects: Redirect[] = [];
  /** Where the `(( … ))` around the cursor closes: before it, `<<`, `<`, `>` and `#` are arithmetic. */
  private arithmeticEnd = 0;
  /** Between a `[[` and its `]]`, where a `#` can be regex text. */
  private inTest = false;
  /** Open `${ … }` expansions, where a `#` is an operator and no comment. */
  private parameterDepth = 0;

  private readonly handlers = [
    this.escape,
    this.comment,
    this.ansiCQuote,
    this.parameterExpansion,
    this.singleQuote,
    this.doubleQuote,
    this.substitution,
    this.heredoc,
    this.redirection,
    this.operator,
    this.group,
    this.blank,
  ];

  constructor(private readonly input: string) {}

  run(): ShellCommand[] {
    while (this.i < this.input.length) this.step();
    this.endCommand("end");
    return this.commands;
  }

  private get ch(): string {
    return this.input[this.i];
  }

  private step(): void {
    if (this.handlers.some((handle) => handle.call(this))) return;
    this.add(this.ch);
    this.i++;
  }

  private add(text: string): void {
    this.token += text;
    this.hasToken = true;
  }

  private endToken(): void {
    if (!this.hasToken) return;
    this.trackTest();
    if (this.redirecting === null) this.current.push(this.token);
    else {
      const redirect = { operator: this.redirecting, target: this.token };
      this.redirects.push(redirect);
      this.currentRedirects.push(redirect);
    }
    this.redirecting = null;
    this.dropToken();
  }

  /**
   * `[[` in command position opens a test and `]]` closes it, both typed bare: a quoted one, or a glob like
   * `[[:space:]]`, is another word. A test may run over several lines.
   */
  private trackTest(): void {
    const bare = (word: string) => this.token === word && this.input.startsWith(word, this.i - word.length);
    if (bare("]]")) this.inTest = false;
    else if (bare("[[") && this.current.every((word) => KEYWORDS.has(word))) this.inTest = true;
  }

  private dropToken(): void {
    this.token = "";
    this.hasToken = false;
  }

  /** `next` is what follows the command; it also becomes the `sep` of the one after. */
  private endCommand(next: Sequencing): void {
    this.endToken();
    this.redirecting = null;
    const hadCommand = this.current.length > 0;
    let closedGroup = false;
    if (hadCommand) {
      const { current: tokens, currentRedirects: redirects } = this;
      const command = { tokens, sep: this.sep, next, grouped: this.depth > 0, nested: false, redirects, background: next === "bg", runners: [] };
      this.commands.push(command);
      const script = nestedScript(tokens);
      if (script !== undefined) this.pushScript(script, command);
      this.current = [];
    } else {
      closedGroup = this.closeGroupWith(next);
    }
    this.currentRedirects = [];
    if (next === "group" || next === "end") return;
    // A newline straight after `&&`, `||` or `|` continues the list: the next command stays joined to it.
    const continuation = !hadCommand && !closedGroup && next === "seq" && CONTINUING.has(this.sep);
    if (!continuation) this.sep = next;
  }

  /** `(a) & b`: the operator after a group's `)` is what follows the group's last command. */
  private closeGroupWith(next: Sequencing): boolean {
    if (next === "group" || next === "end") return false;
    const last = this.commands.findLast((command) => !command.nested);
    if (last?.next !== "group") return false;
    last.next = next;
    last.background = next === "bg";
    return true;
  }

  /** A script the current command runs inside itself; its commands' position in the sequence is unknowable. */
  private pushScript(script: string, runner?: ShellCommand): void {
    const inner = new CommandSplitter(script);
    for (const command of inner.run()) {
      const runners = runner ? [runner, ...command.runners] : command.runners;
      this.commands.push({ ...command, sep: "start", next: "end", grouped: true, nested: true, runners });
    }
    this.redirects.push(...inner.redirects);
  }

  /** The next character is literal; backslash-newline is a continuation the shell drops. */
  private addEscaped(): void {
    const next = this.input[this.i + 1];
    if (next !== undefined && next !== "\n") this.add(next);
    this.i += 2;
  }

  private escape(): boolean {
    if (this.ch !== "\\") return false;
    this.addEscaped();
    return true;
  }

  /** `#` at the start of a word: the rest of the line is no shell text, so its quotes open nothing. */
  private comment(): boolean {
    if (this.ch !== "#" || this.hasToken || this.parameterDepth > 0 || this.i < this.arithmeticEnd) return false;
    if (this.i > 0 && !COMMENT_PRECEDERS.has(this.input[this.i - 1])) return false;
    // In a test, `(#|$)`, `(//|#)` and `)#` are regex text. After anything else a `#` stays a comment.
    if (this.inTest && "(|)".includes(this.input[this.i - 1])) return false;
    // zsh glob flags, `*(#qN)` and `(#i)x`: a letter right after `(#` is no comment.
    if (this.input[this.i - 1] === "(" && /[a-zA-Z]/.test(this.input[this.i + 1] ?? "")) return false;
    this.i = quoteEnd(this.input, this.i, "\n"); // the newline stays, it ends the command
    return true;
  }

  /** `$'…'`: unlike in single quotes, a backslash escapes here, `\'` included. */
  private ansiCQuote(): boolean {
    // `$$'…'` is the shell's PID followed by a plain single quote.
    if (this.input.startsWith("$$'", this.i)) {
      this.add("$$");
      this.i += 2;
      return true;
    }
    if (!this.input.startsWith("$'", this.i)) return false;
    let end = this.i + 2;
    while (end < this.input.length && this.input[end] !== "'") end += this.input[end] === "\\" ? 2 : 1;
    this.add(decodeAnsiC(this.input.slice(this.i + 2, end)));
    this.i = end + 1;
    return true;
  }

  /**
   * An unquoted `${name}` is one word, never a group: `> ${HOME}/x` has the target `${HOME}/x`. Substitutions
   * inside (`${x:-$(cmd)}`) still run. An unclosed one is left to `group`.
   */
  private parameterExpansion(): boolean {
    if (!this.input.startsWith("${", this.i)) return false;
    const close = parameterEnd(this.input, this.i + 2);
    if (close >= this.input.length) return false;
    const text = this.input.slice(this.i, close + 1);
    const scripts: string[] = [];
    collectSubstitutions(text, scripts);
    for (const script of scripts) this.pushScript(script);
    this.add(text);
    this.i = close + 1;
    return true;
  }

  /** Single quotes: pure data, no substitution of any kind. */
  private singleQuote(): boolean {
    if (this.ch !== "'") return false;
    const end = quoteEnd(this.input, this.i + 1, "'");
    this.add(this.input.slice(this.i + 1, end));
    this.i = end + 1;
    return true;
  }

  /** Double quotes: data, but $(...) and `...` still run. */
  private doubleQuote(): boolean {
    if (this.ch !== '"') return false;
    this.i++;
    while (this.i < this.input.length && this.ch !== '"') this.doubleQuotedChar();
    this.i++; // past closing quote
    this.hasToken = true; // "" is still a token
    return true;
  }

  private doubleQuotedChar(): void {
    if (this.ch === "\\") return this.addEscaped();
    if (this.substitution()) return;
    this.add(this.ch);
    this.i++;
  }

  /** Parse a nested command substitution and fold its commands into ours. */
  private substitution(): boolean {
    const span = substitutionSpan(this.input, this.i);
    if (!span) return false;
    this.pushScript(substitutionScript(this.input, this.i, span));
    // The substitution itself yields a value in the outer token.
    this.add("\0");
    this.i = span.end + 1;
    return true;
  }

  /**
   * Heredoc. The body is stdin data, never commands: a commit message or a doc
   * written with `<<'EOF'` routinely *mentions* docker. The rest of the opener
   * line is still commands (`<<EOF | pkill …`), so the body waits for its newline.
   */
  private heredoc(): boolean {
    if (this.i < this.arithmeticEnd || !isHeredocStart(this.input, this.i)) return false; // a shift, not a heredoc
    const header = readHeredocHeader(this.input, this.i);
    if (header.word === "") {
      // Not a heredoc we understand — treat as ordinary redirection chars.
      this.add("<<");
      this.i += 2;
      return true;
    }
    if (this.isDescriptor("<<")) this.dropToken();
    else this.endToken();
    this.pending.push(header);
    this.i = header.end;
    return true;
  }

  /** Consume the pending bodies from `start`; returns the index just past the last terminator. */
  private consumeHeredocBodies(start: number): number {
    let end = start - 1;
    for (const header of this.pending) {
      const { body, bodyEnd } = readHeredocBody(this.input, end + 1, header);
      // An unquoted delimiter still expands substitutions inside the body.
      if (!header.literal) {
        const substituted: string[] = [];
        collectSubstitutions(body, substituted);
        for (const script of substituted) this.pushScript(script);
      }
      end = bodyEnd;
    }
    this.pending = [];
    return end;
  }

  /**
   * An unquoted redirection is no word of the command: its operator, its descriptor and its target leave the
   * tokens, so the `&` of `2>&1` or `&>log` separates nothing. A process substitution (`<(…)`) is none.
   */
  private redirection(): boolean {
    if (this.i < this.arithmeticEnd) return false;
    const operator = REDIRECTION_OPERATOR.exec(this.input.slice(this.i, this.i + 3))?.[0];
    if (!operator || this.input[this.i + operator.length] === "(") return false;
    const descriptor = this.isDescriptor(operator) ? this.token : "";
    if (descriptor) this.dropToken();
    else this.endToken();
    this.redirecting = descriptor + operator;
    this.i += operator.length;
    return true;
  }

  /** The `2` of `2>`: digits typed bare, right before the operator. `&>` takes none. */
  private isDescriptor(operator: string): boolean {
    return !operator.startsWith("&") && /^\d+$/.test(this.token) && this.input.slice(this.i - this.token.length, this.i) === this.token;
  }

  /** Unquoted operators end the current simple command. */
  private operator(): boolean {
    const ch = this.ch;
    if (!OPERATOR_CHARS.has(ch)) return false;
    if (ch === "\n" && this.pending.length > 0) {
      // Before the command ends: the body's substitutions run ahead of it.
      const end = this.consumeHeredocBodies(this.i + 1);
      this.endCommand("seq");
      this.i = end;
      return true;
    }
    const doubled = DOUBLED_OPERATORS.has(ch) && this.input[this.i + 1] === ch;
    this.endCommand(operatorSequencing(ch, doubled));
    if (doubled) this.i++;
    this.i++;
    return true;
  }

  /** Subshell / group boundaries also start a fresh command position. */
  private group(): boolean {
    if (!GROUP_CHARS.has(this.ch)) return false;
    this.trackArithmetic();
    this.trackParameter();
    this.endCommand("group");
    this.depth = Math.max(0, this.depth + (OPENING_GROUP_CHARS.has(this.ch) ? 1 : -1));
    this.i++;
    return true;
  }

  /** `((` whose inner parenthesis closes right before another is arithmetic; else it is two subshells. */
  private trackArithmetic(): void {
    if (!this.input.startsWith("((", this.i)) return;
    const close = findClosing(this.input, this.i + 2, "(", ")");
    if (this.input[close + 1] === ")") this.arithmeticEnd = Math.max(this.arithmeticEnd, close);
  }

  private trackParameter(): void {
    if (this.ch === "{" && this.input[this.i - 1] === "$") this.parameterDepth++;
    else if (this.ch === "}" && this.parameterDepth > 0) this.parameterDepth--;
  }

  private blank(): boolean {
    if (!BLANK_CHARS.has(this.ch)) return false;
    this.endToken();
    this.i++;
    return true;
  }
}

/** Strip a leading path so `/usr/local/bin/docker` reads as `docker`. */
function basename(token: string): string {
  return token.split("/").pop() ?? token;
}

export interface DockerInvocation {
  /** The subcommand, or null if the command ended before one appeared. */
  subcommand: string | null;
  /** Tokens after the subcommand, in order. */
  args: string[];
  /**
   * Values of every `-f` / `--file` the invocation carries — the compose files
   * and Dockerfiles it operates on. These name the project far more reliably
   * than the cwd does, which is why the gate consults them; see
   * projectDirectories.
   */
  fileArgs: string[];
}

/**
 * `docker build --check` is BuildKit's Dockerfile linter: it resolves the
 * frontend, evaluates the build graph and prints warnings, but produces no
 * image and runs no build step. It is the only way to verify a Dockerfile
 * against the exact frontend a `# syntax=` pin selects, and it is what
 * ~/.claude/rules/dockerfile.md asks for. Nothing about it touches the secret
 * injection, deploy order, or flags a Makefile target encodes, so blocking it
 * bought nothing and cost the ability to check our own Dockerfiles.
 */
function isLintOnlyBuild({ subcommand, args }: DockerInvocation): boolean {
  const isBuild =
    subcommand === "build" || (subcommand === "buildx" && args[0] === "build");
  return isBuild && args.includes("--check");
}

/**
 * Objects whose `prune` reclaims host disk and destroys nothing a project owns.
 *
 * `volume` is deliberately absent and must stay absent: eleven volumes are
 * active on this machine and `idss-mysql` holds real data, so `docker volume
 * prune` is the one prune that destroys work rather than reclaiming waste.
 * `system` is absent too — it is a compound that sweeps several objects at once
 * and grows `--volumes`, so allowing it would smuggle the volume case back in
 * under a different spelling.
 */
const PRUNABLE_OBJECTS = new Set(["image", "container", "builder", "buildx"]);

/**
 * `docker image|container|builder prune` is host-level daemon maintenance: it
 * deletes dangling layers and stale build cache belonging to the *daemon*, not
 * to any project. There is no secret injection, deploy order, or flag set for a
 * Makefile target to encode, and no repo here ships a target for it — the same
 * reasoning that already lets `ps`/`logs`/`inspect` through.
 *
 * Blocking it cost something real: 84 G of `~/.colima` on a host at 70% disk,
 * with the only remedy being a hand-run command outside the hook's view. The
 * carve-out is by *verb after object*, never a blanket `prune`, so
 * `docker volume prune` stays blocked — see PRUNABLE_OBJECTS.
 */
function isHostDaemonPrune({ subcommand, args }: DockerInvocation): boolean {
  if (subcommand === null || !PRUNABLE_OBJECTS.has(subcommand)) return false;
  return args[0] === "prune";
}

/**
 * Docker spells most subcommands two ways: the terse alias (`docker inspect`)
 * and the management form (`docker image inspect`). Matching only the first
 * non-flag token saw the object noun, not the verb, so every management-form
 * read was denied while its alias sailed through — `docker inspect web` allowed,
 * `docker image inspect web` blocked. The verb is what reads or writes, so that
 * is what gets classified.
 */
function isReadOnlyManagement({ subcommand, args }: DockerInvocation): boolean {
  if (subcommand === null || !MANAGEMENT_OBJECTS.has(subcommand)) return false;
  const verb = args[0];
  // `docker image` / `docker image --help` print help and do nothing.
  if (verb === undefined || verb.startsWith("-")) return true;
  return READ_ONLY_VERBS.has(verb);
}

/**
 * Inspect one simple command. Returns null when it does not invoke docker.
 */
export function inspectDockerCommand(tokens: string[]): DockerInvocation | null {
  tokens = unwrapWrappers(tokens);
  let i = 0;

  if (tokens.length === 0) return null;

  const name = basename(tokens[i]);
  if (name !== "docker" && name !== "docker-compose") return null;
  i++;

  const fileArgs: string[] = [];
  const collectFile = (flag: string, value: string | undefined) => {
    if (!FILE_FLAGS.has(flag)) return;
    if (value !== undefined && !value.startsWith("-")) fileArgs.push(value);
  };

  const skipFlags = () => {
    while (i < tokens.length && tokens[i].startsWith("-")) {
      const flag = tokens[i];
      i++;
      if (VALUE_FLAGS.has(flag) && i < tokens.length) {
        collectFile(flag, tokens[i]);
        i++;
      } else {
        const eq = flag.indexOf("=");
        if (eq > 0) collectFile(flag.slice(0, eq), flag.slice(eq + 1));
      }
    }
  };

  skipFlags();
  if (name === "docker" && tokens[i] === "compose") {
    i++;
    skipFlags();
  }

  const args = tokens.slice(i + 1);

  // `-f` after the subcommand too: `docker build -f apps/api/Dockerfile .`
  for (let j = 0; j < args.length; j++) {
    const eq = args[j].indexOf("=");
    if (args[j].startsWith("--") && eq > 0) {
      collectFile(args[j].slice(0, eq), args[j].slice(eq + 1));
    } else {
      collectFile(args[j], args[j + 1]);
    }
  }

  return { subcommand: tokens[i] ?? null, args, fileArgs };
}

/**
 * Should this Bash command be blocked (assuming a Makefile exists)?
 *
 * Blocks when any simple command invokes docker with a subcommand that is not
 * read-only. Mentions of "docker" inside quoted arguments are not invocations.
 */
export function shouldBlock(command: string): boolean {
  for (const tokens of splitIntoCommands(command)) {
    const invocation = inspectDockerCommand(tokens);
    if (!invocation) continue;
    // A bare `docker` with no subcommand just prints help — harmless.
    if (invocation.subcommand === null) continue;
    if (READ_ONLY.has(invocation.subcommand)) continue;
    if (isReadOnlyManagement(invocation)) continue;
    if (isLintOnlyBuild(invocation)) continue;
    if (isHostDaemonPrune(invocation)) continue;
    return true;
  }
  return false;
}

/**
 * The directory a command actually operates in.
 *
 * The hook receives the *session* cwd, which is wherever Claude was started —
 * not where the command runs. A `cd elsewhere && docker …` was therefore judged
 * against the session's Makefile, so a session started in a repo that has one
 * blocked docker everywhere, including scratch directories that have no project
 * to speak of. That is backwards: the policy is "use the Makefile of the project
 * you are operating on", and the leading `cd` names that project.
 *
 * Only a leading `cd` is honoured — tracking directory state across a whole
 * pipeline is guesswork, and guessing wrong here fails open.
 *
 * On its own this is not a gate: consulting *only* the `cd` target let one
 * prepended token switch the guardrail off, because `cd /tmp && docker compose
 * -f ~/homelab/compose.yml up -d` is judged against /tmp, which has no Makefile
 * to deny on behalf of — while the command still deploys the homelab stack. See
 * projectDirectories, which is what the gate actually consults.
 */
export function effectiveCwd(command: string, sessionCwd: string): string {
  const first = splitIntoCommands(command)[0];
  if (!first || first[0] !== "cd" || first.length !== 2) return sessionCwd;

  const target = first[1];
  if (target.startsWith("-")) return sessionCwd;

  const resolved = expandPath(target, sessionCwd);

  return isDirectory(resolved) ? resolved : sessionCwd;
}

/**
 * Every directory a command might belong to, most specific first.
 *
 * A `-f` path is the strongest signal there is: it names the project the command
 * operates on outright, regardless of where the shell happens to be standing.
 * The `cd` target comes next, then the session cwd as the backstop — which is
 * what makes this fail *closed*. Consulting the `cd` target alone meant a
 * directory with no Makefile silently allowed the command; now a Makefile-less
 * scratch dir just falls through to the next candidate, and only a command that
 * matches nothing anywhere is allowed.
 *
 * Relative `-f` paths resolve against the effective cwd, since that is where the
 * command runs.
 */
export function projectDirectories(command: string, sessionCwd: string): string[] {
  const cwd = effectiveCwd(command, sessionCwd);
  const dirs: string[] = [];

  for (const tokens of splitIntoCommands(command)) {
    const invocation = inspectDockerCommand(tokens);
    if (!invocation) continue;
    for (const file of invocation.fileArgs) {
      const abs = expandPath(file, cwd);
      const dir = abs.includes("/") ? abs.slice(0, abs.lastIndexOf("/")) : cwd;
      dirs.push(dir || "/");
    }
  }

  dirs.push(cwd);
  if (cwd !== sessionCwd) dirs.push(sessionCwd);

  // A `-f` can name a path that does not exist. Spawning git with a missing cwd
  // throws rather than failing, so drop those before anyone tries.
  return [...new Set(dirs)].filter(isDirectory);
}

export function expandPath(target: string, base: string): string {
  const home = process.env.HOME ?? "";
  const expanded =
    target === "~" ? home : target.startsWith("~/") ? home + target.slice(1) : target;
  return expanded.startsWith("/") ? expanded : `${base}/${expanded}`;
}

export function isDirectory(path: string): boolean {
  try {
    return statSync(path).isDirectory();
  } catch {
    // Missing, unreadable, or no path at all: a `$(...)` in a word leaves a NUL placeholder (splitWithContext).
    return false;
  }
}

/** The text of `dir`'s Makefile, or null when there is none to read. */
function readMakefile(dir: string): string | null {
  try {
    return readFileSync(`${dir}/Makefile`, "utf8");
  } catch {
    return null;
  }
}

function findGitRoot(cwd: string): string | null {
  const result = Bun.spawnSync(["git", "rev-parse", "--show-toplevel"], {
    cwd,
    stdout: "pipe",
    stderr: "pipe",
  });
  if (result.exitCode !== 0) return null;
  return result.stdout.toString().trim();
}

/**
 * Does this project drive docker through its Makefile?
 *
 * The gate used to be "a Makefile exists", which is not the same claim. The rule
 * this hook enforces is that Makefile targets encode secret injection, deploy
 * order and required flags *for docker* — a Makefile that never mentions docker
 * encodes none of that, and denying on its behalf just blocks work while naming
 * targets that cannot help. `free-planning-poker` and `basalt-ui` both have
 * Makefiles with zero docker references.
 *
 * Deliberately a plain substring check over the whole file, not a target scan:
 * a target that shells out to a script which runs docker still counts, and
 * over-blocking is the safe direction when in doubt.
 */
function makefileDrivesDocker(dir: string): boolean {
  return readMakefile(dir)?.includes("docker") ?? false;
}

function getMakeTargets(dir: string): string[] {
  const result = Bun.spawnSync(["make", "-pnRr"], {
    cwd: dir,
    stdout: "pipe",
    stderr: "pipe",
  });
  if (result.exitCode !== 0) return [];

  const output = result.stdout.toString();
  const targets: string[] = [];

  for (const line of output.split("\n")) {
    // Lines like "target: deps" that aren't built-in
    if (
      line.match(/^[a-zA-Z][\w-]*\s*:/) &&
      !line.startsWith(".") &&
      !line.includes("=")
    ) {
      const target = line.split(":")[0].trim();
      if (target && !target.startsWith("_") && target !== "Makefile") {
        targets.push(target);
      }
    }
  }

  return [...new Set(targets)].sort();
}

// ── Long-running containers from a worktree ─────────────────────────────────
//
// rules/run-on-mini.md: a lead never starts a long-running compose project from a worktree. Containers a test needs run inside
// `factory slot run`, which names the project after the slot and removes the containers when the step ends. Until now a second
// `up` was refused only by accident (container_name and fixed 127.0.0.1 ports in the compose files; none pins the project name).
//
// Decided here, from the command and FACTORY_SESSION: a `make` target whose recipe (or a target it depends on, or a `$(MAKE)` it
// calls, three levels deep, in the same Makefile) runs `docker compose up` or `docker run -d`, and a raw `docker compose up` /
// `docker run -d`, in a git worktree. A run-and-exit container (`up --abort-on-container-exit`, `--exit-code-from`, `run --rm`
// without -d) and everything under `factory slot run` pass.
//
// Not caught: a target that reaches docker through a script, a shell variable or another Makefile; a make invocation inside
// `sh -c` with a computed target; `docker` started by a test's own code; any session outside the factory (FACTORY_SESSION unset).

const LONG_UP = /\bdocker(?:-compose|\s+compose)\b[^\n]*\bup\b/;
const RUN_AND_EXIT = /--abort-on-container-(?:exit|failure)|--exit-code-from/;
const LONG_RUN = /\bdocker\s+run\b[^\n]*\s(?:-d|--detach)\b/;

export function startsLongRunning(line: string): boolean {
  // a recipe line that already runs under a slot is the sanctioned way: the slot names the project and removes the containers
  if (/^[@+-]*\s*factory\s+slot\b/.test(line)) return false;
  if (LONG_UP.test(line)) return !RUN_AND_EXIT.test(line);
  return LONG_RUN.test(line);
}

/** The recipe lines of a target, with the targets it depends on and the ones its `$(MAKE)` lines call. */
export function recipeOf(makefile: string, target: string): { lines: string[]; next: string[] } | null {
  const rows = makefile.replace(/\\\n/g, " ").split("\n");
  const head = new RegExp(`^(?:[\\w./-]+\\s+)*${target.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?:\\s+[\\w./-]+)*\\s*::?(?!=)(.*)$`);
  const at = rows.findIndex((r) => !r.startsWith("\t") && !r.startsWith(".PHONY") && head.test(r));
  if (at < 0) return null;
  const lines: string[] = [];
  for (const r of rows.slice(at + 1)) {
    if (r.startsWith("\t")) lines.push(r.trim());
    else if (r.trim() !== "" && !r.startsWith("#")) break;
  }
  const next = (rows[at].match(head)![1] ?? "").split("#")[0].split("|")[0].trim().split(/\s+/).filter(Boolean);
  for (const l of lines) {
    const m = l.match(/(?:\$\(MAKE\)|\bmake)(?=\s)(.*)$/);
    if (m) next.push(...m[1].split(/\s+/).filter((t) => /^[A-Za-z][\w.-]*$/.test(t)));
  }
  return { lines, next };
}

export function targetStartsLongRunning(makefile: string, target: string, depth = 3, seen = new Set<string>()): boolean {
  if (depth < 0 || seen.has(target)) return false;
  seen.add(target);
  const recipe = recipeOf(makefile, target);
  if (!recipe) return false;
  return recipe.lines.some(startsLongRunning) || recipe.next.some((t) => targetStartsLongRunning(makefile, t, depth - 1, seen));
}

export interface WorktreeProbe {
  /** The command runs in a git worktree. */
  isWorktree(dir: string): boolean;
  readMakefile(dir: string): string | null;
}

export const realWorktreeProbe: WorktreeProbe = {
  isWorktree(dir) {
    if (!isDirectory(dir)) return false; // a mistyped `make -C` is make's error to report, not a crash of the hook
    const git = Bun.spawnSync(["git", "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"], { cwd: dir, stdout: "pipe", stderr: "pipe" });
    const [here, common] = git.stdout.toString().trim().split("\n");
    return git.exitCode === 0 && here !== common;
  },
  readMakefile,
};

/** make's short flags that take an argument: the rest of the word, or the next word when nothing is attached. */
const MAKE_VALUE_FLAGS = "CfIoWE";
/** make's short flags whose optional argument may be attached: the rest of the word is theirs (`-j8`, `-Otarget`). */
const MAKE_ATTACHED_FLAGS = "jlO";
/** make's long options that take an argument, given as the next word or after `=`. */
const MAKE_LONG_VALUE_FLAGS = new Set(["--directory", "--file", "--makefile", "--include-dir", "--old-file", "--assume-old", "--new-file", "--assume-new", "--what-if"]);

/**
 * The `-C` / `--directory` values and the targets among make's arguments. Directories are in order; each
 * one is relative to the last (GNU make's order). Words after `--` are all targets.
 */
export function makeInvocation(args: string[]): { directories: string[]; targets: string[] } {
  const directories: string[] = [];
  const targets: string[] = [];
  for (let k = 0; k < args.length; k++) {
    const word = args[k];
    if (word === "--") {
      targets.push(...args.slice(k + 1));
      break;
    }
    if (word.startsWith("--")) {
      const eq = word.indexOf("=");
      const name = eq < 0 ? word : word.slice(0, eq);
      if (!MAKE_LONG_VALUE_FLAGS.has(name)) continue;
      const value = eq < 0 ? (args[++k] ?? "") : word.slice(eq + 1);
      if (name === "--directory") directories.push(value);
    } else if (word.startsWith("-") && word.length > 1) {
      // A cluster (`-sC dir`): read letter by letter until one claims what follows.
      for (let c = 1; c < word.length && !MAKE_ATTACHED_FLAGS.includes(word[c]); c++) {
        if (!MAKE_VALUE_FLAGS.includes(word[c])) continue;
        const value = word.slice(c + 1) || (args[++k] ?? "");
        if (word[c] === "C") directories.push(value);
        break;
      }
    } else if (!word.includes("=")) {
      targets.push(word);
    }
  }
  return { directories, targets };
}

/** The reason to deny, or null. Only a factory session is judged: pass `factorySession` from FACTORY_SESSION. */
export function longRunningInWorktree(command: string, sessionCwd: string, factorySession: boolean, probe: WorktreeProbe = realWorktreeProbe): string | null {
  if (!factorySession) return null;
  const cwd = effectiveCwd(command, sessionCwd);
  for (const raw of splitIntoCommands(command)) {
    const tokens = unwrapWrappers(raw);
    if (tokens[0] === "factory" && tokens[1] === "slot") continue;
    if (tokens[0] === "make") {
      const { directories, targets } = makeInvocation(tokens.slice(1));
      const dir = directories.reduce((from, value) => expandPath(value, from), cwd);
      const file = probe.isWorktree(dir) ? probe.readMakefile(dir) : null;
      const hit = file && targets.find((t) => targetStartsLongRunning(file, t));
      if (hit) return `make ${hit} starts a long-running container project from a worktree (${dir}).`;
      continue;
    }
    const docker = inspectDockerCommand(raw);
    if (docker && (docker.subcommand === "up" || (docker.subcommand === "run" && docker.args.some((a) => a === "-d" || a === "--detach"))) && probe.isWorktree(cwd)) {
      if (docker.subcommand === "up" && docker.args.some((a) => RUN_AND_EXIT.test(a))) continue;
      return `docker ${docker.subcommand} starts a long-running container project from a worktree (${cwd}).`;
    }
  }
  return null;
}

/** Shared PreToolUse deny: print the permission decision and exit 0. */
export function deny(reason: string): never {
  const output = JSON.stringify({
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: reason,
    },
  });
  process.stdout.write(output);
  process.exit(0);
}

// ── Main ─────────────────────────────────────────────────────────────────────

/** The deny reason for this call, or null. */
export async function check(input: HookInput): Promise<string | null> {
  if (input.tool_name !== "Bash") return null;

  const command = (input.tool_input?.command ?? "").trim();

  const worktreeReason = longRunningInWorktree(command, input.cwd ?? process.cwd(), Boolean(process.env.FACTORY_SESSION));
  if (worktreeReason) {
    return (
      [
        worktreeReason,
        "",
        "A lead never starts a long-running compose project from a worktree (rules/run-on-mini.md). A container a test needs runs",
        "inside `factory slot run -- <command>`: the slot names the compose project and the containers are removed when the step ends.",
        "A project that must stay up belongs to its repo's main checkout and its own make targets, started by the owner or its deploy.",
      ].join("\n")
    );
  }

  if (!shouldBlock(command)) return null;

  // Find a project that drives docker through its Makefile. Every candidate is
  // checked, so a scratch directory in the chain cannot switch the gate off.
  const candidates = projectDirectories(command, input.cwd ?? process.cwd());
  const root = candidates
    .map((dir) => findGitRoot(dir) ?? dir)
    .find((dir) => makefileDrivesDocker(dir));

  if (!root) return null;

  // Makefile exists — deny and suggest targets
  const targets = getMakeTargets(root);
  const targetList =
    targets.length > 0
      ? `Available targets: ${targets.join(", ")}`
      : "Run `make` or `make help` to see available targets.";

  return (
    [
      "Raw docker/docker-compose commands are blocked when a Makefile exists.",
      "",
      "Makefiles in this project encode secret injection, deployment order, and required flags.",
      "Use the appropriate `make` target instead.",
      "",
      targetList,
      "",
      "If no target fits your need, ask the user rather than running docker directly.",
    ].join("\n")
  );
}

if (import.meta.main) {
  const reason = await check(JSON.parse(await Bun.stdin.text()));
  if (reason) deny(reason);
}
