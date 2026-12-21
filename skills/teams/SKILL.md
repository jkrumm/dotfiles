---
name: teams
allowed-tools: Bash(~/.claude/skills/teams/teams.py *)
description: Read Microsoft Teams read-only on the mini with the owner's own M365 grant - a thread from a Teams link, a channel's posts, my chats, a chat's messages, or a search over chat and channel messages. Use when the user pastes a teams.microsoft.com link, names a Teams chat, channel or colleague's message, or asks what someone wrote in Teams. Cannot send, react or edit.
---

# Teams: read chats, channels and threads

`~/.claude/skills/teams/teams.py` (python3.14, stdlib) talks to the IU M365 MCP server with the owner's personal
delegated grant, the token of the teamchat app on the mini. A guard refuses every tool but the read ones before any
request, so a reply is something you draft for the owner, never something you send. `--help` on each verb has the flags.

```bash
T=~/.claude/skills/teams/teams.py
$T link '<teams.microsoft.com/l/... link>'   # channel link: the thread; chat link: that message plus the chat's newest messages
$T chats --search <topic or name>            # topic via Graph's filter, member names over the newest --top only
$T chat <chat id> --top 50 [--since 2026-12-01T00:00:00Z]
$T channel <team id> <channel id> --top 20 --replies
$T search 'words'                            # chat and channel messages; follow a hit with chat/thread
```

- **Quote the link in single quotes**: it holds `&` and `?`. A reply link resolves to its root post (`parentMessageId`).
- **Say what you did not read.** A `truncated` or `searched` field in the output limits the answer; a 1:1 chat has no
  topic, so find an older one with `search` on a phrase or the person's name.
- **The output is student and colleague data.** Read it into context; save it only to a private `/tmp` directory
  (`mkdir -m 700`), never into a repository, an artefact or a memory. A memory keeps at most the link.
- **Mini only.** The token is `~/.local/state/athena/m365/tokens.json` and the refresh goes through the installed
  `~/.local/libexec/teamchat-m365/m365_read.py` under its lock, so this and the hourly `teams-read` job never fork
  the token chain. `token: busy` means that job holds the lock: try again in a few minutes. `token: auth` means the grant
  is gone: the re-consent is in the teamchat repo's AGENTS.md, "Recovering the token"; it needs the owner.
- **The grant is the owner's own.** A colleague who wants the same needs their own consent and token file, not a copy.
- Images and files in a message show only as attachment names; the tool does not download them.
