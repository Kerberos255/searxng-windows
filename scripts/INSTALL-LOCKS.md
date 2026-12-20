# Refreshing the Windows install locks

Install and update use the upstream commit and ZIP digest in `config/upstream.lock.json`
and the corresponding `config/requirements-win-3.11.lock` or
`config/requirements-win-3.12.lock`. Dependency pins include the build tools and
the API Pool's dependencies. No source distributions are accepted. The installer
uses Python's bundled `ensurepip` to bootstrap pip without reaching the network;
the lock then verifies the downloaded wheels.

## Initial pin provenance

The first pinned SearXNG commit is
[d370bd309721f54f4548c93c13fc2161153c4634](https://github.com/searxng/searxng/commit/d370bd309721f54f4548c93c13fc2161153c4634).
It is the last official `master` commit before both upstream downloads logged
by the [v0.2.10 Windows smoke job](https://github.com/Kerberos255/searxng-windows/actions/runs/50389651786/job/155464326518).
The older logs did not record an archive digest; the archive at the exact commit
was downloaded separately and checked against the pinned SHA-256. The initial
dependency versions came from that run's clean Windows 3.11/3.12 jobs, including
the broker and packaging tools. The 45 PyPI pins were queried in OSV on
2026-12-20; the database returned no matching advisories at that point.
Dependency hashes were taken from the official PyPI release metadata.

## Refresh deliberately

1. Review an exact new upstream commit and its dependency changes. Download
   `https://codeload.github.com/searxng/searxng/zip/<commit>` from the official
   repo over HTTPS, review the commit/tree and calculate its SHA-256 yourself
   (`Get-FileHash <file> -Algorithm SHA256`). Do not substitute a hash from an
   installer error or resolve a moving branch inside the installer.
2. On disposable Windows x64 CPython 3.11 and 3.12 environments, resolve upstream
   `requirements.txt`, project `api_pool/requirements.txt` and the chosen pip,
   setuptools and wheel together. Resolve from official PyPI and require
   wheels. Review every direct and transitive version, wheel availability
   for both supported runtimes, and current advisories. Prepare a plain
   `package-name==version` list for the common dependency closure.
3. Generate candidates in a new directory, then review the changes:
   `python scripts/refresh-install-locks.py --commit <40-hex-commit> --sha256 <64-hex-hash> --pins reviewed-pins.txt --output reviewed-locks`.
   Do not run this maintainer utility from the installer. Keep the source lock
   and both dependency locks in the same review and release. If dependency
   versions cannot be shared, resolve separately and adapt the maintainer
   utility rather than forcing either runtime to install a bad combination.
4. Run the clean install, search/health, update, update rollback and no-Git
   tests on both Windows runtimes before shipping. Include a mismatch test
   showing an incorrect source hash or wheel hash cannot replace the working
   install. Run `pip check` and compare the installed versions to the
   corresponding lock. Missing or yanked artifacts need a reviewed refresh,
   not a version or digest bypass.
