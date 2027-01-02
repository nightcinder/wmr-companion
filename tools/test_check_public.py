"""Regression tests for tools/check_public.py.

Run: python3 -m unittest -v tools/test_check_public.py
"""
import codecs
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import check_public  # noqa: E402
from check_public import scan_text  # noqa: E402


def kinds(text):
    return [kind for _, kind, _ in scan_text(text)]


class PublicDataTests(unittest.TestCase):
    def test_private_ipv4_fails(self):
        # Split literals so this test file does not itself trip the repo scan.
        self.assertIn("private IPv4 address", kinds("host 192.168." + "1.20"))
        self.assertIn("private IPv4 address", kinds("host 10.1." + "2.3"))
        self.assertIn("private IPv4 address", kinds("host 172.20." + "0.9"))

    def test_private_ipv4_url_fails(self):
        cases = [
            "http://10.0." + "0.5/wmr",
            "ws://10.0." + "0.5/wmr",
            "http://192.168." + "1.20/path",
            "http://192.168." + "1.0/24",
            "https://user@10.0." + "0.0/8",
            "192.168." + "1.0/path",
            "192.168." + "1.0/24/api",
        ]
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertIn("private IPv4 address", kinds(sample))

    def test_private_ipv4_host_prefix_fails(self):
        cases = [
            "10.1." + "2.3/24",
            "inet 192.168." + "7.42/24",
            "host 192.168." + "7.42/32",
            "host 192.168." + "1.0/32",
        ]
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertIn("private IPv4 address", kinds(sample))

    def test_documentation_and_loopback_pass(self):
        self.assertEqual(kinds("host 192.0.2.10"), [])
        self.assertEqual(kinds("host 198.51.100.20"), [])
        self.assertEqual(kinds("host 127.0.0.1"), [])
        self.assertEqual(kinds("network 10.0.0.0/8"), [])
        self.assertEqual(kinds("network 192.168.1.0/24"), [])
        self.assertEqual(kinds("subnet 172.16.0.0/12."), [])

    def test_personal_paths_fail(self):
        unix_cases = (
            "/home/" + "alice/config.json",
            "/var/home/" + "alice/x",
            "/export/home/" + "bob",
            "/mnt/data/home/" + "alice",
            "~/home/" + "alice",
        )
        for sample in unix_cases:
            with self.subTest(sample=sample):
                self.assertIn("personal home path", kinds(sample))
        self.assertIn("personal Windows home path", kinds(r"C:\Users" + r"\Alice\file.txt"))

    def test_forward_slash_windows_home_fails(self):
        self.assertEqual(
            kinds("C:/Users" + "/Alice/file.txt"),
            ["personal Windows home path"],
        )

    def test_git_bash_wsl_and_cygwin_windows_home_fails(self):
        # Split literals so this test file does not itself trip the repo scan.
        cases = (
            "/c/Users" + "/alice/file.txt",
            "cd /D/users" + "/alice",
            "/mnt/c/Users" + "/alice/file.txt",
            "/cygdrive/c/Users" + "/alice",
            "file:///c/Users" + "/alice",
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertEqual(kinds(sample), ["personal Windows home path"])

    def test_escaped_windows_home_fails(self):
        bs = "\\"
        cases = (
            bs.join(("C:", "", "Users", "", "alice")),  # JSON or source string
            bs.join(("C:", "", "", "", "Users", "", "", "", "alice")),  # escaped twice
            "C:" + bs + "/Users" + bs + "/alice",  # JSON with escaped slashes
            "sdk.dir=C" + bs + ":" + bs * 2 + "Users" + bs * 2 + "alice",  # .properties
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertEqual(kinds(sample), ["personal Windows home path"])

    def test_wrapped_windows_home_fails(self):
        bs = "\\"
        cases = (
            bs + "/c" + bs + "/Users" + bs + "/alice",  # JSON-escaped slashes
            bs + "/mnt" + bs + "/c" + bs + "/Users" + bs + "/alice",
            "-I/c/Users" + "/alice/inc",
            "-L/mnt/c/Users" + "/alice/lib",
            "-LC:" + bs + "Users" + bs + "alice" + bs + "lib",
            "-IC:" + bs * 2 + "Users" + bs * 2 + "alice",
            "a" + bs + "nC:" + bs * 2 + "Users" + bs * 2 + "alice",
            "a" + bs + "n/mnt/c/Users" + "/alice",
            "/host_mnt/c/Users" + "/alice",
            "/mnt/host/c/Users" + "/alice",
            "/run/desktop/mnt/host/c/Users" + "/alice",
            bs * 2 + "pc" + bs + "C$" + bs + "Users" + bs + "alice",
            "file:///c%3A/Users" + "/alice",
            "C%3A%5CUsers" + "%5Calice",
            "%2Fc%2FUsers" + "%2Falice",
            "/mnt/c/Users" + "/Øyvind",
            "C:" + bs + "Users" + bs + "Øyvind",
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertEqual(kinds(sample), ["personal Windows home path"])

    def test_matches_that_decoding_would_break_still_fail(self):
        self.assertEqual(kinds("host=%10." + "0.0.5"), ["private IPv4 address"])
        self.assertEqual(kinds("C:" + "\\Users\\tj: x"), ["personal Windows home path"])

    def test_wrapped_unix_home_fails(self):
        bs = "\\"
        cases = (
            bs + "/Users" + bs + "/alice",
            bs + "/home" + bs + "/alice",
            "a" + bs + "t/Users" + "/alice",
            "-I/Users" + "/alice/inc",
            "/home/" + "Øyvind",
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertEqual(kinds(sample), ["personal home path"])

    def test_utf16_with_zero_low_bytes_is_scanned(self):
        # U+2500 has a zero low byte, so NULs fall on both bytes of each pair.
        text = "─" * 200 + "\n/home/" + "alice\n"
        with tempfile.TemporaryDirectory() as tmp:
            for encoding in ("utf-16-le", "utf-16-be"):
                with self.subTest(encoding=encoding):
                    path = os.path.join(tmp, encoding + ".log")
                    with open(path, "wb") as fh:
                        fh.write(text.encode(encoding))
                    self.assertEqual(
                        [(line, kind) for _, line, kind, _ in check_public.scan_paths([path])],
                        [(2, "personal home path")],
                    )

    def test_utf16_files_are_scanned(self):
        text = "log\r\nC:" + "\\Users" + "\\alice\\file.txt\r\n"
        cases = {
            "le-bom": codecs.BOM_UTF16_LE + text.encode("utf-16-le"),
            "be-bom": codecs.BOM_UTF16_BE + text.encode("utf-16-be"),
            "le": text.encode("utf-16-le"),
            "be": text.encode("utf-16-be"),
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in cases.items():
                with self.subTest(name=name):
                    path = os.path.join(tmp, name + ".txt")
                    with open(path, "wb") as fh:
                        fh.write(data)
                    self.assertEqual(
                        [(line, kind) for _, line, kind, _ in check_public.scan_paths([path])],
                        [(2, "personal Windows home path")],
                    )

    def test_text_in_files_with_nul_bytes_is_scanned(self):
        path = "C:" + "\\Users\\alice"
        cases = {
            "stray-nul": b"\x00\n" + path.encode(),
            "appended-even": b"log!\n" + b" " + path.encode("utf-16-le"),
            "appended-odd": b"log\n\n" + b"" + path.encode("utf-16-le"),
            "then-utf8": codecs.BOM_UTF16_LE + "log\n".encode("utf-16-le") + path.encode(),
            "utf32-bom": codecs.BOM_UTF32_LE + path.encode("utf-32-le"),
            "utf32-be": path.encode("utf-32-be"),
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in cases.items():
                with self.subTest(name=name):
                    target = os.path.join(tmp, name)
                    with open(target, "wb") as fh:
                        fh.write(data)
                    self.assertEqual(
                        [kind for _, _, kind, _ in check_public.scan_paths([target])],
                        ["personal Windows home path"],
                    )

    def test_binary_suffix_is_still_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = os.path.join(tmp, "image.png")
            with open(target, "wb") as fh:
                fh.write(("/home/" + "alice").encode())
            self.assertEqual(check_public.scan_paths([target]), [])

    def test_symlink_target_is_scanned(self):
        with tempfile.TemporaryDirectory() as tmp:
            link = os.path.join(tmp, "link")
            os.symlink("/home/" + "alice/missing", link)
            self.assertEqual(
                [kind for _, _, kind, _ in check_public.scan_paths([link])],
                ["personal home path"],
            )

    def test_wsl_share_home_fails(self):
        bs = "\\"
        for host in ("wsl$", "wsl.localhost"):
            sample = bs.join(("", "", host, "Ubuntu", "home", "alice"))
            with self.subTest(host=host):
                self.assertEqual(kinds(sample), ["personal Windows home path"])

    def test_wsl_share_root_home_and_escaped_dollar_fail(self):
        bs = "\\"
        cases = (
            bs.join(("", "", "wsl$", "Ubuntu", "root", ".ssh")),
            "//wsl.localhost/Ubuntu/" + "root/.ssh",
            bs.join(("", "", "wsl$", "Ubuntu", "root.")),
            bs.join(("", "", "", "", "wsl" + bs + "$", "Ubuntu", "home", "alice")),
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertEqual(kinds(sample), ["personal Windows home path"])
        self.assertEqual(kinds(bs.join(("", "", "wsl$", "Ubuntu", "rootfs"))), [])

    def test_utf32_appended_at_any_offset_is_scanned(self):
        text = "C:" + "\\Users\\alice"
        with tempfile.TemporaryDirectory() as tmp:
            for encoding in ("utf-32-le", "utf-32-be"):
                for prefix in (b"log\n", b"log\n ", b"log\n  ", b"log\n   "):
                    with self.subTest(encoding=encoding, prefix=prefix):
                        path = os.path.join(tmp, "mixed.log")
                        with open(path, "wb") as fh:
                            fh.write(prefix + text.encode(encoding))
                        self.assertEqual(
                            [kind for _, _, kind, _ in check_public.scan_paths([path])],
                            ["personal Windows home path"],
                        )

    def test_allowed_name_at_end_of_a_wide_file_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            for encoding in ("utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be"):
                with self.subTest(encoding=encoding):
                    path = os.path.join(tmp, "wide.log")
                    with open(path, "wb") as fh:
                        fh.write("/home/runner".encode(encoding))
                    self.assertEqual(check_public.scan_paths([path]), [])

    def test_wide_name_ending_in_0a_or_0d_byte_still_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            for ch in ("\u0a72", "\u0d72"):
                for encoding in ("utf-16-le", "utf-32-le"):
                    with self.subTest(encoding=encoding, ch=repr(ch)):
                        path = os.path.join(tmp, "wide.log")
                        with open(path, "wb") as fh:
                            fh.write(("/home/" + "use" + ch).encode(encoding))
                        self.assertEqual(
                            [kind for _, _, kind, _ in check_public.scan_paths([path])],
                            ["personal home path"],
                        )

    def test_data_right_after_another_script_fails(self):
        self.assertEqual(kinds("路径C:" + "\\Users\\alice"), ["personal Windows home path"])
        self.assertEqual(kinds("地址10.0." + "0.5"), ["private IPv4 address"])
        self.assertEqual(kinds("密钥ghp_" + "a" * 30), ["credential-like token"])

    def test_repeats_on_one_line_all_count(self):
        ip = "10.0." + "0.5"
        self.assertEqual(kinds(ip + " " + ip), ["private IPv4 address"] * 2)

    def test_macos_home_fails(self):
        self.assertIn("personal home path", kinds("/Users/" + "alice/config.json"))

    def test_root_home_fails(self):
        cases = (
            "/" + "root/.ssh/id_rsa",
            "cd /" + "root",
            'homePath = "/' + 'root"',
            "cat </" + "root",
        )
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertIn("personal home path", kinds(sample))

    def test_placeholder_paths_pass(self):
        self.assertEqual(kinds("/home/user/config.json"), [])
        self.assertEqual(kinds("/home/$USER/config.json"), [])
        self.assertEqual(kinds("/Users/user/config.json"), [])
        self.assertEqual(kinds("/Users/$USER/config.json"), [])
        self.assertEqual(kinds("/Users/<user>/config.json"), [])
        self.assertEqual(kinds("https://api.example.com/Users/alice"), [])
        self.assertEqual(kinds("$HOME/config.json"), [])
        self.assertEqual(kinds(r"C:\Users\<user>\file.txt"), [])
        self.assertEqual(kinds(r"C:\Users\Public\file.txt"), [])
        self.assertEqual(kinds("C:/Users/<user>/file.txt"), [])
        self.assertEqual(kinds("C:/Users/Public/file.txt"), [])
        self.assertEqual(kinds("/c/Users/<user>/file.txt"), [])
        self.assertEqual(kinds("/mnt/c/Users/Public/file.txt"), [])
        self.assertEqual(kinds("https://api.example.com/v/Users/alice"), [])
        self.assertEqual(kinds('ROOT="${BUILD_DIR}/root"'), [])
        self.assertEqual(kinds("root/root"), [])
        self.assertEqual(kinds("/rootfs/etc"), [])
        self.assertEqual(kinds('<root status_code="200"></root>'), [])

    def test_credentials_fail(self):
        self.assertIn("credential-like token", kinds("token ghp_" + "a" * 30))
        self.assertIn("credential-like token", kinds("AKIA" + "A" * 16))
        self.assertIn("credential-like token", kinds("-----BEGIN " + "RSA PRIVATE KEY-----"))

    def test_normal_text_passes(self):
        self.assertEqual(kinds("The bridge listens on port 8788 and returns JSON."), [])

    def test_git_files_fails_closed_on_error_and_empty(self):
        failed = subprocess.CompletedProcess(
            ["git", "ls-files", "-z"],
            128,
            stdout=b"",
            stderr=b"fatal: not a git repository\n",
        )
        with mock.patch.object(check_public.subprocess, "run", return_value=failed):
            with self.assertRaises(RuntimeError):
                check_public.git_files()
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                rc = check_public.main([])
            self.assertEqual(rc, 2)
            self.assertIn("git ls-files", err.getvalue())

        empty = subprocess.CompletedProcess(
            ["git", "ls-files", "-z"],
            0,
            stdout=b"",
            stderr=b"",
        )
        with mock.patch.object(check_public.subprocess, "run", return_value=empty):
            with self.assertRaises(RuntimeError):
                check_public.git_files()
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                rc = check_public.main([])
            self.assertEqual(rc, 2)
            self.assertIn("no tracked files", err.getvalue())

        with mock.patch.object(check_public.subprocess, "run", side_effect=FileNotFoundError("git")):
            with self.assertRaises(RuntimeError):
                check_public.git_files()
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                rc = check_public.main([])
            self.assertEqual(rc, 2)
            self.assertIn("git ls-files", err.getvalue())


if __name__ == "__main__":
    unittest.main()
