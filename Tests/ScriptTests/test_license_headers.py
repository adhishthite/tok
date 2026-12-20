# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

import importlib.util
import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "license_headers",
    Path(__file__).resolve().parents[2] / "Scripts/license_headers.py",
)
license_headers = importlib.util.module_from_spec(spec)
spec.loader.exec_module(license_headers)

SWIFT_HEADER = (
    "// Copyright 2026 Adhish Thite\n// SPDX-License-Identifier: Apache-2.0\n\n"
)
HASH_HEADER = "# Copyright 2026 Adhish Thite\n# SPDX-License-Identifier: Apache-2.0\n\n"


def _git(repo: Path, *args: str) -> None:
    subprocess.run(
        ["git", *args],
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
        timeout=10,
    )


class LicenseHeaderTests(unittest.TestCase):
    def test_swift_header_precedes_imports(self):
        result = license_headers.with_header("import Foundation\n", ".swift")
        self.assertEqual(result, SWIFT_HEADER + "import Foundation\n")

    def test_header_follows_shebang(self):
        source = '#!/usr/bin/env python3\n"""Doc."""\n'
        result = license_headers.with_header(source, ".py")
        self.assertEqual(
            result, '#!/usr/bin/env python3\n' + HASH_HEADER + '"""Doc."""\n'
        )
        self.assertTrue(license_headers.has_header(result, ".py"))

    def test_adding_twice_is_unchanged(self):
        once = license_headers.with_header("#!/bin/bash\nset -e\n", ".sh")
        self.assertEqual(license_headers.with_header(once, ".sh"), once)

    def test_wrong_comment_style_is_missing(self):
        self.assertFalse(license_headers.has_header(HASH_HEADER, ".swift"))

    def test_default_check_and_write_only_touch_tracked_regular_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _git(root, "init")
            tracked = root / "tracked.py"
            spaced = root / "with space.py"
            untracked = root / "untracked.py"
            target = root / "target.py"
            link = root / "link.py"
            tracked.write_text("print('tracked')\n", encoding="utf-8")
            spaced.write_text("print('spaced')\n", encoding="utf-8")
            untracked.write_text("print('untracked')\n", encoding="utf-8")
            target.write_text("print('target')\n", encoding="utf-8")
            link.symlink_to(target)
            _git(root, "add", "tracked.py", "with space.py", "link.py")

            with mock.patch.object(license_headers, "ROOT", root):
                self.assertEqual(
                    set(license_headers.tracked_files()),
                    {tracked, spaced},
                )
                stderr = io.StringIO()
                with redirect_stderr(stderr):
                    self.assertEqual(license_headers.main(["--check"]), 1)
                self.assertIn("tracked.py", stderr.getvalue())
                self.assertIn("with space.py", stderr.getvalue())
                self.assertNotIn("untracked.py", stderr.getvalue())
                self.assertNotIn("target.py", stderr.getvalue())
                self.assertNotIn("link.py", stderr.getvalue())

                stdout = io.StringIO()
                with redirect_stdout(stdout):
                    self.assertEqual(license_headers.main(["--write"]), 0)
                self.assertTrue(
                    license_headers.has_header(tracked.read_text(encoding="utf-8"), ".py")
                )
                self.assertTrue(
                    license_headers.has_header(spaced.read_text(encoding="utf-8"), ".py")
                )
                self.assertEqual(
                    untracked.read_text(encoding="utf-8"), "print('untracked')\n"
                )
                self.assertEqual(target.read_text(encoding="utf-8"), "print('target')\n")

                stdout = io.StringIO()
                with redirect_stdout(stdout):
                    self.assertEqual(license_headers.main(["--check"]), 0)
                self.assertIn(
                    "PASS: every tracked source file has the license header.",
                    stdout.getvalue(),
                )

    def test_include_untracked_checks_and_writes_untracked_regular_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _git(root, "init")
            (root / ".gitignore").write_text("ignored.py\n", encoding="utf-8")
            tracked = root / "tracked.py"
            untracked = root / "untracked.py"
            ignored = root / "ignored.py"
            target = root / "target.py"
            link = root / "link.py"
            tracked.write_text(HASH_HEADER + "print('tracked')\n", encoding="utf-8")
            untracked.write_text("print('untracked')\n", encoding="utf-8")
            ignored.write_text("print('ignored')\n", encoding="utf-8")
            target.write_text("print('target')\n", encoding="utf-8")
            link.symlink_to(target)
            _git(root, "add", ".gitignore", "tracked.py", "link.py")

            with mock.patch.object(license_headers, "ROOT", root):
                stderr = io.StringIO()
                with redirect_stderr(stderr):
                    self.assertEqual(
                        license_headers.main(["--check", "--include-untracked"]), 1
                    )
                self.assertIn("untracked.py", stderr.getvalue())
                self.assertIn("target.py", stderr.getvalue())
                self.assertNotIn("ignored.py", stderr.getvalue())
                self.assertNotIn("link.py", stderr.getvalue())

                stdout = io.StringIO()
                with redirect_stdout(stdout):
                    self.assertEqual(
                        license_headers.main(["--write", "--include-untracked"]), 0
                    )
                self.assertTrue(
                    license_headers.has_header(
                        untracked.read_text(encoding="utf-8"), ".py"
                    )
                )
                self.assertTrue(
                    license_headers.has_header(target.read_text(encoding="utf-8"), ".py")
                )
                self.assertEqual(ignored.read_text(encoding="utf-8"), "print('ignored')\n")

                stdout = io.StringIO()
                with redirect_stdout(stdout):
                    self.assertEqual(
                        license_headers.main(["--check", "--include-untracked"]), 0
                    )

    def test_rejects_conflicting_and_unknown_flags(self):
        for args in (["--check", "--write"], ["--check", "--check"], ["--bogus"]):
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                self.assertEqual(license_headers.main(args), 2)


if __name__ == "__main__":
    unittest.main()
