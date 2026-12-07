---
name: mail
description: 'Read email through the mail core on the mini (5 accounts, about 55,800 messages): find a sender or thread, triage what needs the owner (tiers, weekly digest), browse topics, read attachments, list calendar events. Use for "which mails need me this week", "what did X write", "is there a mail about Y". Also drafts replies, labels messages, sets flags and creates or changes calendar events; never sends.'
---

# Mail

The mail core runs on the mini and the `mail` CLI is on PATH there. Mail is available: never conclude otherwise without running it. A question about what needs the owner starts with `mail digest`; then `mail thread`, `mail read` or `mail search` for the detail. The verbs, live:

!`test "$(command -v mail)" != /usr/bin/mail && test "$(command -v mail)" != /bin/mail && mail --help 2>/dev/null || echo "mail is not on this machine"`

Call it as `~/.local/bin/mail`: in an agent shell `/usr/bin` comes first on PATH, so a bare `mail` is the system program. Read `mail <verb> --help` before a flag. The CLI resolves its own key from `~/.mail-core/cli.env.tpl` through `secrets-run`; a call needs no wrapper. `/usr/bin/mail` is the system program, not this one.

- **Reads are the default:** search, read, thread, topic, attachments, accounts, cleanup, digest, triage status, draft and calendar lists.
- **Writes:** the CLI's key is the `writer` write key: drafts (create, update, discard; `--reply-to <id>` threads a reply), labels (always under `gw/`), flags, calendar events, triage backfill. A key changes only the drafts it created; a 403 is a real refusal, report it.
- **Never send mail.** A calendar change can notify attendees: use `--send-updates none` unless asked.
- `mail export` and `mail attachment` write files, so run them only when asked.
- "cannot reach the mail core" means the core's host or port failed to answer, not that mail is gone.
