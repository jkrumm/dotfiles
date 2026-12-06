---
name: mail
description: Read email, find a sender or thread, triage mail needing attention, explore topics and attachments, or list calendar events through the mail core. Use for questions such as "which mails need me this week?", drafts and labels.
---

# Mail

The mail core runs on the mini. Reads are the default; for a weekly attention question start with `mail digest`. Search, read threads, explore topics and triage tiers, inspect attachments, and list calendar events through the CLI. Its verbs, live:

!`test "$(command -v mail)" != /usr/bin/mail && test "$(command -v mail)" != /bin/mail && mail --help 2>/dev/null || echo "mail is not on this machine"`

Before using a verb, read `mail <verb> --help`. On the mini, inject the read key from the local template for every call:

```sh
secrets-run run --env-file="$HOME/.mail-core/cli.env.tpl" -- mail digest
```

Creating, updating or discarding drafts, changing labels or flags, changing calendar events, and triage backfill need a write key. Draft lists and calendar lists are reads. Never send mail; calendar changes can notify attendees. Exporting an attachment writes to the documents inbox, so do it only when requested.
