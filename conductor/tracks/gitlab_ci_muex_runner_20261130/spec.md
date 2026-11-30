# Specification: GitLab CI Managed Sharded Hetzner Muex Runner & ZSTD Parquet Archiving

## Overview

Running long Muex mutation-testing shards from a local workstation requires keeping the local machine powered on for 2–4 hours until SSH/SCP completes and VMs are cleaned up. Moving orchestration to GitLab CI allows manual or scheduled sharded Hetzner Cloud runs that provision ephemeral VMs, convert reports to ZSTD Parquet, upload artifacts, and guarantee cleanup even if a job fails or times out.

Initial draft scripts are preserved on branch `ci/gitlab-muex-runner` (`a1d7617`: `.gitlab-ci.yml`, `scripts/ci/muex_hetzner_shard.sh`, `scripts/ci/muex_hetzner_cleanup.sh`, `scripts/ci/muex_parquet.py`).

## Functional Requirements

1. **GitLab CI Pipeline (`.gitlab-ci.yml`)**
   - Manual and scheduled `muex:shard` matrix jobs fanning out across Hetzner VMs.
   - `muex:merge` job merging shard Parquets into a single ZSTD Parquet + TSV summary and enforcing `MUEX_FAIL_AT`.
   - Scheduled `muex:cleanup-stale` job sweeping orphaned VMs and SSH keys.
   - Always print `summary_by_file.tsv` even when `muex:merge` fails the score threshold.

2. **Hetzner Shard Runner (`scripts/ci/muex_hetzner_shard.sh`)**
   - Default to the 160 GB snapshot (`xitdb-muex-cx43`) with multi-location / server-type fallback (`cx43`, `cpx42`, `cx53`).
   - Invoke `mix muex` with valid CLI flags (`--format json > .tmp/muex_${SHARD_NAME}.json || true`) and verify the JSON file is non-empty before converting to Parquet.
   - Fail explicitly if SSH readiness times out after 60s.
   - Configure a `systemd-run` dead-man's switch to auto-poweroff the VM if the CI runner dies.

3. **Idempotent Cleanup (`scripts/ci/muex_hetzner_cleanup.sh`)**
   - Delete both the ephemeral `muex-<id>` server and its `muex-key-<id>` SSH key in `after_script`.
   - In `--sweep-stale`, delete both stale `muex-*` servers and their corresponding `muex-key-*` SSH keys.

4. **Resilient ZSTD Parquet Converter (`scripts/ci/muex_parquet.py`)**
   - Use `load_muex_json/1` (`raw.find("{")` + `json.JSONDecoder().raw_decode`) to ignore any leading/trailing Mix stdout noise.
   - Ensure parent directories exist for `output_parquet` and escape single quotes in DuckDB SQL paths.
   - Print the summary table before exiting non-zero on threshold failure.

## Acceptance Criteria

- All 6 script review findings are resolved on `ci/gitlab-muex-runner`.
- Python unit tests for `muex_parquet.py` pass.
- A manual GitLab CI pipeline run completes end-to-end, archives `.tmp/muex-report.parquet` and `.tmp/summary_by_file.tsv`, and leaves 0 `muex-*` servers and 0 `muex-key-*` SSH keys in Hetzner.
