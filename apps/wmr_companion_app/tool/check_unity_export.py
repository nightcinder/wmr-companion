#!/usr/bin/env python3
"""Host-side content check for the pinned unified Unity UaaL export.

The release job takes one 258 MB `unityLibrary.zip` from the private
nightcinder/viture-sdk repository and builds the signed unified APK from it. The
SHA-256 pin proves the bytes are the approved ones, but a version or digest
edited by mistake can still point at an
older export that builds a different app. This check refuses such a zip before
the 120-minute release build:

  - it is a UaaL export with exactly one libunity.so;
  - both vendor runtimes are present (VITURE and XREAL, native libs and Unity
    subsystem manifests);
  - the IL2CPP metadata carries the ONY-612 stereo path: WmrStereoCameraRig,
    StereoStage, StereoMode, its three stage names and its three stereo modes;
  - the metadata carries the unified dispatch types (WmrTrackingUnifiedBridge,
    VendorLoaderGate, VendorRelayDispatch), so an export that still ships the
    separate vendor relays cannot pass;
  - the metadata carries the ONY-802 displayless hand path
    (DisplaylessHandTracking), so an export built before the Vulkan crash fix
    is rejected even when everything else matches;
  - the metadata carries the ONY-840 hand-only UaaL gate (`_embeddedUaaL`,
    `NeedsVitureHandOnly`), so an export built before it still starts VITURE's
    display provider and is rejected;
  - the metadata carries the ONY-856 input start
    (`VITURE input subsystem did not start`), so an export built before it
    leaves `Camera.main` at (0,0,0) and is rejected;
  - StereoMode no longer emits `mono`, so an export built from the mono source
    is rejected even if the rest matches.

`unity-export-1.0` (the ONY-354 export) predates the rig and fails on the stage
names; `unity-export-1.1` predates the ONY-802 hand path and fails on
`DisplaylessHandTracking`; `unity-export-1.2` predates the ONY-840 hand-only
gate and `unity-export-1.3` predates the ONY-856 input start; the pinned
`unity-export-1.4` passes. The script reads only the zip central directory plus
`global-metadata.dat`, so it costs seconds.

    python3 tool/check_unity_export.py path/to/unityLibrary.zip

Exit codes: 0 = all checks pass, 1 = a required check failed, 64 = bad usage.
"""

from __future__ import annotations

import json
import struct
import sys
import zipfile
from pathlib import Path

# The vendor manifest names/versions are the same contract the built APK is
# checked against, so reuse them rather than keeping a second copy in sync.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_unified_apk import REQUIRED_STEREO_LITERALS, UNITY_SUBSYSTEMS  # noqa: E402

EXPORT_ROOT = "unityLibrary"
METADATA_PATH = f"{EXPORT_ROOT}/src/main/assets/bin/Data/Managed/Metadata/global-metadata.dat"

# The export's own layout, before install_unity_export.sh flattens the paths.
REQUIRED_FILES = {
    f"{EXPORT_ROOT}/build.gradle",
    f"{EXPORT_ROOT}/src/main/jniLibs/arm64-v8a/libunity.so",
    f"{EXPORT_ROOT}/src/main/jniLibs/arm64-v8a/libXREALXRPlugin.so",
    f"{EXPORT_ROOT}/libs/VitureUnityXR.aar",
    f"{EXPORT_ROOT}/libs/nr_loader.aar",
    f"{EXPORT_ROOT}/libs/nr_common.aar",
}
# ONY-612's scene scripts and the wire names Kotlin reads back. A pre-ONY-612
# export carries none of them; requiring the modes also rejects one built from
# the mono StereoMode source.
REQUIRED_METADATA = (
    "WmrStereoCameraRig",
    "StereoStage",
    "StereoMode",
    *REQUIRED_STEREO_LITERALS,
    "multiPass",
    "singlePass",
    "singlePassInstanced",
    # The unified relay replaced the per-vendor Unity scenes. An export that
    # still carries only the old vendor bridges must not pass the release gate.
    "WmrTrackingUnifiedBridge",
    "VendorLoaderGate",
    "VendorRelayDispatch",
    # ONY-802: a Vulkan player starts the hand subsystem without the display
    # one. An export built before that fix has no such member and would crash
    # on the Neckband, so a stale unityLibrary must not pass the release gate.
    "DisplaylessHandTracking",
    # ONY-840: in embedded UaaL the bridge is always hand-only, and the flag is
    # what selects that path. An export built before it still starts VITURE's
    # display provider, which takes over the Flutter host activity.
    "_embeddedUaaL",
    "NeedsVitureHandOnly",
    # ONY-856: without the XR input subsystem the displayless VITURE session
    # starts hand tracking but never feeds 6DoF head pose, so Camera.main stays
    # at (0,0,0) and the app locks to 0DoF. The literal is the gate's own
    # failure message; an export built before the input start lacks it.
    "VITURE input subsystem did not start",
)
# IL2CPP keeps C# string literals in a delimiter-free `stringLiteralData` blob,
# indexed by an `Il2CppStringLiteral` table of (length, dataIndex) pairs. The
# ONY-612 source has no `mono` literal; an export built from the mono StereoMode
# source still carries it, so reject any literal whose bytes are exactly `mono`.
METADATA_SANITY = 0xFAB11BAF
STRING_LITERAL_ENTRY = 8  # uint32 length + uint32 dataIndex
MONO_LITERAL = b"mono"


def fail(message: str) -> None:
    print(f"FAIL: {message}")


def check_subsystems(archive: zipfile.ZipFile, names: set[str]) -> int:
    failures = 0
    for apk_path, (plugin_name, version) in UNITY_SUBSYSTEMS.items():
        path = f"{EXPORT_ROOT}/src/main/{apk_path}"
        if path not in names:
            fail(f"missing Unity subsystem: {path}")
            failures += 1
            continue
        manifest = json.loads(archive.read(path))
        if manifest.get("name") != plugin_name or manifest.get("version") != version:
            fail(f"unexpected subsystem {path}: {manifest.get('name')} {manifest.get('version')}")
            failures += 1
        else:
            print(f"PASS Unity: {plugin_name} {version}")
    return failures


def string_literals(metadata: bytes) -> set[bytes]:
    """Return the C# string literals recorded in global-metadata.dat.

    The header starts with sanity/version, then byte offset/size pairs; the
    first pair is the `Il2CppStringLiteral` table, the second its data blob.
    """
    if len(metadata) < 24:
        raise ValueError("metadata is too short for a global-metadata header")
    sanity, version = struct.unpack_from("<II", metadata, 0)
    if sanity != METADATA_SANITY:
        raise ValueError(f"bad metadata magic 0x{sanity:08x} (version {version})")
    offset, size, data_offset, data_size = struct.unpack_from("<IIII", metadata, 8)
    if offset + size > len(metadata) or data_offset + data_size > len(metadata):
        raise ValueError("the string literal table is outside the metadata")
    if size % STRING_LITERAL_ENTRY:
        raise ValueError(
            f"string literal table size {size} is not a multiple of {STRING_LITERAL_ENTRY}"
        )
    literals: set[bytes] = set()
    for index in range(size // STRING_LITERAL_ENTRY):
        length, data_index = struct.unpack_from(
            "<II", metadata, offset + index * STRING_LITERAL_ENTRY
        )
        end = data_index + length
        if end > data_size:
            raise ValueError("a string literal points outside the literal data")
        literals.add(metadata[data_offset + data_index : data_offset + end])
    return literals


def check_metadata(archive: zipfile.ZipFile, names: set[str]) -> int:
    if METADATA_PATH not in names:
        fail(f"missing IL2CPP metadata: {METADATA_PATH}")
        return 1
    metadata = archive.read(METADATA_PATH)
    missing = [name for name in REQUIRED_METADATA if name.encode() not in metadata]
    if missing:
        fail(
            "IL2CPP metadata is stale, missing the stereo, unified dispatch "
            f"or displayless hand path, the ONY-840 hand-only UaaL gate or the "
            f"ONY-856 input start: {missing}"
        )
        return 1
    print(
        "PASS metadata: stereo rig, unified dispatch, displayless hand path, "
        "hand-only UaaL gate, input start"
    )
    try:
        literals = string_literals(metadata)
    except ValueError as exc:
        fail(f"cannot read the IL2CPP string literal table: {exc}")
        return 1
    if MONO_LITERAL in literals:
        fail("IL2CPP metadata still emits the `mono` stereo mode")
        return 1
    print("PASS mono: no `mono` stereo mode literal")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 64
    zip_path = Path(argv[1])
    if not zip_path.is_file():
        print(f"FAIL: not found: {zip_path}", file=sys.stderr)
        return 64

    print(f"Export: {zip_path.name} ({zip_path.stat().st_size} bytes)")
    failures = 0
    with zipfile.ZipFile(zip_path) as archive:
        names = set(archive.namelist())

        missing = REQUIRED_FILES - names
        if missing:
            fail(f"missing export content: {sorted(missing)}")
            failures += 1
        else:
            print("PASS export: both vendor runtimes, native libs and build.gradle")

        libunity = [name for name in names if name.endswith("/libunity.so")]
        if len(libunity) != 1:
            fail(f"expected exactly one libunity.so, found {len(libunity)}: {sorted(libunity)}")
            failures += 1

        failures += check_subsystems(archive, names)
        failures += check_metadata(archive, names)

    print("RESULT:", "PASS" if failures == 0 else f"FAIL ({failures} check(s))")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
