# Implementation Plan: Muex `:tools` Ergonomics & Resilient JSON Report Parsing

## Phase 1: `:tools` Ergonomics in `mix.exs` & Shard Script

- [ ] Task: Include `:tools` in `:test` `extra_applications` in `mix.exs`
    - [ ] Update `application/0` in `mix.exs` to append `:tools` to `extra_applications` when `Mix.env() == :test`.
    - [ ] Verify `MIX_ENV=test mix run --no-start -e ":cover.module_info()"` succeeds.
- [ ] Task: Simplify `scripts/ci/muex_hetzner_shard.sh`
    - [ ] Replace `mix do run -e 'Application.ensure_all_started(:tools)' + muex` with direct `mix muex`.
    - [ ] Guard `mix muex` with `|| true` so below-threshold exit codes still run `muex_parquet.py` and `scp`.

## Phase 2: Resilient JSON Parsing & Verification

- [ ] Task: Harden `scripts/ci/muex_parquet.py` JSON loading
    - [ ] Add `load_muex_json(input_json: str) -> dict` using `raw.find("{")` + `json.JSONDecoder().raw_decode(raw, start)`.
    - [ ] Wire `to_parquet` to use `load_muex_json`.
- [ ] Task: Add Python unit tests for `scripts/ci/muex_parquet.py`
    - [ ] Test clean JSON, leading Mix stdout preamble, trailing Mix/ExUnit output, and missing `{` error handling.
    - [ ] Run the Python unit tests and confirm all pass.
- [ ] Task: Full verification
    - [ ] Run `mix precommit && mix credo --strict` and verify 0 warnings and 0 Credo issues.
