---
name: browse
allowed-tools: Bash(shared-chrome --help *)
description: Browser checks on the shared headless Chrome (shared-chrome, playwright-cli, chrome-devtools) via a haiku subagent — screenshots, DOM, console, network, traces, Lighthouse, CSS, performance, demo videos. Keeps screenshots and page dumps out of the main context.
context: fork
agent: browser
background: false
model: haiku
---

# Browse — checks on the shared Chrome

Drive a page in a real browser from an isolated forked context. Pass the URL and what to check as the skill argument: with none the run has no target. The shared Chrome blocks `file:` URLs, so use an http(s) URL.

Verbs of shared-chrome, live from the CLI (if you see the command and not its output, run it).

!`shared-chrome --help 2>&1 || echo "shared-chrome is not on this machine"`

## How It Works

The `browser` agent runs in this forked context, so screenshots and DOM dumps (5-20k tokens) stay out of the main thread. Chrome stops by itself 60 s after the last context (`shared-chrome ensure` starts it). No MCP server is registered anywhere.

Not for basalt-ui's own layout and quality suites (they start their own Chrome inside test slots) and not for the research Chrome on port 9222 (`agw web`).

**Auth:** Pass the secret as an environment variable or a `secrets-run` ref, never as text in the skill argument.

## Output Format

Return a concise findings report to the main agent:
```
## Browse: [URL]

**Console errors:** [count] — [summary]
**Network failures:** [count] — [summary]
**Page:** [title and first heading, verbatim]
**Visual:** [description or "looks correct"] ([screenshot path], [WxH])
**Action needed:** [yes/no + what]
```

Keep response under 1500 characters. List findings, not process.
