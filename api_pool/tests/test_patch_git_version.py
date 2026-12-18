"""Check the archive fallback without requiring an installed SearXNG instance."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "patch_git_version.py"
spec = importlib.util.spec_from_file_location("patch_git_version", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

SOURCE = b"""import os
VERSION_STRING, VERSION_TAG, DOCKER_TAG, GIT_URL, GIT_BRANCH = ["archive"] * 5
try:
    if not frozen:
        raise ImportError
    VERSION_STRING = "frozen"
except ImportError:
    VERSION_STRING, VERSION_TAG, DOCKER_TAG, GIT_URL, GIT_BRANCH = get_information()
"""


class ArchiveVersionTests(unittest.TestCase):
    def test_frozen_git_and_no_git(self):
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            target = repo / "searx" / "version.py"
            target.parent.mkdir()
            for nl in (b"\n", b"\r\n"):
                target.write_bytes(SOURCE.replace(b"\n", nl))
                module.patch(repo)
                fixed = target.read_bytes()
                self.assertNotIn(b"\n", fixed.replace(nl, b""))
                module.patch(repo)
                self.assertEqual(target.read_bytes(), fixed)
                for frozen, git, expected in [(False, None, "archive"), (False, "git", "live"), (True, None, "frozen"), (True, "git", "frozen")]:
                    with self.subTest(frozen=frozen, git=git), patch("shutil.which", return_value=git):
                        def get_information():
                            self.assertTrue(git and not frozen)
                            return ["live"] * 5
                        ns = {"frozen": frozen, "get_information": get_information}
                        exec(fixed, ns)
                        self.assertEqual(ns["VERSION_STRING"], expected)

    def test_unrecognized_or_ambiguous_source_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "searx" / "version.py"
            target.parent.mkdir()
            for source in (b"# different upstream layout", SOURCE * 2, SOURCE.replace(b"get_information()", b"get_information() or other()")):
                target.write_bytes(source)
                with self.assertRaises(ValueError):
                    module.patch(Path(folder))
                self.assertEqual(target.read_bytes(), source)
