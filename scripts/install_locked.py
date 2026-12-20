"""Install the package's locked Windows runtime. Invoke via install.ps1/update.ps1."""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import shutil
import subprocess
import sys
import sysconfig
import tempfile
from urllib.request import urlopen
from uuid import uuid4

PACKAGE = Path(__file__).resolve().parents[1]
INDEX = "https://pypi.org/simple"
CACHE = ".searxng-cache"
TRANSACTION = ".searxng-transaction"
LAUNCHERS = ("start-searxng.cmd", "stop-searxng.cmd", "check-searxng.cmd")
UTF8 = "utf-8-sig"


def check_platform():
    if (os.name != "nt" or sys.version_info[:2] not in {(3, 11), (3, 12)}
            or sysconfig.get_platform() != "win-amd64" or sys.implementation.name != "cpython"):
        raise ValueError("Choose a 64-bit Windows CPython 3.11 or 3.12 installation.")
    if sys.prefix != sys.base_prefix:
        raise ValueError("Pass the path to your installed system Python, not an existing virtual environment.")


def run(*args, cwd=None, env=None):
    subprocess.run([str(item) for item in args], cwd=cwd, env=env, check=True)


def powershell(script, root, *args):
    ps = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    run(ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
        script, "-Root", root, *args)


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def source_spec(package):
    spec = json.loads((package / "config/upstream.lock.json").read_text(encoding=UTF8))
    commit, digest = spec["commit"], spec["sha256"]
    if not (isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{40}", commit)
            and isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)):
        raise ValueError("Invalid upstream commit or SHA256 in the release lock.")
    return commit, digest


def get_source(package, cache, stage):
    commit, digest = source_spec(package)
    destination = cache / f"upstream-{digest}.zip"
    if destination.exists():
        if sha256(destination) != digest:
            raise ValueError(f"Cached upstream ZIP failed SHA256. Remove {destination} and retry.")
    else:
        url = f"https://codeload.github.com/searxng/searxng/zip/{commit}"
        part = stage / "upstream.download"
        print(f"Downloading pinned SearXNG {commit}...", flush=True)
        with urlopen(url, timeout=90) as data, part.open("xb") as outfile:
            shutil.copyfileobj(data, outfile)
        if sha256(part) != digest:
            raise ValueError("Downloaded upstream ZIP failed the release SHA256; nothing was installed.")
        part.replace(destination)
    print(f"Verified upstream ZIP {commit} ({digest}).", flush=True)
    return destination


def pip(python, *args, cwd=None, build_sandbox=None):
    hidden = {"BRAVE_API_KEY", "TAVILY_API_KEY", "PARALLEL_API_KEY", "FIRECRAWL_API_KEY"}
    env = {k: os.environ[k] for k in os.environ if k.upper() not in hidden
           and not k.upper().startswith(("PIP_", "PYTHON", "SEARXNG_", "API_POOL_"))}
    if build_sandbox is not None:
        scratch = str(build_sandbox)
        cfg = build_sandbox / "build-settings.yml"
        cfg.write_text("use_default_settings: true\n", encoding="utf-8")
        env.update({"TEMP": scratch, "TMP": scratch, "TMPDIR": scratch,
                    "APPDATA": scratch, "LOCALAPPDATA": scratch, "USERPROFILE": scratch,
                    "HOME": scratch, "XDG_CACHE_HOME": scratch, "XDG_DATA_HOME": scratch,
                    "SEARXNG_SETTINGS_PATH": str(cfg),
                    "API_POOL_ENV_FILE": str(build_sandbox / "no-provider-keys.env")})
    # Some pip global/site settings survive --isolated. Disable all config files;
    # interpreter trust is the selected Windows Python installation and its ensurepip.
    env.update({"PIP_CONFIG_FILE": os.devnull, "PYTHONUTF8": "1"})
    run(python, "-I", "-m", "pip", "--isolated", "--disable-pip-version-check",
        "--no-cache-dir", *args, cwd=cwd, env=env)


def py(venv):
    return venv / "Scripts/python.exe"


def verify_lock(path):
    # Only the pinned, SHA256-hashed wheel format is accepted. No editable refs,
    # includes, indexes, direct URLs, options or alternative bootstrap channels.
    lines = path.read_text(encoding=UTF8).replace("\\\n", " ").splitlines()
    names = set()
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"([A-Za-z0-9][A-Za-z0-9._-]*)==([A-Za-z0-9][A-Za-z0-9.!+_-]*)"
                             r"(?:\s+--hash=sha256:[0-9a-f]{64})+", line)
        if not match:
            raise ValueError(f"Unsupported requirement in {path.name}; expected an exact hash-locked wheel.")
        name = re.sub(r"[-_.]+", "-", match[1]).lower()
        if name in names:
            raise ValueError(f"Duplicate project {name} in {path.name}.")
        names.add(name)
    if not {"pip", "wheel", "setuptools", "flask"} <= names:
        raise ValueError(f"{path.name} is missing locked build/runtime requirements.")


def wheelhouse(package, cache, stage):
    major, minor = sys.version_info[:2]
    lock = package / f"config/requirements-win-{major}.{minor}.lock"
    verify_lock(lock)
    cached = cache / ("wheels-" + sha256(lock))
    verified = stage / "wheels"
    verified.mkdir()
    boot = stage / "bootstrap"
    run(sys.executable, "-I", "-m", "venv", boot)
    source = (["--no-index", "--find-links", cached] if cached.is_dir()
              else ["--index-url", INDEX])
    # Resolve the entire dependency graph (no --no-deps); every downloaded
    # wheel, whether cached or fetched, must match the reviewed release lock.
    pip(py(boot), "download", *source, "--only-binary=:all:", "--require-hashes",
        "--dest", verified, "-r", lock)
    if not cached.exists():
        staged_cache = stage / "new-wheel-cache"
        shutil.copytree(verified, staged_cache)
        staged_cache.rename(cached)
    return lock, verified


def ship_files(package):
    # Preserve private config, local Broker records and data during in-place
    # updates. Ship only maintainer-controlled code/examples, never a whole config tree.
    files = [Path(n) for n in (*LAUNCHERS, "config/settings.example.yml",
             "config/api-pool.env.example", "config/upstream.lock.json",
             "config/requirements-win-3.11.lock", "config/requirements-win-3.12.lock",
             "patches/api_pool.py", "api_pool/requirements.txt")]
    for folder in ("scripts", "api_pool", "api_pool/providers"):
        files += [p.relative_to(package) for p in (package / folder).iterdir()
                  if p.is_file() and p.suffix in {".ps1", ".py", ".vbs"}]
    for f in files:
        if not (package / f).is_file():
            raise ValueError(f"Incomplete distribution: missing {f.as_posix()}.")
    return sorted(set(files))


def allowed_entry(name):
    p = PurePosixPath(name)
    if (not name or p.is_absolute() or "\\" in name or ":" in name
            or ".." in p.parts or p.as_posix() != name):
        return False
    if name in {"searxng", ".venv", *LAUNCHERS, "config/settings.yml",
                "config/api-pool.env", "config/settings.example.yml",
                "config/api-pool.env.example", "config/upstream.lock.json",
                "config/requirements-win-3.11.lock", "config/requirements-win-3.12.lock",
                "api_pool/requirements.txt", "patches/api_pool.py"}:
        return True
    return (p.parent.as_posix() in {"scripts", "api_pool", "api_pool/providers"}
            and p.suffix in {".py", ".ps1", ".vbs"})


def remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    elif path.exists() or path.is_symlink():
        path.unlink()


@contextlib.contextmanager
def install_lock(root):
    import msvcrt
    root.mkdir(parents=True, exist_ok=True)
    with (root / ".searxng-install.lock").open("a+b") as f:
        f.seek(0, os.SEEK_END)
        if not f.tell():
            f.write(b"L")
            f.flush()
        f.seek(0)
        try:
            msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            raise ValueError("Another install or update is running in this folder.") from exc
        try:
            yield
        finally:
            f.seek(0)
            msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)


def journal(tx, entries):
    tx.mkdir()
    partial = tx / "manifest.tmp"
    with partial.open("x", encoding="utf-8") as outfile:
        json.dump(entries, outfile)
        outfile.flush()
        os.fsync(outfile.fileno())
    partial.replace(tx / "manifest.json")


def rollback(root, tx):
    entries = json.loads((tx / "manifest.json").read_text(encoding="utf-8"))
    if not isinstance(entries, dict) or not entries or any(
        not allowed_entry(k) or type(v) is not bool for k, v in entries.items()
    ):
        raise ValueError(f"Invalid transaction journal; backup preserved at {tx}.")
    for name, existed in reversed(list(entries.items())):
        active, saved = root / name, tx / "previous" / name
        if saved.exists():
            remove(active)
            saved.rename(active)
        elif not existed:
            remove(active)
    shutil.rmtree(tx)


def recover(root):
    tx = root / TRANSACTION
    if not tx.exists():
        return
    if (tx / "committed").exists():
        shutil.rmtree(tx)
    elif (tx / "manifest.json").is_file():
        print("Recovering the previous installation from an interrupted update.", flush=True)
        rollback(root, tx)
    elif not (tx / "previous").exists():
        shutil.rmtree(tx)
    else:
        raise ValueError(f"Unrecognized transaction state; backup preserved at {tx}.")


def service_running(root, package):
    # Do not probe global ports: another install may own 8888. stop.ps1 checks
    # exact process identity before touching it. Active managed instances have PID files.
    if not any((root / name).is_file() for name in ("searxng.pid", "broker.pid")):
        return False
    ps = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    r = subprocess.run([str(ps), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                        "-File", str(package / "scripts/stop.ps1"), "-Root", str(root), "-ProbeOnly"])
    if r.returncode not in (0, 10):
        raise ValueError("Could not verify the managed process identity; the update was not applied.")
    return r.returncode == 10


def install(package, root, updating):
    root = root.resolve()
    package = package.resolve()
    with install_lock(root):
        recover(root)
        if updating and not (root / "searxng/searx/webapp.py").is_file():
            raise ValueError("No existing installation at this path. Use install.ps1 first.")
        distribution = ship_files(package)
        cache = root / CACHE
        cache.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".searxng-stage-", dir=root) as tmp:
            stage = Path(tmp)
            archive = get_source(package, cache, stage)
            source = stage / "source"
            run(sys.executable, "-I", package / "scripts/extract-source.py", archive, source)
            lock, wheels = wheelhouse(package, cache, stage)
            # Always rebuild from fully verified bytes; do not reuse an existing
            # source tree or import sitecustomize from the previous environment.
            run(sys.executable, "-I", package / "scripts/patch_git_version.py", source)
            files = [] if package == root else distribution
            settings = root / "config/settings.yml"
            provider = root / "config/api-pool.env"
            names = ["searxng", ".venv", *(f.as_posix() for f in files)]
            if not settings.exists():
                names.append("config/settings.yml")
            if not provider.exists():
                names.append("config/api-pool.env")
            tx = root / TRANSACTION
            running = service_running(root, package)
            journal(tx, {name: (root/name).exists() for name in names})
            start_attempt = False
            try:
                if running:
                    powershell(package / "scripts/stop.ps1", root)
                for name in names:
                    old, backup = root / name, tx / "previous" / name
                    if old.exists():
                        backup.parent.mkdir(parents=True, exist_ok=True)
                        old.rename(backup)
                for f in files:
                    target = root / f
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(package / f, target)
                settings.parent.mkdir(exist_ok=True)
                if not provider.exists():
                    shutil.copyfile(root / "config/api-pool.env.example", provider)
                if not settings.exists():
                    template = (root / "config/settings.example.yml").read_text(encoding=UTF8)
                    placeholder = "CHANGE_ME_GENERATE_WITH_SECRETS_TOKEN_URLSAFE"
                    if template.count(placeholder) != 1:
                        raise ValueError("Invalid settings template.")
                    settings.write_text(template.replace(placeholder, secrets.token_urlsafe(48)),
                                        encoding="utf-8")
                source.rename(root / "searxng")
                venv = root / ".venv"
                run(sys.executable, "-I", "-m", "venv", venv)
                python = py(venv)
                pip(python, "install", "--no-index", "--find-links", wheels,
                    "--only-binary=:all:", "--require-hashes", "--force-reinstall", "-r", lock)
                powershell(root / "scripts/apply-windows-patch.ps1", root)
                repo = root / "searxng"
                pip(python, "install", "--no-deps", "--no-index", "--no-build-isolation", "-e", repo,
                    cwd=repo, build_sandbox=stage)
                pip(python, "check")
                if running:
                    start_attempt = True
                    powershell(root / "scripts/start.ps1", root)
                (tx / "committed").touch(exist_ok=False)
            except BaseException:
                if start_attempt:
                    powershell(package / "scripts/stop.ps1", root)
                rollback(root, tx)
                if running:
                    powershell(root / "scripts/start.ps1", root)
                raise
            old_source = tx / "previous/searxng"
            if old_source.exists():
                from datetime import datetime
                name = f"searxng.backup-{datetime.now():%Y%m%d-%H%M%S}-{uuid4().hex[:8]}"
                old_source.rename(root / name)
                print(f"Previous source: {name}")
            shutil.rmtree(tx)
            print("Verified SearXNG installation complete.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--update", action="store_true")
    args = parser.parse_args()
    check_platform()
    install(PACKAGE, args.root, args.update)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Installation failed: {exc}")
