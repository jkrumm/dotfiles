---
name: brain
description: Read and write the second brain — a git-backed Obsidian vault at ~/SourceRoot/brain (PARA structure + a top-level wiki/ knowledge tree). Use whenever the user mentions "brain", "second brain", "knowledge base", "note", "remember", "look up", "find note", "capture", "wiki", or "okf". Also use for any request to save, retrieve, or organize personal knowledge that belongs in the brain rather than in a repo-specific doc.
---

# Brain — second-brain interaction skill

Interact with the private knowledge base at `~/SourceRoot/brain` (`jkrumm/brain`): a git-backed Obsidian vault shared by Claude Code (this skill) and Hermes. The write, traversal and ingestion contract is the vault's own `AGENTS.md`; this skill covers only what is specific to this tool. Validation: `node .scripts/vault-lint.mjs` (0 errors required; passing is necessary, not sufficient).

## Where the rules are

- The contract: `~/SourceRoot/brain/AGENTS.md`. Read it before any non-trivial write.
- Before writing a `wiki/` note, read `~/SourceRoot/brain/docs/vault-schema.md`.
- Before a curated page (`Projects/`, `Areas/`), a capture, an image or any ingestion, read `~/SourceRoot/brain/docs/vault-writes.md`.
- Pull before writing. A write is durable only once committed; the sync model is in `brain/docs/brain-access.md`.

## Prerequisites

The brain repo must be cloned at `~/SourceRoot/brain`. If it does not exist, tell the user:

> The brain repo is not found at `~/SourceRoot/brain`. Clone it from `jkrumm/brain` (private GitHub repo) and try again.

## Agent door

The first-party `obsidian` CLI (first on PATH; `which -a obsidian` lists both shims) is metadata-aware — prefer it: `search`, `search:context`, `backlinks`, `orphans`, `deadends`, `base:query`, `eval` (Dataview, top-level `await`). Fall back to plain filesystem reads/writes when Obsidian isn't running.

Three traps, from Obsidian's own `obsidian-cli` skill (`obsidianmd/obsidian-skills`):

- **It exits 0 even when a command fails** (`Error: File "…" not found.`, rc 0). Read the output before reporting success.
- `content=` turns every `\n` into a newline and `\t` into a tab, with no escape, so text holding a backslash (LaTeX, a regex, a Windows path) is corrupted. Write such text, and anything over about 4 KB, to the file directly.
- Rename and move with `obsidian rename` / `obsidian move`, never `mv`: only the app rewrites the links that point at the note. `append` and `prepend` take `heading=<name>` to write under an existing section.

## How to read

1. Start at `/Users/jkrumm/SourceRoot/brain/index.md` and follow `[[wikilinks]]`.
2. Route by folder and by `type`/`tags` frontmatter. Each `wiki/` domain level has an `index.md` MOC; each curated Area/Project has a folder note (`{name}.md`) as its local MOC — open the MOC before reading children individually.
3. **Never** default-traverse `Inbox/` — read them only on an explicit ingestion request.
4. For broad search, use `obsidian search` / `obsidian backlinks` (or `obsidian orphans` / `obsidian deadends` for graph health) rather than reading many files inline; delegate wide fan-out reads to the Explore subagent.

## Lookup through agw

For a question that would mean reading many notes, run `agw brain "<question>"` before (or instead of) an Explore fan-out. It is cheap and read-only (Haiku EU, no fallback), and answers with citations to the vault paths it read. It never reads `Inbox/` or symlinked notes. The result is the run envelope; `.output` carries `answer`, `citations[{path, claim}]`, `grounding`, `read` and `warnings` (`jq -r '.output.answer'`). Exit 10 → `agw run wait <runId>`. Mini-only (`agw`).

Verify a cited note (open it) before relying on it for a write. Reads and writes are otherwise unchanged.

## Day canvas

Root `CANVAS.canvas` is the owner's day scratchpad and the one place a todo lives in the vault. Touch it only when he names the canvas, through `node .scripts/canvas.mjs list|add|done` (it edits only the `# Today` card), then commit `CANVAS.canvas`.

## Safety

- Never commit secrets, real hostnames or real IPs; use placeholders.
