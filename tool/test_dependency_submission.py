"""Guards the rules of .github/workflows/dependency-submission.yml."""

import os
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

WORKFLOW = pathlib.Path(__file__).resolve().parents[1] / ".github/workflows/dependency-submission.yml"
TEXT = WORKFLOW.read_text(encoding="utf-8")
GRAPH, SUBMIT = TEXT.split("\njobs:\n", 1)[1].split("\n  submit:\n", 1)
SHA = "0" * 40


def guard_script():
    step = SUBMIT.split("- name: Stop if the branch has moved on\n", 1)[1]
    body = step.split("        run: |\n", 1)[1].split("\n\n", 1)[0]
    return textwrap.dedent(body)


class DependencySubmission(unittest.TestCase):
    def test_runs_on_a_push_to_main_only(self):
        triggers = TEXT.split("\non:\n", 1)[1].split("\npermissions:\n", 1)[0]
        self.assertEqual(triggers.strip(), "push:\n    branches: [main]")

    def test_only_submit_may_write(self):
        self.assertNotIn(": write", TEXT.split("\n  submit:\n", 1)[0])
        self.assertIn("contents: write", SUBMIT)
        self.assertNotIn("actions/checkout", SUBMIT)

    def test_a_failed_build_uploads_no_graph(self):
        self.assertIn("dependency-graph: generate\n", GRAPH)
        upload = GRAPH.split("actions/upload-artifact", 1)[1]
        self.assertNotIn("if:", upload)
        # The layout `download-and-submit` reads.
        self.assertIn("name: dependency-graph_", upload)
        self.assertIn("path: graph-out\n", upload)
        self.assertIn("dependency-graph-report-dir: graph-out/dependency-graph-reports\n", GRAPH)

    def run_guard(self, gh_body):
        with tempfile.TemporaryDirectory() as tmp:
            gh = pathlib.Path(tmp) / "gh"
            gh.write_text(f"#!/bin/sh\n{gh_body}\n")
            gh.chmod(0o755)
            env = dict(
                os.environ,
                PATH=f"{tmp}{os.pathsep}{os.environ['PATH']}",
                GITHUB_REPOSITORY="owner/repo",
                GITHUB_REF_NAME="main",
                GITHUB_SHA=SHA,
            )
            return subprocess.run(
                ["bash", "-e", "-c", guard_script()], env=env, capture_output=True, text=True
            ).returncode

    def test_submits_only_the_newest_commit(self):
        self.assertEqual(self.run_guard(f"echo {SHA}"), 0)
        self.assertEqual(self.run_guard(f"echo {'1' * 40}"), 1)
        self.assertNotEqual(self.run_guard("exit 1"), 0)


if __name__ == "__main__":
    unittest.main()
