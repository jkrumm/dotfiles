#!/usr/bin/env python3
"""Render agents/*.md (Claude Code subagents) into ~/.config/opencode/agent/.

OpenCode rejects Claude's frontmatter outright — `tools` must be an object, `color`
a hex/theme name — and one invalid file fails the whole config load, so the agents
cannot be symlinked. This keeps the body (the actual brief) verbatim and rewrites
the frontmatter: `description` kept, `mode: subagent`, `tools` as the object form,
`color`/`permissionMode` dropped (permission is global `allow`). A Claude alias in
`model` maps through OPEN_SEAT to the gateway row and effort of the same rung on
Argo's combined index (/models); an alias without a row leaves the session's model.
Rendered files carry a marker; anything without it is left alone.
"""
import re
import sys
from pathlib import Path

SRC = Path(__file__).resolve().parent.parent / "agents"
DST = Path.home() / ".config" / "opencode" / "agent"
# Claude Code only (the Agent tool's own agents): never rendered, and pruned if an earlier run did. `reviewer` is rendered:
# an OpenCode lead has no other second context to review its change in (the review skill, `ready`). `writer`: rendered it would
# map to an OpenAI model, and GPT never writes text under the owner's name.
SKIP = {"review-verifier.md", "Explore.md", "general-purpose.md", "writer.md"}
# Claude tools OpenCode has no counterpart for in a subagent: `Agent` would let the reviewer spawn `review-verifier`,
# which is not rendered, and a subagent of a subagent is the lead's call, not the reviewer's.
NO_TOOL = {"agent"}
# Written for the OpenCode render only. `reviewer`: permission is global `allow`, so an unlisted tool may still be on; deny the
# writers and the shell by name. Without `review-verifier` its Verify step cannot run, and the Claude text there says to drop
# any finding that is not confirmed, which would turn a real bug into a clean reply.
DENY = {"reviewer.md": ["bash", "edit", "write", "patch"]}
NOTE = {
    "reviewer.md": (
        "**OpenCode:** there is no `review-verifier` here, so skip the Verify section: at `tier=deep` keep every `important` "
        'finding, set its `votes` to `"0/1"` and say in `summary` that nothing was verified. Never drop a finding for that reason.'
    ),
}
# Claude alias -> (opencode.json row, reasoningEffort), the same rung on Argo's combined index: haiku high (AA 30.0,
# $0.16 a task) -> Terra low (29.4, $0.07); sonnet high (41.5) -> Sol low (40.6); opus high (51.8) -> Sol medium (52.4).
# modelpick repo, docs/decisions/agent-gateway-tiers.md §2026-12-02.
OPEN_SEAT = {
    "haiku": ("iu-responses/gpt-6.1-terra", "low"),
    "sonnet": ("iu-responses/gpt-6.2-sol", "low"),
    "opus": ("iu-responses/gpt-6.2-sol", "medium"),
}
MARK = "<!-- rendered from dotfiles/agents by scripts/opencode-agents.py — edit the source -->"


def render(text: str, name: str) -> str:
    """Raise ValueError (message prefixed with `name`) on invalid frontmatter."""
    m = re.match(r"^---\n(.*?)\n---\n(.*)$", text, re.S)
    if not m:
        raise ValueError(f"{name}: no frontmatter")
    fm = dict(l.split(": ", 1) for l in m.group(1).splitlines() if ": " in l)
    if "description" not in fm:
        raise ValueError(f"{name}: frontmatter has no `description` — OpenCode needs one")
    key = Path(name).name
    tools = [t for t in (t.strip().lower() for t in fm.get("tools", "").split(",")) if t and t not in NO_TOOL]
    out = ["---", f"description: {fm['description']}", "mode: subagent"]
    seat = OPEN_SEAT.get(fm.get("model", "").strip())
    if seat:
        out += [f"model: {seat[0]}", f"reasoningEffort: {seat[1]}"]
    if tools:
        out.append("tools:")
        out += [f"  {t}: true" for t in tools]
        out += [f"  {t}: false" for t in DENY.get(key, []) if t not in tools]
    body = m.group(2) + (f"\n{NOTE[key]}\n" if key in NOTE else "")
    out += ["---", MARK, body]
    return "\n".join(out)


def main() -> int:
    # Validate every source before touching DST: all errors reported together,
    # nothing written and no stale cleanup on failure.
    rendered: dict[Path, str] = {}
    errors: list[str] = []
    for src in sorted(SRC.glob("*.md")):
        if src.name in SKIP:
            continue
        try:
            rendered[src] = render(src.read_text(), str(src))
        except ValueError as e:
            errors.append(str(e))
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1

    DST.mkdir(parents=True, exist_ok=True)
    for src, text in rendered.items():
        dst = DST / src.name
        if dst.exists() and MARK not in dst.read_text():
            print(f"    · {dst} is hand-written — left alone")
            continue
        dst.write_text(text)
        print(f"    ✓ {dst}")
    for stale in DST.glob("*.md"):
        if (stale.name in SKIP or not (SRC / stale.name).exists()) and MARK in stale.read_text():
            stale.unlink()
            print(f"    − removed {stale}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
