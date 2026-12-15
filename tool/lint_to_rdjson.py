#!/usr/bin/env python3
"""Convert Dart/Flutter lint & quality reports into reviewdog rdjson.

Usage:
  python3 tool/lint_to_rdjson.py <tool> <input_path> [--repo-root <dir>]

Supported tools:
  dart-analyze
  dcl-analyze
  dcl-unused-code
  dcl-unused-files
  dependency-validator
  jscpd
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import sys


def _extract_json(raw: str) -> dict:
  """Parse JSON from tool output that may contain leading progress text."""
  stripped = raw.strip()
  if not stripped:
    return {}
  idx = stripped.find("{")
  if idx < 0:
    raise ValueError("Expected JSON object in tool output")
  return json.loads(stripped[idx:])


def _rel_path(path: str, repo_root: pathlib.Path) -> str:
  p = pathlib.Path(path)
  if p.is_absolute():
    try:
      return p.resolve().relative_to(repo_root.resolve()).as_posix()
    except ValueError:
      return os.path.relpath(p, repo_root).replace(os.sep, "/")
  return path.replace("\\", "/")


def _rdjson_loc(
    path: str,
    start_line: int,
    start_col: int | None = None,
    end_line: int | None = None,
    end_col: int | None = None,
) -> dict:
  start: dict[str, int] = {"line": max(1, int(start_line))}
  if start_col is not None and int(start_col) > 0:
    start["column"] = int(start_col)
  rng: dict[str, dict[str, int]] = {"start": start}
  if end_line is not None and int(end_line) >= start["line"]:
    end: dict[str, int] = {"line": int(end_line)}
    if end_col is not None and int(end_col) > 0:
      end["column"] = int(end_col)
    rng["end"] = end
  return {"path": path, "range": rng}


def _map_severity(sev: str | None) -> str:
  s = (sev or "").strip().upper()
  if s in ("ERROR", "SEVERE"):
    return "ERROR"
  if s in ("WARNING", "WARN"):
    return "WARNING"
  return "INFO"


def convert_dart_analyze(raw: str, repo_root: pathlib.Path) -> dict:
  data = _extract_json(raw)
  diagnostics = []
  for item in data.get("diagnostics", []):
    loc = item.get("location", {})
    rng = loc.get("range", {})
    start = rng.get("start", {})
    end = rng.get("end", {})
    msg = item.get("problemMessage", "")
    corr = item.get("correctionMessage")
    if corr:
      msg = f"{msg} {corr}"
    diagnostics.append({
        "message": msg.strip(),
        "severity": _map_severity(item.get("severity")),
        "code": {"value": str(item.get("code", "dart_analyze"))},
        "location": _rdjson_loc(
            _rel_path(loc.get("file", ""), repo_root),
            start.get("line", 1),
            start.get("column"),
            end.get("line"),
            end.get("column"),
        ),
    })
  return {"source": {"name": "dart-analyze"}, "diagnostics": diagnostics}


def convert_dcl_analyze(raw: str, repo_root: pathlib.Path) -> dict:
  # dart_code_linter writes empty stdout when zero records/issues exist.
  if not raw.strip():
    return {"source": {"name": "dart-code-linter"}, "diagnostics": []}
  data = _extract_json(raw)
  diagnostics = []
  for rec in data.get("records", []):
    path = _rel_path(rec.get("path", ""), repo_root)
    for key in ("issues", "antiPatternCases"):
      for iss in rec.get(key, []):
        span = iss.get("codeSpan", {})
        start = span.get("start", {})
        end = span.get("end", {})
        diag: dict = {
            "message": str(iss.get("message", "")).strip(),
            "severity": _map_severity(iss.get("severity")),
            "code": {"value": str(iss.get("ruleId", "dart_code_linter"))},
            "location": _rdjson_loc(
                path,
                start.get("line", 1),
                start.get("column"),
                end.get("line"),
                end.get("column"),
            ),
        }
        doc = iss.get("documentation")
        if doc:
          diag["code"]["url"] = str(doc)
        diagnostics.append(diag)
  return {"source": {"name": "dart-code-linter"}, "diagnostics": diagnostics}


def convert_dcl_unused_code(
    raw: str,
    repo_root: pathlib.Path,
    *,
    exit_code: int = 0,
) -> dict:
  if "{" not in raw:
    if exit_code == 0 or "no unused code found" in raw.lower():
      return {"source": {"name": "unused-code"}, "diagnostics": []}
    raise ValueError("Expected JSON object in check-unused-code output")
  data = _extract_json(raw)
  diagnostics = []
  for rec in data.get("unusedCode", []):
    path = _rel_path(rec.get("path", ""), repo_root)
    for iss in rec.get("issues", []):
      if iss.get("issueKind") == "couldBePrivate":
        continue
      decl_type = iss.get("declarationType", "symbol")
      decl_name = iss.get("declarationName", "")
      diagnostics.append({
          "message": f"Unused {decl_type}: {decl_name}".strip(),
          "severity": "WARNING",
          "code": {"value": "unused-code"},
          "location": _rdjson_loc(
              path,
              iss.get("line", 1),
              iss.get("column"),
          ),
      })
  return {"source": {"name": "unused-code"}, "diagnostics": diagnostics}


def convert_dcl_unused_files(
    raw: str,
    repo_root: pathlib.Path,
    *,
    exit_code: int = 0,
) -> dict:
  if "{" not in raw:
    if exit_code == 0 or "no unused files found" in raw.lower():
      return {"source": {"name": "unused-files"}, "diagnostics": []}
    raise ValueError("Expected JSON object in check-unused-files output")
  data = _extract_json(raw)
  diagnostics = []
  for rec in data.get("unusedFiles", []):
    path = _rel_path(rec.get("path", ""), repo_root)
    diagnostics.append({
        "message": f"Unused Dart file: {path}",
        "severity": "WARNING",
        "code": {"value": "unused-files"},
        "location": _rdjson_loc(path, 1, 1),
    })
  return {"source": {"name": "unused-files"}, "diagnostics": diagnostics}


_ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
_TOP_LEVEL_KEY_RE = re.compile(r"^([A-Za-z0-9_]+)\s*:")
_INDENT_RE = re.compile(r"^([ \t]+)")
_DEP_KEY_RE = re.compile(r"^['\"]?([A-Za-z0-9_-]+)['\"]?\s*:")


def _package_pubspec_map(repo_root: pathlib.Path) -> dict[str, str]:
  mapping: dict[str, str] = {}
  name_re = re.compile(r"^\s*name\s*:\s*['\"]?([A-Za-z0-9_]+)['\"]?(?:\s*#.*)?\s*$")
  for pubspec in repo_root.rglob("pubspec.yaml"):
    rel = _rel_path(str(pubspec), repo_root)
    if "/." in f"/{rel}" or "/build/" in f"/{rel}":
      continue
    try:
      for line in pubspec.read_text(encoding="utf-8").splitlines():
        m = name_re.match(line)
        if m:
          mapping[m.group(1)] = rel
          break
    except OSError:
      continue
  return mapping


def _pubspec_dependency_lines(
    pubspec_path: pathlib.Path,
) -> dict[str, dict[str, tuple[int, int]]]:
  """Map 'dependencies' and 'dev_dependencies' entries to 1-based (line, col)."""
  sections: dict[str, dict[str, tuple[int, int]]] = {
      "dependencies": {},
      "dev_dependencies": {},
  }
  try:
    lines = pubspec_path.read_text(encoding="utf-8").splitlines()
  except OSError:
    return sections

  current_section: str | None = None
  section_indent: str | None = None
  for lineno, raw_line in enumerate(lines, start=1):
    stripped = raw_line.strip()
    if not stripped or stripped.startswith("#"):
      continue
    if not raw_line[0].isspace():
      m_top = _TOP_LEVEL_KEY_RE.match(raw_line)
      current_section = m_top.group(1) if m_top else None
      section_indent = None
      continue
    if current_section not in sections:
      continue
    m_indent = _INDENT_RE.match(raw_line)
    if not m_indent:
      continue
    indent = m_indent.group(1)
    if section_indent is None:
      section_indent = indent
    if indent != section_indent:
      continue
    m_dep = _DEP_KEY_RE.match(raw_line[len(indent):])
    if m_dep:
      sections[current_section].setdefault(
          m_dep.group(1), (lineno, len(indent) + 1)
      )
  return sections


def _resolve_dependency_location(
    dep_entry: str,
    heading: str,
    section_lines: dict[str, dict[str, tuple[int, int]]],
) -> tuple[int, int]:
  dep_name = re.split(r"[\s:]", dep_entry, maxsplit=1)[0]
  heading_lower = heading.lower()
  if (
      "promoted to actual dependencies" in heading_lower
      or heading_lower.startswith("under-promoted")
  ):
    order = ("dev_dependencies", "dependencies")
  else:
    order = ("dependencies", "dev_dependencies")

  for section in order:
    if dep_name in section_lines[section]:
      return section_lines[section][dep_name]
  return (1, 1)


def convert_dependency_validator(raw: str, repo_root: pathlib.Path) -> dict:
  pubspecs = _package_pubspec_map(repo_root)
  dep_lines_cache: dict[str, dict[str, dict[str, tuple[int, int]]]] = {}
  pkg_re = re.compile(r"^Validating dependencies for ([A-Za-z0-9_]+)\.\.\.$")
  bullet_re = re.compile(r"^\s*\*\s+(.+?)\s*$")
  heading_prefixes = (
      "These packages ",
      "The following packages contain executables, and are only used",
      "Missing ",
      "Over-promoted ",
      "Under-promoted ",
      "Unused ",
  )
  diagnostics = []
  current_pkg = None
  current_heading = None
  for raw_line in raw.splitlines():
    clean_line = _ANSI_RE.sub("", raw_line)
    line = clean_line.strip()
    m_pkg = pkg_re.match(line)
    if m_pkg:
      current_pkg = m_pkg.group(1)
      current_heading = None
      continue
    if not line or line.startswith("✓ No dependency issues found"):
      current_heading = None
      continue
    if line.startswith(heading_prefixes):
      current_heading = line.rstrip(":")
      continue
    m_bul = bullet_re.match(clean_line)
    if m_bul and current_pkg and current_heading:
      dep = m_bul.group(1).strip()
      pubspec_path = pubspecs.get(current_pkg, "pubspec.yaml")
      if pubspec_path not in dep_lines_cache:
        dep_lines_cache[pubspec_path] = _pubspec_dependency_lines(
            repo_root / pubspec_path
        )
      start_line, start_col = _resolve_dependency_location(
          dep, current_heading, dep_lines_cache[pubspec_path]
      )
      diagnostics.append({
          "message": f"{current_pkg}: {current_heading}: {dep}",
          "severity": "WARNING",
          "code": {"value": "dependency_validator"},
          "location": _rdjson_loc(pubspec_path, start_line, start_col),
      })
    elif not m_bul:
      current_heading = None
  return {
      "source": {"name": "dependency-validator"},
      "diagnostics": diagnostics,
  }


def convert_jscpd(raw: str, repo_root: pathlib.Path) -> dict:
  if not raw.strip():
    return {"source": {"name": "jscpd"}, "diagnostics": []}
  data = _extract_json(raw)
  diagnostics = []
  for dup in data.get("duplicates", []):
    if not dup.get("isNew", True):
      continue
    f1 = dup.get("firstFile", {})
    f2 = dup.get("secondFile", {})
    p1 = _rel_path(f1.get("name", ""), repo_root)
    p2 = _rel_path(f2.get("name", ""), repo_root)
    s1 = f1.get("startLoc", {})
    e1 = f1.get("endLoc", {})
    s2 = f2.get("startLoc", {})
    e2 = f2.get("endLoc", {})
    lines = dup.get("lines", 0)
    tokens = dup.get("tokens", 0)
    l1 = s1.get("line", f1.get("start", 1))
    l2 = s2.get("line", f2.get("start", 1))
    # Emit both sides so reviewdog -filter-mode=added catches the clone
    # whichever file the PR modified.
    diagnostics.append({
        "message": (
            f"Duplicated Dart block ({lines} lines, {tokens} tokens); "
            f"also in {p2}:{l2}"
        ),
        "severity": "WARNING",
        "code": {"value": "duplicate-code"},
        "location": _rdjson_loc(
            p1, l1, s1.get("column"), e1.get("line"), e1.get("column")
        ),
    })
    diagnostics.append({
        "message": (
            f"Duplicated Dart block ({lines} lines, {tokens} tokens); "
            f"also in {p1}:{l1}"
        ),
        "severity": "WARNING",
        "code": {"value": "duplicate-code"},
        "location": _rdjson_loc(
            p2, l2, s2.get("column"), e2.get("line"), e2.get("column")
        ),
    })
  return {"source": {"name": "jscpd"}, "diagnostics": diagnostics}


CONVERTERS = {
    "dart-analyze": convert_dart_analyze,
    "dcl-analyze": convert_dcl_analyze,
    "dcl-unused-code": convert_dcl_unused_code,
    "dcl-unused-files": convert_dcl_unused_files,
    "dependency-validator": convert_dependency_validator,
    "jscpd": convert_jscpd,
}


def main(argv: list[str] | None = None) -> int:
  ap = argparse.ArgumentParser(description=__doc__)
  ap.add_argument("tool", choices=sorted(CONVERTERS))
  ap.add_argument("input_path")
  ap.add_argument("--repo-root", default=".")
  ap.add_argument("--exit-code", type=int, default=0)
  args = ap.parse_args(argv)
  raw = pathlib.Path(args.input_path).read_text(encoding="utf-8")
  if args.tool in ("dcl-unused-code", "dcl-unused-files"):
    result = CONVERTERS[args.tool](
        raw, pathlib.Path(args.repo_root), exit_code=args.exit_code
    )
  else:
    result = CONVERTERS[args.tool](raw, pathlib.Path(args.repo_root))
  json.dump(result, sys.stdout, indent=2)
  sys.stdout.write("\n")
  return 0


if __name__ == "__main__":
  sys.exit(main())
