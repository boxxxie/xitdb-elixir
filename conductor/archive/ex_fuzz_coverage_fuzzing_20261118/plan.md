# Implementation Plan: Integrate `ExFuzz` Coverage-Guided Fuzz Testing

> [!IMPORTANT]
> **Track Metadata:**
> - **Track ID:** `ex_fuzz_coverage_fuzzing_20261118`
> - **Specification:** [`./spec.md`](./spec.md)
> - **Target Repository:** `xitdb` (`/home/pauli/projects/elixir/xitdb`)
> - **Done When:** `ex_fuzz` (`~> 0.1.0`, `only: [:dev, :test]`) is integrated, all three fuzz target suites (`parsers_and_codecs_fuzz_test.exs`, `nif_boundary_and_search_fuzz_test.exs`, `cursor_state_machine_fuzz_test.exs`) run under `mix fuzz` and `mix test`, all Elixir crashes/parity bugs uncovered in initial fuzzing are fixed with regression seeds in `test/fixtures/fuzz/`, and `mix precommit` passes with zero warnings.

---

## Phase 1: Dependency Setup, Compatibility Check & Harness Smoke Test

- [x] Task: Add `ex_fuzz` dependency and configuration in `mix.exs`
    - [x] Add `{:ex_fuzz, "~> 0.1.0", only: [:dev, :test]}` to `deps/0` in `mix.exs` and run `mix deps.get`
    - [x] Configure `ex_fuzz: [corpus_dir: "test/fixtures/fuzz", cache_dir: "_build/ex_fuzz/corpus", crash_dump_dir: "_build/ex_fuzz"]` in `project/0` (confirming `_build/` ignores cache/dumps while `test/fixtures/fuzz/` is tracked)
    - [x] Verify precompiled `ExFuzz.Engine` NIF loading and `:peer` worker startup against the repo's Erlang/OTP runtime and `test/test_helper.exs` (`Xitdb.Cursor.register_beam_tracer/0`, `Xitdb.Ash.TestSandbox`)
- [x] Task: Benchmark startup `ExFuzz.Scope.modules/1` instrumentation cost across `:xitdb` and optional `:ash`/`:spark` deps
    - [x] Confirm a minimal smoke `fuzz` test runs cleanly with both `mix test --only fuzz` (replay mode) and `mix fuzz <file>:<line> --max-runs 1000` (fuzz mode)
- [x] Task: Conductor - User Manual Verification 'Phase 1: Dependency Setup, Compatibility Check & Harness Smoke Test' (Protocol in workflow.md)

---

## Phase 2: Core Elixir Parsers, Escapers & Codecs (`parsers_and_codecs_fuzz_test.exs`)

- [x] Task: Write fuzz targets in `test/fuzz/parsers_and_codecs_fuzz_test.exs` (`async: true`)
    - [x] Add `fuzz` target for `Xitdb.Selector.parse_selector_steps/2`, `normalize_root_or_steps/1`, and `format_step/2` round-trip invariants (no non-`ArgumentError` crashes or hangs)
    - [x] Add `fuzz` target for `Xitdb.Sigils.validate_selector!/1` and `validate_datalog!/1` checking `ArgumentError`-only failure behavior and delimiter consistency with `Selector`
    - [x] Add `fuzz` target for `Xitdb.Pull.compile/1` and `Pull.split_wildcard_plan/1`
    - [x] Add `fuzz` target for `Xitdb.Ash.Search.tokenize/1` across arbitrary raw binaries / malformed UTF-8 / NUL bytes
    - [x] Add `fuzz` target for `Xitdb.Ash.Codec` (`encode_doc_id/1`, `decode_doc_id/2`, and composite `encode_index_key/2` order preservation & NUL-escaping collision freedom)
- [x] Task: Run initial bounded `mix fuzz` campaigns for Group 1 and fix uncovered Elixir defects
    - [x] Run `mix fuzz` (`--max-time 20000` / `--max-runs 50000` per target) across all Group 1 targets
    - [x] Fix `Xitdb.Ash.Search.tokenize/1` handling of non-UTF-8 inputs (`String.replace_invalid/1`) and `Xitdb.Selector.do_bare_key?/1` quoting of control/whitespace/non-ASCII bytes
    - [x] Ensure every discovered failing input saved in `test/fixtures/fuzz/` passes once the fix is applied
- [x] Task: Conductor - User Manual Verification 'Phase 2: Core Elixir Parsers, Escapers & Codecs' (Protocol in workflow.md)

---

## Phase 3: NIF Boundary & `:nif` vs `:elixir` Search Parity (`nif_boundary_and_search_fuzz_test.exs`)

- [x] Task: Write NIF boundary and search parity fuzz targets in `test/fuzz/nif_boundary_and_search_fuzz_test.exs`
    - [x] Add `fuzz` target exercising `Xitdb.select/2`, `Xitdb.pull/3`, `Xitdb.query/3`, `Xitdb.history_of/2`, and `Xitdb.transact_ops/2` with fuzzed binaries against an isolated `:memory` database (closed in `after`), asserting `{:ok, _}` / `{:error, %Xitdb.Error{}}` / `ArgumentError` only
    - [x] Add `fuzz` target indexing byte-derived document strings into an isolated `:memory` Ash store and verifying exact result/rank parity between `Xitdb.Ash.Search.query(..., backend: :nif)` and `backend: :elixir`
- [x] Task: Run bounded `mix fuzz` campaigns for Group 2 and resolve discrepancies
    - [x] Run `mix fuzz` across Group 2 targets (`--max-runs 15000 --max-time 20000` per target), checking for Elixir boundary crashes, parity mismatches, timeouts, or worker `:node_down` events
    - [x] Verify zero boundary or `:nif`/`:elixir` parity discrepancies across 30,000 total executions
- [x] Task: Conductor - User Manual Verification 'Phase 3: NIF Boundary & Search Backend Parity' (Protocol in workflow.md)

---

## Phase 4: Bytecode-Driven Stateful `Cursor` / `Tx` Fuzzing (`cursor_state_machine_fuzz_test.exs`)

- [x] Task: Implement deterministic bytecode-to-operation interpreter and reference oracle
    - [x] Decode `data <- binary()` into bounded `Xitdb` operations (`put_in`/`update_in`/`pop_in`, top-level map merges, `insert_at`/`delete_at`, `as_of`, `diff_moments`, `compact`) paired with an Elixir reference map history oracle
    - [x] Assert consistency across `Access`, `Xitdb.select/2`, `Xitdb.pull(db, "*")`, `Xitdb.materialize/1`, and historical `as_of/2` snapshots
- [x] Task: Run bounded `mix fuzz` campaign for Group 3 and fix any uncovered state-machine bugs
    - [x] Run `mix fuzz` on the stateful `Cursor`/`Tx` target (`--max-runs 10000 --max-time 25000`) and fix NIF `ATOM_INSERT` tail insertion (`index == count`) in `native/xitdb_nif.odin`
- [x] Task: Conductor - User Manual Verification 'Phase 4: Bytecode-Driven Stateful Cursor / Tx Fuzzing' (Protocol in workflow.md)

---

## Phase 5: Documentation & Final Verification

- [x] Task: Document `mix fuzz` workflows and verify full project gate
    - [x] Add concise usage notes for `mix test --only fuzz` and `mix fuzz <file>:<line>` to `AGENTS.md` / `README.md` (keeping existing docs intact and respecting Markdown/MathJax rules)
    - [x] Run `mix precommit` (`mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix test`) and confirm zero warnings and 100% passing tests (including replayed `test/fixtures/fuzz/` regression corpus)
- [x] Task: Conductor - User Manual Verification 'Phase 5: Documentation & Final Verification' (Protocol in workflow.md)
