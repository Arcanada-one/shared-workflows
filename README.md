# shared-workflows

Reusable GitHub Actions workflows for the Arcanada ecosystem.

Public because cross-organization `workflow_call` on the GitHub Free plan
requires the reusable workflow to live in a public repository. This repo holds
reusable workflow definitions and their tested shell helpers — no secrets and no
directly scheduled self-hosted jobs run here.
Per-site callers (in private site repos) reference these via
`uses: Arcanada-one/shared-workflows/.github/workflows/<name>.yml@v1`.

## Workflows

### `deploy-static-site.yml`

Push-to-main deploy for static / PHP sites onto the `arcana-www` self-hosted
runner. Atomic install via temp-dir + double `mv` (opcache-safe — no fpm reload
needed). Inputs: `domain`, `webroot`, optional `build`, `health_scheme`.

Pipeline: checkout → live caller main check → disk preflight → optional build →
source stamps → validate Cloudflare purge inputs → stage → recheck caller main →
atomic install → origin health and exact revision checks →
Cloudflare cache purge → public generation and revision verification → prune eligible
archives. A failed step triggers the Ops Bot notification.

**Disk controls.** Before dependency installation/build, the workflow warns at
80% filesystem usage and fails at 90%. The publish rsync excludes dependency and
cache directories (`node_modules`, `.cache`, `.venv`, and equivalents) at every
depth while preserving legitimate `dist`/`build` content. After purge and public verification, it keeps the two newest sequenced
archives, the current predecessor, the newest verified generation, later generations and the predecessors of
unverified retirement attempts. A later successful deploy leaves those
predecessors available for recovery. Host-local verification records survive later runs. Archives
without a trusted sequence remain available.

**Forward-only deployment.** The shared workflow checks the caller's live main
tip before deployment preparation and again just before the live webroot moves.
A superseded push skips. A stale manual dispatch, a non-main ref, or an API
response that cannot prove the live main SHA fails the workflow.

**Source stamps.** The workflow exposes the full 40-hex source SHA in
`SOURCE_COMMIT` and `build-info.php` (`$config['build_sha']`). Same-repository
builds default to the caller commit. For a cross-repository build, pass the
verified public revision as `public_source_sha`. Existing matching stamps are
preserved byte for byte. A caller can supply `SOURCE_COMMIT`, the canonical PHP
stamp written by `scripts/write-build-info.sh`, or both. Conflicting or
noncanonical stamps fail before install. The PHP stamp answers 404 only when
requested directly; a page that includes it still receives `build_sha`. Before purging
the edge, the workflow requires the exact `SOURCE_COMMIT` from the loopback
origin with HTTP 200. Configure the origin to serve that file directly.

**Cloudflare cache purge.** After a green health check the workflow purges the
deployed domain's CF zone (`purge_everything`) so direct links reflect the deploy
immediately. Input `cloudflare_purge` (default `required`):

- `required` — a missing `CF_API_TOKEN` or an empty zone lookup fails the job.
  Forward `secrets.CF_API_TOKEN` with an explicit map or `secrets: inherit`.
- `optional` — log a skip when the secret is unset or the zone lookup is empty.
- `off` — skip purge entirely.

Input `cloudflare_zone` defaults to `auto`, which resolves the deployed domain's
zone before the webroot moves. Set `cloudflare_zone: none` only for a non-Cloudflare
domain with `optional` or `off` mode. Pairing `none` with `required` fails before
installation. An allowed skip logs the decision without requesting a purge.
Grant the token `Zone.Zone:Read` and `Cache Purge:Purge` for the target zone.
HTTP errors, ambiguous zone results, a missing or mismatched zone name, and
unsuccessful API responses fail the workflow. A failed purge leaves a healthy origin and its predecessor in place
and skips pruning. An origin health failure restores the predecessor from the
same install. The public check requires HTTP 200 and the unique attempt
marker at its HTTPS `.well-known` URL, plus HTTP 200 and the exact full SHA at
the public HTTPS `SOURCE_COMMIT` URL. The workflow logs the observed SHA and
records the verified generation before pruning. A failed public readback
restores the predecessor. If this is the first install, a failed origin or
public check moves that generation out of the webroot and restores its prior
absence. An allowed purge skip still requires a public revision check before
pruning. Both bearer credentials reach curl through config on stdin with
redirect following disabled.

The origin health check connects to loopback without a proxy and follows at
most three redirects on the same host. It allows a redirect from HTTP to HTTPS
and requires a final `2xx`. During rollback the recorded device and inode identify
the live attempt even if its marker is lost. After restoring an archive the
workflow verifies origin health and compares the recorded predecessor SHA when
one is available. The predecessor SHA for a legacy archive remains unverified.

Caller example (in a private site repo, `.github/workflows/deploy.yml`):

```yaml
name: deploy
on: { push: { branches: [main] } }
jobs:
  call:
    uses: Arcanada-one/shared-workflows/.github/workflows/deploy-static-site.yml@v1
    with:
      domain: example.com
      webroot: example.com
      # cloudflare_purge: required  # default
    secrets:
      CF_API_TOKEN: ${{ secrets.CF_API_TOKEN }}
```

Origin: INFRA-0302 (parent INFRA-0299).

### `runner-workdir-janitor.yml`

Reusable cleanup for private consumer repositories. It targets explicitly supplied
self-hosted runner roots and removes only reproducible build/dependency directories
below `_work/<repo>/<repo>`. It never removes source files, `.git`, `_tool`,
`_actions`, `_diag`, webroots, or paths outside configured roots.

Dry-run is the default. The janitor refuses all cleanup while an exact
`Runner.Worker` process is active; the permanently running `Runner.Listener` does
not count as a job. Schedule this workflow only from a trusted private repository:

```yaml
name: runner-workdir-maintenance
on:
  schedule:
    - cron: '17 2 * * 0'
  workflow_dispatch:
jobs:
  dry-run:
    uses: Arcanada-one/shared-workflows/.github/workflows/runner-workdir-janitor.yml@v1
    with:
      dry_run: true
```

Review the uploaded report before changing a private caller to `dry_run: false`.
The deploy workflow never invokes this janitor.

### Per-runner pnpm store isolation

Self-hosted fleets that run several `Runner.Listener` units as one OS user
(for example every `arcana-prd-general-*` as `ci-runner`) share
`~/.local/share/pnpm/store/v11/index.db` by default. Concurrent `pnpm install`
jobs then contend on that SQLite index and can fail with
`[ERR_PNPM_ERR_SQLITE_ERROR] disk I/O error` even when the host disk itself is
healthy.

Two complementary fixes ship here:

1. **Host drop-in (preferred for the whole fleet).** Render a systemd drop-in
   that sets `pnpm_config_store_dir=<runner-root>/_work/_pnpm-store` (mirrors the
   existing per-runner `npm_config_cache` pattern). Do **not** use
   `npm_config_store_dir` for pnpm 11 — it is ignored.

```bash
# Requires an existing <runner-root>/_work directory; refuses relative paths,
# '..' segments, and characters outside [A-Za-z0-9/._-] (no Environment= injection).
./scripts/render-runner-pnpm-store-dropin.sh /opt/arcanada-runners/arcana-prd-general-11 \
  > /tmp/30-pnpm-store.conf
# Root/ops installs the file under the unit's .service.d/ and reloads; this
# repository never mutates production hosts.
```

2. **Job-level composite (immediate, per workflow).** Call before any
   `pnpm install`:

```yaml
- uses: Arcanada-one/shared-workflows/.github/actions/isolate-pnpm-store@<sha>
```

Regression coverage: `tests/pnpm-store-isolation.bats` plus
`scripts/assert-pnpm-store-isolation.sh` (pinned `pnpm@11.20.0` via corepack).
