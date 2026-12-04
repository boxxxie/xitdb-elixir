# Implementation Plan: GitLab CI Managed Sharded Hetzner Muex Runner & ZSTD Parquet Archiving

## Phase 1: Harden Scripts on `ci/gitlab-muex-runner`

- [ ] Task: Fix `scripts/ci/muex_hetzner_shard.sh`
    - [ ] Switch `mix muex` to stdout redirection (`--format json > .tmp/muex_${SHARD_NAME}.json || true`), remove invalid `--fail-at`/`--output` flags, and assert non-empty JSON output.
    - [ ] Fail explicitly when the SSH readiness loop times out.
    - [ ] Update default snapshot/server type to `xitdb-muex-cx43` with multi-location fallback.
- [ ] Task: Fix `scripts/ci/muex_hetzner_cleanup.sh`
    - [ ] Delete matching `muex-key-<id>` SSH keys during `--sweep-stale`.
- [ ] Task: Fix `scripts/ci/muex_parquet.py` & `.gitlab-ci.yml`
    - [ ] Create parent directories for `output_parquet` and escape single quotes in DuckDB SQL paths.
    - [ ] Ensure `summary_by_file.tsv` is printed even when `muex:merge` exits non-zero.
    - [ ] Add Python `unittest` coverage for `muex_parquet.py`.

## Phase 2: GitLab CI Verification & PR

- [ ] Task: Verify end-to-end on GitLab CI
    - [ ] Configure `HCLOUD_TOKEN` in GitLab CI variables and trigger a manual shard + merge run.
    - [ ] Confirm Parquet + TSV artifacts upload cleanly and 0 Hetzner VMs / SSH keys remain.
    - [ ] Open PR for `ci/gitlab-muex-runner`.
