"""Keep SearXNG's own archive version defaults when git is unavailable."""
import sys
from pathlib import Path

_ASSIGNMENT = b"    VERSION_STRING, VERSION_TAG, DOCKER_TAG, GIT_URL, GIT_BRANCH = get_information()"


def patch(source_dir: Path) -> None:
    target = source_dir / "searx" / "version.py"
    source = target.read_bytes()
    nl = b"\r\n" if b"except ImportError:\r\n" in source else b"\n"
    old = nl.join([b"", b"except ImportError:", _ASSIGNMENT, b""])
    new = nl.join([
        b"", b"except ImportError:",
        b"    from shutil import which",
        b"",
        b'    if which("git.exe" if os.name == "nt" else "git") is not None:',
        b"    " + _ASSIGNMENT, b"",
    ])
    if source.count(new) == 1 and old not in source:
        return
    if source.count(old) != 1 or new in source:
        raise ValueError("unrecognized SearXNG version fallback; source left unchanged")
    target.write_bytes(source.replace(old, new, 1))


if __name__ == "__main__":
    patch(Path(sys.argv[1]))
