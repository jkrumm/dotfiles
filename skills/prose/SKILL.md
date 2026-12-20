---
name: prose
description: 'Write a text people read (article, vault page, docs/README, UI copy, briefing) from a sheet through a fresh `writer` subagent that has seen neither code nor draft, then gate it with `agw prose-gate`. Use for such a text, new or drafted, or when the user says "prose", "polish this", "de-slop", "run it through prose". Not for chat replies, code comments or commit messages. Mini-only: needs agw.'
---

# Prose — sheet, `writer` agent, `agw prose-gate`

The session that built the thing knows too much to write about it. It states the point and the facts; the `writer` subagent, which has seen neither code nor draft, writes; the gate decides. No model call leaves this session's subscription.

**Medium `landing`: no writer call.** A landing page is tightened in the rendered page.

**Mini-only:** `agw` is on the mini's PATH, not the MacBook's.

## Steps

1. **Sheet.** Write it to a file (`SHEET=$(mktemp)`) from what you know:

```
POINT: <one sentence, what the reader takes away>
STRUCTURE: <labels in order, or none>
FACTS:
- <at most five lines>
```

The owner's own phrases stay word for word. Leave out how the thing is built, its history and internal names unless the reader acts on them. A URL or wikilink the text must keep goes word for word into its fact.

2. **Word limit.** The draft's words (`wc -w`) when a draft exists, else the slot's limit. A draft goes to a file (`DRAFT=$(mktemp)`) holding only the prose: cut fenced code, callouts and components out and splice them back around the result.

3. **Writer.** Call the Agent tool with `subagent_type: "writer"` and no model override. The prompt holds only the sheet's content, the reader, the medium (`article`, `vault`, `docs`, `briefing`, `landing`, `ui`), the language, the format and the limit. Never the draft, never a path into a repo.

4. **Gate.** Save the answer to a file (`TEXT=$(mktemp)`). For a new text the gate counts no words: run `wc -w` on the answer yourself, and over the limit ask the writer once more with the excess named and take that answer. Then:

```bash
agw prose-gate --original "$(cat "$DRAFT")" < "$TEXT"   # a draft exists
agw prose-gate < "$TEXT"                                # the text is new
```

`--language en|de|auto` (default `auto`) names the text's language; set it when it is not auto-detectable. Read `.output.kept`, `.output.text` and `.output.needs`, and write `.output.text` where the text lives.

- **The verdict is binding.** `kept: "original"` means the rewrite failed (`.output.reason` names why) and `text` is the draft. No second pass gets past it.
- A `[NEED:` in `.output.needs`: fill it from the source with one more writer call, the fact added to the sheet, and gate that answer; or report it.
- Exit 10 = still running: `agw run wait <runId>`. Any other non-zero exit = failure; say so, do not claim the text was gated.

Diff a rewrite against its draft before replacing anything; the human owns the final read.

## Without the `writer` agent

A session without it (OpenCode) writes from the sheet alone itself, under the rules in `agents/writer.md` of the dotfiles repo, then gates.
