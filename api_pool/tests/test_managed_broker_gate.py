"""Offline coverage of free-only routing and the managed launch probe."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

from test_api_first_routing import FakeQuery
from test_searxng_adapter import _load_engine_module

PROBE = Path(__file__).resolve().parents[2] / "scripts" / "probe-api-pool.py"


class TestManagedFreeOnly(unittest.TestCase):
    def test_routing_and_direct_engine_skip_auth_and_all_http(self):
        flask = types.SimpleNamespace(has_request_context=lambda: False, request=None)
        with patch.dict(sys.modules, {"flask": flask}):
            engine = _load_engine_module()
        with (
            patch.dict(os.environ, {"SEARXNG_WINDOWS_BROKER_DISABLED": "1"}),
            patch.object(engine, "_client_authorization") as auth,
            patch.object(engine, "HTTPConnection") as connection,
            patch("urllib.request.build_opener") as opener,
        ):
            for form, specific in (({}, False), ({"engines": "api pool"}, True)):
                query = FakeQuery("bing", "api pool")
                engine.apply_default_search_priority(
                    query, types.SimpleNamespace(specific=specific), form
                )
                self.assertEqual(query.names, ["bing"])
            self.assertEqual(engine.search("fixture", {}).results, [])
            self.assertFalse(engine._broker_has_configured_providers())
        auth.assert_not_called()
        connection.assert_not_called()
        opener.assert_not_called()


class TestProviderProbe(unittest.TestCase):
    def probe_exit(self, data: bytes | None = None, **env: str) -> int:
        with tempfile.TemporaryDirectory(prefix="searxng probe ") as tmp:
            path = Path(tmp) / "fake providers.env"
            if data is not None:
                path.write_bytes(data)
            # Never inherit real provider keys or installation settings.
            clean_env = {
                name: os.environ[name]
                for name in ("SYSTEMROOT", "WINDIR")
                if name in os.environ
            }
            result = subprocess.run(
                [sys.executable, "-I", str(PROBE)],
                cwd=tmp,
                env={**clean_env, "API_POOL_ENV_FILE": str(path), **env},
                capture_output=True,
                timeout=15,
                check=False,
            )
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")
        return result.returncode

    def test_missing_and_placeholder_are_absent(self):
        self.assertEqual(self.probe_exit(), 10)
        self.assertEqual(self.probe_exit(b"BRAVE_API_KEY=\" *** \"\nTAVILY_API_KEY=''\n"), 10)

    def test_configured_file_and_process_environment(self):
        self.assertEqual(self.probe_exit(b"FIRECRAWL_API_KEY=' fixture-value '\n"), 0)
        self.assertEqual(self.probe_exit(PARALLEL_API_KEY="fixture-value"), 0)
        self.assertEqual(self.probe_exit(b"BRAVE_API_KEY=fixture-value\n", BRAVE_API_KEY="***"), 10)

    def test_config_error_is_silent_and_distinct_from_missing(self):
        self.assertEqual(self.probe_exit(b"BRAVE_API_KEY=\xff"), 20)
        self.assertEqual(self.probe_exit(API_POOL_PORT="not-a-number"), 20)


if __name__ == "__main__":
    unittest.main()
