"""Runs the first step of `release-unified` (ci.yml) against a fake `gh`.

The step's own script is read out of the workflow, so this tests what a tag
runs. The fake answers with the shapes of the two REST calls and applies the
step's `--jq` filter with the real `jq`.
"""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest

CI = pathlib.Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"
STEP = "Refuse a commit whose builds did not pass"
SHA = "0" * 40

FAKE_GH = """\
#!{python}
import json, os, subprocess, sys

assert sys.argv[1] == "api" and sys.argv[3] == "--jq", sys.argv
url, jq = sys.argv[2], sys.argv[4]
fake = json.loads(os.environ["FAKE_GH"])
if "/actions/workflows/ci.yml/runs?" in url:
    assert "head_sha={sha}&event=push&branch=main" in url, url
    body = fake["runs"]
else:
    assert "/actions/runs/7/jobs?filter=latest" in url, url
    body = fake["jobs"]
if body is None:
    sys.exit("gh: HTTP 502")
sys.exit(subprocess.run(["jq", "-r", jq], input=json.dumps(body), text=True).returncode)
"""


def release_job():
    text = CI.read_text(encoding="utf-8")
    return text.split("\n  release-unified:\n", 1)[1].split("\n  release-checksums:\n", 1)[0]


def step_script():
    step = release_job().split(f"- name: {STEP}\n", 1)[1]
    lines = step.split("        run: |\n", 1)[1].split("\n")
    body = []
    for line in lines:
        if line and not line.startswith(" " * 10):
            break
        body.append(line)
    return textwrap.dedent("\n".join(body))


def runs(*ids):
    return {"total_count": len(ids), "workflow_runs": [{"id": i} for i in ids]}


def jobs(**conclusions):
    found = {"build": "success", "android-flavors": "success", "ios": "success"}
    found.update({name.replace("_", "-"): c for name, c in conclusions.items()})
    return {"jobs": [{"name": n, "conclusion": c} for n, c in found.items() if c != "absent"]}


class ReleaseCiGate(unittest.TestCase):
    def run_step(self, runs_body, jobs_body):
        with tempfile.TemporaryDirectory() as tmp:
            gh = pathlib.Path(tmp) / "gh"
            gh.write_text(FAKE_GH.format(python=sys.executable, sha=SHA))
            gh.chmod(0o755)
            env = dict(
                os.environ,
                PATH=f"{tmp}{os.pathsep}{os.environ['PATH']}",
                GITHUB_REPOSITORY="owner/repo",
                GITHUB_SHA=SHA,
                FAKE_GH=json.dumps({"runs": runs_body, "jobs": jobs_body}),
            )
            # `bash -e` is how Actions starts a `run:` step.
            return subprocess.run(
                ["bash", "-e", "-c", step_script()], env=env, capture_output=True, text=True
            )

    def test_it_is_the_first_step(self):
        first = release_job().split("\n    steps:\n", 1)[1]
        first = next(line for line in first.split("\n") if line.strip().startswith("- "))
        self.assertEqual(first.strip(), f"- name: {STEP}")

    def test_all_three_succeeded(self):
        result = self.run_step(runs(7), jobs())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_each_required_job_must_succeed(self):
        for name in ("build", "android_flavors", "ios"):
            for conclusion in ("failure", "cancelled", "skipped", None, "absent"):
                with self.subTest(job=name, conclusion=conclusion):
                    result = self.run_step(runs(7), jobs(**{name: conclusion}))
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(f"::error::{name.replace('_', '-')} did not succeed", result.stdout)

    def test_a_similar_job_name_does_not_count(self):
        result = self.run_step(runs(7), jobs(build="failure", build_static="success"))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)

    def test_no_main_run_for_the_commit(self):
        result = self.run_step(runs(), jobs())
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("No CI run", result.stdout)

    def test_an_api_error_stops_the_release(self):
        for bodies in ((None, jobs()), (runs(7), None)):
            with self.subTest(bodies=bodies):
                self.assertNotEqual(self.run_step(*bodies).returncode, 0)


if __name__ == "__main__":
    unittest.main()
