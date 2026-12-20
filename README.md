# searxng-windows

English | [简体中文](README.zh-CN.md)

A native Windows installer and maintenance toolkit for running a self-hosted
SearXNG instance without Docker. Use it directly in a browser or as a local
SearXNG-compatible search backend for tools and AI agents.

## Highlights

- Installs and runs SearXNG natively on Windows; Docker is not required
- Listens locally at `http://127.0.0.1:8888`
- Includes an optional API-first fallback gateway for Parallel, Tavily, Brave,
  Firecrawl, and free SearXNG engines
- Stops after the first API provider with results, then uses
  Bing/Sogou/Qwant/Mojeek only when the API tier is unavailable or empty
- Uses standard Python and a virtual environment
- Supports optional outbound proxy settings
- Includes install, start, stop, update, health-check, and logon-startup scripts
- Applies the required Windows compatibility patch automatically
- Keeps API keys, local state, logs, and generated configuration out of Git

## Who is this for?

- Windows users who want a local SearXNG instance without Docker Desktop
- Developers and AI-agent users who need a local SearXNG-compatible HTTP endpoint
- Users who prefer to control configuration, logs, and proxy routing on their own PC
- Anyone who wants serial API fallback without caching provider results

> SearXNG and the optional API Pool are self-hosted gateways, not offline search
> indexes. Queries are still sent to configured upstream search engines or API
> providers, so do not include passwords, API keys, or other sensitive data.

## Requirements

- Windows 10 or Windows 11
- Python 3.11 or 3.12 x64
- Internet access during installation
- Git is not required; the installer downloads the upstream source ZIP and skips filenames that Windows cannot create
- The full installation workflow is CI-tested on Windows Server 2022/2025 with Python 3.11/3.12; desktop Windows 10/11 configurations can differ

## Quick Start

1. Download these two files from the latest GitHub Release into the same folder:
   - `install-searxng-windows.cmd`
   - `install-searxng-windows.ps1`
2. Double-click `install-searxng-windows.cmd`.
3. Open `%USERPROFILE%\Apps\searxng-windows` and double-click
   `start-searxng.cmd`.
4. Optionally double-click `check-searxng.cmd` to verify service health.
   This does not spend API provider credits.
5. Open `http://127.0.0.1:8888`.

The PowerShell scripts under `scripts\` remain available for automation and
advanced options.
New installations follow the browser UI language. Existing `config/settings.yml`
files remain unchanged; to switch an older Chinese-language installation to
browser detection, set `ui.default_locale` to `""` and restart SearXNG.

The default installation directory is:

```text
%USERPROFILE%\Apps\searxng-windows
```

The bootstrap installer resolves the latest Release by default, downloads that
package and upstream SearXNG, safely extracts the source ZIP while skipping
Windows-incompatible Unix template filenames, creates a virtual environment,
installs dependencies, generates a local `secret_key`, and applies the Windows
patches. Existing `config/settings.yml` and `config/api-pool.env` files are preserved.

## Client Integration

The normal local SearXNG endpoint is:

```text
http://127.0.0.1:8888
```

SearXNG-compatible clients can use the standard JSON search endpoint, for example:

```text
http://127.0.0.1:8888/search?q=example&format=json
```

Port `8888` serves ordinary HTML and JSON searches without credentials. These
requests use free engines and cannot trigger the API Pool. Send the local Broker
bearer credential on an `8888` request to opt into API-first general/web routing
when provider keys are configured. Port `8890` is the authenticated JSON
gateway. If no provider keys are configured, free search still works.

## Optional API Pool

The API Pool is installed but **disabled by default**. While disabled, its local
Broker is not started and normal SearXNG engines work as usual.

To enable it:

1. Edit `%USERPROFILE%\Apps\searxng-windows\config\settings.yml`.
2. Change the `api pool` entry from `disabled: true` to `disabled: false`.
3. Optionally add API provider keys to `config\api-pool.env`. The installer creates
   this file with empty placeholders; leave them blank to use the free SearXNG
   fallback without a paid API provider:

```dotenv
BRAVE_API_KEY=
FIRECRAWL_API_KEY=
TAVILY_API_KEY=
PARALLEL_API_KEY=
API_POOL_PRIORITY=parallel,tavily,brave,firecrawl
```

4. Restart SearXNG. If an old Broker is still running, stop it before starting
   the updated package.
5. Keep ordinary browsers/clients on `8888` for free search. For API-first,
   configure an `Authorization: Bearer <credential>` header on `8888` or `8890`.
   See [locating the credential](api_pool/README.md#local-search-credential).

The Broker starts only while the API Pool is enabled. It listens on
`http://127.0.0.1:8890`, exposes a SearXNG-compatible search endpoint, and uses
this sequence:

```text
Parallel -> Tavily -> Brave -> Firecrawl -> Bing/Sogou/Qwant/Mojeek free fallback
```

It stops after the first API provider with results, so one search does not
consume all configured quotas. Empty results continue to the next API provider.
Only when the API tier is unavailable or empty does the gateway query the free
Bing, Sogou, Qwant, and Mojeek engines through SearXNG on port `8888`. This also
works when **no API keys are configured**, provided the free search backend is
reachable. If the API Pool is disabled, clients should stay on port `8888` and
use ordinary SearXNG directly.

Relative `time_range=day|week|month|year` filters are best-effort: engines with
native support receive the restriction, while unsupported engines still search
without it. Results may therefore include older pages or lack a known publication
date. Date-limited Tavily searches request publication metadata where available
without discarding undated sources. Exact boundaries use `date_after` and
`date_before` in `YYYY-MM-DD` format. For time-sensitive research, verify dates
on the original pages. See [`api_pool/README.md`](api_pool/README.md) for the API,
provider state, and fallback details.

## Proxy Configuration

Proxy use is disabled by default. If outbound searches time out, edit
`config/settings.yml` and enable the example proxy block:

```yaml
outgoing:
  request_timeout: 10.0
  max_request_timeout: 20.0
  extra_proxy_timeout: 10
  proxies:
    all://:
      - http://127.0.0.1:10808
```

Replace the address with your proxy. Pass the same proxy to the launcher so the
API Pool and supporting tools receive standard proxy environment variables:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\Apps\searxng-windows\scripts\start.ps1" -ProxyUrl "http://127.0.0.1:10808"
```

## Common Operations

For normal desktop use, double-click these files in the installation directory:

```text
start-searxng.cmd   Start SearXNG and the configured API Pool
stop-searxng.cmd    Stop this installation’s SearXNG and API Pool
check-searxng.cmd   Check service health without issuing searches
```

API Pool starts only when enabled in `config/settings.yml` and at least one
provider is configured. If it is not configured or cannot start, SearXNG still
starts with free search. Starting again does not duplicate running services.
If another program owns the SearXNG port, the launcher reports the conflict
and leaves it alone. After changing API Pool settings, run `stop-searxng.cmd`,
then start again. You can still pass a custom `-EnvFile` to `start.ps1`.

The command-line equivalents are:

```powershell
$Root = "$env:USERPROFILE\Apps\searxng-windows"

# Start SearXNG and the API Pool when configured
powershell -ExecutionPolicy Bypass -File "$Root\scripts\start.ps1"

# Stop local services
powershell -ExecutionPolicy Bypass -File "$Root\scripts\stop.ps1"

# Check service health (add -LiveSearch for a real upstream search)
powershell -ExecutionPolicy Bypass -File "$Root\scripts\check.ps1"

# Update the downloaded upstream SearXNG source and dependencies
powershell -ExecutionPolicy Bypass -File "$Root\scripts\update.ps1"

# Register startup at Windows logon
powershell -ExecutionPolicy Bypass -File "$Root\scripts\register-startup-task.ps1" -Root $Root
```

`update.ps1` rebuilds the upstream commit and dependencies locked by this Windows release. To upgrade to a newer set, run the installer from a newer release. Your settings and API Pool data are preserved. The installer verifies the upstream ZIP and every Windows wheel before installing. On failure it restores the previous source and virtual environment and attempts to restart a previously running service.

## Advanced Installation from a Git Clone

```powershell
git clone https://github.com/Kerberos255/searxng-windows.git
cd searxng-windows
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Root "$env:USERPROFILE\Apps\searxng-windows"
```

The install script creates `config/settings.yml` and generates its local secret
automatically when the file does not already exist. Use `-RuntimePython` with a
full executable path when `python` is not available in `PATH`. The bootstrap
installer accepts `-Ref v0.2.7` when a specific release must be pinned.

## Troubleshooting

**Installation does not create runtime logs.** After installation, start the
service with `start-searxng.cmd`. If startup fails before the background process
is created (for example, an invalid path or a missing helper script), the log
files may **not exist at all**. In that case, read and copy the error shown in
the CMD window first; the absence of a log is not itself a separate failure.

When background startup proceeds, output is redirected into these files in the
**installation root** (normally `%USERPROFILE%\Apps\searxng-windows`):

```text
searxng-run.log          SearXNG launcher standard output
searxng-run.err.log      SearXNG launcher standard error
broker-run.log          API Pool launcher standard output (when enabled)
broker-console.err.log  API Pool launcher standard error (when enabled)
broker-run.err.log      API Pool diagnostic warnings/errors (when enabled)
```

The error logs may exist but be empty when startup succeeds. API Pool logs are
not expected while the API Pool is disabled. After startup, run
`check-searxng.cmd` to check local service health without making a live search;
use `scripts\check.ps1 -LiveSearch` for an upstream JSON search test (which may use
provider credits).

Installation folders containing spaces or non-ASCII characters are supported.
Avoid square brackets (`[` or `]`) in installation paths: Windows PowerShell 5.1
cannot reliably redirect process logs for those paths, so the launcher reports
an error before creating the background process.

- Port `8888` is SearXNG; port `8890` is the optional API Pool Broker.
- A failed search engine does not normally block results from other engines.
- DuckDuckGo variants are disabled in the template because shared or proxied
  traffic frequently triggers CAPTCHA challenges.
- The SearXNG Brave engine scrapes Brave's public results and does not use the
  official Brave API key. The API Pool's Brave provider does use that key.

## Repository Boundaries

This repository intentionally does not contain:

- a virtual environment or a copied SearXNG source tree
- generated `config/settings.yml` or real API keys
- `config/api-pool.env`, SQLite state, logs, PID files, or downloaded archives
- machine-specific client configuration

## CI and Releases

Pushes and pull requests run Windows CI: PowerShell launcher regression tests,
Python compilation, API Pool unit tests, and public-package safety checks.
Integration jobs also install SearXNG, launch and health-check it, stop and
reinstall while preserving settings, and test an upstream source update. A
separate matrix downloads the actual CMD and PowerShell bootstrap installers
from GitHub and tests Windows Server 2022/2025 with Python 3.11/3.12. The
extended case starts both SearXNG and the API Pool, exercises the no-key free
fallback, injects an update failure to verify rollback, and checks that both
service ports close after stopping.

Pushing a semantic version tag such as `v0.2.7` triggers the Release workflow.
It verifies that the tagged commit belongs to `main` and **must pass a real
GitHub-downloaded installer, dual-service, and rollback smoke test before**
building release assets. It then produces the ZIP and bootstrap installers,
generates SHA-256 checksums, and publishes a GitHub Release automatically.

## License

The deployment scripts, standalone API Pool Broker, and documentation are MIT
licensed.

SearXNG is downloaded from its upstream project and is licensed under
AGPL-3.0-or-later. The small `patches/api_pool.py` SearXNG engine adapter is also
marked AGPL-3.0-or-later. Distributions that bundle SearXNG source or modified
SearXNG files must comply with its upstream license.
