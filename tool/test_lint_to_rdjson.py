#!/usr/bin/env python3
"""Unit tests for tool/lint_to_rdjson.py."""

import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lint_to_rdjson


class LintToRdjsonTests(unittest.TestCase):

  def setUp(self):
    self._tmp = tempfile.TemporaryDirectory()
    self.root = pathlib.Path(self._tmp.name)

  def tearDown(self):
    self._tmp.cleanup()

  def test_dart_analyze_maps_relative_path_and_severity(self):
    file_path = self.root / "apps" / "wmr_companion_app" / "lib" / "main.dart"
    raw = json.dumps({
        "version": 1,
        "diagnostics": [{
            "code": "unawaited_futures",
            "severity": "INFO",
            "location": {
                "file": str(file_path),
                "range": {
                    "start": {"line": 12, "column": 5},
                    "end": {"line": 12, "column": 15},
                },
            },
            "problemMessage": "Missing an await.",
            "correctionMessage": "Try adding await.",
        }],
    })
    out = lint_to_rdjson.convert_dart_analyze(raw, self.root)
    self.assertEqual(len(out["diagnostics"]), 1)
    d = out["diagnostics"][0]
    self.assertEqual(d["severity"], "INFO")
    self.assertEqual(d["code"]["value"], "unawaited_futures")
    self.assertEqual(
        d["location"]["path"], "apps/wmr_companion_app/lib/main.dart"
    )
    self.assertEqual(d["location"]["range"]["start"], {"line": 12, "column": 5})
    self.assertIn("Try adding await.", d["message"])

  def test_dcl_analyze_handles_empty_and_issues(self):
    empty = lint_to_rdjson.convert_dcl_analyze("", self.root)
    self.assertEqual(empty["diagnostics"], [])

    raw = "Analyzing...\n" + json.dumps({
        "formatVersion": 2,
        "records": [{
            "path": "apps/wmr_companion_app/lib/a.dart",
            "issues": [{
                "ruleId": "always-remove-listener",
                "severity": "warning",
                "message": "Listener is not removed.",
                "documentation": "https://dcl.apps.bancolombia.com/docs",
                "codeSpan": {
                    "start": {"line": 20, "column": 5},
                    "end": {"line": 20, "column": 30},
                },
            }],
            "antiPatternCases": [],
        }],
    })
    out = lint_to_rdjson.convert_dcl_analyze(raw, self.root)
    self.assertEqual(len(out["diagnostics"]), 1)
    d = out["diagnostics"][0]
    self.assertEqual(d["severity"], "WARNING")
    self.assertEqual(d["code"]["value"], "always-remove-listener")
    self.assertEqual(d["location"]["path"], "apps/wmr_companion_app/lib/a.dart")

  def test_dcl_unused_code_skips_could_be_private(self):
    raw = json.dumps({
        "formatVersion": 3,
        "unusedCode": [{
            "path": "packages/wmr_core/lib/x.dart",
            "issues": [
                {
                    "issueKind": "couldBePrivate",
                    "declarationType": "function",
                    "declarationName": "helper",
                    "line": 5,
                    "column": 1,
                },
                {
                    "issueKind": "unused",
                    "declarationType": "function",
                    "declarationName": "deadFn",
                    "line": 10,
                    "column": 1,
                },
            ],
        }],
    })
    out = lint_to_rdjson.convert_dcl_unused_code(raw, self.root)
    self.assertEqual(len(out["diagnostics"]), 1)
    self.assertIn("deadFn", out["diagnostics"][0]["message"])

  def test_dcl_unused_files(self):
    raw = json.dumps({
        "formatVersion": 2,
        "unusedFiles": [{"path": "packages/wmr_core/lib/orphan.dart"}],
    })
    out = lint_to_rdjson.convert_dcl_unused_files(raw, self.root)
    self.assertEqual(len(out["diagnostics"]), 1)
    self.assertEqual(
        out["diagnostics"][0]["location"]["path"],
        "packages/wmr_core/lib/orphan.dart",
    )

    spinner_only = lint_to_rdjson.convert_dcl_unused_files(
        "Checking unused files... 12.0s\n", self.root, exit_code=0
    )
    self.assertEqual(spinner_only["diagnostics"], [])

    with self.assertRaises(ValueError):
      lint_to_rdjson.convert_dcl_unused_files(
          "spinner only", self.root, exit_code=1
      )

  def test_dependency_validator_maps_pubspec(self):
    pkg_dir = self.root / "apps" / "wmr_companion_app"
    pkg_dir.mkdir(parents=True)
    (pkg_dir / "pubspec.yaml").write_text("name: wmr_companion_app\n")
    raw = (
        "Validating dependencies for wmr_companion_app...\n"
        "These packages may be unused, or you may be using assets from these"
        " packages:\n"
        "  * mocktail\n"
    )
    out = lint_to_rdjson.convert_dependency_validator(raw, self.root)
    self.assertEqual(len(out["diagnostics"]), 1)
    self.assertEqual(
        out["diagnostics"][0]["location"]["path"],
        "apps/wmr_companion_app/pubspec.yaml",
    )
    self.assertIn("mocktail", out["diagnostics"][0]["message"])

  def test_dependency_validator_resolves_lines_and_missing_fallback(self):
    pkg_dir = self.root / "apps" / "wmr_companion_app"
    pkg_dir.mkdir(parents=True)
    pubspec_text = "\n".join([
        "name: wmr_companion_app",
        "version: 0.1.0",
        "dependencies:",
        "  archive: ^4.7.1",
        "  flutter:",
        "    sdk: flutter",
        "  wmr_core: ^0.3.0",
        "  wmr_fusion: ^0.3.0",
        "dev_dependencies:",
        "  flutter_test:",
        "    sdk: flutter",
        "  mocktail: ^1.0.0",
        "flutter:",
        "  uses-material-design: true",
        "",
    ])
    (pkg_dir / "pubspec.yaml").write_text(pubspec_text, encoding="utf-8")
    fixture_lines = pubspec_text.splitlines()
    wmr_fusion_line = fixture_lines.index("  wmr_fusion: ^0.3.0") + 1
    flutter_dep_line = fixture_lines.index("  flutter:") + 1
    mocktail_line = fixture_lines.index("  mocktail: ^1.0.0") + 1

    raw = (
        "Validating dependencies for wmr_companion_app...\n"
        "The following packages contain executables, they are assumed to be"
        " used:\n"
        "  * archive\n"
        "These packages are used in lib/, bin/, or hook/ but are not"
        " dependencies:\n"
        "  * http\n"
        "These packages are only used outside lib/, bin/, and hook/ and should"
        " be downgraded to dev_dependencies:\n"
        "  * wmr_fusion\n"
        "The following packages contain executables, and are only used outside"
        " of lib/, bin/, and hook/. These should be downgraded to"
        " dev_dependencies:\n"
        "  * flutter\n"
        "These packages are used in lib/, bin/, or hook/ and should be promoted"
        " to actual dependencies:\n"
        "  * mocktail\n"
    )
    out = lint_to_rdjson.convert_dependency_validator(raw, self.root)
    diags = out["diagnostics"]
    self.assertEqual(len(diags), 4)

    by_dep = {d["message"].split(": ")[-1]: d for d in diags}
    self.assertNotIn("archive", by_dep)
    self.assertEqual(
        by_dep["http"]["location"],
        {
            "path": "apps/wmr_companion_app/pubspec.yaml",
            "range": {"start": {"line": 1, "column": 1}},
        },
    )
    self.assertEqual(
        by_dep["wmr_fusion"]["location"],
        {
            "path": "apps/wmr_companion_app/pubspec.yaml",
            "range": {"start": {"line": wmr_fusion_line, "column": 3}},
        },
    )
    self.assertEqual(
        by_dep["flutter"]["location"],
        {
            "path": "apps/wmr_companion_app/pubspec.yaml",
            "range": {"start": {"line": flutter_dep_line, "column": 3}},
        },
    )
    self.assertEqual(
        by_dep["mocktail"]["location"],
        {
            "path": "apps/wmr_companion_app/pubspec.yaml",
            "range": {"start": {"line": mocktail_line, "column": 3}},
        },
    )

  def test_jscpd_filters_baseline_and_emits_both_files(self):
    raw = json.dumps({
        "duplicates": [
            {
                "isNew": False,
                "lines": 10,
                "tokens": 60,
                "firstFile": {
                    "name": "a.dart",
                    "startLoc": {"line": 1, "column": 1},
                },
                "secondFile": {
                    "name": "b.dart",
                    "startLoc": {"line": 1, "column": 1},
                },
            },
            {
                "isNew": True,
                "lines": 8,
                "tokens": 55,
                "firstFile": {
                    "name": "old.dart",
                    "startLoc": {"line": 10, "column": 3},
                    "endLoc": {"line": 17, "column": 4},
                },
                "secondFile": {
                    "name": "new.dart",
                    "startLoc": {"line": 20, "column": 3},
                    "endLoc": {"line": 27, "column": 4},
                },
            },
        ]
    })
    out = lint_to_rdjson.convert_jscpd(raw, self.root)
    paths = [d["location"]["path"] for d in out["diagnostics"]]
    self.assertEqual(paths, ["old.dart", "new.dart"])


if __name__ == "__main__":
  unittest.main()
