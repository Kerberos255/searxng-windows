"""Functional tests for integrity checks and recovery, without network or services."""
from __future__ import annotations

from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = spec_from_file_location("locked_install", ROOT / "scripts/install_locked.py")
locked = module_from_spec(spec)
spec.loader.exec_module(locked)


class InstallRecoveryTests(unittest.TestCase):
    def test_verified_cache_does_not_need_network(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = root / "config"
            cfg.mkdir()
            blob = b"synthetic source fixture"
            digest = sha256(blob).hexdigest()
            (cfg / "upstream.lock.json").write_text(json.dumps({"sha256": digest, "commit": "1"*40}))
            zipfile = root / ("upstream-" + digest + ".zip")
            zipfile.write_bytes(blob)
            with patch.object(locked, "urlopen", side_effect=AssertionError("network")):
                self.assertEqual(locked.get_source(root, root, root), zipfile)
                zipfile.write_bytes(b"different synthetic fixture")
                with self.assertRaisesRegex(ValueError, "failed SHA256"):
                    locked.get_source(root, root, root)

    def test_download_digest_is_checked_before_cache_acceptance(self):
        from io import BytesIO
        with TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / "config").mkdir()
            (base / "config/upstream.lock.json").write_text(json.dumps({"sha256":"a"*64,"commit":"1"*40}))
            with patch.object(locked, "urlopen", return_value=BytesIO(b"test fixture")):
                with self.assertRaisesRegex(ValueError, "failed the release SHA256"):
                    locked.get_source(base, base, base)
            self.assertFalse(any(base.glob("upstream-*.zip")))

    def test_both_locks_validate_and_unpinned_input_is_rejected(self):
        for name in ("3.11", "3.12"):
            locked.verify_lock(ROOT / f"config/requirements-win-{name}.lock")
        with TemporaryDirectory() as tmp:
            p = Path(tmp) / "input.lock"
            p.write_text("flask>=3\n")
            with self.assertRaisesRegex(ValueError, "exact hash-locked"):
                locked.verify_lock(p)

    def test_interrupted_partial_swaps_restore_source_and_venv_but_keep_existing_settings(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("searxng", ".venv"):
                (root / name).mkdir()
                (root / name / "prior").write_bytes(b"prior")
            (root / "config").mkdir()
            settings = root / "config/settings.yml"
            settings.write_bytes(b"user-config")
            tx = root / locked.TRANSACTION
            locked.journal(tx, {"searxng":True, ".venv":True, "config/api-pool.env":False})
            saved = tx / "previous"
            saved.mkdir()
            for name in ("searxng", ".venv"):
                (root / name).rename(saved / name)
                (root / name).mkdir()
                (root / name / "partial").write_bytes(b"new")
            (root / "config/api-pool.env").write_bytes(b"partial")
            locked.recover(root)
            self.assertEqual(settings.read_bytes(), b"user-config")
            self.assertFalse((root / "config/api-pool.env").exists())
            self.assertFalse(tx.exists())
            for name in ("searxng", ".venv"):
                self.assertEqual((root / name / "prior").read_bytes(), b"prior")
                self.assertFalse((root / name / "partial").exists())

    def test_recovery_does_not_remove_prior_file_if_it_was_never_moved(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "searxng").mkdir()
            marker = root / "searxng/prior"
            marker.touch()
            locked.journal(root / locked.TRANSACTION, {"searxng":True})
            locked.recover(root)
            self.assertTrue(marker.exists())


if __name__ == "__main__":
    unittest.main()
