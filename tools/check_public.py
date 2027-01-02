#!/usr/bin/env python3
"""Reject private data in this public repository.

Usage:
  python3 tools/check_public.py [path ...]     (default: every git-tracked file)

Fails on private IPv4 addresses (except the RFC 5737 documentation ranges, loopback and CIDR network
ranges), personal home paths and credential-looking strings. Files with a binary suffix are skipped.
Every other file is read as UTF-8, and also as UTF-16 and UTF-32 if it has NUL bytes. The exit status
is 1 on any finding and 2 on scanner/git error.
"""
import argparse
import ipaddress
import os
import re
import subprocess
import sys
from urllib.parse import unquote

BINARY_SUFFIXES = (
    ".c4z", ".zip", ".png", ".jpg", ".jpeg", ".gif", ".ico", ".webp", ".pdf", ".gz", ".tgz", ".pyc", ".woff",
    ".woff2", ".ttf", ".otf", ".mp3", ".mp4",
)
PRIVATE_IP = re.compile(
    r"\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|"
    r"172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b",
    re.ASCII,
)
CIDR_SUFFIX = re.compile(r"/(\d{1,2})(?![0-9A-Za-z_/-]|\.[0-9A-Za-z])")
DOC_IP_PREFIXES = ("192.0.2.", "198.51.100.", "203.0.113.", "127.", "0.0.0.0")
# Backslash separators may be doubled by escaping, the colon may be escaped too (`C\:\\` in Java
# .properties files), and an admin share writes the drive as `C$`.
WINDOWS_HOME = re.compile(
    # Not `\b`: text in other scripts may run straight into the drive letter.
    r"(?<![A-Za-z0-9_])[A-Za-z](?:\\*:|\$)(?:\\+|/)Users(?:\\+|/)(\w[\w.-]*)",
    re.IGNORECASE,
)
# The same Windows home as Git Bash (/c/...), WSL (/mnt/c/...), Cygwin (/cygdrive/c/...) and Docker
# Desktop (/host_mnt/c/..., /run/desktop/mnt/host/c/...) write it.
MOUNTED_HOME = re.compile(
    r"(?<![A-Za-z0-9_.)}~-])(?:(?:/run/desktop)?/mnt(?:/host)?|/host_mnt|/cygdrive)?"
    r"/[A-Za-z]/Users/(\w[\w.-]*)",
    re.IGNORECASE,
)
# A Linux home reached from Windows: \\wsl$\<distro>\home\<name> or \root, also as \\wsl.localhost\...
# A shell string may write the `$` as `\$`. Group 1 is the user's name, or `root`.
WSL_HOME = re.compile(
    r"(?<=[\\/])wsl(?:\\*\$|\.localhost)(?:\\+|/)[^\\/\s]+(?:\\+|/)"
    r"(?:home(?:\\+|/)|(?=root(?![\w-]|\.\w)))(\w[\w-]*(?:\.[\w-]+)*)",
    re.IGNORECASE,
)
UNIX_HOME = re.compile(r"(?:/home|(?<![A-Za-z0-9_.)}~-])/Users)/(\w[\w.-]*)")
# Undone before matching: JSON's `\/`, a written-out `\n`, `\r` or `\t` in front of a path, and the
# compiler flags -I and -L joined to a path.
ESCAPED_SLASH = re.compile(r"\\+/")
ESCAPED_BREAK = re.compile(r"\\+[nrt](?=/|[A-Za-z](?:\\*:|\$))")
PATH_FLAG = re.compile(r"(?<![A-Za-z0-9_])-[IL](?=/|[A-Za-z](?:\\*:|\$))")
ROOT_HOME = re.compile(r"(?<![A-Za-z0-9_.)}~-])/root(?:/[A-Za-z0-9._-]+|(?![A-Za-z0-9_.-]))")
ALLOWED_USERS = {"user", "users", "example", "runner", "public"}
TOKEN = re.compile(
    r"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|pcp_board_[A-Za-z0-9]{20,}|"
    r"sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16})\b|-----BEGIN [A-Z ]*PRIVATE KEY-----",
    re.ASCII,
)


def decodings(data):
    """Yield every reading of a file's bytes that could hold text."""
    yield data.decode("utf-8", "replace")
    if b"\x00" not in data:
        return
    # NULs can mean UTF-16 or UTF-32, also appended to UTF-8 text at an odd offset. Guessing which
    # misses real text, so read them all.
    # Aligned readings come first: a shifted one can lose line breaks, and with them line numbers.
    # Strip trailing raw CR/LF bytes so a raw newline after big-endian data does not merge with the
    # last byte into a stray code unit (e.g. `r` + `\n` -> U+0A72) and turn `runner` into `runneੲ`.
    wide = data.rstrip(b"\r\n")
    for start in (0, 1):
        for encoding in ("utf-16-le", "utf-16-be"):
            chunk = wide[start:]
            # As below: complete a last character, so `runner` is not read as `runne`.
            yield (chunk + b"\0" * (len(chunk) % 2)).decode(encoding, "replace")
    # Every alignment. The padding completes a last character that a shifted start cuts off.
    for start in range(4):
        for encoding in ("utf-32-le", "utf-32-be"):
            yield (wide[start:] + b"\0\0\0").decode(encoding, "replace")


def normalise(line):
    """Undo the encodings that hide a path from the patterns."""
    line = ESCAPED_SLASH.sub("/", unquote(line))
    return PATH_FLAG.sub(" ", ESCAPED_BREAK.sub(" ", line))


def _is_cidr_network(line, match):
    """Return True only for a private IPv4 CIDR network address, never a URL or host."""
    before = line[:match.start()]
    token_before = before.rsplit(None, 1)[-1] if before and not before[-1].isspace() else ""
    if "://" in token_before:
        return False
    suffix = CIDR_SUFFIX.match(line, match.end())
    if not suffix:
        return False
    try:
        net = ipaddress.IPv4Network(f"{match.group(0)}/{suffix.group(1)}", strict=True)
    except ValueError:
        return False
    return net.prefixlen < 32


def scan_line(line):
    """Yield (kind, matched text) for private data in one line, as it is written."""
    for m in PRIVATE_IP.finditer(line):
        ip = m.group(0)
        if ip.startswith(DOC_IP_PREFIXES):
            continue
        if _is_cidr_network(line, m):
            continue
        yield "private IPv4 address", ip
    win_spans = []
    for pattern in (WINDOWS_HOME, MOUNTED_HOME, WSL_HOME):
        for m in pattern.finditer(line):
            win_spans.append(m.span())
            if m.group(1).lower() not in ALLOWED_USERS:
                yield "personal Windows home path", m.group(0)
    for m in UNIX_HOME.finditer(line):
        if any(ws <= m.start() and m.end() <= we for ws, we in win_spans):
            continue
        if m.group(1).lower() not in ALLOWED_USERS:
            yield "personal home path", m.group(0)
    for m in ROOT_HOME.finditer(line):
        # Skip XML/HTML closing tags like </root>.
        if (
            m.group(0) == "/" + "root"
            and m.start() > 0
            and line[m.start() - 1] == "<"
            and line[m.end():m.end() + 1] == ">"
        ):
            continue
        yield "personal home path", m.group(0)
    for m in TOKEN.finditer(line):
        yield "credential-like token", m.group(0)[:8] + "..."


def scan_text(text):
    """Yield (line number, kind, matched text) for private data in one file's text."""
    for lineno, line in enumerate(text.splitlines(), 1):
        # Both forms: undoing an encoding can also break a match (`%10.` or a user named `tj:`).
        found = list(scan_line(line))
        found += [f for f in scan_line(normalise(line)) if f not in found]
        for kind, match in found:
            yield lineno, kind, match


def git_files():
    try:
        r = subprocess.run(["git", "ls-files", "-z"], capture_output=True)
    except OSError as exc:
        raise RuntimeError(f"git ls-files failed: {exc}") from exc
    if r.returncode != 0:
        detail = r.stderr.decode("utf-8", "replace").strip()
        msg = f"git ls-files failed (exit {r.returncode})"
        if detail:
            msg += f": {detail}"
        raise RuntimeError(msg)
    files = [f for f in r.stdout.decode("utf-8", "replace").split("\0") if f]
    if not files:
        raise RuntimeError("git ls-files returned no tracked files")
    return files


def scan_file(path):
    """Return the findings for one path: a symlink's target and a file's content."""
    texts = []
    if os.path.islink(path):
        texts.append(os.readlink(path))  # git publishes the target, even a dangling one
    if os.path.isfile(path) and not path.lower().endswith(BINARY_SUFFIXES):
        with open(path, "rb") as fh:
            texts.extend(decodings(fh.read()))
    found, seen = [], set()
    for text in texts:
        # Two readings can show the same data; repeats within one reading all count.
        new = [f for f in scan_text(text) if f[1:] not in seen]
        found += new
        seen.update(f[1:] for f in new)
    return found


def scan_paths(paths):
    return [(path, *finding) for path in paths for finding in scan_file(path)]


def main(argv=None):
    ap = argparse.ArgumentParser(description="Reject private data in this public repository.")
    ap.add_argument("paths", nargs="*", help="files to scan (default: every git-tracked file)")
    args = ap.parse_args(argv)
    if args.paths:
        paths = args.paths
    else:
        try:
            paths = git_files()
        except RuntimeError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 2
    findings = scan_paths(paths)
    for path, lineno, kind, text in findings:
        print(f"FAIL {path}:{lineno} [S001] {kind}: {text}")
    print(f"{len(findings)} finding(s) in {len(paths)} file(s)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
