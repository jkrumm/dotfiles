---
description: The CLIs an agent on this machine uses, what each is for, and the command that lists everything it can do
---

# CLIs on this machine

For uses not covered here or in a skill, run the list command. Before writing a flag, run the verb's help.

| CLI | For | Lists everything | Skill |
|-|-|-|-|
| `agw` | web, research, review, checks, media, observability, vault | `agw schema --index` | research, review, check, prose, img, otel, podcast |
| `factory` | issues, plans and the queue, signals, merge and deploy locks | `factory --help` | factory |
| `hc` | terminals and agents in herdr-core: run, read, send, wait | `hc --help` | herdr |
| `rd` | place work on the mini, read and steer its agents, repos | `rd --help` | remote-dev |
| `macbook-file` | list, fetch, drop MacBook files | `macbook-file --help` | remote-dev |
| `agent-note` | message agents across machines | `agent-note --help` | remote-dev |
| `claude-account` | Claude Max account pick, quota, mode, expiry | `claude-account --help` | none |
| `secrets-run` | read secrets on the mini | `secrets-run --help` | secrets |
| `argo` | Argo's API: finance, mail and calendar, documents, tasks, health data | `argo --help` | fin, mail, documents |
| `paper` | scanner and printer | `paper --help` | documents |
| `rollhook` | what runs on the VPS, why a deploy failed, rollback (never ssh to the VPS) | `rollhook --help` | [rollhook](../skills/rollhook/SKILL.md) |
| `hl` | HomeLab files over S3: list, copy, presign, mount | `hl --help` | none |
| `jobrun` | run and record a scheduled job | `jobrun --help` | mini-service |
| `shared-chrome`, `playwright-cli`, `chrome-devtools` | browser | `shared-chrome --help`, `playwright-cli --help`, `chrome-devtools --help` | browse |
| `home` | Apple Home, TVs and audio | `home --help` | [home](../skills/home/SKILL.md) |
| `epx` | IuRoot work only: tickets, code index, wiki, read-only databases and logs | `epx schema --index` | none |
