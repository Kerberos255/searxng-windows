"""Offline integration test engine, never in a release package."""
from searx.result_types import EngineResults

about = {"website": "https://fixture.invalid", "require_api_key": False, "results": "Synthetic"}
engine_type = "offline"
categories = ["general"]
paging = True


def search(query, params):
    result = EngineResults()
    result.add(result.types.MainResult(
        url="https://fixture.invalid/qa-free",
        title="QA offline free result",
        content="Synthetic result from the isolated Windows runner",
        score=1.0,
    ))
    return result
