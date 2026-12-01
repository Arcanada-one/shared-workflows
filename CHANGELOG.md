# Changelog

## Unreleased

- **fix(deploy-static-site):** the generated `build-info.php` now refuses only a
  direct web request for itself (`get_included_files()[0] === __FILE__`). The
  previous guard required every caller to define `CUBRIM_ENTRY`, so any PHP site
  that includes the stamp from its own pages answered 404 with an empty body on
  every page under web SAPI. CLI behaviour is unchanged. A caller that commits
  its own `build-info.php` must match the new canonical stamp byte for byte.
- **fix(deploy-static-site)!:** the publish sync now refuses to deploy when the
  files it would copy include a dot-named entry (a `.git` file, `.env*`,
  `.gitignore`, a tool directory, `.DS_Store`). Only a real `.well-known/`
  directory is allowed, and dot names inside it are refused too. Refusal lists
  the paths, never contents, and happens before the live webroot is touched.
  Directories the sync never copied are still skipped in the source. The binding
  check runs on the staged tree, which is created anew for every run (`mktemp -d`,
  no per-commit path) and must pass in full before the live webroot is renamed.
  Every symbolic link in the payload is refused. **Breaking for a caller
  whose publish tree holds such an entry, once it moves its pin here**: with
  `publish_dir: .` a root `.gitignore` is enough. A build can remove the entry or
  publish a subdirectory. A publish directory that is itself a symbolic link is
  refused.
- **fix(runners):** isolate pnpm 11+ stores per self-hosted runner so concurrent
  jobs that share one OS user no longer contend on
  `~/.local/share/pnpm/store/v11/index.db` (`ERR_PNPM_ERR_SQLITE_ERROR`). Adds
  `scripts/render-runner-pnpm-store-dropin.sh` (systemd drop-in body),
  `.github/actions/isolate-pnpm-store` (job-level `pnpm_config_store_dir`), and
  Bats/assert coverage that locks `pnpm_config_store_dir` (not
  `npm_config_store_dir`) as the working control. Does not apply drop-ins on
  production hosts; Root/ops installs the rendered unit file.
- **fix(runners):** drop-in renderer fails closed on missing `_work`,
  `..` segments, and charset outside `[A-Za-z0-9/._-]` (blocks Environment=
  line injection). Composite action resolves the same canonical
  `<runner>/_work/_pnpm-store` via `resolve-runner-pnpm-store-dir.sh` and
  refuses temps outside `*/_work/`.
- **fix(deploy-static-site):** Cloudflare purge no longer hides a missing
  `CF_API_TOKEN` behind a green deploy. New input `cloudflare_purge` defaults to
  `required` (fail closed when the secret is not forwarded); `optional` keeps the
  legacy skip; `off` disables purge. Callers must pass `secrets.CF_API_TOKEN`.
  Rotating a dead org token remains an operator step (shared-workflows#9).

## v1.3 — 2026-07-11

- **fix(deploy-static-site):** warn at 80% disk usage and stop before build at
  90%; exclude dependency/cache directories from every publish payload; retain
  only the two newest rename-based rollback generations after a green health check.
- **feat(runner-workdir-janitor):** add a dry-run-first reusable janitor for
  trusted private callers. It refuses cleanup while `Runner.Worker` is active and
  deletes only reproducible artifacts below explicitly configured runner roots.
- Regression coverage: deterministic Bats suites for thresholds, rsync filters,
  rollback retention, path/symlink guards, dry-run behavior, and busy runners.
  (QCK-0052)

## v1.2 — 2026-07-03

- **feat(deploy-static-site):** footer build-stamp — a new step writes
  `build-info.php` (`$config['build_sha'] = '<short-sha>'`) from this site repo's
  `github.sha` into the checked-out tree before the atomic install. Parity with
  `Projects/Websites/deploy.sh` `write_build_stamp`: preserves the footer build-SHA
  and the ecosystem drift detector (`check-repo-site-sync.sh`) after a site migrates
  off `deploy.sh` to gh-actions. Under gh-actions the site repo is the payload's
  source of truth, so `github.sha` is the correct stamp (not a cross-repo SHA). (INFRA-0320)
- **feat(deploy-static-site):** Cloudflare cache purge (opt-in) — after a green
  health check, purges the deployed domain's CF zone (`purge_everything`) so direct
  links reflect the deploy immediately. Parity with `deploy.sh`. Fail-soft: if the
  `CF_API_TOKEN` secret is unset, or the domain is not a CF zone, the purge is
  skipped with a note — the deploy already succeeded and the edge cache self-expires.
  Migration stays unblocked when the CF secret is not yet provisioned. (INFRA-0320)
- The floating `v1` tag is moved to this commit so existing `@v1` callers pick up
  both features; `v1.2` is the immutable pin.

## v1.1 — 2026-07-02

- **fix(deploy-static-site):** health check now follows redirects (`curl -fsSL`)
  and accepts any final `2xx`. Previously it required exactly `200` on `/` with
  no `-L`, so any site issuing a language/canonical redirect (`/` → `/en/`)
  was misreported as unhealthy and rolled back. Discovered on the first live
  migration (cubrim.com, INFRA-0301) which returns `302 → /en/`. (INFRA-0318)
- **fix(deploy-static-site):** health probe adds `-k` — it resolves to 127.0.0.1
  (bypassing the CDN) so it hits the origin cert (Cloudflare origin / self-signed),
  which is not a publicly-trusted chain; without `-k` an http->https redirect on
  loopback fails cert verification (curl 60). Edge TLS is validated by the CDN.
- The floating `v1` tag is moved to this commit so existing `@v1` callers pick
  up the fix; `v1.1` is the immutable pin.

## v1 — 2026-06-30

- Initial `deploy-static-site.yml`: push-to-main deploy onto arcana-www
  self-hosted runner, atomic install (temp-dir + double `mv`), health check
  with rollback, Ops Bot failure notification. (INFRA-0302)
