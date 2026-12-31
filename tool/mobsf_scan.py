#!/usr/bin/env python3
"""Gate a release APK on MobSF and record its native libraries.

The new APK and the last release's APK are scanned by the same MobSF, so a rule
MobSF adds later shows in both and does not read as new. A high-severity finding
that only the new APK has fails the run; findings both have are only reported.
Anything that leaves the answer unknown (MobSF failing, a report without its
analysis) fails the run too.

High-severity findings are MobSF's ``appsec`` high list (manifest, certificate,
network, code and so on), matched by section and title, plus the hardening
checks of each shared object marked high, matched by library path and check.

``native-libs.json`` and ``native-libs-diff.md`` hash every ``lib/<abi>/*.so``
of the two APKs. MobSF cannot say what changed since the last release.

    python3 tool/mobsf_scan.py --apk new.apk --baseline-apk last.apk \
        --baseline-tag v0.3.26 --tag v0.3.27 --out-dir "$RUNNER_TEMP/mobsf"

The API key comes from ``--api-key`` or ``MOBSF_API_KEY``. MobSF's full report
is never written out: it quotes strings from the native libraries.

Exit codes: 0 = no new high finding, 1 = MobSF failed or its report is
incomplete, 2 = an APK is missing or unreadable, 4 = a new high finding,
64 = bad usage.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import zipfile
from dataclasses import dataclass
from pathlib import Path

DEFAULT_URL = "http://127.0.0.1:8000"
INVENTORY_SCHEMA = 1
CHUNK = 1024 * 1024
# Scan log statuses of MobSF 4.7.2 (StaticAnalyzer/views/android/converter.py).
JADX_FAILURES = (
    "Decompiling with JADX failed",
    "Decompiling with JADX timed out",
    "Some DEX files failed to decompile",
)


@dataclass(frozen=True)
class NativeLib:
    """One shared object inside the APK, identified by content."""

    path: str  # lib/arm64-v8a/libapp.so
    abi: str  # arm64-v8a
    size: int
    sha256: str


def read_native_libs(apk: Path) -> list[NativeLib]:
    """Every ``lib/<abi>/*.so`` entry in the APK, sorted by path.

    Hashes the decompressed bytes, so a rebuild that changes a library is
    visible even when the file name and size stay the same.
    """
    libs: list[NativeLib] = []
    with zipfile.ZipFile(apk) as archive:
        for info in archive.infolist():
            if info.is_dir() or not info.filename.endswith(".so"):
                continue
            parts = info.filename.split("/")
            if len(parts) < 3 or parts[0] != "lib":
                continue
            digest = hashlib.sha256()
            with archive.open(info) as handle:
                while chunk := handle.read(CHUNK):
                    digest.update(chunk)
            libs.append(
                NativeLib(
                    path=info.filename,
                    abi=parts[1],
                    size=info.file_size,
                    sha256=digest.hexdigest(),
                )
            )
    return sorted(libs, key=lambda lib: lib.path)


def inventory_payload(libs: list[NativeLib]) -> dict:
    return {
        "schema": INVENTORY_SCHEMA,
        "libraries": [
            {"path": lib.path, "abi": lib.abi, "size": lib.size, "sha256": lib.sha256}
            for lib in libs
        ],
    }


def write_inventory(libs: list[NativeLib], path: Path) -> None:
    path.write_text(
        json.dumps(inventory_payload(libs), indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


@dataclass(frozen=True)
class InventoryDiff:
    added: list[NativeLib]
    removed: list[NativeLib]
    changed: list[tuple[NativeLib, NativeLib]]  # (baseline, current)

    @property
    def is_empty(self) -> bool:
        return not (self.added or self.removed or self.changed)


def diff_inventories(
    baseline: list[NativeLib], current: list[NativeLib]
) -> InventoryDiff:
    before = {lib.path: lib for lib in baseline}
    after = {lib.path: lib for lib in current}
    added = [after[path] for path in sorted(after.keys() - before.keys())]
    removed = [before[path] for path in sorted(before.keys() - after.keys())]
    changed = [
        (before[path], after[path])
        for path in sorted(before.keys() & after.keys())
        if before[path].sha256 != after[path].sha256
    ]
    return InventoryDiff(added=added, removed=removed, changed=changed)


def _short(digest: str) -> str:
    return digest[:12]


def render_diff(diff: InventoryDiff, baseline_tag: str, tag: str) -> str:
    """Markdown for the job summary and the ``native-libs-diff.md`` artifact."""
    lines = [f"## Native libraries: {baseline_tag} -> {tag}", ""]
    if diff.is_empty:
        lines.append("Identical inventory: no library was added, removed or changed.")
        return "\n".join(lines) + "\n"

    def size(count: int) -> str:
        return f"{count} librar{'y' if count == 1 else 'ies'}"

    lines.append(
        f"Added {len(diff.added)}, removed {len(diff.removed)}, "
        f"changed {len(diff.changed)}."
    )
    if diff.added:
        lines += ["", f"### Added ({size(len(diff.added))})", ""]
        lines += [
            f"- `{lib.path}` ({_short(lib.sha256)}, {lib.size:,} bytes)"
            for lib in diff.added
        ]
    if diff.changed:
        lines += ["", f"### Changed ({size(len(diff.changed))})", ""]
        for old, new in diff.changed:
            lines.append(
                f"- `{new.path}` {_short(old.sha256)} -> {_short(new.sha256)} "
                f"({old.size:,} -> {new.size:,} bytes)"
            )
    if diff.removed:
        lines += ["", f"### Removed ({size(len(diff.removed))})", ""]
        lines += [f"- `{lib.path}` ({_short(lib.sha256)})" for lib in diff.removed]
    return "\n".join(lines) + "\n"


def _curl(args: list[str]) -> bytes:
    """Run curl and return stdout, keeping large bodies off the Python heap."""
    completed = subprocess.run(
        ["curl", "--silent", "--show-error", "--fail-with-body", *args],
        capture_output=True,
        check=False,
    )
    if completed.returncode != 0:
        detail = completed.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError(f"curl exited {completed.returncode}: {detail[:400]}")
    return completed.stdout


class MobSF:
    """The subset of the MobSF REST API this script needs.

    Scanning is two steps and the report call is POST: ``/api/v1/upload``
    returns the md5 the scan is keyed by, ``/api/v1/scan`` blocks until the
    analysis is done, and ``/api/v1/report_json`` takes that hash as a form
    field.
    """

    def __init__(self, url: str, api_key: str) -> None:
        self.url = url.rstrip("/")
        self.api_key = api_key

    def _auth(self) -> list[str]:
        return ["--header", f"Authorization: {self.api_key}"]

    def upload(self, apk: Path, timeout: int = 600) -> str:
        body = _curl(
            [
                *self._auth(),
                "--max-time",
                str(timeout),
                "--form",
                f"file=@{apk}",
                f"{self.url}/api/v1/upload",
            ]
        )
        payload = json.loads(body)
        if payload.get("status") != "success" or not payload.get("hash"):
            raise RuntimeError(f"upload did not return a hash: {body[:300]!r}")
        return payload["hash"]

    def scan(self, checksum: str, timeout: int = 3600) -> dict:
        body = _curl(
            [
                *self._auth(),
                "--max-time",
                str(timeout),
                "--data-urlencode",
                f"hash={checksum}",
                "--data-urlencode",
                "scan_type=apk",
                f"{self.url}/api/v1/scan",
            ]
        )
        payload = json.loads(body)
        if payload.get("error"):
            raise RuntimeError(f"scan failed: {payload['error']}")
        return payload

    def report_json(self, checksum: str, timeout: int = 600) -> bytes:
        return _curl(
            [
                *self._auth(),
                "--max-time",
                str(timeout),
                "--data-urlencode",
                f"hash={checksum}",
                f"{self.url}/api/v1/report_json",
            ]
        )


def _summary(line: str) -> None:
    """Print to stdout and to the Actions job summary when running in CI."""
    print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(line + "\n")


def high_findings(report: dict, libs: list[NativeLib]) -> set[str]:
    """One stable line for each high-severity finding in a MobSF report.

    A report that lacks an analysis is refused: read as "no findings" it would
    pass a new APK, or make every finding look new in the old one. That includes
    a binary analysis without one of the APK's ``libs``: MobSF leaves out a
    library it could not parse, and stops the list at one that raises.
    """
    high = (report.get("appsec") or {}).get("high")
    code = (report.get("code_analysis") or {}).get("findings")
    binaries = report.get("binary_analysis")
    if not isinstance(high, list) or not code or not binaries:
        raise RuntimeError("the report lacks appsec, code or binary analysis")
    logs = report.get("logs")
    if not logs:
        raise RuntimeError("the report lacks its scan log")
    for entry in logs:
        # A decompile that timed out or failed still returns a normal report,
        # with code findings for whatever Java it had written by then.
        if entry["status"].startswith(JADX_FAILURES):
            raise RuntimeError(entry["status"])
    missing = {lib.path for lib in libs} - {binary["name"] for binary in binaries}
    if missing:
        raise RuntimeError(
            f"MobSF did not analyse {len(missing)} libraries: "
            f"{', '.join(sorted(missing))}"
        )
    found = {f"{item['section']}: {item['title']}" for item in high}
    for binary in binaries:
        for check, result in binary.items():
            if isinstance(result, dict) and result.get("severity") == "high":
                found.add(f"binary: {check} in {binary['name']}")
    return found


def render_findings(
    new: set[str], old: set[str], baseline_tag: str, tag: str
) -> str:
    """Markdown for the job summary and the ``findings.md`` artifact."""
    lines = [f"## MobSF high-severity findings: {baseline_tag} -> {tag}", ""]
    lines.append(f"### New, these stop the release ({len(new)})")
    lines += ["", *(f"- {finding}" for finding in sorted(new))]
    lines += ["", f"### Also in {baseline_tag}, reported only ({len(old)})"]
    lines += ["", *(f"- {finding}" for finding in sorted(old))]
    return "\n".join(lines) + "\n"


def scan_apk(client: MobSF, apk: Path, libs: list[NativeLib]) -> set[str]:
    checksum = client.upload(apk)
    print(f"{apk.name}: uploaded as {checksum}")
    client.scan(checksum)
    return high_findings(json.loads(client.report_json(checksum)), libs)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Fail a release APK that has a new high-severity MobSF finding."
    )
    parser.add_argument("--apk", required=True, type=Path, help="APK to judge")
    parser.add_argument(
        "--baseline-apk", required=True, type=Path, help="last release's APK"
    )
    parser.add_argument("--out-dir", required=True, type=Path, help="writes reports here")
    parser.add_argument(
        "--url", default=os.environ.get("MOBSF_URL", DEFAULT_URL), help="MobSF base URL"
    )
    parser.add_argument(
        "--api-key",
        default=os.environ.get("MOBSF_API_KEY", ""),
        help="MobSF API key (or set MOBSF_API_KEY)",
    )
    parser.add_argument("--tag", default="this release", help="tag being released")
    parser.add_argument(
        "--baseline-tag", default="the last release", help="tag of the baseline APK"
    )
    args = parser.parse_args(argv)

    if not args.api_key:
        print("error: no API key; pass --api-key or set MOBSF_API_KEY", file=sys.stderr)
        return 64
    args.out_dir.mkdir(parents=True, exist_ok=True)

    inventories = []
    for apk in (args.baseline_apk, args.apk):
        try:
            inventories.append(read_native_libs(apk))
        except (zipfile.BadZipFile, OSError) as error:
            print(f"error: {apk} is not a readable APK: {error}", file=sys.stderr)
            return 2
    before, after = inventories
    write_inventory(after, args.out_dir / "native-libs.json")
    diff = render_diff(diff_inventories(before, after), args.baseline_tag, args.tag)
    (args.out_dir / "native-libs-diff.md").write_text(diff, encoding="utf-8")
    _summary(diff)

    client = MobSF(args.url, args.api_key)
    try:
        previous = scan_apk(client, args.baseline_apk, before)
        current = scan_apk(client, args.apk, after)
    except (RuntimeError, ValueError, KeyError, AttributeError, TypeError) as error:
        print(f"error: MobSF scan failed: {error}", file=sys.stderr)
        return 1

    new = current - previous
    report = render_findings(new, current & previous, args.baseline_tag, args.tag)
    (args.out_dir / "findings.md").write_text(report, encoding="utf-8")
    _summary(report)
    if new:
        print(f"::error::{len(new)} high-severity finding(s) that {args.baseline_tag} "
              "does not have; the release is stopped.")
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
