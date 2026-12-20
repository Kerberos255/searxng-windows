"""Public package safety and configuration tests."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from api_pool import config


REPO_ROOT = Path(__file__).resolve().parents[2]
KEY_NAMES = (
    "BRAVE_API_KEY",
    "FIRECRAWL_API_KEY",
    "TAVILY_API_KEY",
    "PARALLEL_API_KEY",
)


class TestPublicConfiguration(unittest.TestCase):
    def test_default_env_path_is_install_local(self):
        self.assertEqual(config.DEFAULT_ENV_FILE, REPO_ROOT / "config" / "api-pool.env")

    def test_example_keys_are_empty(self):
        text = (REPO_ROOT / "config" / "api-pool.env.example").read_text(encoding="utf-8")
        values = {}
        for line in text.splitlines():
            if "=" not in line or line.lstrip().startswith("#"):
                continue
            name, value = line.split("=", 1)
            values[name.strip()] = value.strip()
        for name in KEY_NAMES:
            self.assertIn(name, values)
            self.assertEqual(values[name], "")
        self.assertIn(
            "# SEARXNG_FREE_ENGINES=bing,sogou,qwant,mojeek",
            text,
        )

    def test_env_file_and_priority_override(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            env_path = Path(temp_dir) / "api-pool.env"
            env_path.write_text(
                f"{KEY_NAMES[1]}=fixture-firecrawl-value\n"
                "API_POOL_PRIORITY=firecrawl,brave\n",
                encoding="utf-8",
            )
            with patch.object(config, "ENV_FILE", env_path), patch.dict(os.environ, {}, clear=True):
                self.assertTrue(config.is_provider_configured("firecrawl"))
                self.assertFalse(config.is_provider_configured("brave"))
                self.assertEqual(
                    config.get_priority(),
                    ["firecrawl", "brave", "parallel", "tavily"],
                )

    def test_process_environment_precedes_file(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            env_path = Path(temp_dir) / "api-pool.env"
            env_path.write_text(f"{KEY_NAMES[0]}=file-value\n", encoding="utf-8")
            with patch.object(config, "ENV_FILE", env_path), patch.dict(
                os.environ, {"BRAVE_API_KEY": "process-value"}, clear=True
            ):
                self.assertEqual(config.get_brave_key(), "process-value")


class TestPublicPackageSafety(unittest.TestCase):
    def test_no_private_local_paths_in_package(self):
        forbidden = ("C:" + "\\Users\\developer\\PrivateWorkspace").lower()
        private_env = (".config" + "\\private-runtime.env").lower()
        runtime_roots = {
            ".venv",
            ".pytest_cache",
            "backups",
            "runtime",
            "searxng",
        }
        private_files = {
            "api_pool/tests/live_smoke_test.py",
            "config/api-pool.env",
            "config/settings.yml",
        }
        findings = []
        for path in REPO_ROOT.rglob("*"):
            relative = path.relative_to(REPO_ROOT)
            relative_text = relative.as_posix()
            if not relative.parts:
                continue
            if relative.parts[0] in runtime_roots:
                continue
            if ".git" in relative.parts or "__pycache__" in relative.parts:
                continue
            if relative_text in private_files or relative.parts[:2] == ("api_pool", "data"):
                continue
            if path.suffix.lower() in {".log", ".pid", ".pyc", ".sqlite", ".zip"}:
                continue
            try:
                if not path.is_file():
                    continue
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError):
                continue
            lowered = text.lower()
            if forbidden in lowered or private_env in lowered:
                findings.append(relative_text)
        self.assertEqual(findings, [])

    def test_clickable_launchers_are_public_and_installed(self):
        launchers = {
            "start-searxng.cmd": "scripts\\start.ps1",
            "stop-searxng.cmd": "scripts\\stop.ps1",
            "check-searxng.cmd": "scripts\\check.ps1",
        }
        installer = (REPO_ROOT / "scripts" / "install_locked.py").read_text(encoding="utf-8")
        for name, target in launchers.items():
            path = REPO_ROOT / name
            self.assertTrue(path.is_file(), name)
            text = path.read_text(encoding="utf-8")
            self.assertIn("%~dp0", text)
            self.assertIn(target, text)
            self.assertIn(name, installer)

    def test_engine_patch_license_and_template_entry(self):
        engine = (REPO_ROOT / "patches" / "api_pool.py").read_text(encoding="utf-8")
        settings = (REPO_ROOT / "config" / "settings.example.yml").read_text(encoding="utf-8")
        self.assertIn("SPDX-License-Identifier: AGPL-3.0-or-later", engine)
        self.assertIn("engine: api_pool", settings)
        self.assertIn("disabled: true", settings)
        self.assertIn("enable_http: true", settings)
        self.assertIn('bind_address: "127.0.0.1"', settings)
        self.assertIn("port: 8888", settings)
        self.assertIn('method: "GET"', settings)

        deployment = (REPO_ROOT / "skill" / "references" / "deployment.md").read_text(
            encoding="utf-8"
        )
        self.assertIn('method: "GET"', deployment)

    def test_installer_and_updater_use_locked_artifacts(self):
        installer = (REPO_ROOT / "scripts" / "install.ps1").read_text(encoding="utf-8")
        updater = (REPO_ROOT / "scripts" / "update.ps1").read_text(encoding="utf-8")
        guarded_install = REPO_ROOT / "scripts" / "install_locked.py"

        self.assertTrue(guarded_install.is_file())
        self.assertTrue((REPO_ROOT / "scripts" / "extract-source.py").is_file())
        guarded = guarded_install.read_text(encoding="utf-8")
        self.assertIn("install_locked.py", installer)
        self.assertTrue("install_locked.py" in updater or "install.ps1" in updater)
        self.assertIn("--require-hashes", guarded)
        self.assertIn("--only-binary", guarded)
        for script in (installer, updater, guarded):
            self.assertNotIn("refs/heads/master.zip", script)
            self.assertNotIn("git clone", script.lower())
            self.assertNotIn("git pull", script.lower())

        config_root = REPO_ROOT / "config"
        upstream = json.loads((config_root / "upstream.lock.json").read_text(encoding="utf-8"))
        self.assertRegex(upstream["commit"], r"^[0-9a-f]{40}$")
        self.assertRegex(upstream["sha256"], r"^[0-9a-f]{64}$")
        for version in ("3.11", "3.12"):
            locked = (config_root / f"requirements-win-{version}.lock").read_text(
                encoding="utf-8"
            )
            for dependency in ("pip", "setuptools", "wheel", "flask"):
                self.assertRegex(locked.lower(), rf"(?m)^{dependency}==")
            self.assertRegex(locked, r"--hash=sha256:[0-9a-f]{64}")

    def test_health_check_uses_literal_windows_path_lookup(self):
        check = (REPO_ROOT / "scripts" / "check.ps1").read_text(encoding="utf-8")
        self.assertIn("[System.IO.Path]::GetFullPath($Root)", check)
        self.assertIn("[System.IO.File]::Exists($ApiPoolHelper)", check)
        self.assertNotIn("Test-Path $ApiPoolHelper", check)

    def test_lifecycle_treats_api_pool_as_optional_and_passes_free_mode(self):
        scripts = REPO_ROOT / "scripts"
        start = (scripts / "start.ps1").read_text(encoding="utf-8")
        check = (scripts / "check.ps1").read_text(encoding="utf-8")
        run = (scripts / "run.ps1").read_text(encoding="utf-8")
        helper = (scripts / "api-pool.ps1").read_text(encoding="utf-8")
        probe = (scripts / "probe-api-pool.py").read_text(encoding="utf-8")
        optional = start.split("function Start-OptionalBroker", 1)[1].split(
            "function Start-SearxngServices", 1
        )[0]
        self.assertLess(optional.index("Test-ApiPoolEnabled"), optional.index("Get-ApiPoolProviderState"))
        self.assertLess(optional.index('if ($ProbeStatus -ne "Configured")'), optional.index("Start-ManagedWorker"))
        self.assertIn('("-BrokerMode", "Disabled")', start)
        self.assertIn('$env:SEARXNG_WINDOWS_BROKER_DISABLED = "1"', run)
        self.assertIn("probe-api-pool.py", helper)
        self.assertIn("get_configured_providers", probe)
        self.assertIn("if ($ApiPoolEnabled)", check)
        self.assertIn('if ($BrokerReady)', check)
        self.assertIn('$Verified.State -ne "Owned"', check)
        self.assertIn('$WebProcess.State -ne "Owned"', check)

    def test_stop_only_targets_verified_installation_processes(self):
        scripts = REPO_ROOT / "scripts"
        stop = (scripts / "stop.ps1").read_text(encoding="utf-8")
        identity = (scripts / "process-identity.ps1").read_text(encoding="utf-8")
        self.assertIn("Get-SearxngProcessInventory", stop)
        self.assertIn("Stop-SearxngOwnedProcess", stop)
        self.assertIn("Test-SearxngProcessIdentity", identity)
        self.assertIn("$Current.CreationDate -eq $Target.CreationDate", identity)
        self.assertIn("GetProcessTimes(process", identity)
        self.assertIn("OpenProcessToken(process", identity)
        self.assertIn("TerminateProcess(process", identity)
        self.assertNotIn("Stop-Process -Id", stop)

    def test_health_check_does_not_spend_api_credits_by_default(self):
        check = (REPO_ROOT / "scripts" / "check.ps1").read_text(encoding="utf-8")
        self.assertIn("[switch]$LiveSearch", check)
        self.assertIn("if ($LiveSearch)", check)
        self.assertIn("$ResultCount = if ($null -eq $Search.results)", check)

    def test_release_workflow_is_gated_by_validation(self):
        workflow = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        self.assertIn('tags:', workflow)
        self.assertIn('"v*.*.*"', workflow)
        self.assertIn("contents: write", workflow)
        self.assertIn("needs: validate", workflow)
        self.assertIn("merge-base --is-ancestor", workflow)
        self.assertIn("Check Windows PowerShell 5.1 syntax", workflow)
        self.assertIn("shell: powershell", workflow)
        self.assertIn("build-release.ps1", workflow)

        builder = (REPO_ROOT / "scripts" / "build-release.ps1").read_text(encoding="utf-8")
        self.assertIn("git archive", builder)
        self.assertIn("Get-FileHash", builder)
        self.assertIn("SHA256SUMS.txt", builder)

        installer = (REPO_ROOT / "install-searxng-windows.ps1").read_text(encoding="utf-8")
        self.assertIn("releases/latest", installer)
        self.assertNotIn('[string]$Ref = "v0.1.0"', installer)


if __name__ == "__main__":
    unittest.main()
