#!/usr/bin/env bun

/**
 * Tests for the broad-kill-guard PreToolUse hook (incident 2026-11-01 20:12).
 *
 * A false allow ends other agents' sessions; a false deny blocks a legitimate
 * kill of the agent's own process. Both directions are covered.
 */

import { describe, expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(30_000);
import { mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { type Caller, findViolation, parseProcesses, readEnv, readProcesses } from "./broad-kill-guard";

const HOOK = `${import.meta.dir}/${process.env.GUARD_ENTRY || "broad-kill-guard.ts"}`;

const denied = (cmd: string) => expect(findViolation(cmd)).not.toBeNull();
const allowed = (cmd: string) => expect(findViolation(cmd)).toBeNull();

describe("deny", () => {
  test("the exact incident command", () => {
    denied(`for p in $(pgrep -f 'gate.sh'); do pkill -TERM -P $p; kill $p; done`);
  });

  test("pkill -f in any flag cluster", () => {
    denied("pkill -f gate.sh");
    denied("pkill -9 -f gate.sh");
    denied("pkill -fx gate.sh");
    denied("pkill -xf gate.sh");
    denied("pkill --full gate.sh");
    denied("pkill -f -P 123 gate.sh");
  });

  test("pkill with a pattern and no -P/-g scope", () => {
    denied("pkill gate.sh");
    denied("pkill -TERM claude");
    denied("pkill -9 -x bun");
    denied("pkill -u someuser");
  });

  test("a signal named -PIPE does not count as -P scope", () => {
    denied("pkill -PIPE gate.sh");
  });

  test("killall", () => {
    denied("killall node");
    denied("killall -9 claude");
    denied("sudo killall bun");
  });

  test("kill fed by a pgrep -f substitution", () => {
    denied("kill $(pgrep -f gate.sh)");
    denied('kill -9 "$(pgrep -f gate.sh)"');
    denied("kill `pgrep -f gate.sh`");
    denied("pids=$(pgrep -fl gate.sh); kill $pids");
  });

  test("pipe from pgrep -f into xargs kill", () => {
    denied("pgrep -f gate.sh | xargs kill");
    denied("pgrep -f gate.sh | xargs -r kill -9");
    denied("pgrep -af gate.sh | awk '{print $1}' | xargs -n1 kill -TERM");
  });

  test("pkill -P / -g fed by pgrep -f", () => {
    denied("pkill -P $(pgrep -f gate.sh)");
    denied("pkill -g $(pgrep -f gate.sh)");
    denied("for p in $(pgrep -f x); do pkill -P $p; done");
  });

  test("for loop whose body kills", () => {
    denied("for p in $(pgrep -f gate.sh); do\n  kill $p\ndone");
    denied("while read p; do kill $p; done < <(pgrep -f gate.sh)");
  });

  test("wrappers, env assignments and shells do not hide the call", () => {
    denied("sudo pkill -f gate.sh");
    denied("sudo -n pkill -f gate.sh");
    denied("env FOO=1 pkill gate.sh");
    denied("timeout 5 killall node");
    denied("gtimeout -k 5 60 pkill -f gate.sh");
    denied("gtimeout 5m killall node");
    denied("watch -n 5 pkill -f gate.sh");
    denied("watch killall node");
    denied("nohup killall node");
    denied("/usr/bin/pkill -f gate.sh");
    denied("echo ok && pkill -f gate.sh");
    denied("bash -c 'pkill -f gate.sh'");
    denied(`sh -lc "killall node"`);
    denied(`eval "pkill -f gate.sh"`);
    denied("xargs pkill < list");
  });

  test("ANSI-C quotes, comments, shifts and keywords do not hide the call", () => {
    denied("echo $'it\\'s'; pkill -f gate.sh");
    denied("# it's\npkill -f gate.sh");
    denied("((x<<=1))\npkill -f gate.sh");
    denied("(( 1 << 2 ))\npkill -f gate.sh");
    denied("if true; then bash -c 'pkill -f gate.sh'; fi");
    denied("[[ $line =~ ^(//|#) ]] && pkill -f gate.sh");
    denied("coproc pkill -f gate.sh");
    allowed("echo ok # it's not pkill -f gate.sh");
  });

  test("redirections, long wrapper options, env -S and shell stdin do not hide the call", () => {
    denied(">/dev/null pkill -f gate.sh");
    denied("2>&1 pkill -f gate.sh");
    denied("> /dev/null killall node");
    denied("sudo --user root pkill -f gate.sh");
    denied("sudo --user=root pkill -f gate.sh");
    denied("env -S 'pkill -f gate.sh'");
    denied("env --split-string='killall node'");
    denied("bash <<'EOF'\npkill -f gate.sh\nEOF");
    denied("bash 2>&1 <<'EOF'\npkill -f gate.sh\nEOF");
    denied("bash &>log <<< 'pkill -f gate.sh'");
    denied("pkill 2>&1 -f gate.sh");
    denied("timeout 2>&1 10 pkill -f gate.sh");
    denied("timeout 2>/dev/null 10 killall node");
    denied("sudo -T 5 pkill -f gate.sh");
    denied("bash -c 2>&1 'pkill -f gate.sh'");
    denied("bash <<EOF\nkillall node\nEOF");
    denied("sh <<< 'pkill -f gate.sh'");
    denied("bash <<'END-SCRIPT'\npkill -f gate.sh\nEND-SCRIPT");
    denied("2>&- pkill -f gate.sh");
    denied("env -S 'pkill -P 123' -f gate.sh");
    denied(`env -S "'killall' node"`);
    denied("env -S '-i pkill -f gate.sh'");
    denied("sudo -n bash <<EOF\nkillall node\nEOF");
    denied("cat <<EOF | pkill -f gate.sh\nbody\nEOF");
    denied("cat <<'EOF' && killall node\nbody\nEOF");
    denied("cat <<A <<B; pkill -f gate.sh\none\nA\ntwo\nB");
    denied("cat <<EOF # it's the gate\nbody\nEOF\npkill -f gate.sh");
    denied("cat <<EOF\nit's $(pkill -f gate.sh)\nEOF");
    denied("cat <<EOF\nit's \`pkill -f gate.sh\`\nEOF");
  });

  test("xargs -I{} replacement operands do not hide the kill", () => {
    denied("pgrep -f gate.sh | xargs -I{} kill {}");
    denied("pgrep -f gate.sh | xargs -I{} pkill -P {}");
    denied("pgrep -f gate.sh | xargs -I{} kill 1234 {}");
  });
});

describe("allow", () => {
  test("kill of a literal pid, $!, job or pidfile", () => {
    allowed("kill 1234");
    allowed("kill -9 1234");
    allowed("kill -TERM 1234 5678");
    allowed("kill -s TERM 1234");
    allowed("kill $!");
    allowed("kill -TERM -- -1234");
    allowed("kill %1");
    allowed("kill %%");
    allowed('kill "$(cat /tmp/gate.pid)"');
    allowed("kill $(cat /tmp/gate.pid)");
    allowed('kill -TERM "$(cat "$PIDFILE")"');
  });

  test("kill of a variable without any pgrep -f", () => {
    allowed("kill $pid");
  });

  test("pkill -P / -g with a literal pid or $!", () => {
    allowed("pkill -P 1234");
    allowed("pkill -TERM -P 1234");
    allowed("pkill -P $!");
    allowed("pkill -P1234");
    allowed("pkill --parent 1234");
    allowed("pkill -g 4321");
    allowed("pkill -TERM -P $parent");
    allowed("pkill -9 -P 1234 gate.sh");
  });

  test("literal kills beside an unrelated pgrep -f read", () => {
    allowed("pgrep -f gate.sh; kill 1234");
    allowed("pgrep -f gate.sh && kill $!");
    allowed("pgrep -f gate.sh | head -1; pkill -P 1234");
  });

  test("pgrep alone is a read", () => {
    allowed("pgrep -f gate.sh");
    allowed("pgrep -fl gate.sh");
    allowed("pgrep -af gate.sh | head");
    allowed("pgrep -P 1234");
    allowed("echo $(pgrep -f gate.sh)");
  });

  test("xargs kill without a pgrep -f", () => {
    allowed("cat /tmp/pids | xargs kill");
  });

  test("the words inside quoted text are data", () => {
    allowed(`grep -n 'pkill -f' hooks/*.ts`);
    allowed(`grep -rn "killall" docs/`);
    allowed(`git commit -m "deny pkill -f and killall"`);
    allowed(`git commit -m "fix: for p in \\$(pgrep -f x); do kill \\$p; done"`);
    allowed(`echo "pgrep -f gate.sh | xargs kill"`);
    allowed(`echo pkill -f gate.sh`);
    allowed(`cat <<'EOF'\npkill -f gate.sh\nkillall node\nEOF`);
    allowed(`rg 'killall|pkill' .`);
  });

  test("empty and unrelated commands", () => {
    allowed("");
    allowed("ls -la");
    allowed("bash -c 'echo hi'");
    allowed("make hooks-test");
    allowed("bash <<'EOF'\necho hi\nEOF");
    allowed(">/dev/null kill 1234");
    allowed(`echo "sh <<< 'pkill -f gate.sh'"`);
    allowed("env -S 'echo hello; killall node'");
    allowed("sudo --user root kill 1234");
  });
});

describe("deny reason", () => {
  test("names the safe alternative", () => {
    const reason = findViolation("pkill -f gate.sh") ?? "";
    expect(reason).toContain("Pattern kills hit every agent on this machine (incident 2026-11-01)");
    expect(reason).toContain("keep $! in a pidfile");
  });
});

describe("hook I/O", () => {
  const run = async (tool_name: string, command: string) => {
    const proc = Bun.spawn(["bun", HOOK], {
      stdin: new Blob([JSON.stringify({ tool_name, tool_input: { command } })]),
      stdout: "pipe",
      stderr: "pipe",
    });
    const stdout = await new Response(proc.stdout).text();
    return { code: await proc.exited, stdout };
  };

  test("denies with the PreToolUse deny shape", async () => {
    const { code, stdout } = await run("Bash", "pkill -f gate.sh");
    expect(code).toBe(0);
    const out = JSON.parse(stdout).hookSpecificOutput;
    expect(out.hookEventName).toBe("PreToolUse");
    expect(out.permissionDecision).toBe("deny");
    expect(out.permissionDecisionReason).toContain("pidfile");
  });

  test("silent on an allowed command", async () => {
    expect(await run("Bash", "kill $!")).toEqual({ code: 0, stdout: "" });
  });

  test("silent on a non-Bash tool", async () => {
    expect(await run("Edit", "pkill -f gate.sh")).toEqual({ code: 0, stdout: "" });
  });
});

describe("another agent's process", () => {
  // Two lead sessions under one terminal holder, and a detached server. The hook runs as 130, a child of lead 100.
  const table = parseProcesses(`
      1     0     1 /sbin/launchd
     50     1    50 /Applications/Core.app/Contents/MacOS/herdr-core
    100    50   100 claude
    110   100   110 /bin/zsh
    111   110   110 factory
    130   100   100 bun
    200    50   200 claude
    210   200   210 /bin/zsh
    211   210   210 factory
    212   211   212 make
    300     1   300 bun
  `);
  const caller: Caller = { pid: 130, processes: () => table };
  const deniedFor = (cmd: string) => expect(findViolation(cmd, caller)).toContain("another agent");
  const allowedFor = (cmd: string) => expect(findViolation(cmd, caller)).toBeNull();

  test("the incident: a literal PID of another lead's land run or its shell", () => {
    deniedFor("kill '211'");
    deniedFor("kill 210");
    deniedFor('kill -9 "211"');
    deniedFor("kill -TERM 111 211");
    deniedFor("kill 212");
    deniedFor("kill 200");
  });

  test("its process group, and pkill scoped to it", () => {
    deniedFor("kill -- -210");
    deniedFor("kill -9 -212");
    deniedFor("pkill -P 211");
    deniedFor("pkill -g 210");
  });

  test("a scoped pgrep that names another agent's tree and feeds a kill", () => {
    deniedFor("pgrep -P 210 | xargs kill");
    deniedFor("kill $(pgrep -g 210)");
    allowedFor("kill $(pgrep -P 110)");
    allowedFor("ps -p 211; kill 111");
  });

  test("the caller's own, an unowned or a gone process stays killable", () => {
    allowedFor("kill 111");
    allowedFor("kill -- -110");
    allowedFor("pkill -P 110");
    allowedFor("kill 300");
    allowedFor("kill 999999");
    allowedFor("kill $!");
  });

  test("two OpenCode leads: each --standalone client keeps a private server, which is its lead's agent", () => {
    // `ps` shape read on the mini: core -> `opencode --standalone` -> `opencode.exe serve --stdio` -> shell.
    const leads = parseProcesses(`
       50     1    50 /Applications/Core.app/Contents/MacOS/herdr-core
      400    50   400 /opt/opencode-bin/bin/opencode.exe
      401   400   400 /opt/opencode-bin/bin/opencode.exe
      410   401   410 /bin/zsh
      411   410   410 sleep
      430   401   430 bun
      500    50   500 /opt/opencode-bin/bin/opencode.exe
      501   500   500 /opt/opencode-bin/bin/opencode.exe
      510   501   510 /bin/zsh
      511   510   510 sleep
    `);
    const lead: Caller = { pid: 430, processes: () => leads };
    expect(findViolation("kill 511", lead)).toContain("another agent");
    expect(findViolation("kill -- -510", lead)).toContain("another agent");
    expect(findViolation("kill 411", lead)).toBeNull();
  });

  describe("sessions of the shared OpenCode service", () => {
    // 600 is the service; 610 and 620 are two sessions' shells, 630 a session's /bin/sleep, whose env macOS withholds.
    const shared = parseProcesses(`
        1     0     1 /sbin/launchd
      600     1   600 /opt/opencode-bin/bin/opencode.exe
      610   600   610 /bin/zsh
      611   610   610 bun
      612   611   610 sleep
      620   600   620 /bin/zsh
      621   620   620 bun
      630   600   630 sleep
      640   600   640 bun
    `);
    const env: Record<number, string> = {
      611: " OPENCODE_SESSION_ID=ses_mine TERM=x",
      621: " OPENCODE_SESSION_ID=ses_other TERM=x",
      640: " OPENCODE_SESSION_ID=ses_mine",
    };
    const service = (args: string): Caller => ({
      pid: 640,
      processes: () => shared,
      session: "ses_mine",
      args: () => args,
      env: (pid) => env[pid] ?? "",
    });
    const oc = service("/opt/opencode-bin/bin/opencode.exe serve --service");

    test("another session's child is refused, by PID, group and parent", () => {
      for (const cmd of ["kill 621", "kill -- -620", "pkill -P 620", "kill 611 621", "kill 600 621"]) {
        expect(findViolation(cmd, oc)).toContain("another agent's session (OpenCode session ses_other)");
      }
    });

    test("the own child passes, also under a parent whose env is withheld", () => {
      for (const cmd of ["kill 611", "kill 610", "kill 612", "kill -- -610", "pkill -P 610"]) {
        expect(findViolation(cmd, oc)).toBeNull();
      }
    });

    test("a process that tells no session passes", () => {
      expect(findViolation("kill 630", oc)).toBeNull();
      expect(findViolation("kill 620", oc)).toBeNull();
    });

    test("a private server's sessions are one agent: a factory lead kills its subagent's process", () => {
      expect(findViolation("kill 621", service("/opt/opencode-bin/bin/opencode.exe serve --stdio --port 0"))).toBeNull();
    });
  });

  test.skipIf(process.platform !== "darwin")("the hook tells two sessions of a real service apart", async () => {
    // Stand-ins: bun under the name `opencode` as the service, one bun child per session.
    const dir = mkdtempSync(`${tmpdir()}/kill-guard-`);
    symlinkSync(process.execPath, `${dir}/opencode`);
    writeFileSync(
      `${dir}/service.js`,
      `const child = (session) => Bun.spawn([process.execPath, "-e", "process.stdin.resume()"], {
        stdin: "pipe", env: { ...process.env, OPENCODE_SESSION_ID: session },
      });
      const mine = child("ses_mine");
      const other = child("ses_other");
      const ask = async (pid) => {
        const hook = Bun.spawn([${JSON.stringify(HOOK)}], {
          stdin: new TextEncoder().encode(JSON.stringify(
            { session_id: "ses_mine", tool_name: "Bash", tool_input: { command: "kill " + pid } })),
          stdout: "pipe",
        });
        return await new Response(hook.stdout).text();
      };
      console.log(JSON.stringify({ mine: await ask(mine.pid), other: await ask(other.pid) }));
      mine.kill();
      other.kill();`,
    );
    try {
      const service = Bun.spawn([`${dir}/opencode`, `${dir}/service.js`, "serve", "--service"], { stdout: "pipe" });
      const out = JSON.parse(await new Response(service.stdout).text());
      expect(out.mine).toBe("");
      expect(out.other).toContain("OpenCode session ses_other");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test.skipIf(process.platform !== "darwin")("the environment of an Apple binary is withheld, so it names no session", () => {
    const child = Bun.spawn(["/bin/sleep", "5"], { env: { OPENCODE_SESSION_ID: "ses_x" } });
    try {
      expect(readEnv(child.pid)).not.toContain("ses_x");
    } finally {
      child.kill();
    }
  });

  test("signal 0 only probes", () => {
    allowedFor("kill -0 211");
    allowedFor("kill -s 0 211");
  });

  test("a redirect with an ampersand does not move the PID out of the kill", () => {
    deniedFor("kill 2>&1 211");
    deniedFor("kill &>log 211");
    deniedFor("kill 211&>log");
    deniedFor("kill &>> log 211");
    deniedFor("kill >&2 211");
    deniedFor("kill >& log 211");
    deniedFor("kill 2>&1 -9 211");
    deniedFor("&>log kill 211");
    deniedFor("pkill 2>&1 -P 211");
    deniedFor("pkill -P 2>&1 211");
    deniedFor("pkill -g &>log 210");
  });

  test("redirect words are no targets, and a probe stays a probe", () => {
    expect(findViolation("kill 2>&1 -0 211", caller)).toBeNull();
  });

  test("a caller outside any agent is not judged", () => {
    expect(findViolation("kill 211", { pid: 300, processes: () => table })).toBeNull();
  });

  test("a parent's children and a comma list are judged", () => {
    deniedFor("pkill -P 111,211");
    deniedFor("pkill -g 110,210");
    deniedFor("pkill -P 50");
  });

  test("the live table holds this process under its parent", () => {
    expect(readProcesses().find((p) => p.pid === process.pid)?.ppid).toBe(process.ppid);
  });

  test("the hook denies another agent's process on a real table", async () => {
    // Two stand-in agents, siblings: the hook runs under one and is asked to kill the other.
    const dir = mkdtempSync(`${tmpdir()}/kill-guard-`);
    symlinkSync("/bin/bash", `${dir}/claude`);
    symlinkSync("/bin/bash", `${dir}/codex`);
    // Bash, not sleep: a multicall coreutils (Ubuntu 26.04) refuses to run under another name. It blocks on the pipe.
    const other = Bun.spawn([`${dir}/codex`, "-c", "read _"], { stdin: "pipe" });
    try {
      const hook = Bun.spawn([`${dir}/claude`, "-c", `${HOOK}; true`], {
        stdin: new TextEncoder().encode(
          JSON.stringify({ tool_name: "Bash", tool_input: { command: `kill ${other.pid}` } }),
        ),
        stdout: "pipe",
      });
      expect(await new Response(hook.stdout).text()).toContain("another agent");
    } finally {
      other.kill();
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("pattern matches without -f", () => {
  test("deny", () => {
    denied("kill $(pgrep factory)");
    denied("kill $(pgrep -P $P -f 'factory land')");
    denied("pgrep -x factory | xargs kill");
    denied("ps -axo pid,command | grep 'factory land' | awk '{print $1}' | xargs kill");
    denied("kill $(ps -axo pid,command | grep 'factory land' | awk '{print $1}')");
    denied("for p in $(ps ax | awk '/factory land/ {print $1}'); do kill $p; done");
    denied("ps -p 211 -o pid= | xargs kill");
    denied("kill $(ps -p 211 -o ppid=)");
    denied("ps -p $FOREIGN -o pid= | xargs kill");
    denied("kill -9 -1");
  });

  test("allow: a scoped pgrep and a plain ps beside a literal kill", () => {
    allowed("kill $(pgrep -P 1234)");
    allowed("ps -p 1234; kill 1234");
    allowed('ps -p 1234 && kill -0 "$PID"');
    allowed("ps aux; kill $!");
    allowed('pgrep -x caddy; kill -0 "$PID" && echo alive');
    allowed("kill -1 1234");
    allowed("kill 1234 2>/dev/null; ps -p 1234");
    allowed("kill 1234 2>&1; ps -p 1234");
    allowed("kill 1234 > /dev/null; pgrep -x caddy");
  });
});

describe("unbounded CPU burners", () => {
  test("an empty loop or yes to /dev/null without a timeout is denied", () => {
    denied("while :; do :; done");
    denied("while true; do :; done");
    denied("while true; do true; done");
    denied("sh -c 'while :; do :; done'");
    denied('bash -c "while true; do :; done"');
    denied("(while :; do :; done) &");
    denied("yes >/dev/null");
    denied("yes > /dev/null &");
    denied("sh -c 'yes >/dev/null'");
    denied("env -S 'yes' >/dev/null");
    denied("doas yes >/dev/null");
    denied("true && yes >/dev/null");
    denied("sh -c 'i=0; while :; do :; done'");
    denied("eval 'while :; do :; done'");
    denied("echo $(yes >/dev/null)");
    denied("echo `yes >/dev/null`");
    denied("echo $(while :; do :; done)");
    denied("timeout 60 echo $(yes >/dev/null)");
    denied('timeout 60 sh -c "echo $(yes >/dev/null)"');
    denied("while :\ndo\n  :\ndone");
    denied("if true; then while :; do :; done; fi");
    denied("for i in $(seq 1 24); do sh -c 'while :; do :; done' & done");
    denied("yes >/dev/null | head -n 3");
    denied("timeout 60 sh -c 'for i in 1 2; do while :; do :; done & done; sleep 30'");
    denied("timeout 60 sh -c 'yes >/dev/null & sleep 30'");
    denied("timeout 60 sh -c '(while :; do :; done) & sleep 30'");
    denied(`timeout 60 sh -c "sh -c 'while :; do :; done' & sleep 30"`);
    denied("timeout 60 sh -c 'yes >/dev/null &'; sh -c 'wait'");
    denied("command yes -v >/dev/null");
    denied("yes &>/dev/null");
    denied("nohup yes 1>/dev/null 2>&1 &");
    denied("bash <<'EOF'\nwhile :; do :; done\nEOF");
  });

  test("a timeout in front of the burner in the same simple command is allowed", () => {
    allowed("timeout 60 sh -c 'while :; do :; done'");
    allowed("timeout -s KILL 60 sh -c 'while true; do :; done'");
    allowed("gtimeout 5 yes >/dev/null");
    allowed("env -S 'timeout 5 yes' >/dev/null");
    allowed("timeout 60 yes >/dev/null & sleep 1");
    allowed("timeout 60 sh -c 'i=0; while :; do :; done'");
    allowed("timeout 60 eval 'while :; do :; done'");
    allowed("timeout 60 sh -c 'for i in 1 2; do while :; do :; done & done; wait'");
    allowed("timeout 60 sh -c 'for i in 1 2; do yes >/dev/null & done; wait'");
    allowed("sh -c \"timeout 60 sh -c 'while :; do :; done' & sleep 1\"");
    allowed("for i in 1 2; do timeout 60 yes >/dev/null & done");
    allowed("command -v yes >/dev/null");
    allowed("timeout 60 sh -c 'yes >/dev/null'");
    allowed("timeout 60 sh -c 'echo $(yes >/dev/null)'");
  });

  test("a timeout in an earlier command does not bound a later burner", () => {
    denied("timeout 5 true; while :; do :; done");
    denied("timeout 5 true && sh -c 'while :; do :; done'");
  });

  test("a burner's text as data (an argument, a commit message, a pattern) is allowed", () => {
    allowed('git commit -m "deny while :; do :; done and yes >/dev/null"');
    allowed("grep -n 'while :; do :; done' hooks/broad-kill-guard.ts");
    allowed('echo "yes >/dev/null"');
    allowed("echo yes > /dev/null");
    allowed("yes | head -n 3 >/dev/null");
    allowed("yes 2>/dev/null | head -n 3");
    allowed("echo '$(yes >/dev/null)'");
    allowed("while :; do sleep 5; done");
    allowed("while read -r line; do :; done < file");
    allowed("make check > .check.log 2>&1; echo rc=$?");
  });
});
