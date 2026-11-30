# Specification: Muex `:tools` Ergonomics & Resilient JSON Report Parsing

## Overview

Under Elixir 1.20+, `mix` prunes `:tools` (which provides `:cover`) from code paths unless `:tools` is explicitly declared in `extra_applications`. Working around this with `mix do run --no-start -e "Mix.ensure_application!(:tools)" + muex --format json > file.json` can emit non-JSON stdout lines before the opening `{` (or after the closing `}`), causing `scripts/ci/muex_parquet.py` (`json.load(f)`) to fail with `json.decoder.JSONDecodeError`.

This track eliminates the root cause in `mix.exs` and hardens `scripts/ci/muex_parquet.py` and `scripts/ci/muex_hetzner_shard.sh` so Muex JSON reports are always generated cleanly and parsed resiliently.

## Functional Requirements

1. **Include `:tools` in `:test` `extra_applications` (`mix.exs`)**
   - Ensure `:tools` is included in `extra_applications` when `Mix.env() == :test` so `mix muex --coverage-guided` works directly without `mix do run ... + muex ...`.
   - Do not bloat `:prod` releases with `:tools`.

2. **Resilient JSON loading in `scripts/ci/muex_parquet.py`**
   - Replace bare `json.load(f)` in `to_parquet/3` with a helper (`load_muex_json/1`) that locates the first `{` in the file and decodes the JSON object using `json.JSONDecoder().raw_decode(raw, start)`.
   - Raise a clear `SystemExit` error if no `{` is found or if the JSON payload is malformed.

3. **Simplify `scripts/ci/muex_hetzner_shard.sh`**
   - Remove the `mix do run -e 'Application.ensure_all_started(:tools)' +` wrapper and invoke `mix muex` directly.
   - Ensure non-zero exit codes from `mix muex` (when mutation score is below default threshold) do not abort Parquet conversion and artifact `scp` under `set -e`.

4. **Unit Test Coverage for `scripts/ci/muex_parquet.py`**
   - Add a lightweight Python `unittest` suite covering:
     - Clean JSON input
     - Leading non-JSON stdout lines before `{`
     - Trailing non-JSON stdout lines after `}`
     - Missing JSON object (clean error exit)

## Acceptance Criteria

- `MIX_ENV=test mix run --no-start -e ":cover.module_info()"` succeeds without manual `Mix.ensure_application!(:tools)`.
- `scripts/ci/muex_parquet.py` converts Muex JSON reports with leading/trailing Mix stdout noise into valid ZSTD Parquet + TSV summary.
- Python unit tests for `muex_parquet.py` pass.
- `mix precommit && mix credo --strict` passes with zero warnings and zero Credo issues.

## Out of Scope

- Refactoring or splitting monolith modules (`lib/xitdb/ash/query.ex`, `lib/xitdb/ash/mutator.ex`, `lib/xitdb/cursor.ex`).
- Running new Hetzner Cloud Muex shards.
