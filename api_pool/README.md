# API Pool Broker

The API Pool is a local-only search broker. It can be used either as one SearXNG
engine or as a SearXNG-compatible gateway for local tools and AI agents. It tries
API providers serially and stops after the first non-empty successful response,
so multiple quotas are not consumed by every search.

Default order:

```text
Parallel -> Tavily -> Brave -> Firecrawl
```

The public Windows template keeps this engine disabled by default. Set the
`api pool` entry in `config/settings.yml` to `disabled: false` before starting
the Broker through the normal `start.ps1` workflow.

## Configuration

Copy `config/api-pool.env.example` to `config/api-pool.env` and fill only the
providers you want to enable:

```dotenv
BRAVE_API_KEY=
FIRECRAWL_API_KEY=
TAVILY_API_KEY=
PARALLEL_API_KEY=
API_POOL_PRIORITY=parallel,tavily,brave,firecrawl
```

The real `config/api-pool.env` is ignored by Git. Process environment variables
take precedence over the env file.

## Behavior

- One provider succeeds: return its results and stop.
- One provider returns no results: try the next API provider in gateway mode.
- Quota exhausted: persist the state and try the next provider.
- HTTP 429, timeout, connection error, or server error: enter cooldown and try the next provider.
- Invalid or missing key: mark unavailable/misconfigured and skip it.
- Gateway mode: only after every API provider fails or returns no results, query
  the configured free SearXNG engines (default: Bing, Sogou, Qwant, and Mojeek).
- SearXNG engine mode: all providers unavailable returns an empty result list so
  other SearXNG engines can still contribute.
- Quota-exhausted providers are probed at low frequency with a single-flight lease.
- `time_range` supports day/week/month/year. `date_after` and `date_before`
  accept exact `YYYY-MM-DD` boundaries where the upstream provider supports them.
- Parallel supports `date_after` but not `date_before`; exact upper-bound queries
  skip Parallel and continue with Tavily to avoid spending a Parallel request on
  a filter it cannot enforce.

Provider state is stored locally in `api_pool/data/api_pool.sqlite`. The database
contains status and counters only; API keys are never stored in SQLite or returned
by `/status`.

## Local search credential

The normal Broker launcher creates a per-install bearer credential on first
start. On Windows, it lives under your current user profile:
`%LOCALAPPDATA%\SearXNG-Windows\broker\`. In PowerShell, run the following from
the installation root to show the credential **file path**, not the credential:

```powershell
.\.venv\Scripts\python.exe .\api_pool\auth.py
```

Set `Authorization: Bearer <file contents, trimmed>` in a local client's private
header configuration. This is not a provider key. Never use it in a URL or
publish the file; do not point credentialed clients at a proxy or remote host.
The bundled skill's search script reads the file when its path is set via
`SEARXNG_BROKER_TOKEN_FILE` and refuses non-loopback destinations as well as
redirects. On the launcher this same optional variable overrides the storage
path; use a private directory accessible only to the launching Windows account.
Run both launchers under the same account. This credential does not isolate
different processes already running with that account's permissions.

Unauthenticated requests to `8888`, including from an ordinary browser, still
use the free engines. To retain API-first there, configure the same bearer header
for that origin only. Clients without custom headers can stay on `8888` for free
search. For all `8890/search` calls (even if no paid keys are configured), a missing
or invalid credential returns 401; health and status remain read-only and do not
show the credential.

## Endpoints

- `GET http://127.0.0.1:8890/health`
- `GET http://127.0.0.1:8890/status`
- `GET http://127.0.0.1:8890/search?q=...&format=json`
- `POST http://127.0.0.1:8890/search`

Example request:

```json
{
  "query": "httpx proxy parameter",
  "pageno": 1,
  "time_range": "month",
  "date_after": "2026-06-01",
  "date_before": "2026-06-30",
  "safesearch": 0,
  "max_results": 10,
  "fallback_on_empty": true
}
```

SearXNG-compatible clients should use `http://127.0.0.1:8888` while the API Pool
is disabled. After enabling the API Pool, credentialed clients can use
`http://127.0.0.1:8890` for the serial API-first chain. The gateway falls
back to `SEARXNG_BACKEND_URL` only when the API tier produces no results.

Firecrawl is called in search-only mode (`sources: ["web"]`) without
`scrapeOptions`, avoiding additional page-scraping credit consumption.

## Tests

```powershell
python -m pip install -r api_pool\requirements.txt
python -m unittest discover -s api_pool\tests -v
```

The test suite uses mocked upstream APIs and does not need real credentials.

### Connection reuse and time limits

The Broker reuses a small HTTP connection pool for each proxy mode and preserves
sequential provider priority. Gateway requests default to a 27-second overall
budget, reserving 10 seconds for the free SearXNG fallback; calls from the
SearXNG engine adapter use a separate 17-second budget. Each provider is limited
to the smaller of its own 15-second timeout and the remaining request budget.
Connection and pool waits have shorter limits. These values can be overridden
with the optional environment settings in `config/api-pool.env.example`.

Diagnostic warnings are rotated (1 MiB, three backups). HTTP access logs with
user search strings are disabled; exceptions are logged by provider and error
type rather than by exposing search URLs or API credentials.
