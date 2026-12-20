"""Local Search Broker bearer credential. The secret is never a provider key."""
from __future__ import annotations

import hashlib
import hmac
import os
from pathlib import Path
import re
import secrets
import tempfile
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
TOKEN_PATTERN = re.compile(r"[A-Za-z0-9_-]{43}")


def token_file(root: Path = ROOT) -> Path:
    override = os.environ.get("SEARXNG_BROKER_TOKEN_FILE")
    if override:
        return Path(override).expanduser()
    base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / ".local" / "share")
    identity = os.path.normcase(str(root.resolve())).encode("utf-8")
    return base / "SearXNG-Windows" / "broker" / (hashlib.sha256(identity).hexdigest() + ".token")


def read_token() -> str | None:
    try:
        with token_file().open(encoding="ascii") as handle:
            token = handle.read(46).strip()
    except (OSError, UnicodeError):
        return None
    return token if TOKEN_PATTERN.fullmatch(token) else None


def ensure_token() -> None:
    path = token_file()
    if read_token():
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    # A hard link publishes a fully written file atomically and cannot overwrite
    # an existing token; separate launchers can safely initialize concurrently.
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        pending = Path(tmp) / "token"
        descriptor = os.open(pending, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "w", encoding="ascii") as handle:
            handle.write(secrets.token_urlsafe(32) + "\n")
        try:
            os.link(pending, path)
        except FileExistsError:
            pass
    if not read_token():
        raise RuntimeError("Broker credential file is unreadable or malformed")


def authorized_header(value: str) -> bool:
    expected = read_token()
    scheme, _, supplied = value.partition(" ")
    return bool(
        expected and scheme.lower() == "bearer" and TOKEN_PATTERN.fullmatch(supplied)
        and hmac.compare_digest(supplied, expected)
    )


def local_http_endpoint(url: str) -> bool:
    try:
        endpoint = urlsplit(url)
        return (
            endpoint.scheme == "http"
            and endpoint.hostname in ("127.0.0.1", "::1")
            and endpoint.username is None and endpoint.password is None
        )
    except ValueError:
        return False


if __name__ == "__main__":
    # Show the file location, never its contents.
    print(token_file())
