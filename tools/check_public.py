#!/usr/bin/env python3
"""Reject private data in this public repository.

Usage:
  python3 tools/check_public.py [path ...]     (default: every git-tracked file)

Fails on private IPv4 addresses (except the RFC 5737 documentation ranges, loopback and CIDR network
ranges), personal home paths and credential-looking strings. Binary files are skipped; UTF-16 text is
decoded and scanned. The exit status is 1 on any finding and 2 on scanner/git error.
"""
import argparse
import ipaddress
import os
import re
import subprocess
import sys

BINARY_SUFFIXES = (
    ".c4z", ".zip", ".png", ".jpg", ".jpeg", ".gif", ".ico", ".webp", ".pdf", ".gz", ".tgz", ".pyc", ".woff",
    ".woff2", ".ttf", ".otf", ".mp3", ".mp4",
)
PRIVATE_IP = re.compile(
    r"\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|"
    r"172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b"
)
CIDR_SUFFIX = re.compile(r"/(\d{1,2})(?![0-9A-Za-z_/-]|\.[0-9A-Za-z])")
DOC_IP_PREFIXES = ("192.0.2.", "198.51.100.", "203.0.113.", "127.", "0.0.0.0")
# Separators may be escaped any number of times (`\\`, `\\\\`, `\/`), and the colon may be escaped
# too (`C\:\\` in Java .properties files).
WINDOWS_HOME = re.compile(
    r"\b[A-Za-z]\\*:(?:\\+/?|/)Users(?:\\+/?|/)([A-Za-z0-9_][A-Za-z0-9._-]*)",
    re.IGNORECASE,
)
# The same Windows home as Git Bash (/c/...), WSL (/mnt/c/...) and Cygwin (/cygdrive/c/...) write it.
MOUNTED_HOME = re.compile(
    r"(?<![A-Za-z0-9_.)}~-])(?:/mnt|/cygdrive)?/[A-Za-z]/Users/([A-Za-z0-9_][A-Za-z0-9._-]*)",
    re.IGNORECASE,
)
UNIX_HOME = re.compile(
    r"(?:/home|(?<![A-Za-z0-9_.)}~-])/Users)/([A-Za-z0-9_][A-Za-z0-9._-]*)"
)
ROOT_HOME = re.compile(r"(?<![A-Za-z0-9_.)}~-])/root(?:/[A-Za-z0-9._-]+|(?![A-Za-z0-9_.-]))")
ALLOWED_USERS = {"user", "users", "example", "runner", "public"}
TOKEN = re.compile(
    r"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|pcp_board_[A-Za-z0-9]{20,}|"
    r"sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16})\b|-----BEGIN [A-Z ]*PRIVATE KEY-----"
)


def text_encoding(path, data):
    """Return the encoding to scan a file with, or None for a binary file."""
    if path.lower().endswith(BINARY_SUFFIXES):
        return None
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return "utf-16"
    sample = data[:8192]
    if b"\x00" not in sample:
        return "utf-8"
    # UTF-16 without a byte order mark: mostly-ASCII text has its NULs on one byte of each pair only.
    half = len(sample) // 2
    even, odd = sample[0::2].count(0), sample[1::2].count(0)
    for encoding, high, low in (("utf-16-le", odd, even), ("utf-16-be", even, odd)):
        if high > 0 and high >= 0.2 * half and low <= 0.05 * half:
            return encoding
    return None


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


def scan_text(text):
    """Yield (line number, kind, matched text) for private data in one file's text."""
    for lineno, line in enumerate(text.splitlines(), 1):
        for m in PRIVATE_IP.finditer(line):
            ip = m.group(0)
            if ip.startswith(DOC_IP_PREFIXES):
                continue
            if _is_cidr_network(line, m):
                continue
            yield lineno, "private IPv4 address", ip
        win_spans = []
        for pattern in (WINDOWS_HOME, MOUNTED_HOME):
            for m in pattern.finditer(line):
                win_spans.append(m.span())
                if m.group(1).lower() not in ALLOWED_USERS:
                    yield lineno, "personal Windows home path", m.group(0)
        for m in UNIX_HOME.finditer(line):
            if any(ws <= m.start() and m.end() <= we for ws, we in win_spans):
                continue
            if m.group(1).lower() not in ALLOWED_USERS:
                yield lineno, "personal home path", m.group(0)
        for m in ROOT_HOME.finditer(line):
            # Skip XML/HTML closing tags like </root>.
            if (
                m.group(0) == "/" + "root"
                and m.start() > 0
                and line[m.start() - 1] == "<"
                and line[m.end():m.end() + 1] == ">"
            ):
                continue
            yield lineno, "personal home path", m.group(0)
        for m in TOKEN.finditer(line):
            yield lineno, "credential-like token", m.group(0)[:8] + "..."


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


def scan_paths(paths):
    findings = []
    for path in paths:
        if not os.path.isfile(path):
            continue
        with open(path, "rb") as fh:
            data = fh.read()
        encoding = text_encoding(path, data)
        if encoding is None:
            continue
        for lineno, kind, text in scan_text(data.decode(encoding, "replace")):
            findings.append((path, lineno, kind, text))
    return findings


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
