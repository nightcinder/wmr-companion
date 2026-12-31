#!/usr/bin/env python3
"""Tests for tool/release_baseline.py with a fake ``git`` and ``gh``."""

from __future__ import annotations

import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_baseline  # noqa: E402


def published(*names: str, draft: bool = False) -> tuple[int, str, str]:
    assets = [{"name": name} for name in names]
    return 0, json.dumps({"isDraft": draft, "assets": assets}), ""


APK = "wmr-companion-1.0.0-unified-arm64-v8a.apk"
NOT_FOUND = (1, "", "release not found\n")


class BaselineTest(unittest.TestCase):
    def run_baseline(self, tags: str, releases: dict, ref: str = "v1.0.3") -> str:
        def fake(command, **_):
            if command[0] == "git":
                return subprocess.CompletedProcess(command, 0, tags, "")
            code, out, err = releases[command[3]]
            return subprocess.CompletedProcess(command, code, out, err)

        with mock.patch.object(release_baseline.subprocess, "run", fake):
            return release_baseline.baseline(ref)

    def test_skips_itself_prereleases_and_unpublished_tags(self) -> None:
        tag = self.run_baseline(
            "v1.0.3\nv1.0.3-rc.1\nv1.0.2\nv1.0.1\nv1.0.0\n",
            {
                "v1.0.2": NOT_FOUND,  # stopped by the gate
                "v1.0.1": published("native-libs.json"),  # no APK
                "v1.0.0": published(APK),
            },
        )
        self.assertEqual(tag, "v1.0.0")

    def test_skips_a_draft(self) -> None:
        tag = self.run_baseline(
            "v1.0.2\nv1.0.0\n",
            {"v1.0.2": published(APK, draft=True), "v1.0.0": published(APK)},
        )
        self.assertEqual(tag, "v1.0.0")

    def test_an_outage_stops_instead_of_moving_back(self) -> None:
        with self.assertRaises(SystemExit) as raised:
            self.run_baseline(
                "v1.0.2\nv1.0.0\n",
                {"v1.0.2": (1, "", "HTTP 502"), "v1.0.0": published(APK)},
            )
        self.assertIn("HTTP 502", str(raised.exception))

    def test_no_release_at_all_fails(self) -> None:
        with self.assertRaises(SystemExit):
            self.run_baseline("v1.0.2\n", {"v1.0.2": NOT_FOUND})


if __name__ == "__main__":
    unittest.main()
