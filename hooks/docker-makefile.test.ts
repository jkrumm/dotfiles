#!/usr/bin/env bun

/**
 * Tests for the docker-makefile PreToolUse hook.
 *
 * The hook is symlinked live into ~/.claude/hooks, so a regression here blocks
 * real commands immediately. The two failure directions are not symmetric:
 * a false block is loud and annoying, a false allow silently runs raw docker
 * and defeats the point of the hook. Both are covered below.
 */

import { afterAll, beforeAll, describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  effectiveCwd,
  isDirectory,
  inspectDockerCommand,
  longRunningInWorktree,
  makeInvocation,
  realWorktreeProbe,
  recipeOf,
  startsLongRunning,
  targetStartsLongRunning,
  type WorktreeProbe,
  projectDirectories,
  shouldBlock,
  splitIntoCommands,
  redirectTargets,
  splitWithContext,
  splitWrappers,
  unwrapWrappers,
} from "./docker-makefile";

describe("splitWithContext — how each command is sequenced", () => {
  const view = (input: string) =>
    splitWithContext(input).map((c) => [c.tokens.join(" "), c.sep, c.next, c.grouped, c.nested]);

  test("records the operator on each side", () => {
    expect(view("a && b || c; d | e & f")).toEqual([
      ["a", "start", "and", false, false],
      ["b", "and", "or", false, false],
      ["c", "or", "seq", false, false],
      ["d", "seq", "pipe", false, false],
      ["e", "pipe", "bg", false, false],
      ["f", "bg", "end", false, false],
    ]);
  });

  test("marks group members, and unmarks them after the group", () => {
    expect(view("(a && b); c")).toEqual([
      ["a", "start", "and", true, false],
      ["b", "and", "seq", true, false],
      ["c", "seq", "end", false, false],
    ]);
  });

  test("marks commands from substitutions and shell strings as nested", () => {
    const nested = splitWithContext("x=$(a); bash -c 'b'").filter((c) => c.nested);
    expect(nested.map((c) => c.tokens.join(" "))).toEqual(["a", "b"]);
  });

  test("a newline after an operator continues the list; after a command it ends it", () => {
    expect(view("a &&\nb\nc").map((r) => [r[1], r[2]])).toEqual([["start", "and"], ["and", "seq"], ["seq", "end"]]);
    expect(view("a ||\nb").map((r) => r[1])).toEqual(["start", "or"]);
  });

  test("an operator after a group's close is what follows its last command", () => {
    expect(view("(a) & b").map((r) => [r[1], r[2]])).toEqual([["start", "bg"], ["bg", "end"]]);
  });

  test("a newline is a sequence point", () => {
    expect(view("a\nb").map((r) => r[1])).toEqual(["start", "seq"]);
  });
});

describe("splitIntoCommands", () => {
  test("a redirection is no word of the command, and its & separates nothing", () => {
    for (const cmd of ["kill 2>&1 12", "kill &>log 12", "kill 12&>>log", "kill >& log 12", "kill >&2 <&3 12", "2>err kill 12 >| out"]) {
      expect(splitIntoCommands(cmd)).toEqual([["kill", "12"]]);
    }
  });

  test("a lone or doubled & still separates", () => {
    expect(splitIntoCommands("a & >f b")).toEqual([["a"], ["b"]]);
    expect(splitIntoCommands("a &&>f b")).toEqual([["a"], ["b"]]);
  });

  test("quoted and escaped operators, and process substitutions, are no redirections", () => {
    expect(splitIntoCommands("a '>' '<x>' b")).toEqual([["a", ">", "<x>", "b"]]);
    expect(splitIntoCommands("a \\>& b")).toEqual([["a", ">"], ["b"]]);
    expect(splitIntoCommands("diff <(ls a) b")).toContainEqual(["ls", "a"]);
  });

  test("an unquoted ${…} stays inside its word, its substitutions still run", () => {
    expect(splitIntoCommands("ls ${HOME}/x ${a:-b c} ${#v}")).toEqual([["ls", "${HOME}/x", "${a:-b c}", "${#v}"]]);
    expect(splitIntoCommands("echo ${a:-${b}}/x")).toEqual([["echo", "${a:-${b}}/x"]]);
    expect(splitIntoCommands("echo ${x:-$(pkill -f x)}")).toContainEqual(["pkill", "-f", "x"]);
    expect(splitIntoCommands("echo '${x}' \"${y}\"")).toEqual([["echo", "${x}", "${y}"]]);
  });

  test("a quoted or substituted } closes no ${…}", () => {
    for (const input of ['echo ${x:-"}"} ; docker compose up', "echo ${x:-'}'} ; docker compose up", 'echo ${x:-"$(echo "}")"} ; docker compose up', "echo ${x:-\\}} ; docker compose up"]) {
      expect(splitIntoCommands(input)).toContainEqual(["docker", "compose", "up"]);
    }
    expect(splitIntoCommands('echo ${x:-"}"}/y')).toEqual([["echo", '${x:-"}"}/y']]);
  });

  test("a redirection target keeps its ${…}", () => {
    expect(redirectTargets("echo x > ${HOME}/.local/bin/hc")).toEqual(["${HOME}/.local/bin/hc"]);
    expect(redirectTargets("echo x >${HOME:-/tmp}/a")).toEqual(["${HOME:-/tmp}/a"]);
  });

  test("output targets are read wherever they stand", () => {
    expect(redirectTargets("a >x 2>&1 <in; bash -c 'b >>y' \"$(c &>z)\"")).toEqual(["x", "1", "z", "y"]);
  });

  test("splits on unquoted operators", () => {
    expect(splitIntoCommands("a && b | c ; d")).toEqual([["a"], ["b"], ["c"], ["d"]]);
  });

  test("keeps quoted text as a single data token", () => {
    expect(splitIntoCommands("grep -n 'a|b;c' file")).toEqual([
      ["grep", "-n", "a|b;c", "file"],
    ]);
  });

  test("double quotes preserve operators as data", () => {
    expect(splitIntoCommands('echo "a && b"')).toEqual([["echo", "a && b"]]);
  });

  test("parses command substitution recursively", () => {
    const cmds = splitIntoCommands("echo $(docker compose up)");
    expect(cmds).toContainEqual(["docker", "compose", "up"]);
  });

  test("a quoted ) inside a command substitution does not end it", () => {
    const docker = ["docker", "compose", "up"];
    for (const input of [
      "echo $(echo ')') ; docker compose up",
      'echo "$(echo ")")" ; docker compose up',
      "echo $(echo $')') ; docker compose up",
      "echo $(echo \")\") ; docker compose up",
      "echo {a,$(echo ')')} ; docker compose up",
      "{ echo $(echo ')') ; docker compose up; }",
      "echo ${x:-$(echo ')')} ; docker compose up",
      "echo $(echo $(echo ')')) ; docker compose up",
    ]) {
      expect(splitIntoCommands(input)).toContainEqual(docker);
      expect(shouldBlock(input)).toBe(true);
    }
  });

  test("a command inside a substitution is seen past a quoted )", () => {
    expect(splitIntoCommands("echo $(echo ')'; docker compose up)")).toContainEqual(["docker", "compose", "up"]);
    expect(shouldBlock("cat <<EOF\n$(echo ')'; docker compose up)\nEOF")).toBe(true);
  });

  test("handles escaped characters outside quotes", () => {
    expect(splitIntoCommands("echo a\\ b")).toEqual([["echo", "a b"]]);
  });
});

describe("forms that hid the rest of the input", () => {
  const PKILL = ["pkill", "-f", "x"];

  test.each([
    ["ANSI-C quote with an escaped quote", "echo $'it\\'s'; pkill -f x"],
    ["ANSI-C quote as a heredoc delimiter", "cat <<$'EOF'\nbody\nEOF\npkill -f x"],
    ["quote in a comment line", "# it's\npkill -f x"],
    ["quote in a trailing comment", "echo a # it's \"so\npkill -f x"],
    ["shift-assign in an arithmetic command", "((x<<=1))\npkill -f x"],
    ["shift in an arithmetic command", "(( 1 << 2 ))\npkill -f x"],
    ["shift in an arithmetic expansion", "n=$((1 << 2))\npkill -f x"],
    ["substitution behind a shift", "echo $(( 1 << $(pkill -f x) ))"],
    ["shell string behind keywords", "if true; then bash -c 'pkill -f x'; fi"],
    ["eval behind a keyword and a wrapper", "for i in a; do sudo eval 'pkill -f x'; done"],
  ])("sees the command after a %s", (_, input) => {
    expect(splitIntoCommands(input)).toContainEqual(PKILL);
  });

  test("decodes ANSI-C escapes, and leaves what it does not know as typed", () => {
    expect(splitIntoCommands("a $'x\\ty\\x41\\101\\u0042' $'\\q\\U99999999' $$'b'")).toEqual([["a", "x\tyAAB", "\\q\\U99999999", "$$b"]]);
    expect(splitIntoCommands("bash -c $'echo\\npkill -f x'")).toContainEqual(PKILL);
  });

  test("a # inside a word, a quote or an expansion opens no comment", () => {
    for (const input of ["echo a#b; pkill -f x", "echo '#' \\#; pkill -f x", "echo ${#v} ${v// #/}; pkill -f x", "echo $# \"\" ''#; pkill -f x", "((16#ff)); pkill -f x", "ls *(#qN) (#i)a*; pkill -f x"]) {
      expect(splitIntoCommands(input)).toContainEqual(PKILL);
    }
    expect(splitIntoCommands("a # pkill -f x")).toEqual([["a"]]);
  });

  test("a # in a [[ … ]] regex opens no comment, one after it does", () => {
    for (const input of ["[[ $l =~ ^[[:space:]]*(#|$) ]] && pkill -f x", "if [[ $l =~ ^(//|#) ]]; then pkill -f x; fi", '[[ "a ]] " =~ (#) ]] && pkill -f x', "[[ $m =~ (fixes|closes)#[0-9]+ ]] && pkill -f x", "[[ -n $l &&\n$l =~ ^(#|;) ]] && pkill -f x"]) {
      expect(splitIntoCommands(input).map((c) => c.join(" ")).join("\n")).toMatch(/pkill -f x/);
    }
    expect(splitIntoCommands("[[ a ]] # pkill -f x")).toEqual([["[[", "a", "]]"]]);
    for (const input of ["grep [[:space:]]x f # it's\n[[ a ]]; pkill -f x", "[[ a # it's\n[[ b ]]; pkill -f x", "ls [[:alpha:]] x # it's ]]\npkill -f x", "echo [[ # it's\npkill -f x", "[[ -n a &&#'\n-n b ]]; pkill -f x; echo '\ny'"]) {
      expect(splitIntoCommands(input)).toContainEqual(PKILL);
    }
  });

  test("a comparison in arithmetic is no redirection, a subshell's redirection still is one", () => {
    expect(redirectTargets("((a > b)); ((echo c) > d)")).toEqual(["d"]);
    expect(redirectTargets("((cat <<EOF) )\n> no\nEOF")).toEqual([]);
  });

  test("a redirection in a shell string behind a keyword is read", () => {
    expect(redirectTargets("then bash -c 'a > b'")).toEqual(["b"]);
  });
});

describe("mentions of docker are not invocations", () => {
  // The exact command that misfired: the `|` inside the quoted grep pattern
  // read as a pipe, and `docker-socket` read as the docker binary.
  test("the regression case — grep pattern containing a pipe and docker-socket", () => {
    expect(
      shouldBlock(
        "cd ~/SourceRoot/dotfiles && grep -n '_setup-caddy\\|_setup-dnsmasq\\|docker-socket' Makefile | head -20"
      )
    ).toBe(false);
  });

  test.each([
    "grep -rn 'docker compose up' docs/",
    'echo "run docker compose up to start"',
    "rg --files | grep docker-makefile.ts",
    "cat docker-compose.yml",
    "ls /var/run/docker.sock",
    "sed -i 's/docker run/make up/' README.md",
    "git commit -m 'fix: docker compose ordering'",
  ])("allows: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(false);
  });
});

describe("heredoc bodies are data, not commands", () => {
  // Hit for real: committing the fix for this hook was blocked by the hook,
  // because the commit message mentioned `$(docker compose up)`.
  test("a quoted heredoc mentioning a substitution does not execute it", () => {
    const cmd = [
      "git commit -q -F - <<'EOF'",
      "fix(hooks): docker gate matched mentions, not invocations",
      "",
      "Substitutions are parsed recursively, so `$(docker compose up)` is caught.",
      "EOF",
    ].join("\n");
    expect(shouldBlock(cmd)).toBe(false);
  });

  test("a quoted heredoc whose body starts with a docker line", () => {
    expect(shouldBlock("cat <<'EOF' > run.sh\ndocker compose up -d\nEOF")).toBe(false);
  });

  test("<<- strips leading tabs when matching the delimiter", () => {
    expect(shouldBlock("cat <<-'EOF'\ndocker compose up\n\tEOF")).toBe(false);
  });

  test("an UNQUOTED heredoc still expands substitutions, so they are caught", () => {
    expect(shouldBlock("cat <<EOF\nresult: $(docker compose up)\nEOF")).toBe(true);
  });

  test("an apostrophe in an unquoted heredoc body hides no substitution after it", () => {
    expect(shouldBlock("cat <<EOF\nit's $(docker compose up)\nEOF")).toBe(true);
    expect(shouldBlock("cat <<EOF\nit's \`docker compose up\`\nEOF")).toBe(true);
  });

  test("a herestring is not a heredoc", () => {
    expect(shouldBlock("grep docker <<< 'docker compose up'")).toBe(false);
  });

  test("the rest of the opener line is commands, the bodies follow it in order", () => {
    expect(splitIntoCommands("cat <<A 3<<-B | grep x && ls\n$a\nA\n\tb\n\tB\npwd")).toEqual([
      ["cat"],
      ["grep", "x"],
      ["ls"],
      ["pwd"],
    ]);
    expect(shouldBlock("cat <<EOF | docker compose up\nbody\nEOF")).toBe(true);
  });

  test("a pipe that ends the opener line continues after the body", () => {
    expect(splitWithContext("cat <<EOF |\nbody\nEOF\nwc -l").map((c) => [c.tokens[0], c.sep])).toEqual([
      ["cat", "start"],
      ["wc", "pipe"],
    ]);
  });

  test("a comment on the opener line opens no quote and no second heredoc", () => {
    expect(splitIntoCommands("cat <<EOF # don't <<X\nbody\nEOF\nls ${#a}")).toEqual([["cat"], ["ls", "${#a}"]]);
  });

  test("parsing resumes after the heredoc terminator", () => {
    expect(shouldBlock("cat <<'EOF'\nhello\nEOF\ndocker compose up")).toBe(true);
  });
});

describe("a make -C whose directory is a substitution", () => {
  // The deploy recipe of a factory lead. A `$(...)` in a word becomes a NUL placeholder, so the directory
  // is not a path; spawning `test -d` with it threw, and the hook exited 1 (OpenCode denies on that).
  const recipe = 'make -B -C "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")" deploy';

  test("is not a directory, and the guard lets the recipe through", () => {
    expect(isDirectory(`${import.meta.dir}/\0`)).toBe(false);
    expect(longRunningInWorktree(recipe, import.meta.dir, true)).toBeNull();
  });
});

describe("real invocations are still blocked", () => {
  test.each([
    "docker compose up -d",
    "docker-compose up",
    "docker run -it alpine sh",
    "sudo docker compose down",
    "sudo -S docker compose restart",
    "cd /srv && docker compose up",
    "make foo; docker rm -f web",
    "echo hi && docker volume prune",
    "DOCKER_HOST=tcp://x docker compose up",
    "/usr/local/bin/docker compose up",
    "docker compose -f prod.yml up",
    "docker -H tcp://x run alpine",
    "echo $(docker compose up)",
    'bash -c "true" && docker stop web',
  ])("blocks: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(true);
  });
});

describe("read-only subcommands stay allowed", () => {
  test.each([
    "docker ps",
    "docker compose logs -f web",
    "docker-compose ps",
    "docker inspect web",
    "docker exec -it web sh",
    "sudo docker stats",
    "docker images | head",
    "docker compose -f prod.yml logs",
  ])("allows: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(false);
  });

  test("a bare docker with no subcommand just prints help", () => {
    expect(shouldBlock("docker")).toBe(false);
  });
});

describe("the management form is classified on the verb, not the object", () => {
  // Observed in the wild: `docker inspect X` was allowed while the equivalent
  // `docker image inspect X` was denied, taking an unrelated batched command
  // down with it.
  test.each([
    "docker image inspect alpine",
    "docker image ls",
    "docker container ls -a",
    "docker container inspect web",
    "docker volume inspect rb_rb-data",
    "docker volume ls",
    "docker network inspect bridge",
    "docker system df",
    "docker buildx ls",
    "docker context ls",
    "docker context show",
    // Help output, not an action.
    "docker image",
    "docker image --help",
  ])("allows: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(false);
  });

  test.each([
    "docker image rm alpine",
    // `docker image prune -f` used to sit here. It moved to the host-daemon
    // prune carve-out below — reclaiming dangling layers is daemon maintenance
    // with no project orchestration to bypass. `docker volume prune` and
    // `docker system prune` stay blocked and are asserted in both places.
    "docker container rm -f web",
    "docker container stop web",
    "docker volume prune",
    "docker volume rm rb_rb-data",
    "docker network create foo",
    "docker system prune -af",
    "docker service update web",
    "docker stack deploy -c stack.yml app",
  ])("still blocks: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(true);
  });

  test("an object noun does not launder a write verb that shares its name", () => {
    // `build` is a verb, never an object — it must not reach the management path.
    expect(shouldBlock("docker buildx build --push .")).toBe(true);
  });
});

describe("docker build --check is a linter, not a build", () => {
  test.each([
    "docker build --check .",
    "docker build --check -f apps/api/Dockerfile .",
    "docker buildx build --check .",
    "cd ~/SourceRoot/argo && docker build --check -f apps/api/Dockerfile .",
  ])("allows: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(false);
  });

  test.each([
    "docker build .",
    "docker build -t app:latest .",
    "docker buildx build --push .",
    // --check on a non-build subcommand is not a linter run.
    "docker compose up --check",
  ])("still blocks: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(true);
  });

  test("a build-arg whose value merely contains --check does not open the gate", () => {
    expect(shouldBlock("docker build --build-arg MODE=--check .")).toBe(true);
  });
});

describe("host-level prune is daemon maintenance, not project orchestration", () => {
  test.each([
    "docker builder prune -f",
    "docker image prune -a -f",
    "docker container prune -f",
    "docker buildx prune -f",
    "cd ~/SourceRoot/homelab && docker image prune -a -f",
    // Already allowed as a read-only verb; pinned so the carve-out cannot regress it.
    "docker system df",
  ])("allows: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(false);
  });

  test.each([
    // The one prune that destroys data: idss-mysql plus 11 active volumes.
    "docker volume prune",
    "docker volume prune -f",
    // A compound that sweeps several objects and grows --volumes — it would
    // smuggle the volume case back in under a different spelling.
    "docker system prune",
    "docker system prune -a --volumes",
    // prune is only ever a verb; as an object it is not a thing, and as an
    // image name it must not open the gate.
    "docker prune",
    "docker run prune",
  ])("still blocks: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(true);
  });

  test("prune must be the verb, not a later argument", () => {
    expect(shouldBlock("docker image build --tag prune .")).toBe(true);
  });
});

describe("effectiveCwd — the Makefile that matters is the one you cd into", () => {
  const HOME = process.env.HOME ?? "";

  test("no leading cd keeps the session cwd", () => {
    expect(effectiveCwd("docker compose up", "/tmp")).toBe("/tmp");
  });

  test("a leading cd to an absolute dir wins", () => {
    expect(effectiveCwd("cd /usr && docker compose up", "/tmp")).toBe("/usr");
  });

  test("expands a leading tilde", () => {
    expect(effectiveCwd("cd ~ && docker compose up", "/tmp")).toBe(HOME);
  });

  test("resolves a relative dir against the session cwd", () => {
    expect(effectiveCwd("cd bin && docker compose up", "/usr")).toBe("/usr/bin");
  });

  test("falls back to the session cwd when the dir does not exist", () => {
    expect(effectiveCwd("cd /nope/nowhere && docker compose up", "/tmp")).toBe("/tmp");
  });

  test("a cd that is not the first command is ignored", () => {
    expect(effectiveCwd("docker compose up && cd /usr", "/tmp")).toBe("/tmp");
  });

  test("`cd -` and bare `cd` are not directory names", () => {
    expect(effectiveCwd("cd - && docker compose up", "/tmp")).toBe("/tmp");
    expect(effectiveCwd("cd && docker compose up", "/tmp")).toBe("/tmp");
  });
});

describe("inspectDockerCommand", () => {
  test("returns null for non-docker commands", () => {
    expect(inspectDockerCommand(["grep", "docker"])).toBeNull();
  });

  test("sees through wrappers and env assignments", () => {
    expect(inspectDockerCommand(["FOO=1", "sudo", "-S", "docker", "compose", "up"]))
      .toEqual({ subcommand: "up", args: [], fileArgs: [] });
  });

  test("skips global flags that take a value", () => {
    expect(inspectDockerCommand(["docker", "compose", "-f", "a.yml", "up"]))
      .toEqual({ subcommand: "up", args: [], fileArgs: ["a.yml"] });
  });

  test("carries the tokens after the subcommand", () => {
    expect(inspectDockerCommand(["docker", "build", "--check", "."]))
      .toEqual({ subcommand: "build", args: ["--check", "."], fileArgs: [] });
  });

  test("collects -f before the subcommand, after it, and in --file= form", () => {
    const files = (tokens: string[]) => inspectDockerCommand(tokens)?.fileArgs;

    expect(files(["docker", "compose", "-f", "a.yml", "up"])).toEqual(["a.yml"]);
    expect(files(["docker", "build", "-f", "apps/api/Dockerfile", "."])).toEqual([
      "apps/api/Dockerfile",
    ]);
    expect(files(["docker", "compose", "--file=a.yml", "up"])).toEqual(["a.yml"]);
    expect(files(["docker", "compose", "-f", "a.yml", "-f", "b.yml", "up"])).toEqual([
      "a.yml",
      "b.yml",
    ]);
  });

  test("does not mistake other value flags for files", () => {
    expect(inspectDockerCommand(["docker", "compose", "-p", "proj", "up"])?.fileArgs)
      .toEqual([]);
    expect(inspectDockerCommand(["docker", "compose", "--env-file", ".env", "up"])
      ?.fileArgs).toEqual([]);
  });
});

/**
 * The regression that motivated projectDirectories: consulting only the `cd`
 * target let one prepended token switch the gate off, because the scratch dir it
 * landed in has no Makefile to deny on behalf of — while `-f` meant the command
 * still operated on a real project. A `-f` path names the project outright, so
 * it is the first thing checked, and the session cwd is kept as a backstop so a
 * Makefile-less directory anywhere in the chain cannot fail the gate open.
 */
describe("projectDirectories — a cd cannot shake off the project", () => {
  // A throwaway HOME: the tests must not depend on ~/SourceRoot/dotfiles existing.
  const realHome = process.env.HOME;
  const HOME = realpathSync(mkdtempSync(join(tmpdir(), "dm-home-")));
  const REPO = `${HOME}/SourceRoot/dotfiles`;

  beforeAll(() => {
    mkdirSync(REPO, { recursive: true });
    process.env.HOME = HOME;
  });
  afterAll(() => {
    process.env.HOME = realHome;
    rmSync(HOME, { recursive: true, force: true });
  });

  test("an absolute -f puts its own directory first", () => {
    expect(projectDirectories(`cd /tmp && docker compose -f ${REPO}/x.yml up`, "/usr")[0])
      .toBe(REPO);
  });

  test("expands ~ in a -f path", () => {
    expect(
      projectDirectories("cd /tmp && docker compose -f ~/SourceRoot/dotfiles/x.yml up", "/usr")
    ).toContain(REPO);
  });

  test("resolves a relative -f against the effective cwd, not the session cwd", () => {
    expect(projectDirectories("cd /usr && docker build -f bin/Dockerfile .", "/tmp"))
      .toContain("/usr/bin");
  });

  test("keeps the session cwd as a backstop so a scratch dir cannot fail it open", () => {
    expect(projectDirectories("cd /usr && docker compose up", "/tmp")).toEqual([
      "/usr",
      "/tmp",
    ]);
  });

  test("drops directories that do not exist rather than spawning git in them", () => {
    expect(projectDirectories("docker compose -f /nope/nowhere/x.yml up", "/tmp")).toEqual([
      "/tmp",
    ]);
  });

  test("does not duplicate a directory reached two ways", () => {
    const dirs = projectDirectories("cd /usr && docker compose -f /usr/x.yml up", "/usr");
    expect(dirs).toEqual(["/usr"]);
  });
});

describe("a keyword before the command is not the command", () => {
  test.each([
    "if true; then docker compose up; fi",
    "while true; do docker compose up -d; done",
    "if ! docker compose up; then echo no; fi",
    "if true; then sudo -u deploy docker compose up; fi",
    "true && if true; then DOCKER_HOST=tcp://x docker compose up; fi",
  ])("blocks: %s", (cmd) => {
    expect(shouldBlock(cmd)).toBe(true);
  });

  test("unwrapWrappers skips leading keywords, and only leading ones", () => {
    expect(unwrapWrappers(["then", "docker", "up"])).toEqual(["docker", "up"]);
    expect(unwrapWrappers(["if", "!", "env", "A=1", "docker", "up"])).toEqual(["docker", "up"]);
    expect(unwrapWrappers(["sudo", "then", "docker"])).toEqual(["then", "docker"]);
    expect(unwrapWrappers(["echo", "then"])).toEqual(["echo", "then"]);
  });

  test("a mention behind a keyword stays allowed", () => {
    expect(shouldBlock("if true; then echo docker compose up; fi")).toBe(false);
  });
});

describe("shouldBlock — wrappers with arguments, and shell strings", () => {
  test.each([
    ["timeout 120 docker compose up -d"],
    ["gtimeout 5m docker compose up -d"],
    ["timeout -k 5 -s KILL 120 docker compose up -d"],
    ["timeout --signal=KILL 10 docker compose up -d"],
    ["xargs docker rm"],
    ["xargs -I {} docker rm {}"],
    ["watch docker compose up -d"],
    ["watch -n 2 docker compose up -d"],
    ["sudo -u deploy docker compose up -d"],
    ["sudo -g wheel -u deploy docker compose up -d"],
    ["sudo -D /srv -C 3 docker compose up -d"],
    ["env -u FOO docker compose up -d"],
    ["env -C /srv docker compose up -d"],
    ["nice -n 10 docker compose up -d"],
    ["stdbuf -o L docker compose up -d"],
    ["stdbuf -i0 -o L -e L docker compose up -d"],
    ["bash -c 'docker compose up -d'"],
    ['sh -c "docker compose up -d"'],
    ['zsh -c "cd /srv && docker compose up -d"'],
    ["bash -lc 'docker compose up -d'"],
    ["bash -euo pipefail -c 'docker compose up -d'"],
    ["bash -ceuo pipefail 'docker compose up -d'"],
    ["bash -c -e 'docker compose up -d'"],
    ["bash +e -O extglob -c 'docker compose up -d'"],
    ["bash --rcfile x -c 'docker compose up -d'"],
    ["env -S 'docker compose up -d'"],
    ["env --split-string='A=1 docker compose' up -d"],
    ["doas docker compose up -d"],
    ["doas -u deploy docker compose up -d"],
    ["sudo bash -c 'docker compose up -d'"],
    ["timeout 60 bash -c 'docker run x'"],
    ["bash -c \"bash -c 'docker compose up -d'\""],
    ['eval "docker compose up -d"'],
  ])("blocks: %s", (command) => {
    expect(shouldBlock(command)).toBe(true);
  });

  test.each([
    ["docker ps"],
    ["timeout 10 docker ps"],
    ["sudo -u deploy docker logs web"],
    ["bash -c 'docker ps'"],
    ["make up"],
    ["timeout 120 make up"],
    ["sudo -u deploy make up"],
    ["bash -c 'make up'"],
    ["xargs echo docker"],
    ["bash -c 'echo docker compose up'"],
    ["bash script.sh"],
    ["bash script.sh -c 'docker compose up'"],
    ["bash -e script.sh -c 'docker compose up'"],
    ["bash -c"],
    ["env -S 'docker ps'"],
    ["env -S"],
  ])("allows: %s", (command) => {
    expect(shouldBlock(command)).toBe(false);
  });

  test("a backslash-newline between docker and its subcommand is a continuation", () => {
    expect(shouldBlock("docker \\\ncompose up -d")).toBe(true);
  });

  test("splitWrappers names the prefix, also when env -S stands for more words than were typed", () => {
    expect(splitWrappers(["env", "-S", "A=1 timeout 5 docker ps", "-a"])).toEqual({ prefix: ["env", "A=1", "timeout", "5"], command: ["docker", "ps", "-a"] });
    expect(splitWrappers(["docker", "ps"])).toEqual({ prefix: [], command: ["docker", "ps"] });
  });

  test("unwrapWrappers gives value flags their arity", () => {
    expect(unwrapWrappers(["sudo", "-u", "x", "docker", "ps"])).toEqual(["docker", "ps"]);
    expect(unwrapWrappers(["timeout", "-k", "1", "60", "docker", "ps"])).toEqual(["docker", "ps"]);
    expect(unwrapWrappers(["env", "A=1", "-u", "B", "docker"])).toEqual(["docker"]);
    expect(unwrapWrappers(["exec", "docker", "ps"])).toEqual(["docker", "ps"]);
  });
});

describe("long-running containers from a worktree", () => {
  const MAKEFILE = [
    ".PHONY: up down e2e test-integration check wrapper",
    "up: ## start the stack",
    "\tdocker compose up -d",
    "down:",
    "\tdocker compose down",
    "e2e: up",
    "\tbun test e2e",
    "wrapper:",
    "\t@$(MAKE) --no-print-directory up",
    "check:",
    "\tdocker compose -f c.yaml up --abort-on-container-exit --exit-code-from t",
    "test-integration:",
    "\tgo test ./...",
    "",
  ].join("\n");
  const probe = (worktree: boolean, makefile: string | null = MAKEFILE): WorktreeProbe => ({ isWorktree: () => worktree, readMakefile: () => makefile });
  const judge = (command: string, opts: { worktree?: boolean; factory?: boolean; makefile?: string | null } = {}) =>
    longRunningInWorktree(command, "/wt", opts.factory ?? true, probe(opts.worktree ?? true, opts.makefile === undefined ? MAKEFILE : opts.makefile));

  test("what counts as long-running", () => {
    expect(startsLongRunning("docker compose up -d")).toBe(true);
    expect(startsLongRunning("docker-compose -f x.yml up")).toBe(true);
    expect(startsLongRunning("docker run -d --name x img")).toBe(true);
    expect(startsLongRunning("docker compose up --abort-on-container-exit")).toBe(false);
    expect(startsLongRunning("docker compose up --exit-code-from tests")).toBe(false);
    expect(startsLongRunning("docker run --rm img go test")).toBe(false);
    expect(startsLongRunning("docker compose down")).toBe(false);
    expect(startsLongRunning("@factory slot run -- sh -c 'docker compose up -d && bun test'")).toBe(false);
  });

  test("a target is long-running through its recipe, its dependencies and a $(MAKE) call", () => {
    expect(targetStartsLongRunning(MAKEFILE, "up")).toBe(true);
    expect(targetStartsLongRunning(MAKEFILE, "e2e")).toBe(true);
    expect(targetStartsLongRunning(MAKEFILE, "wrapper")).toBe(true);
    expect(targetStartsLongRunning(MAKEFILE, "check")).toBe(false);
    expect(targetStartsLongRunning(MAKEFILE, "test-integration")).toBe(false);
    expect(targetStartsLongRunning(MAKEFILE, "missing")).toBe(false);
    expect(recipeOf(MAKEFILE, "down")?.lines).toEqual(["docker compose down"]);
  });

  test("a make target that starts a project is denied from a worktree in a factory session", () => {
    expect(judge("make up")).toContain("make up starts a long-running container project");
    expect(judge("make -C /wt e2e")).toContain("e2e");
    expect(judge("cd /wt && make wrapper")).not.toBeNull();
  });

  test("make -C is read where it is bundled, attached, repeated or long, and the chain is followed", () => {
    const other: WorktreeProbe = {
      isWorktree: (dir) => dir === "/wt/other",
      readMakefile: (dir) => (dir === "/wt/other" ? MAKEFILE : null),
    };
    const denied = (command: string) => longRunningInWorktree(command, "/wt", true, other);
    expect(denied("make -sC other up")).toContain("make up starts a long-running container project from a worktree (/wt/other)");
    expect(denied("make -Cother up")).toContain("make up");
    expect(denied("make --directory=other up")).toContain("make up");
    expect(denied("make --directory other up")).toContain("make up");
    expect(denied("make -C /wt -C other up")).toContain("make up");
    expect(denied("make -j8 -C other -- up")).toContain("make up");
    expect(denied("make -f Makefile.dev -C other up")).toContain("make up");
    expect(denied("make -C other -C /wt up")).toBeNull();
    expect(denied("make -sC other check")).toBeNull();
    expect(denied("make -sC /wt up")).toBeNull();
  });

  test("makeInvocation names the -C directories in order and the targets, whatever the flags", () => {
    expect(makeInvocation(["-sC", "../other", "up"])).toEqual({ directories: ["../other"], targets: ["up"] });
    expect(makeInvocation(["-C", "a", "-C", "b", "t"])).toEqual({ directories: ["a", "b"], targets: ["t"] });
    expect(makeInvocation(["--directory=a", "--file", "x.mk", "t", "VAR=1"])).toEqual({ directories: ["a"], targets: ["t"] });
    expect(makeInvocation(["-j8", "-Cx", "t", "--", "u"])).toEqual({ directories: ["x"], targets: ["t", "u"] });
    expect(makeInvocation(["-n", "-CCore", "check"])).toEqual({ directories: ["Core"], targets: ["check"] });
  });

  test("passes: a plain checkout, a session outside the factory, a run-and-exit target, a slot", () => {
    expect(judge("make up", { worktree: false })).toBeNull();
    expect(judge("make up", { factory: false })).toBeNull();
    expect(judge("make check")).toBeNull();
    expect(judge("make test-integration")).toBeNull();
    expect(judge("factory slot run -- make up")).toBeNull();
    expect(judge("make up", { makefile: null })).toBeNull();
  });

  test("a directory that does not exist is not probed, so the hook does not crash", () => {
    expect(longRunningInWorktree("make -C /no/such/dir up && ls", "/no/such/cwd", true)).toBeNull();
    expect(realWorktreeProbe.readMakefile("/no/such/dir")).toBeNull();
    expect(realWorktreeProbe.isWorktree("/no/such/dir")).toBe(false);
  });

  test("the real probe tells a worktree from its main checkout, and reads a Makefile", () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "dm-wt-")));
    const main = join(root, "main");
    const git = (...args: string[]) => {
      const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")));
      const r = Bun.spawnSync(["git", "-C", main, "-c", "user.name=t", "-c", "user.email=t@example.com", ...args], { env, stderr: "pipe" });
      if (r.exitCode !== 0) throw new Error(r.stderr.toString());
    };
    try {
      mkdirSync(join(main, "sub"), { recursive: true });
      git("init", "-q");
      git("commit", "-q", "--allow-empty", "-m", "init");
      git("worktree", "add", "-q", "-b", "wt", join(root, "wt"));
      writeFileSync(join(main, "Makefile"), "up:\n");
      expect(realWorktreeProbe.isWorktree(main)).toBe(false);
      expect(realWorktreeProbe.isWorktree(join(main, "sub"))).toBe(false);
      expect(realWorktreeProbe.isWorktree(join(root, "wt"))).toBe(true);
      expect(realWorktreeProbe.isWorktree(root)).toBe(false);
      expect(realWorktreeProbe.readMakefile(main)).toBe("up:\n");
      expect(realWorktreeProbe.readMakefile(root)).toBeNull();
      expect(isDirectory(main)).toBe(true);
      expect(isDirectory(join(main, "Makefile"))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("a raw up or detached run is denied from a worktree, a run-and-exit one is not", () => {
    expect(judge("docker compose up -d", { makefile: null })).toContain("docker up");
    expect(judge("docker run -d img", { makefile: null })).toContain("docker run");
    expect(judge("docker compose up --abort-on-container-exit", { makefile: null })).toBeNull();
    expect(judge("docker ps", { makefile: null })).toBeNull();
  });
});
