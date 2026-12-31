---
description: The CLIs an agent on this machine uses, what each is for, and the command that lists everything it can do
---

# CLIs on this machine

Run the list command for other uses, a verb's help for its flags.

| CLI | For | Lists everything | Skill |
|-|-|-|-|
| `agw` | the web (`agw web search`, `agw web read`; WebSearch and WebFetch are refused), research, review, checks, media, observability, vault | `agw schema --index` | research, review, prose, img, otel, podcast |
| `factory` | issues, plans and the queue, signals, merge and deploy locks | `factory --help` | factory |
| `hc` | terminals and agents in herdr-core: run, read, send, wait | `hc --help` | herdr |
| `rd` | place work on the mini, read and steer its agents, repos | `rd --help` | herdr |
| `macbook-file` | MacBook files: list, fetch, drop | `macbook-file --help` | herdr |
| `mac-guest` | GUI checks in a VM | `mac-guest -h` | none |
| `agent-note` | message agents across machines | `agent-note --help` | herdr |
| `claude-account` | Claude Max account pick, quota, mode, expiry | `claude-account --help` | none |
| `secrets-run` | read secrets on the mini | `secrets-run --help` | secrets |
| `argo` | Argo's API: finance, mail and calendar, documents, tasks, health data | `argo --help` | fin, mail, documents |
| `paper` | scanner and printer | `paper --help` | documents |
| `rollhook` | what runs on the VPS, is production fine, why a deploy failed, rollback (never ssh to the VPS) | `rollhook --help` | rollhook |
| `hl` | HomeLab files over S3: list, copy, presign, mount | `hl --help` | none |
| `jobrun` | run and record a scheduled job | `jobrun --help` | mini-service |
| `shared-chrome`, `playwright-cli`, `chrome-devtools` | browser | `shared-chrome --help`, `playwright-cli --help`, `chrome-devtools --help` | browse |
| `home` | Apple Home, TVs and audio | `home --help` | home |
| `epx` | IuRoot work only: tickets, code index, wiki, read-only databases and logs | `epx schema --index` | none |
