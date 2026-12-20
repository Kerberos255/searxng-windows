"""Install an offline search fixture into a disposable hosted Windows CI installation."""
import os
from pathlib import Path
import sys

import yaml


def main():
    root = Path(sys.argv[1]).resolve(strict=True)
    runner_temp = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    if os.environ.get("GITHUB_ACTIONS") != "true" or root.parent != runner_temp:
        raise SystemExit("The search fixture requires a dedicated hosted runner and a disposable local install.")

    settings_path = root / "config" / "settings.yml"
    settings = yaml.safe_load(settings_path.read_text(encoding="utf-8-sig"))
    upstream = yaml.safe_load((root / "searxng" / "searx" / "settings.yml").read_text(encoding="utf-8-sig"))
    settings["use_default_settings"] = {"engines": {"keep_only": ["bing"]}}
    settings["plugins"] = {name: {"active": False} for name in upstream["plugins"]}
    pool = next(engine for engine in settings["engines"] if engine["name"] == "api pool")
    settings["engines"] = [
        pool,
        {"name": "bing", "engine": "fixture_offline", "shortcut": "bi",
         "disabled": False, "categories": ["general"]},
    ]
    settings_path.write_text(yaml.safe_dump(settings, sort_keys=False), encoding="utf-8")
    (root / "searxng" / "searx" / "engines" / "fixture_offline.py").write_text(
        """from searx.result_types import EngineResults

engine_type = "offline"
categories = ["general"]
paging = False

def search(query, params):
    result = EngineResults()
    result.add(result.types.MainResult(
        url="https://offline.invalid/result",
        title="Fixture Offline Bing",
        content="This result was generated without an upstream connection.",
    ))
    return result
""", encoding="utf-8",
    )
    (root / "api_pool" / "providers" / "brave.py").write_text(
        """from .base import ProviderResult, make_result_item

def search(query, **kwargs):
    results = [] if query == "fixture-empty" else [make_result_item(
        url="https://offline.invalid/provider",
        title="Fixture Local Provider",
        content="Synthetic provider response",
    )]
    return ProviderResult(success=True, results=results, http_status=200)
""", encoding="utf-8",
    )


if __name__ == "__main__":
    main()
