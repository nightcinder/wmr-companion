#!/usr/bin/env python3
"""Print the tag of the last published release before a ref.

The release gate compares a new APK with this one, and the release notes start
there. A tag whose release was
stopped has no APK on GitHub, so it is passed over: taking it as the baseline
would leave nothing to compare with. Only stable ``vX.Y.Z`` tags reachable from
the ref count, as in ``release_notes.previous_tag``.

    python3 tool/release_baseline.py v0.3.27

Exit codes: 0 = printed a tag; 1 = no such release, or GitHub did not answer.
"""

from __future__ import annotations

import json
import subprocess
import sys

APK_SUFFIX = "-unified-arm64-v8a.apk"


def stable_tags(ref: str) -> list[str]:
    """Stable version tags reachable from ``ref``, newest first, without it."""
    output = subprocess.run(
        ["git", "tag", "--merged", ref, "--sort=-v:refname", "--list", "v[0-9]*"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return [tag for tag in output.split() if "-" not in tag and tag != ref]


def has_published_apk(tag: str) -> bool:
    """Whether ``tag`` has a release, not a draft, with the unified APK."""
    completed = subprocess.run(
        ["gh", "release", "view", tag, "--json", "assets,isDraft"],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        # An outage must not read as "no release": that would move the
        # baseline back without anyone seeing it.
        if "release not found" in completed.stderr.lower():
            return False
        raise SystemExit(f"could not read the release {tag}: {completed.stderr.strip()}")
    release = json.loads(completed.stdout)
    return not release["isDraft"] and any(
        asset["name"].endswith(APK_SUFFIX) for asset in release["assets"]
    )


def baseline(ref: str) -> str:
    for tag in stable_tags(ref):
        if has_published_apk(tag):
            return tag
    raise SystemExit(f"no published release with a unified APK before {ref}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: release_baseline.py <ref>")
    print(baseline(sys.argv[1]))
