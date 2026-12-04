# Implementation Plan: Zero-Overhead Engine Architecture for Mutation Testability

## Phase 1: `Xitdb.Cursor` + Odin NIF `:plain_entries` & `AccessAnalyzer` Extraction
- [x] Task: Push scalar-only entry detection into Odin NIF (`native/xitdb_nif.odin`)
    - [x] Audit all NIF entry-list builders in `native/xitdb_nif.odin` and track a 1-bit `needs_unwrap` flag during single-pass Erlang term construction.
    - [x] Return `{:plain_entries, entries}` vs `{:entries, entries}` from the NIF while preserving `defer free_all(context.temp_allocator)`.
    - [x] Update `Xitdb.Cursor.unwrap_nif_entries/3` to pattern-match `{:plain_entries, entries}` / `{:entries, entries}` and delete `entries_need_unwrap?/1`.
    - [x] Verify `odin check native -no-entry-point -collection:xitdb=native/xitdb-odin/xitdb` and `mix test`.
- [x] Task: Extract `Xitdb.Cursor.AccessAnalyzer` (`lib/xitdb/cursor/access_analyzer.ex`)
    - [x] Move `BeamTracer`, `check_stream`, `classify_erl_eval_clauses`, `valid_pop_tail?`, and `Kernel` closure classification out of `lib/xitdb/cursor.ex` into `Xitdb.Cursor.AccessAnalyzer`.
    - [x] Preserve `@on_load` registration and `:persistent_term` caching with zero extra runtime overhead.
    - [x] Write focused unit tests in `test/xitdb/cursor/access_analyzer_test.exs` asserting exact `:blind_write | :blind_pop | :traverse | :needs_current` classifications across compiled BEAM and `erl_eval` closures.
- [ ] Task: Verify Phase 1 with `mix muex` on `cursor.ex` + `access_analyzer.ex` and `mix precommit`
    - [ ] Run `mix muex --files "lib/xitdb/cursor.ex,lib/xitdb/cursor/access_analyzer.ex" --mirror native` and confirm `>= 75%` score.
    - [x] Run `mix precommit`.

## Phase 2: Authoritative Bulk Prefetching & Telemetry Hardening in `Xitdb.Ash.Mutator`
- [x] Task: Make `prefetch_bulk_lookups` authoritative for bulk create/upsert batches
    - [x] Audit all consumers of prefetched maps (`verify_bulk_pk_unused`, `resolve_bulk_existing`, `lookup_prefetched`) in `lib/xitdb/ash/mutator.ex`.
    - [x] Guarantee every required PK, parent-slot, and identity key in the batch is populated in the prefetch result, and remove silent per-row `Indexer.fetch_cursor/4` fallback paths inside bulk loops.
    - [x] Add unit/integration tests covering empty collections, existing PKs, nested parent slots, and identity collisions in bulk batches.
- [x] Task: Add telemetry measurement assertions for `Xitdb.Ash.Mutator`
    - [x] Write ExUnit tests asserting `record_count` and non-negative `duration` telemetry measurements across `create`, `bulk_create`, `update_query`, and `destroy_query`.
- [ ] Task: Verify Phase 2 with `mix muex` on `ash/mutator.ex` and `mix precommit`
    - [ ] Run `mix muex --files "lib/xitdb/ash/mutator.ex" --mirror native` and confirm `>= 75%` score.
    - [x] Run `mix precommit`.

## Phase 3: Pure `Xitdb.Ash.Query.Planner` Extraction & Stats Contract Tests
- [x] Task: Extract `Xitdb.Ash.Query.Planner` (`lib/xitdb/ash/query/planner.ex`)
    - [x] Move Stage 1 narrowing strategy selection, top-level conjunct extraction, predicate collection, and Stage 2 hydration dependency expansion into `Xitdb.Ash.Query.Planner`.
    - [x] Return an explicit `%Xitdb.Ash.Query.Planner.Plan{}` struct consumed by `Xitdb.Ash.Query`.
    - [x] Write direct unit tests in `test/xitdb/ash/query/planner_test.exs` covering every narrowing strategy (`:pk`, `:identity`, `:nested_subtree`, `:secondary_index`, `:empty`, `:full_scan`) and hydration dependency expansion.
- [x] Task: Add `Query.execute_with_stats/3` strategy & prefilter assertions
    - [x] Add tests asserting `stats.strategy`, hydrated counts, and Stage 3 prefiltering behavior across indexed, nested, derived, and empty-filter queries.
- [ ] Task: Verify Phase 3 with `mix muex` on `ash/query.ex` + `planner.ex` and `mix precommit`
    - [ ] Run `mix muex --files "lib/xitdb/ash/query.ex,lib/xitdb/ash/query/planner.ex" --mirror native` and confirm `>= 75%` score.
    - [x] Run `mix precommit`.

## Phase 4: Micro-Guard Cleanup, Full Muex Gate & 1v1 Benchmark Verification
- [x] Task: Prune redundant BEAM micro-guards and equivalent multi-clause duplicates
    - [x] Remove no-op `if list == []` / `if map_size(m) == 0` guards before `Enum.reduce/3` across `cursor.ex`, `ash/query.ex`, and `ash/mutator.ex`.
    - [x] Remove redundant `nil` checks before map lookups on atom-keyed maps (e.g., `nested_fk != nil and Map.has_key?(eq_map, nested_fk)`).
    - [x] Collapse equivalent multi-clause base cases or add short-circuit contract tests where load-bearing.
- [ ] Task: Full verification gates
    - [x] Run `odin check native -no-entry-point -collection:xitdb=native/xitdb-odin/xitdb` and `odin check benchmarks -collection:xitdb=native/xitdb-odin/xitdb`.
    - [x] Run `mix precommit` and `mix credo --strict`.
    - [ ] Run full `mix muex --mirror native` and confirm `>= 82.0%` overall and `>= 75.0%` on each of the 3 engine domains.
    - [ ] Run `./benchmarks/compare_1v1.py --runs 5 --warmup 1` and verify zero performance regression (and update `benchmarks/README.md` if applicable).
