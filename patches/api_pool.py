# SPDX-License-Identifier: AGPL-3.0-or-later
"""Engine to search using the local API Pool Broker.

The Broker (api_pool/app.py) manages Brave / Firecrawl / Tavily / Parallel API calls
with automatic failover and quota tracking.
"""

from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from http.client import HTTPConnection
import json
import os
from urllib.parse import urlsplit
from typing import Optional

from flask import has_request_context, request as flask_request

from api_pool.auth import authorized_header, local_http_endpoint
from searx.result_types import EngineResults

about = {
    "website": "https://github.com/Kerberos255/searxng-windows",
    "wikidata_id": None,
    "official_api_documentation": None,
    "use_official_api": False,
    "require_api_key": False,
    "results": "JSON",
}

categories = ["general", "web"]
engine_type = "offline"
paging = True
time_range_support = True
safesearch = True

# Local Broker URL
broker_url = "http://127.0.0.1:8890/search"

# Max results per page
max_results: int = 10

# Broker timeout
timeout: int = 20


def _broker_enabled() -> bool:
    # An explicitly free-only managed process must not touch the Broker.
    return os.environ.get("SEARXNG_WINDOWS_BROKER_DISABLED") != "1"


def _client_authorization() -> str:
    if not has_request_context():
        return ""
    value = flask_request.headers.get("Authorization", "")
    return value if authorized_header(value) else ""


def search(query: str, params) -> EngineResults:
    """Use a direct loopback connection; never route credentials via a proxy or redirect."""
    if not _broker_enabled():
        return EngineResults()
    authorization = _client_authorization()
    if not authorization or not local_http_endpoint(broker_url):
        return EngineResults()
    payload = {
        "query": query,
        "pageno": params.get("pageno", 1),
        "max_results": max_results,
        "fallback_on_empty": True,
    }

    if params.get("time_range"):
        payload["time_range"] = params["time_range"]

    if params.get("safesearch", 0) > 0:
        payload["safesearch"] = params["safesearch"]

    endpoint = urlsplit(broker_url)
    connection = HTTPConnection(endpoint.hostname, endpoint.port, timeout=timeout)
    try:
        connection.request(
            "POST", endpoint.path or "/search", body=json.dumps(payload).encode("utf-8"),
            headers={"Authorization": authorization, "Content-Type": "application/json"},
        )
        reply = connection.getresponse()
        if reply.status != 200:
            return EngineResults()
        return _map_results(json.loads(reply.read(2 * 1024 * 1024)))
    finally:
        connection.close()


def _parse_published_date(value):
    """Convert ISO or RFC 2822 dates to SearXNG-compatible datetimes."""
    if not isinstance(value, str) or not value.strip():
        return None
    normalized = value.strip()
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError:
        try:
            parsed = parsedate_to_datetime(normalized)
        except (TypeError, ValueError, IndexError):
            return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed

def response(resp) -> EngineResults:
    """Process Broker JSON response and return results."""
    return _map_results(resp.json())


def _map_results(data) -> EngineResults:
    res = EngineResults()

    results = data.get("results", [])

    for item in results:
        res.add(
            res.types.MainResult(
                url=item.get("url", ""),
                title=item.get("title", ""),
                content=item.get("content", ""),
                publishedDate=_parse_published_date(item.get("published_date")),
                score=item.get("score"),
            ),
        )

    return res


# Default web searches use the API Pool only if at least one API is configured.
# Explicit engine/bang choices, as well as non-web categories, are unchanged.
def _broker_has_configured_providers() -> bool:
    if not _broker_enabled():
        return False
    import json
    from urllib.parse import urlsplit, urlunsplit
    from urllib.request import ProxyHandler, build_opener

    endpoint = urlsplit(broker_url)
    if not local_http_endpoint(broker_url):
        return False
    status_url = urlunsplit((endpoint.scheme, endpoint.netloc, "/status", "", ""))
    try:
        opener = build_opener(ProxyHandler({}))
        with opener.open(status_url, timeout=0.35) as response:
            if response.status != 200:
                return False
            payload = json.loads(response.read(65536))
        return isinstance(payload, dict) and any(
            provider.get("configured") is True
            for provider in payload.get("providers", ())
            if isinstance(provider, dict)
        )
    except (OSError, ValueError, TypeError, KeyError):
        return False


def apply_default_search_priority(search_query, raw_text_query, form) -> None:
    """Prefer API Pool in default general/web searches; otherwise use free engines.

    Manual !bang and engines= selection must continue to behave as requested.
    """
    if not _broker_enabled() or not _client_authorization():
        search_query.engineref_list = [
            ref for ref in search_query.engineref_list if ref.name != "api pool"
        ]
        return
    if form.get("engines") or raw_text_query.specific:
        return
    selected_categories = set(search_query.categories)
    if not selected_categories or not selected_categories <= {"general", "web"}:
        return

    pool = [ref for ref in search_query.engineref_list if ref.name == "api pool"]
    if not pool:
        return  # API Pool disabled by settings or the user's preferences.

    if _broker_has_configured_providers():
        search_query.engineref_list = pool
    else:
        # Don't make an API request when no API credentials are configured.
        search_query.engineref_list = [
            ref for ref in search_query.engineref_list if ref.name != "api pool"
        ]
