#!/usr/bin/env bun

/**
 * Tests for the test-slot PreToolUse hook. A false rewrite wraps a harmless command in a
 * slot wait; a missed one leaves a test run unbounded; a rewrite inside a slot deadlocks.
 */

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { isQuick, readBoxProjects, rewrite, splitChain, testRunner } from "./test-slot";
import { scratchTmp } from "../scripts/lib/test-tmp";

scratchTmp("slot");

const HOOK = `${import.meta.dir}/${process.env.GUARD_ENTRY || "test-slot.ts"}`;

const base = { cwd: "/tmp", env: {} as Record<string, string | undefined>, cores: 12, hasFactory: true };
const run = (command: string, over: Partial<typeof base> = {}) => rewrite(command, { ...base, ...over });
const wrapped = (command: string) => expect(run(command)).not.toBeNull();
const left = (command: string, over: Partial<typeof base> = {}) => expect(run(command, over)).toBeNull();

describe("runners that are wrapped", () => {
  test.each([
    "vitest run",
    "npx vitest",
    "bunx vitest run --coverage",
    "pytest -x tests/",
    "uv run pytest",
    "poetry run pytest",
    "python3 -m pytest",
    "bun test",
    "bun run test:unit",
    "npm test",
    "npm run test",
    "pnpm test",
    "pnpm exec vitest",
    "yarn check",
    "make check",
    "make -j4 test",
    "make -j 4 test",
    "make -C packages/app check",
    "npx -y vitest",
    "uv run --with x pytest",
    "uv run --python 3.12 pytest -x",
    "gmake test-unit",
    "make ui-check",
    "make -C ui api_test",
    "go test ./...",
    "cargo test",
    "playwright test",
    "xcodebuild -scheme A test",
    "CI=1 time make check",
    "timeout 600 bun test",
    "gtimeout -k 5 600 make check",
    "timeout --signal KILL 10m pytest",
    "nice -n 10 bun test",
    "exec vitest run",
    "echo start && bun test && echo done",
  ])("%s", (cmd) => wrapped(cmd));
});

describe("playwright typed in a project whose make targets take a slot", () => {
  const dir = mkdtempSync(`${tmpdir()}/slot-pw-`);
  writeFileSync(`${dir}/Makefile`, "e2e:\n\tfactory slot run -- bunx playwright test\n");
  test.each([
    "bunx --bun playwright test -c tests/e2e/playwright.config.ts --max-failures=0 > .e2e.log 2>&1",
    "playwright test",
    "npx playwright test --workers 4 --reporter line",
  ])("the whole suite is wrapped: %s", (cmd) => expect(run(cmd, { cwd: dir })?.command).toContain(" playwright' -- "));
  test.each([
    "playwright test -c tests/e2e/playwright.config.ts tests/e2e/a.e2e.ts",
    "bunx playwright test -g 'one title'",
    "bunx playwright test --grep='one title'",
    "bunx playwright test --list",
    "FACTORY_SLOT_ACTIVE=1 playwright test",
    "make e2e",
  ])("left alone: %s", (cmd) => left(cmd, { cwd: dir }));
});

describe("bun test over many files in a project whose make targets take a slot", () => {
  const root = mkdtempSync(`${tmpdir()}/slot-bun-`);
  writeFileSync(`${root}/Makefile`, "test:\n\tfactory slot run -- bun test\n");
  for (const d of ["apps/server/test/read", "packages", "scripts", "x/apps/server/test/read", "x/only-in-x"]) mkdirSync(`${root}/${d}`, { recursive: true });
  writeFileSync(`${root}/x/Makefile`, "test:\n\tfactory slot run -- bun test\n");
  writeFileSync(`${root}/apps/server/a.test.ts`, "");
  test.each([
    "bun test apps packages scripts --parallel=4",
    "bun test",
    "bun test ./apps/server/test/read",
    "bun test --timeout 5000 apps",
    "bun test --max-concurrency 4 apps",
    "bun test --shard 1/3 apps",
    "bun test --reporter-junit-suites flat apps",
    "bun test --rerun-each 2 --max-concurrency 4",
    "cd x; bun test ./apps/server/test/read > log 2>&1",
    "cd x; bun test ./only-in-x",
    "bun test apps/server/a.test.ts apps",
    "bun test a.test.ts b.test.ts c.test.ts d.test.ts e.test.ts f.test.ts",
    "bun test $(ls apps/server/*.test.ts)",
    "bun test `ls apps`",
    "bun test apps/server/*.test.ts",
    "bun test $FILES --parallel",
  ])("a large run is wrapped: %s", (cmd) => expect(run(cmd, { cwd: root })).not.toBeNull());
  test.each([
    "bun test apps/server/a.test.ts",
    "bun test -t 'a b'",
    "bun test apps -t 'a b'",
    "bun test --test-name-pattern=one apps",
    "bun test only-in-x",
    "bun test --bail 1 apps/server/a.test.ts",
    "bun test a.test.ts b.test.ts c.test.ts d.test.ts e.test.ts",
    "bun test --port $PORT a.test.ts > $LOG",
    "bun test -t a $(ls apps)",
    "FACTORY_SLOT_ACTIVE=1 bun test apps",
    "factory slot run -- bun test apps",
  ])("left alone: %s", (cmd) => left(cmd, { cwd: root }));
});

describe("a make target that takes the Apple slot itself", () => {
  const dir = mkdtempSync(`${tmpdir()}/slot-apple-`);
  writeFileSync(
    `${dir}/Makefile`,
    "view-tests:\n\tbunx --package basalt-config@2.2.0 basalt-apple-slot --name x-apple true\n\n" +
      "test:\n\tbun test\n\n" +
      "typecheck:\n\tbunx basalt-apple-slot --name x -- xcodebuild build\n\n" +
      "gap-tests:\n\tbun run prep\n\n# read past the comment\n\tbunx basalt-apple-slot --name x true\n\n" +
      "test-commented:\n\t# needs basalt-apple-slot for the Xcode step\n\tbun test\n\n" +
      "test-cond:\n\tbunx basalt-apple-slot --name x true\nifdef CI\n\tbun run extra\nendif\n\n" +
      "test-inside:\nifdef CI\n\tbunx basalt-apple-slot --name x true\nendif\n\n" +
      "test-before-rule:\n\tbun test\ndefine-types:\n\tbunx basalt-apple-slot --name x true\n\n" +
      "test-before-define:\n\tbun test\ndefine RUN\n\tbunx basalt-apple-slot --name x true\nendef\n\n" +
      "test-defined:\n\t$(RUN)\n\n" +
      "test-called:\n\t$(call RUN,x)\n\n" +
      "define RUN\n\tbunx basalt-apple-slot --name x true\nendef\n\n" +
      "test-echo:\n\techo running; bunx basalt-apple-slot --name x true\n\n" +
      "test-subshell:\n\techo $$(bunx basalt-apple-slot --name x true)\n\n" +
      "test-trailing:\n\tbun test # needs basalt-apple-slot for the Xcode step\n\n" +
      "test-hash:\n\techo 'a # b'; bunx basalt-apple-slot --name x true\n\n" +
      "# a variable, defined after the one that uses it\n" +
      "NOTARY = BASALT_APPLE_RERUN=1 $(APPLE_SLOT) notarize\n" +
      "APPLE_SLOT := bunx --package basalt-config@2.2.0 basalt-apple-slot\n" +
      "OTHER := bun test # not basalt-apple-slot\n\n" +
      "view-tests-var: guard\n\tcd App && xcodegen\n\tAPP_ACTION=test \\\n\t\t$(APPLE_SLOT) --name x-apple build.sh\n\n" +
      "test-nested:\n\t${NOTARY}\n\n" +
      "test-other:\n\t$(OTHER)\n",
  );
  test.each(["make view-tests", "FORCE=1 make view-tests", `make -C ${dir} view-tests`, "make typecheck", "make gap-tests", "make test-cond", "make test-inside", "make test-defined", "make test-called", "make test-echo", "make test-subshell", "make test-hash", "make view-tests-var", "make test-nested"])("is not rewritten: %s", (cmd) => left(cmd, { cwd: dir }));
  test("a test target without it in the same Makefile is wrapped", () => expect(run("make test", { cwd: dir })?.command).toContain(" make test' -- "));
  test("a test target that only mentions it in a comment is wrapped", () => expect(run("make test-commented", { cwd: dir })).not.toBeNull());
  test.each(["make test-trailing", "make test-other", "make test-before-rule", "make test-before-define"])("is wrapped: %s", (cmd) => expect(run(cmd, { cwd: dir })).not.toBeNull());
  test("a call that also names a test target without it is wrapped", () => expect(run("make view-tests test", { cwd: dir })).not.toBeNull());
  test("an unsplittable chain that holds it is left whole", () => left("make view-tests || make test", { cwd: dir }));
});

describe("commands left alone", () => {
  test.each([
    "bun install",
    "bun run build",
    "bun run dev",
    "npm install",
    "make deploy",
    "make verify",
    "make checkout-x",
    "make ui-build",
    "git commit -m 'run bun test and make check'",
    "grep -rn 'vitest' src",
    "echo 'pytest'",
    "cat <<'EOF'\nmake check\nEOF",
    "python3 script.py",
    "go build ./...",
    "xcodebuild -scheme A build",
    "ls",
  ])("%s", (cmd) => left(cmd));

  test.each(["agw check", "agw check --cwd /tmp && bun test", "env -S 'agw check' && bun test"])("agw check takes its own slot: %s", (cmd) => left(cmd));
  test("an explicit factory slot run is not wrapped twice", () => left("factory slot run -- bun test"));
  test("already inside a slot (FACTORY_SLOT_ACTIVE)", () => left("bun test", { env: { FACTORY_SLOT_ACTIVE: "1" } }));
  test("no factory on PATH fails open", () => left("bun test", { hasFactory: false }));

  test("a project that already runs its tests through the slot", () => {
    const dir = mkdtempSync(`${tmpdir()}/slot-`);
    writeFileSync(`${dir}/Makefile`, "test:\n\tfactory slot run -- bun test\n");
    left("make test", { cwd: dir });
    writeFileSync(`${dir}/Makefile`, "check:\n\tagw check\n");
    left("make check", { cwd: dir });
    writeFileSync(`${dir}/Makefile`, "test:\n\tbun test\n");
    expect(run("make test", { cwd: dir })).not.toBeNull();
  });
});

describe("manager flags with a value before the script name", () => {
  test.each([
    ["pnpm --filter web test", "tmp pnpm test"],
    ["pnpm -F web run test:unit", "tmp pnpm run test:unit"],
    ["pnpm -r --workspace-concurrency 1 test", "tmp pnpm test"],
    ["pnpm --filter web exec vitest", "tmp vitest"],
    ["pnpm -w test", "tmp pnpm test"],
    ["npm -w web test", "tmp npm test"],
    ["npm t", "tmp npm test"],
    ["bun --filter '*' run test", "tmp bun run test"],
    ["bun -r ./setup.ts test", "tmp bun test"],
    ["bun run --filter web test", "tmp bun run test"],
    ["bun --cwd apps/api test", "api bun test"],
    ["bun --cwd=apps/api test", "api bun test"],
    ["bun test --cwd apps/api", "api bun test"],
    ["bun --cwd apps/api x vitest", "api vitest"],
    ["npm --prefix web test", "web npm test"],
    ["npm test --prefix web", "web npm test"],
    ["pnpm -C web run check", "web pnpm run check"],
    ["yarn --cwd web test", "web yarn test"],
    ["bun run --cwd apps/api typecheck", "api static"],
    ["bun --cwd $DIR test", "tmp bun test"],
  ])("%s is booked as %s", (cmd, name) => expect(run(cmd)!.command).toContain(`--name '${name}' `));

  test("the script's own arguments move nothing", () => {
    expect(run("npm test -- --prefix web")!.command).toContain("--name 'tmp npm test'");
    expect(run("pnpm test --dir web")!.command).toContain("--name 'tmp pnpm test'");
  });

  test.each(["pnpm --filter test build", "bun --cwd test run build", "npm --prefix test install", "npm check", "bun check", "pnpm --filter web"])("%s runs no test", (cmd) => left(cmd));

  test("the --cwd or --prefix directory says whether the project takes its own slot", () => {
    const root = mkdtempSync(`${tmpdir()}/slot-`);
    mkdirSync(`${root}/api`);
    writeFileSync(`${root}/api/package.json`, JSON.stringify({ scripts: { test: "factory slot run -- bun test" } }));
    left("npm --prefix api test", { cwd: root });
    left("bun --cwd api run test", { cwd: root });
    expect(run("npm --prefix ../ test", { cwd: `${root}/api` })).not.toBeNull();
  });

  test("named files still go quick", () => expect(run("bun --cwd apps/api test a.test.ts")!.quick).toBe(true));
});

describe("another agw verb, env -S, doas and shell options hide no run", () => {
  test("only agw check switches the slot off", () => {
    expect(run("agw web fetch https://example.com && bun test")!.command).toStartWith("agw web fetch https://example.com && factory slot run");
  });

  test.each(["env -S 'bun test'", "env --split-string='bun test'", "doas -u ci bun test", "bash -euo pipefail -c 'bun test'"])("%s is wrapped", (cmd) => wrapped(cmd));

  test("a run marked FACTORY_SLOT_ACTIVE inside env -S is left alone", () => left("env -S 'FACTORY_SLOT_ACTIVE=1 bun test'"));
});

describe("the rewrite", () => {
  test("wraps the whole command in the slot with caps", () => {
    const out = run("bun test", { cwd: "/Users/x/IuRoot/repo/.claude/worktrees/a-1" })!;
    expect(out.command).toStartWith("factory slot run --name 'repo bun test' -- env FACTORY_SLOT_ACTIVE=1 ");
    expect(out.command).toContain("VITEST_MAX_WORKERS=${VITEST_MAX_WORKERS:-6}");
    expect(out.command).toContain("PYTEST_XDIST_AUTO_NUM_WORKERS=${PYTEST_XDIST_AUTO_NUM_WORKERS:-6}");
    expect(out.command).toEndWith(`-c 'bun test'`);
  });

  test("the repo name comes from the worktree's main checkout", () => {
    const out = run("make check", { cwd: "/Users/x/SourceRoot/dotfiles/.claude/worktrees/factory-1-1" })!;
    expect(out.command).toContain("--name 'dotfiles make check'");
  });

  test("single quotes in the command survive", () => {
    const out = run(`bun test -t 'a b'`)!;
    expect(out.command).toEndWith(`-c 'bun test -t '\\''a b'\\'''`);
  });

  test("a leading cd stays outside so the session cwd follows it", () => {
    const out = run("cd /tmp && make check")!;
    expect(out.command).toStartWith("cd /tmp && factory slot run");
    expect(out.command).toEndWith(`-c 'make check'`);
  });

  test("a cd with shell expansion stays outside too", () => {
    const out = run('cd "$X" && make check')!;
    expect(out.command).toStartWith('cd "$X" && factory slot run');
  });

  test("worker caps are at least one", () => {
    expect(run("bun test", { cores: 1 })!.command).toContain(":-1}");
  });
});

describe("package scripts whose body is only Bun's static commands", () => {
  const packageWith = (scripts: Record<string, string>, sub = "") => {
    const root = mkdtempSync(`${tmpdir()}/slot-bun-`);
    mkdirSync(`${root}/${sub}`, { recursive: true });
    writeFileSync(`${root}/${sub}/package.json`, JSON.stringify({ scripts }));
    return root;
  };

  test("bare Bun static commands are left alone", () => {
    left("bun check --no-script");
    left("bun lint --no-script");
    left("bun fmt --no-script --check");
  });

  test("a script whose body is only those commands is left alone", () => {
    const dir = packageWith({ typecheck: "bun check --no-script", "type-check": "bun lint --no-script" });
    left("bun run typecheck", { cwd: dir });
    left("bun typecheck", { cwd: dir });
    left("npm run typecheck", { cwd: dir });
    left("bun run type-check", { cwd: dir });
  });

  test("several of them joined by && or ; are left alone", () => {
    const dir = packageWith({ typecheck: "bun check --no-script && bun lint --no-script", pre: "bun fmt --no-script --check; bun check --no-script" });
    left("bun run typecheck", { cwd: dir });
    left("bun run pre", { cwd: dir });
  });

  test("any other command in the body keeps the queue", () => {
    const dir = packageWith({
      typecheck: "bun check --no-script && astro check",
      "check-types": "tsc --noEmit",
      "check-pipe": "bun check --no-script | tee out.log",
      "check-redirect": "bun check --no-script > deps.log",
      "check-background": "bun check --no-script &",
      "check-trailing": "bun check --no-script;",
    });
    for (const script of ["typecheck", "check-types", "check-pipe", "check-redirect", "check-background", "check-trailing"]) {
      expect(run(`bun run ${script}`, { cwd: dir })?.command).toContain("factory slot run");
    }
  });

  test("a workspace run, a missing script, and a directory without package.json keep the queue", () => {
    const dir = packageWith({ typecheck: "bun check --no-script" });
    expect(run("bun --filter web typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("bun run --filter '*' typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("npm run -w web typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("npm run typecheck -ws", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("npm run typecheck --workspaces", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("pnpm -r typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("bun run typecheck:types", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("bun run typecheck", { cwd: mkdtempSync(`${tmpdir()}/slot-nopkg-`) })?.command).toContain("factory slot run");
  });

  test("the = form of a workspace or directory flag is read the same way", () => {
    const dir = packageWith({ typecheck: "bun check --no-script" });
    mkdirSync(`${dir}/apps/api`, { recursive: true });
    writeFileSync(`${dir}/apps/api/package.json`, JSON.stringify({ scripts: { typecheck: "bun check --no-script" } }));
    expect(run("bun run --filter=web typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("npm run typecheck --workspace=web", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("pnpm -r typecheck", { cwd: dir })?.command).toContain("factory slot run");
    expect(run("bun run --cwd=apps/web typecheck", { cwd: dir })?.command).toContain("factory slot run");
    left("bun run --cwd=apps/api typecheck", { cwd: dir });
  });

  test("a --cwd value the hook cannot read keeps the queue", () => {
    const dir = packageWith({ typecheck: "bun check --no-script" });
    mkdirSync(`${dir}/$PKG`, { recursive: true });
    writeFileSync(`${dir}/$PKG/package.json`, JSON.stringify({ scripts: { typecheck: "bun check --no-script" } }));
    expect(run("bun run --cwd $PKG typecheck", { cwd: dir })?.command).toContain("factory slot run");
  });

  test("--cwd names the package the script runs in", () => {
    const dir = packageWith({ typecheck: "bun check --no-script" }, "apps/api");
    left("bun run --cwd apps/api typecheck", { cwd: dir });
    expect(run("bun run --cwd apps/web typecheck", { cwd: dir })?.command).toContain("factory slot run");
  });
});

describe("whole-project static checks", () => {
  const dir = mkdtempSync(`${tmpdir()}/slot-static-`);
  writeFileSync(`${dir}/Makefile`, "check-fast:\n\tfactory slot run -- bun test\n");
  const name = `--name '${dir.split("/").pop()} static'`;

  test.each([
    "bun run typecheck",
    "npm run typecheck",
    "pnpm run typecheck",
    "pnpm typecheck",
    "bun run pre",
    "bun run pre:static",
    "bun run check-types",
    "bun run check:theme",
    "bun run lint-everything",
    "bun run typecheck:package",
    "bun run --filter '*' typecheck",
    "bun --filter basalt-ui typecheck",
    "npm -w web run type-check",
    "npm run typecheck -w web",
    "pnpm -w typecheck",
    "tsc",
    "tsgo --noEmit",
    "tsc --noEmit --pretty false",
    "tsc -p tsconfig.json",
    "tsc -b",
    "npx tsc --noEmit",
    "bunx --no-install tsc -p tsconfig.json --noEmit",
    "pnpm exec tsgo --noEmit",
    "./node_modules/.bin/tsc --noEmit",
    "GOMEMLIMIT=1700MiB tsc --noEmit",
    "tsgo --noEmit > typecheck.log",
    "tsc --noEmit 2>errors.log",
    "tsc --noEmit 2>&1 | head -20",
    "tsc --noEmit &> typecheck.log",
    "bun run typecheck > output.ts",
  ])("%s takes a static slot even in a slotted project", (command) => {
    const out = run(command, { cwd: dir })!;
    expect(out.command).toContain(name);
    expect(out.quick).toBe(false);
  });

  test.each([
    "make check-fast",
    "make typecheck",
    "make static",
    "oxlint src/file.ts",
    "bun run lint",
    "tsc src/file.ts",
    "tsgo --noEmit src/file.ts",
    "tsc 2>&1 src/file.ts",
    "tsc >& out.log src/file.ts",
    "tsc &>out.log src/file.ts",
    "tsgo --noEmit > output.log src/file.ts",
    "bun run typecheck src/file.ts",
    "bun run check-types -- src/file.ts",
    "tsc --version",
    "tsc --noEmit --watch",
    "tsc -w",
    "bun run typecheck --watch",
    "bun run typecheck:watch",
    "bun run typecheck -w",
    "bun run static",
    "command -v tsc",
    "which tsgo",
    "bun add -d typescript",
    "factory slot run -- bun run typecheck",
    "FACTORY_SLOT_ACTIVE=1 bun run typecheck",
    "env FACTORY_SLOT_ACTIVE=1 tsc --noEmit",
  ])("%s is left as written there", (command) => left(command, { cwd: dir }));

  test("inside a slot nothing is wrapped", () => left("bun run typecheck", { cwd: dir, env: { FACTORY_SLOT_ACTIVE: "1" } }));

  test("make typecheck and static take the slot where the project has none", () => {
    expect(run("make typecheck")!.command).toContain("--name 'tmp static'");
    expect(run("make ui-typecheck")!.command).toContain("--name 'tmp static'");
    expect(run("make static")!.command).toContain("--name 'tmp static'");
    left("make -C static build");
    left("make -f static build");
  });

  test("only the static segment of a chain is wrapped, and it keeps the line", () => {
    const out = run("echo start && bun run typecheck 2>&1 && echo done", { cwd: dir })!;
    expect(out.command).toStartWith("echo start && factory slot run --name '");
    expect(out.command).toEndWith("-c 'bun run typecheck 2>&1' && echo done");
    expect(run("bun test a.test.ts || bun run typecheck", { cwd: dir })!.quick).toBe(false);
  });
});

describe("whole-tree eslint takes the static slot", () => {
  const packageWith = (scripts: Record<string, string>) => {
    const root = mkdtempSync(`${tmpdir()}/slot-eslint-`);
    writeFileSync(`${root}/package.json`, JSON.stringify({ scripts }));
    return root;
  };
  const dir = packageWith({
    lint: "eslint .",
    "lint:src": "eslint '{src,test}/**/*.ts'",
    "lint:one": "eslint src/a.ts",
    "lint:format": "prettier --check .",
    "lint:chain": "tsc --noEmit && eslint . --cache",
  });
  const name = `--name '${dir.split("/").pop()} static'`;

  test.each([
    "eslint .",
    "eslint --max-warnings 0 .",
    "eslint -c eslint.config.js .",
    "eslint '{src,test}/**/*.ts'",
    "eslint --format stylish src test",
    "npx eslint .",
    "bunx eslint .",
    "pnpm exec eslint .",
    "./node_modules/.bin/eslint .",
    "pnpm eslint .",
    "yarn eslint .",
    "bun eslint .",
    "npm run lint",
    "npm run lint -- --fix",
    "bun run lint",
    "pnpm lint",
    "npm run lint:src",
    "bun run lint:chain",
  ])("%s takes the static slot", (command) => {
    const out = run(command, { cwd: dir })!;
    expect(out.command).toContain(name);
    expect(out.quick).toBe(false);
  });

  test.each([
    "eslint src/a.ts",
    "npx eslint src/a.ts test/b.test.ts",
    "eslint --fix src/a.ts",
    "eslint --format stylish src/a.ts",
    "eslint -c eslint.config.js src/a.ts",
    "eslint --cache --cache-strategy content src/a.ts",
    "npx eslint --version",
    "npx eslint --inspect-config",
    "npx eslint --print-config src/a.ts",
    "npm run lint:one",
    "npm run lint:format",
    "bun lint --no-script",
    "bun lint",
  ])("%s is left as written", (command) => left(command, { cwd: dir }));

  test("a command already in a slot, or one that takes its own, is not wrapped again", () => {
    left("npx eslint .", { cwd: dir, env: { FACTORY_SLOT_ACTIVE: "1" } });
    left("FACTORY_SLOT_ACTIVE=1 npx eslint .", { cwd: dir });
    left("factory slot run -- npx eslint .", { cwd: dir });
  });

  test("a lint script that runs no eslint keeps --quick for the test run beside it; a whole-tree one takes the line", () => {
    expect(run("set -o pipefail; bun test a.test.ts; npm run lint:format", { cwd: dir })!.quick).toBe(true);
    expect(run("set -o pipefail; bun test a.test.ts; npm run lint", { cwd: dir })!.quick).toBe(false);
  });

  test("only the whole-tree segment of a chain is wrapped", () => {
    const out = run("npx eslint src/a.ts && npx eslint .", { cwd: dir })!;
    expect(out.command).toStartWith("npx eslint src/a.ts && factory slot run --name '");
    expect(out.command).toEndWith("-c 'npx eslint .'");
  });
});

describe("make -C names the directory the run is booked to", () => {
  const tree = () => {
    const root = mkdtempSync(`${tmpdir()}/slot-`);
    mkdirSync(`${root}/other`);
    return { root, other: `${root}/other` };
  };

  test("the slot is named after the -C directory, not the cwd", () => {
    const { root, other } = tree();
    writeFileSync(`${other}/Makefile`, "check:\n\tbun test\n");
    const out = run(`make -C ${other} check`, { cwd: root })!;
    expect(out.command).toContain("--name 'other make check'");
  });

  test("a relative -C is resolved from the cwd", () => {
    const { root } = tree();
    expect(run("make -C other check", { cwd: root })!.command).toContain("--name 'other make check'");
  });

  test("--directory=, -C with the value attached, and a leading cd all apply", () => {
    const { root } = tree();
    expect(run(`cd ${root} && make --directory=other check`)!.command).toStartWith(
      `cd ${root} && factory slot run --name 'other make check'`,
    );
    expect(run(`make -Cother check`, { cwd: root })!.command).toContain("--name 'other make check'");
  });

  test("-C bundled with other short flags names the directory too", () => {
    const { root, other } = tree();
    writeFileSync(`${other}/Makefile`, "check:\n\tbun test\n");
    writeFileSync(`${root}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    expect(run(`make -sC ${other} check`, { cwd: root })!.command).toContain("--name 'other make check'");
    expect(run(`make -s -C${other} check`, { cwd: root })!.command).toContain("--name 'other make check'");
  });

  test("a C inside another short flag's argument is not -C", () => {
    const { root } = tree();
    writeFileSync(`${root}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    for (const flags of ["-fCustom.mk", "-f Custom.mk", "-sfCustom.mk", "-ICommon", "-OCtarget", "-j8", "-- -C"]) {
      left(`make ${flags} check`, { cwd: root });
    }
  });

  test("the -C value starts right after the C, whatever letters it holds", () => {
    const { root } = tree();
    for (const flag of ["-CCore", "-sCCore", "-C Core"]) {
      expect(run(`make ${flag} check`, { cwd: root })!.command).toContain("--name 'Core make check'");
    }
  });

  test("repeated -C chain, ~ is expanded and a quoted path counts", () => {
    const { root } = tree();
    const named = (command: string) => run(command, { cwd: "/", env: { HOME: root } })!.command;
    expect(named("make -C ~/other check")).toContain("--name 'other make check'");
    expect(named(`make -C ${root} -C other check`)).toContain("--name 'other make check'");
    expect(named(`gmake --directory "${root}/other" check`)).toContain("--name 'other make check'");
  });

  test("a chain that cannot be cut is left alone only when every test run takes its own slot", () => {
    const { root, other } = tree();
    writeFileSync(`${other}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    left("make -C other check || make -C other test", { cwd: root });
    expect(run("make -C other check || bun test", { cwd: root })!.command).toContain(" bun test'");
  });

  test("a -C value the shell expands is judged from the segment's own directory", () => {
    const { root } = tree();
    writeFileSync(`${root}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    left("make -C $PWD check", { cwd: root });
    left("make -C $(pwd) check", { cwd: root });
  });

  test("a target that takes its own slot is left alone, even from a cwd without one", () => {
    const { root, other } = tree();
    writeFileSync(`${other}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    left(`make -C ${other} check`, { cwd: root });
  });

  test("a cwd that takes its slot does not leave an unslotted target running free", () => {
    const { root, other } = tree();
    writeFileSync(`${root}/Makefile`, "check:\n\tfactory slot run -- bun test\n");
    writeFileSync(`${other}/Makefile`, "check:\n\tbun test\n");
    expect(run(`make -C ${other} check`, { cwd: root })!.command).toContain("--name 'other make check'");
  });
});

describe("a chain wraps only its test segment", () => {
  const parts = (command: string, over: Partial<typeof base> = {}) => run(command, over)!.command;

  test("vite build && bun test x", () => {
    const out = parts("vite build && bun test x");
    expect(out).toStartWith("vite build && factory slot run --name 'tmp bun test' -- ");
    expect(out).toEndWith(`-c 'bun test x'`);
    expect(out.match(/factory slot run/g)).toHaveLength(1);
  });

  test("build, shots, then the test, with ; and newlines", () => {
    const out = parts("vite build; bun shots.ts\nbun test apps/x.test.ts");
    expect(out).toStartWith("vite build; bun shots.ts\nfactory slot run");
    expect(out).toEndWith(`-c 'bun test apps/x.test.ts'`);
  });

  test("the part after the test runs outside it", () => {
    expect(parts("echo start && bun test && echo done")).toEndWith(`-c 'bun test' && echo done`);
  });

  test("two test segments take one slot each, one after the other", () => {
    const out = parts("bun test a && pytest b");
    expect(out.match(/factory slot run/g)).toHaveLength(2);
    expect(out).toContain(`-c 'bun test a' && factory slot run --name 'tmp pytest'`);
  });

  test("a segment behind timeout takes the slot, the timeout running inside it", () => {
    const out = parts("vite build && timeout 600 bun test && echo done");
    expect(out).toStartWith("vite build && factory slot run --name 'tmp bun test' -- ");
    expect(out).toEndWith(`-c 'timeout 600 bun test' && echo done`);
  });

  test("make -C behind timeout is booked to its directory", () => {
    expect(parts("vite build && timeout 600 make -C /opt/thing check")).toContain("--name 'thing make check'");
  });

  test("a pipe stays inside its segment", () => {
    const out = parts("make build && bun test x 2>&1 | tee out.log");
    expect(out).toStartWith("make build && factory slot run");
    expect(out).toEndWith(`-c 'bun test x 2>&1 | tee out.log'`);
  });

  test("separators inside quotes and substitutions do not cut", () => {
    const out = parts(`echo "a && b; c" && echo $(a; b) && bun test`);
    expect(out).toStartWith(`echo "a && b; c" && echo $(a; b) && factory slot run`);
  });

  test("the cwd a cd segment sets decides the slot name and the project check", () => {
    const dir = mkdtempSync(`${tmpdir()}/slot-`);
    writeFileSync(`${dir}/Makefile`, "check:\n\tagw check\n");
    expect(run(`cd ${dir} && vite build && make check`)).toBeNull();
    expect(parts("cd /opt/thing && vite build && bun test")).toContain("--name 'thing bun test'");
  });

  test("relative cd segments chain from the directory the last one set", () => {
    const root = mkdtempSync(`${tmpdir()}/slot-`);
    mkdirSync(`${root}/apps/web`, { recursive: true });
    writeFileSync(`${root}/apps/web/Makefile`, "check:\n\tagw check\n");
    expect(run("cd apps && cd web && make check", { cwd: root })).toBeNull();
    expect(parts("cd apps && cd web && cd .. && bun test", { cwd: root })).toContain("--name 'apps bun test'");
  });

  test("a chain taken whole is judged in the directory of the cds it starts with", () => {
    const root = mkdtempSync(`${tmpdir()}/slot-`);
    mkdirSync(`${root}/apps`);
    writeFileSync(`${root}/Makefile`, "check:\n\tfactory slot run --name x -- make all\n");
    expect(run(`cd ${root}/apps && cd ${root}; make check > .check.log 2>&1; echo rc=$? || true`)).toBeNull();
    expect(run(`cd ${root}/apps && cd ..; make check || true`)).toBeNull();
    expect(run(`cd ..\ncd apps && cd ..; make check || true`, { cwd: `${root}/apps` })).toBeNull();
    // A cd that stays in its own shell, or may not run, moves nothing.
    for (const kept of [
      `(cd ${root}); make check`,
      `true || cd ${root}; make check`,
      `cd ${root} | cat; make check`,
      `cd ${root}; cd apps && make check || true`,
      `cd ${root}; pushd apps; make check || true`,
      `cd ${root} & make check`,
      `cd ${root} &\n(make check)`,
      `cd ${root} && sleep 1 & make check`.replace("cd", "echo a; cd"),
    ]) {
      expect(run(kept, { cwd: `${root}/apps` })!.command).toContain("factory slot run --name 'apps make check'");
    }
  });

  test.each([
    "vite build || echo fail && bun test",
    "a && b || bun test",
    "(cd x && vite build) && bun test",
    "vite build & bun test",
    "for f in a b; do bun test $f; done",
    "if true; then bun test; fi",
    "cat <<EOF\nx\nEOF\nbun test",
    "vite build # && later\nbun test",
    "echo 'open && bun test",
    "PORT=4000; bun test --port $PORT",
    'ARGS="--bail --silent"; bun test $ARGS',
    "ARGS=$(cmd x); bun test $ARGS",
    "set -o pipefail; pytest | tee log",
  ])("a chain that cannot be cut takes one slot whole: %s", (cmd) => {
    expect(splitChain(cmd)).toBeNull();
    const out = run(cmd);
    if (out) expect(out.command.match(/factory slot run/g)).toHaveLength(1);
  });

  test("redirections with & are not backgrounding", () => {
    expect(splitChain("a 2>&1 && b &> out")).toHaveLength(2);
  });
});

describe("the quick lane", () => {
  test.each([
    "bun test hooks/test-slot.test.ts",
    "bun test ./a.test.ts b.spec.tsx",
    "bun run test src/a.test.ts",
    "bun run test:unit src/a.test.ts",
    "npm test -- src/a.test.js",
    "npm run test -- src/a.test.ts",
    "pnpm test src/a.test.ts",
    "pnpm exec vitest run src/a.test.ts",
    "npx -y vitest run src/a.test.ts",
    "bun x vitest src/a.test.ts",
    "jest src/a.test.mjs",
    "pytest -x tests/test_a.py::TestA::test_b",
    "uv run --with x pytest a_test.py",
    "python3 -m pytest test_a.py -k name",
    'bun test -t "a name" a.test.ts --timeout 20000',
    "bun test --bail a.test.ts",
    "bun test a.test.ts 2>&1 | tail -20",
    "bun test a.test.ts > out.log 2>&1",
    "bun test a.test.ts >>out.log; echo rc=$?",
    "CI=1 bun test a.test.ts",
    "timeout 600 bun test a.test.ts",
    "bun test 1.test.ts 2.test.ts 3.test.ts 4.test.ts 5.test.ts",
  ])("named test files go quick: %s", (cmd) => {
    const out = run(cmd)!;
    expect(out.quick).toBe(true);
    expect(out.command).toContain("factory slot run --quick --name ");
  });

  test.each([
    "bun test",
    "bun test hooks/",
    "bun test slot",
    "bun test a.test.ts src",
    "bun test src a.test.ts",
    "bun test *.test.ts",
    "bun test src/**/*.test.ts",
    "bun test $FILES",
    'bun test "$DIR/a.test.ts"',
    "bun test $(git diff --name-only)",
    "bun test --watch a.test.ts",
    "bun test --changed=origin/master",
    "bun test -t a.test.ts",
    "bun test 1.test.ts 2.test.ts 3.test.ts 4.test.ts 5.test.ts 6.test.ts",
    "bun run test",
    "bun run check a.test.ts",
    "bun run test:e2e login.spec.ts",
    "npm test",
    "vitest run",
    "vitest related src/a.ts",
    "pytest tests/",
    "pytest conftest.py",
    "pytest latest_x.py",
    "playwright test login.spec.ts",
    "make check",
    "make test FILE=a.test.ts",
    "go test ./a_test.go",
    "cargo test a",
    "bun test a.test.ts || bun test",
    "bash -c 'bun test'",
    "pytest --ignore tests/test_slow.py",
    "pytest --deselect tests/test_a.py::test_slow",
    "vitest run --exclude src/slow.test.ts",
    "jest --testPathIgnorePatterns a.test.js",
    "vitest -w a.test.ts",
    "bun test --unknown-flag a.test.ts",
    "bun test a.test.ts; if [ -f x ]; then make check; fi",
    "bun test a.test.ts || timeout 600 bun test",
    "bun test a.test.ts || ! make check",
  ])("anything else keeps the line: %s", (cmd) => {
    const out = run(cmd)!;
    expect(out.quick).toBe(false);
    expect(out.command).not.toContain("--quick");
  });

  test("each segment of a chain is judged on its own", () => {
    const out = run("bun test a.test.ts && make check")!;
    expect(out.command).toStartWith("factory slot run --quick --name 'tmp bun test' -- ");
    expect(out.command).toContain("&& factory slot run --name 'tmp make check' -- ");
    expect(out.quick).toBe(true);
  });

  test("a whole-wrapped command is quick only when every test run in it is, a few files in all", () => {
    expect(run("bun test a.test.ts || bun test b.test.ts")!.command).toStartWith("factory slot run --quick ");
    expect(isQuick("bun test 1.test.ts 2.test.ts 3.test.ts || bun test 4.test.ts 5.test.ts 6.test.ts", "/", {})).toBe(false);
    expect(isQuick("echo a.test.ts", "/", {})).toBe(false);
  });

  test("the retry without --quick is left alone", () => left("factory slot run -- sh -c 'cd x && bun test a.test.ts'"));
});

describe("testRunner", () => {
  test("names the runner", () => {
    expect(testRunner(["npx", "vitest", "run"])).toBe("vitest");
    expect(testRunner(["make", "check"])).toBe("make check");
    expect(testRunner(["ls"])).toBeNull();
  });
});

describe("hook process", () => {
  const spawn = (payload: unknown, env: Record<string, string> = {}, entry?: string) => {
    const r = Bun.spawnSync(["bun", entry ? `${import.meta.dir}/${entry}` : HOOK], {
      stdin: new TextEncoder().encode(typeof payload === "string" ? payload : JSON.stringify(payload)),
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, ...env },
    });
    return { code: r.exitCode, out: r.stdout.toString() };
  };

  test("garbage input fails open, silently", () => {
    // The guard's own entry: through bash-guard the other guards block a bad payload, as their entries do.
    expect(spawn("not json", {}, "test-slot.ts")).toEqual({ code: 0, out: "" });
  });

  test("non-Bash tools are ignored", () => {
    expect(spawn({ tool_name: "Read", tool_input: { file_path: "/x" } })).toEqual({ code: 0, out: "" });
  });

  test("a test run returns updatedInput with the other fields intact", () => {
    // a fake factory on PATH, so the test does not depend on the machine
    const bin = mkdtempSync(`${tmpdir()}/bin-`);
    writeFileSync(`${bin}/factory`, "#!/bin/sh\n", { mode: 0o755 });
    const { code, out } = spawn(
      { tool_name: "Bash", cwd: "/tmp", tool_input: { command: "pytest", timeout: 5000 } },
      { PATH: `${bin}:${process.env.PATH}`, FACTORY_SLOT_ACTIVE: "" },
    );
    expect(code).toBe(0);
    const o = JSON.parse(out).hookSpecificOutput;
    expect(o.permissionDecision).toBeUndefined();
    expect(o.updatedInput.timeout).toBe(5000);
    expect(o.updatedInput.command).toContain("factory slot run");
    expect(o.additionalContext).toBeUndefined();
  });

  test("a quick rewrite tells the agent how to run it without --quick", () => {
    const bin = mkdtempSync(`${tmpdir()}/bin-`);
    writeFileSync(`${bin}/factory`, "#!/bin/sh\n", { mode: 0o755 });
    const { out } = spawn(
      { tool_name: "Bash", cwd: "/tmp", tool_input: { command: "bun test a.test.ts" } },
      { PATH: `${bin}:${process.env.PATH}`, FACTORY_SLOT_ACTIVE: "" },
    );
    const o = JSON.parse(out).hookSpecificOutput;
    expect(o.updatedInput.command).toContain("factory slot run --quick");
    expect(o.additionalContext).toContain("factory slot run -- sh -c '<command>'");
  });
});

describe("a lead's typed tools leave for the box", () => {
  const repo = mkdtempSync(`${tmpdir()}/box-`);
  mkdirSync(`${repo}/.git`);
  mkdirSync(`${repo}/web`);
  writeFileSync(
    `${repo}/Makefile`,
    [
      "lint:\t## lint",
      "\t@bunx oxlint src",
      "types: lint",
      "\tbunx tsc --noEmit && echo ok",
      "fix:",
      "\tbunx oxlint --fix src",
      "ship:",
      "\tbunx tsc --noEmit",
      "\t./deploy.sh",
      "",
    ].join("\n"),
  );
  const name = repo.split("/").pop()!;
  const boxed = (command: string, over: { env?: Record<string, string>; projects?: string[] } = {}) =>
    rewrite(command, {
      ...base,
      cwd: repo,
      env: over.env ?? { FACTORY_SESSION: "lead-1-1" },
      boxProjects: () => new Set(over.projects ?? [name]),
    })?.command ?? null;
  const slot = (tool: string) => `factory slot run --name '${name} ${tool}' -- env FACTORY_SLOT_ACTIVE=1`;

  test.each([
    ["bunx tsc --noEmit", "tsc"],
    ["tsgo -p tsconfig.json", "tsgo"],
    ["bunx oxlint src", "oxlint"],
    ["bun lint --no-script src", "bun-lint"],
    ["bun check --no-script", "bun-check"],
    ["bunx vitest run src/a.test.ts", "vitest"],
    ["bun x vitest run", "vitest"],
    ["./node_modules/.bin/stylelint 'src/**/*.css'", "stylelint"],
    ["make lint", "make lint"],
    ["make types", "make types"],
    [`bunx oxlint ${repo}/web`, "oxlint"],
  ])("%s", (cmd, tool) => {
    const out = boxed(cmd)!;
    expect(out).toStartWith(slot(tool));
    expect(out).not.toContain("--quick");
  });

  test("a mixed line keeps git, rg, the pipe and the redirections on this machine", () => {
    const out = boxed("git status && bun lint src 2>&1 | tail -5; cd web && bunx vitest run > .test.log 2>&1 && rg x src")!;
    expect(out).toStartWith(`git status && ${slot("bun-lint")}`);
    expect(out).toContain("-c 'bun lint src' 2>&1 | tail -5; cd web && factory slot run");
    expect(out).toEndWith("-c 'bunx vitest run' > .test.log 2>&1 && rg x src");
  });

  test.each(["bunx oxlint --watch", "bun lint --fix", "bunx stylelint --fix 'src/*.css'", "make fix"])(
    "watch and fix run as typed: %s",
    (cmd) => expect(boxed(cmd)).toBeNull(),
  );

  test.each(["oxlint /etc", "bunx oxlint ../elsewhere", "bun lint --config=/opt/x.json", "stylelint ~/a.css"])(
    "a path outside the tree runs as typed: %s",
    (cmd) => expect(boxed(cmd)).toBeNull(),
  );

  test.each([
    "bunx oxlint $(git diff --name-only)",
    "git ls-files | xargs oxlint",
    "bun lint || true",
    "DB=postgres://localhost/x bun check",
    "make ship",
    "make lint FIX=1",
  ])("what cannot be taken apart or belongs here runs as typed: %s", (cmd) => expect(boxed(cmd)).toBeNull());

  test("a package script of the name goes only when it runs box tools and nothing else", () => {
    writeFileSync(`${repo}/web/package.json`, JSON.stringify({ scripts: { lint: "oxlint src", check: "vitest run && ./deploy.sh" } }));
    expect(boxed("cd web && bun lint")).toContain(slot("bun-lint"));
    expect(boxed("cd web && bun check")).toBeNull();
    expect(boxed("cd web && bun check --no-script")).toContain(slot("bun-check"));
  });

  test("a substitution is left as typed", () => expect(boxed("echo $(git ls-files | bunx oxlint)")).toBeNull());

  test("a run that writes files is not named as a box tool", () => {
    expect(boxed("bunx vitest run -u a.test.ts")).toContain("--quick");
    expect(boxed("bunx tsc -b")).toContain(slot("static"));
  });

  test("a recipe is read past its comments, and a conditional stops it", () => {
    writeFileSync(
      `${repo}/web/Makefile`,
      "a:\n\tbunx tsc\n# then\n\t./deploy.sh\nb:\n\tbunx tsc\nifdef CI\n\t./deploy.sh\nendif\n",
    );
    expect(boxed("make -C web a")).toBeNull();
    expect(boxed("make -C web b")).toBeNull();
  });

  test("another session and a project with no box keep the hook's old answer", () => {
    expect(boxed("bun lint", { env: {} })).toBeNull();
    expect(boxed("bun lint", { projects: [] })).toBeNull();
    expect(boxed("bunx vitest run a.test.ts", { env: {} })).toContain("--quick");
  });

  test("a project that takes its own slot still sends a typed tool, never its make target", () => {
    writeFileSync(`${repo}/web/Makefile`, "lint:\n\tbunx oxlint\ncheck:\n\tfactory slot run -- make lint\n");
    expect(boxed("cd web && bunx vitest run")).toContain(slot("vitest"));
    expect(boxed("make -C web lint")).toBeNull();
  });

  test("the box projects come from the factory, are kept for an hour, and a failed read boxes none", () => {
    const home = mkdtempSync(`${tmpdir()}/box-home-`);
    const bin = (body: string) => writeFileSync(`${home}/factory`, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    const env = { XDG_CACHE_HOME: `${home}/cache`, PATH: `${home}:/usr/bin:/bin` };
    bin("exit 3");
    expect([...readBoxProjects(env)]).toEqual([]);
    bin(`echo '{"machines":[{"boxRuns":[{"project":"argo"}]},{"boxRuns":[]}]}'`);
    expect([...readBoxProjects(env)]).toEqual(["argo"]);
    bin("exit 3");
    expect([...readBoxProjects(env)]).toEqual(["argo"]);
  });
});
