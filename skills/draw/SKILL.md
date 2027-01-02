---
name: draw
allowed-tools: Bash(agw schema --index *)
description: 'Draw, edit, check and render Excalidraw drawings (.excalidraw files): diagrams of systems, flows and concepts, new from a brief or changed in an existing file. Use for diagram, drawing, whiteboard, excalidraw, architecture sketch, flowchart. Routes between agw diagram (a whole new diagram from a written brief) and the basalt-ui-draw CLI (read an outline, patch, check, render, history, Mermaid).'
---

# Draw

The agw verb for a new diagram, live from the CLI (if you see the command and not its output, run it):

!`agw schema --index diagram 2>&1 || echo "agw is not on this machine"`

## Which tool

| Task | Tool |
|-|-|
| A new diagram from a written brief | `agw diagram "<brief>"` (below) |
| Change an existing drawing | `bunx basalt-ui-draw`: `show`, then `apply` |
| Lint a layout, render a picture, a Mermaid flow | `npx` with the pinned engine peers (below) |
| Find a drawing, its history | `bunx basalt-ui-draw`: `search`, `history` |

Before the first edit run `bunx basalt-ui-draw skill` and follow it: the loop, the patch format, the traps and the design rules live there. `bunx basalt-ui-draw --help` lists the verbs.

A drawing is named relative to a folder, never by absolute path: `--root <folder>` and `<name>.excalidraw`.

## Engine verbs: check, render, mermaid

`check`, `render` and `mermaid` run the editor, which `bunx` does not install. Run them through npm's `npx` with the three peers the package quotes, all pinned. npm keeps them in its own cache, so there is no install step. npx keeps npm's release-age cooldown (rules/dependency-hygiene.md), which a pin bump waits out; the exact pins still decide what runs, so vet a new one as you would a fresh install. Needs Node 22 or later; `render` also needs a local Chrome, Edge or Firefox.

```bash
npx -y -p basalt-ui-draw@0.1.1 -p @excalidraw/cli@1.4.0 -p playwright-core@1.66.0 -p @excalidraw/excalidraw@0.18.0-0d9da45 basalt-ui-draw --root <folder> check <name>.excalidraw
npx -y -p basalt-ui-draw@0.1.1 -p @excalidraw/cli@1.4.0 -p playwright-core@1.66.0 -p @excalidraw/excalidraw@0.18.0-0d9da45 basalt-ui-draw --root <folder> render <name>.excalidraw --out /absolute/path/preview.png
npx -y -p basalt-ui-draw@0.1.1 -p @excalidraw/cli@1.4.0 -p playwright-core@1.66.0 -p @excalidraw/excalidraw@0.18.0-0d9da45 basalt-ui-draw --root <folder> mermaid <name> --from /absolute/path/flow.mmd
```

## New diagram with agw diagram

The positional argument is a design brief: the real subject, conceptual or technical depth, one visual pattern per major concept (fan-out, convergence, timeline, cycle, side by side), zone groupings, the real names and payloads to show. Look a technical subject up first. Describe roles ("external dependency", "error state"), never hex colours.

```bash
OUT=$(mktemp)
F=/absolute/path/to/diagram.excalidraw
agw diagram "<design brief>" > "$OUT"
jq -r '.output.document' "$OUT" > "$F.new" \
  && jq -e '.type == "excalidraw"' "$F.new" \
  && mv "$F.new" "$F"
```

The `.new` file keeps a failed run from truncating an existing drawing. Exit 10 = still running: resume with `agw run wait <runId>`. `.output.rationale` is the design note.

Then, always: `check` the file, `render` it to a PNG and look at the picture. A file that fails `check` is edited with `apply`, never regenerated blind.

`check` passes arrows that have no length: if the picture lacks arrows (`show` lists them as `w=1 h=0`), `delete` each and `connect` the same pair in one `apply` patch.

## Where the file goes

A drawing for the owner goes into the notes vault, `~/SourceRoot/brain`, next to the note it belongs to; never into a code repo, never into `~/Obsidian/Vault`. An Obsidian `.excalidraw.md` drawing is copied in first with `bunx basalt-ui-draw import`. State the path you wrote.

The dashboard CLI gets its own group of drawing verbs once that part ships; until then this is the whole path.

## Failure modes

- Never write or edit the JSON by hand: it breaks bindings and versions. `agw diagram` creates, `apply` changes.
- Camera sizes in a brief are 4:3 only: 400×300, 600×450, 800×600, 1200×900, 1600×1200.
- A brief like "draw the auth flow" is too thin: settle depth and patterns first.
- Any other non-zero exit of `agw diagram`: report it, do not write the file yourself.
