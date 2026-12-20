"""Hermetic tests for opencode-agents.py: the reviewer renders as a read-only OpenCode subagent on the sonnet rung."""
import importlib.util
import unittest
from pathlib import Path

SRC = Path(__file__).with_name("opencode-agents.py")
spec = importlib.util.spec_from_file_location("opencode_agents", SRC)
oa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oa)
AGENTS = Path(__file__).resolve().parent.parent / "agents"


def frontmatter(rendered: str) -> str:
    return rendered.split("---\n")[1]


class Reviewer(unittest.TestCase):
    def setUp(self):
        self.out = oa.render((AGENTS / "reviewer.md").read_text(), str(AGENTS / "reviewer.md"))
        self.fm = frontmatter(self.out)

    def test_is_rendered(self):
        self.assertNotIn("reviewer.md", oa.SKIP)

    def test_read_only_tools_without_agent(self):
        self.assertEqual(self.fm.split("tools:\n")[1].split(), ["read:", "true", "grep:", "true", "glob:", "true", "bash:", "false", "edit:", "false", "write:", "false", "patch:", "false"])

    def test_runs_on_the_sonnet_rung_not_the_leads_model(self):
        row, effort = oa.OPEN_SEAT["sonnet"]
        self.assertIn(f"model: {row}\n", self.fm)
        self.assertIn(f"reasoningEffort: {effort}\n", self.fm)

    def test_writers_and_shell_are_denied_by_name(self):
        for t in ("bash", "edit", "write", "patch"):
            self.assertIn(f"  {t}: false\n", self.fm + "\n")

    def test_is_a_subagent_with_the_body_verbatim_and_the_verifier_note(self):
        self.assertIn("mode: subagent", self.fm)
        body = (AGENTS / "reviewer.md").read_text().split("\n---\n", 1)[1]
        self.assertIn(body, self.out)
        self.assertIn("no `review-verifier` here", self.out)
        self.assertIn("Never drop a finding", self.out.split(body)[1])


class StillSkipped(unittest.TestCase):
    def test_claude_only_agents(self):
        self.assertEqual(oa.SKIP, {"review-verifier.md", "Explore.md", "general-purpose.md", "writer.md"})

    def test_writer_is_never_rendered(self):
        self.assertIn("writer.md", oa.SKIP)


if __name__ == "__main__":
    unittest.main()
