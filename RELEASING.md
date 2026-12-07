# Releasing

Releases are cut by hand from `main`; automation is deliberately absent (see
below).

## Before tagging

On the commit to release:

1. `just test` is green.
2. Every live gate passes against the DiffBandit checkout at the SHA pinned in
   `.github/workflows/ci.yml`: `just live`, `just live-browser`,
   `just live-compose`, `just revisions`, `just restart`.
3. A fresh clone with a clean `stdpath('data')` can install the plugin, run
   the documented workflow, and find its note database; see
   `:help hunknotes-install`.

## Cutting a release

1. Confirm the reviewed, gated commit is on an up-to-date, clean `main`.
2. Choose the next SemVer version, `vMAJOR.MINOR.PATCH` (first: `v0.1.0`).
3. `git tag vMAJOR.MINOR.PATCH && git push origin vMAJOR.MINOR.PATCH`
4. Create the GitHub release from the tag; write notes from the included
   commits, since there is no changelog.
5. Verify installation from the tagged release.

## Versioning and rollback

- Releases follow SemVer.
- Rollback: disable the plugin or pin the previous tag; the DuckDB database is
  untouched and reusable.

## Deliberately deferred

- Release automation (release-please) and write-scoped tokens are not set up.
