"""Silently report whether the installation's Broker has a configured provider."""
import runpy
from pathlib import Path


def main() -> int:
    """Exit 0 if configured, 10 if absent, 20 if config cannot be checked."""
    try:
        path = Path(__file__).resolve().parents[1] / "api_pool" / "config.py"
        config = runpy.run_path(str(path))
        return 0 if any(config["get_configured_providers"]().values()) else 10
    except Exception:
        # Never print configuration or diagnostics that can expose its values.
        return 20


if __name__ == "__main__":
    raise SystemExit(main())
