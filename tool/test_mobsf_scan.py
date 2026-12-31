#!/usr/bin/env python3
"""Tests for tool/mobsf_scan.py; no network and no MobSF are needed.

Synthetic APKs are built as plain zip archives with the ``lib/<abi>/*.so``
layout Android uses, and MobSF is faked with reports in the shape MobSF 4.7.2
returns, so the diff and the gate run without an SDK.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mobsf_scan  # noqa: E402


def make_apk(path: Path, entries: dict[str, bytes]) -> Path:
    with zipfile.ZipFile(path, "w") as archive:
        for name, payload in entries.items():
            archive.writestr(name, payload)
    return path


class ReadNativeLibsTest(unittest.TestCase):
    def test_reads_only_shared_objects_under_lib(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            apk = make_apk(
                Path(tmp) / "app.apk",
                {
                    "AndroidManifest.xml": b"binary xml",
                    "lib/arm64-v8a/libapp.so": b"app",
                    "lib/arm64-v8a/libflutter.so": b"flutter",
                    "assets/plugin.so": b"not a jni lib",
                    "classes.dex": b"dex",
                },
            )
            libs = mobsf_scan.read_native_libs(apk)

        self.assertEqual(
            [lib.path for lib in libs],
            ["lib/arm64-v8a/libapp.so", "lib/arm64-v8a/libflutter.so"],
        )
        self.assertEqual({lib.abi for lib in libs}, {"arm64-v8a"})
        self.assertEqual(libs[0].size, 3)
        self.assertEqual(len(libs[0].sha256), 64)

    def test_hash_changes_with_content_at_the_same_size(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            first = mobsf_scan.read_native_libs(
                make_apk(Path(tmp) / "a.apk", {"lib/arm64-v8a/libx.so": b"aaaa"})
            )[0]
            second = mobsf_scan.read_native_libs(
                make_apk(Path(tmp) / "b.apk", {"lib/arm64-v8a/libx.so": b"bbbb"})
            )[0]

        self.assertEqual(first.size, second.size)
        self.assertNotEqual(first.sha256, second.sha256)

    def test_sorted_by_path_across_abis(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            apk = make_apk(
                Path(tmp) / "app.apk",
                {
                    "lib/x86/libtwo.so": b"2",
                    "lib/arm64-v8a/libone.so": b"1",
                },
            )
            libs = mobsf_scan.read_native_libs(apk)

        self.assertEqual(
            [lib.abi for lib in libs], ["arm64-v8a", "x86"]
        )


class DiffTest(unittest.TestCase):
    base = [
        mobsf_scan.NativeLib("lib/arm64-v8a/keep.so", "arm64-v8a", 1, "1" * 64),
        mobsf_scan.NativeLib("lib/arm64-v8a/gone.so", "arm64-v8a", 2, "2" * 64),
        mobsf_scan.NativeLib("lib/arm64-v8a/moved.so", "arm64-v8a", 3, "3" * 64),
    ]

    def test_classifies_added_removed_and_changed(self) -> None:
        current = [
            mobsf_scan.NativeLib("lib/arm64-v8a/keep.so", "arm64-v8a", 1, "1" * 64),
            mobsf_scan.NativeLib("lib/arm64-v8a/new.so", "arm64-v8a", 5, "5" * 64),
            mobsf_scan.NativeLib("lib/arm64-v8a/moved.so", "arm64-v8a", 4, "4" * 64),
        ]
        diff = mobsf_scan.diff_inventories(self.base, current)

        self.assertEqual([lib.path for lib in diff.added], ["lib/arm64-v8a/new.so"])
        self.assertEqual([lib.path for lib in diff.removed], ["lib/arm64-v8a/gone.so"])
        self.assertEqual(len(diff.changed), 1)
        old, new = diff.changed[0]
        self.assertEqual(old.sha256, "3" * 64)
        self.assertEqual(new.sha256, "4" * 64)
        self.assertFalse(diff.is_empty)

    def test_identical_inventories_are_empty(self) -> None:
        diff = mobsf_scan.diff_inventories(self.base, list(self.base))
        self.assertTrue(diff.is_empty)

    def test_render_lists_each_change(self) -> None:
        current = [
            mobsf_scan.NativeLib("lib/arm64-v8a/keep.so", "arm64-v8a", 1, "1" * 64),
            mobsf_scan.NativeLib("lib/arm64-v8a/new.so", "arm64-v8a", 5, "5" * 64),
        ]
        report = mobsf_scan.render_diff(
            mobsf_scan.diff_inventories(self.base, current), "v1.0.0", "v1.1.0"
        )

        self.assertIn("v1.0.0 -> v1.1.0", report)
        self.assertIn("Added 1, removed 2, changed 0.", report)
        self.assertIn("`lib/arm64-v8a/new.so`", report)

    def test_render_says_identical(self) -> None:
        report = mobsf_scan.render_diff(
            mobsf_scan.diff_inventories(self.base, list(self.base)), "v1", "v2"
        )
        self.assertIn("Identical inventory", report)


def report(high: list[tuple[str, str]] = (), no_canary: list[str] = ()) -> dict:
    """The parts of a MobSF report the gate reads."""
    return {
        "appsec": {
            "high": [
                {"section": section, "title": title, "description": "d"}
                for section, title in high
            ]
        },
        "code_analysis": {"findings": {"android_logging": {}}},
        "logs": [{"status": "Decompiling APK to Java with JADX"}],
        "binary_analysis": [
            {
                "name": "lib/arm64-v8a/libapp.so",
                "nx": {"severity": "info"},
                "stack_canary": {"severity": "info"},
            },
            *(
                {"name": name, "stack_canary": {"severity": "high"}}
                for name in no_canary
            ),
        ],
    }


class FakeMobSF:
    """Answers with the report set for the APK whose hash it was given."""

    reports: dict[str, object] = {}

    def __init__(self, url: str, api_key: str) -> None:
        pass

    def upload(self, apk: Path) -> str:
        return apk.name

    def scan(self, checksum: str) -> dict:
        return {}

    def report_json(self, checksum: str) -> bytes:
        answer = self.reports[checksum]
        if isinstance(answer, Exception):
            raise answer
        return json.dumps(answer).encode()


OLD = ("manifest", "Clear text traffic is Enabled For App")
NEW = ("manifest", "Activity (com.example.Open) is not Protected.")


class GateTest(unittest.TestCase):
    def run_gate(self, before: object, after: object) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            make_apk(tmp_path / "last.apk", {"lib/arm64-v8a/libapp.so": b"old"})
            make_apk(tmp_path / "new.apk", {"lib/arm64-v8a/libapp.so": b"new"})
            out = tmp_path / "out"
            FakeMobSF.reports = {"last.apk": before, "new.apk": after}
            with mock.patch.object(mobsf_scan, "MobSF", FakeMobSF):
                code = mobsf_scan.main(
                    [
                        "--apk", str(tmp_path / "new.apk"),
                        "--baseline-apk", str(tmp_path / "last.apk"),
                        "--baseline-tag", "v0.3.26",
                        "--tag", "v0.3.27",
                        "--out-dir", str(out),
                        "--api-key", "k",
                    ]
                )
            self.assertIn("Changed", (out / "native-libs-diff.md").read_text())
            self.assertTrue((out / "native-libs.json").is_file())
            findings = out / "findings.md"
            return code, findings.read_text() if findings.is_file() else ""

    def test_old_findings_are_reported_and_pass(self) -> None:
        same = report([OLD], ["lib/arm64-v8a/libglasses.so"])
        code, findings = self.run_gate(same, same)
        self.assertEqual(code, 0)
        self.assertIn("stop the release (0)", findings)
        self.assertIn("reported only (2)", findings)
        self.assertIn(OLD[1], findings)

    def test_a_new_appsec_finding_stops(self) -> None:
        code, findings = self.run_gate(report([OLD]), report([OLD, NEW]))
        self.assertEqual(code, 4)
        self.assertIn("stop the release (1)", findings)
        self.assertIn(NEW[1], findings)

    def test_a_new_library_finding_stops(self) -> None:
        code, findings = self.run_gate(
            report(), report(no_canary=["lib/arm64-v8a/libnew.so"])
        )
        self.assertEqual(code, 4)
        self.assertIn("stack_canary in lib/arm64-v8a/libnew.so", findings)

    def test_a_finding_that_went_away_passes(self) -> None:
        self.assertEqual(self.run_gate(report([OLD]), report())[0], 0)

    def test_an_incomplete_report_on_either_side_stops(self) -> None:
        for key in ("appsec", "code_analysis", "binary_analysis", "logs"):
            broken = report()
            del broken[key]
            self.assertEqual(self.run_gate(report(), broken)[0], 1, key)
            self.assertEqual(self.run_gate(broken, report())[0], 1, key)

    def test_a_library_mobsf_did_not_analyse_stops(self) -> None:
        partial = report(no_canary=["lib/arm64-v8a/libother.so"])
        del partial["binary_analysis"][0]  # libapp.so, which both APKs carry
        self.assertEqual(self.run_gate(report(), partial)[0], 1)
        self.assertEqual(self.run_gate(partial, report())[0], 1)

    def test_a_partial_decompile_stops(self) -> None:
        for status in (
            "Decompiling with JADX timed out",
            "Decompiling with JADX failed for classes3.dex",
            "Some DEX files failed to decompile",
        ):
            partial = report()
            partial["logs"].append({"status": status})
            self.assertEqual(self.run_gate(report(), partial)[0], 1, status)
            self.assertEqual(self.run_gate(partial, report())[0], 1, status)

    def test_a_mobsf_failure_stops(self) -> None:
        down = RuntimeError("curl exited 56")
        self.assertEqual(self.run_gate(report(), down)[0], 1)


class JadxExitCodeTest(unittest.TestCase):
    def check(self, codes: str) -> int:
        script = Path(__file__).resolve().parent / "mobsf_jadx_check.sh"
        return subprocess.run(
            [str(script)], input=codes, text=True, capture_output=True
        ).returncode

    def test_finished_decompiles_pass(self) -> None:
        for codes in ("3\n", "0\n3\n"):
            self.assertEqual(self.check(codes), 0, repr(codes))

    def test_anything_else_stops(self) -> None:
        for codes in ("", "1\n", "3\n137\n", "30\n"):
            self.assertEqual(self.check(codes), 1, repr(codes))


class CommandLineTest(unittest.TestCase):
    def _run(self, apk: str, key: str) -> int:
        with tempfile.TemporaryDirectory() as tmp:
            good = make_apk(Path(tmp) / "good.apk", {"lib/arm64-v8a/a.so": b"a"})
            return mobsf_scan.main(
                [
                    "--apk", str(Path(tmp) / apk),
                    "--baseline-apk", str(good),
                    "--out-dir", str(Path(tmp) / "out"),
                    "--api-key", key,
                ]
            )

    def test_missing_apk_is_a_clean_failure(self) -> None:
        self.assertEqual(self._run("absent.apk", "k"), 2)

    def test_scan_without_a_key_refuses_to_guess(self) -> None:
        self.assertEqual(self._run("good.apk", ""), 64)


if __name__ == "__main__":
    unittest.main()
