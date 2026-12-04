# Specification: Zero-Overhead Engine Architecture for Mutation Testability

## 1. Overview

In the `.tmp/muex_2425/muex-report.parquet` baseline (`2,578` killed, `870` survived across `4,261` total mutants), `16` of `22` files already score between `77%` and `96%`. Half of all surviving mutants (`436 / 870`, `50.1%`) are concentrated in three stateful engine files:

| File | Killed | Survived | Baseline Score | Share of Survivors |
| --- | ---: | ---: | ---: | ---: |
| `lib/xitdb/cursor.ex` | 260 | 166 | 61.0% | 19.1% |
| `lib/xitdb/ash/query.ex` | 233 | 160 | 59.0% | 18.4% |
| `lib/xitdb/ash/mutator.ex` | 225 | 110 | 67.2% | 12.6% |

These three files resist mutation testing not because of missing feature coverage, but because of **architectural coupling**:
1. Pure static analyzers and query planners are interleaved inside stateful executors that silently fall back to general scans when a branch mutates.
2. Bulk prefetching in `Xitdb.Ash.Mutator` is speculative with silent per-row NIF fallbacks (`Indexer.fetch_cursor/4`), masking broken prefetch branches.
3. `Xitdb.Cursor.unwrap_nif_entries/3` runs an `O(N)` Elixir pre-scan (`entries_need_unwrap?/1`) that can be computed for free in Odin (`native/xitdb_nif.odin`).
4. Redundant BEAM micro-guards (`if map_size(m) == 0`, `if list == []` before `Enum.reduce`, redundant `nil` checks before map lookups on atom-keyed maps, and equivalent multi-clause base cases) spawn unkillable `Boolean`, `Conditional`, and `StatementDeletion` mutants with zero performance benefit.

This track refactors these three engines + the Odin NIF to eliminate equivalent-mutant architecture **without compromising runtime performance** (and improving hot-path speed where possible).

---

## 2. Functional Requirements

### FR-1: Odin NIF `:plain_entries` Fast-Path (`native/xitdb_nif.odin` + `lib/xitdb/cursor.ex`)
- Compute a 1-bit `needs_unwrap` flag in Odin during single-pass entry list construction in `native/xitdb_nif.odin`.
- Return `{:plain_entries, entries}` when all entries are plain scalars (binary/number/boolean/nil) and `{:entries, entries}` when any entry contains a cursor, set, map, list, or tagged compression tuple.
- Replace `Xitdb.Cursor.entries_need_unwrap?/1` with a direct structural pattern match in `Xitdb.Cursor.unwrap_nif_entries/3`.
- Preserve all Odin NIF memory hygiene rules (`context = runtime.default_context()`, `defer free_all(context.temp_allocator)`).

### FR-2: Extract Pure `Xitdb.Cursor.AccessAnalyzer` (`lib/xitdb/cursor/access_analyzer.ex`)
- Extract `BeamTracer`, `check_stream`, `classify_erl_eval_clauses`, `valid_pop_tail?`, and `Kernel` closure classification out of `lib/xitdb/cursor.ex` into a dedicated pure module `Xitdb.Cursor.AccessAnalyzer`.
- Return explicit classification atoms (`:blind_write | :blind_pop | :traverse | :needs_current`) while preserving `:persistent_term` caching in production.
- Add direct unit tests asserting exact classifications for compiled BEAM closures, `erl_eval` closures, `Kernel` `put_in`/`pop_in` closures, and pop-tail instruction streams.

### FR-3: Authoritative Bulk Prefetching in `Xitdb.Ash.Mutator` (`lib/xitdb/ash/mutator.ex`)
- Refactor `prefetch_bulk_lookups` and its consumers (`verify_bulk_pk_unused`, `resolve_bulk_existing`, `lookup_prefetched`) so the prefetch phase is **authoritative for the batch**.
- Remove silent per-row NIF fallback calls (`Indexer.fetch_cursor/4`) inside bulk create/upsert loops; missing keys in an authoritative prefetch map must raise or fail explicitly rather than degrading to `O(N)` NIF lookups.
- Add direct telemetry tests asserting `record_count` (`put_mutation_record_count/1`) and non-negative `duration` across `create`, `bulk_create`, `update_query`, and `destroy_query`.

### FR-4: Extract Pure `Xitdb.Ash.Query.Planner` (`lib/xitdb/ash/query/planner.ex`)
- Extract Stage 1 narrowing strategy selection, predicate extraction, and Stage 2 hydration dependency resolution into a pure `Xitdb.Ash.Query.Planner` module returning an inspectable `%Plan{}` struct.
- Keep `Xitdb.Ash.Query` as a thin executor interpreting `%Plan{}`.
- Add unit tests asserting exact `%Plan{}` structs and `Query.execute_with_stats/3` strategies (`:pk`, `:identity`, `:nested_subtree`, `:secondary_index`, `:empty`, `:full_scan`) and hydrated attribute sets.

### FR-5: Prune No-Op BEAM Micro-Guards & Equivalent Multi-Clause Duplicates
- Remove redundant empty-collection guards before `Enum.reduce/3` (`if list == []`, `if map_size(map) == 0`) across `cursor.ex`, `ash/query.ex`, and `ash/mutator.ex`.
- Remove redundant `nil` checks before map lookups on guaranteed-non-nil-keyed maps (e.g. `nested_fk != nil and Map.has_key?(eq_map, nested_fk)`).
- Collapse equivalent multi-clause base cases that duplicate the general clause's behavior, or add direct short-circuit contract tests where the fast-path is load-bearing.
- Prefer structural `case` pattern matching over multi-term boolean `if` chains where equivalent on BEAM.

---

## 3. Non-Functional Requirements

- **Zero Performance Regression:** `./benchmarks/compare_1v1.py --runs 5 --warmup 1` must show no statistically significant regression across Elixir vs. Raw Odin workloads compared to baseline.
- **Zero Warnings & Clean Formatting:** `mix precommit` and `mix credo --strict` must pass with zero warnings.
- **Odin Typecheck:** `odin check native -no-entry-point -collection:xitdb=native/xitdb-odin/xitdb` and `odin check benchmarks -collection:xitdb=native/xitdb-odin/xitdb` must pass cleanly.
- **Public API Compatibility:** No breaking changes to public `Xitdb`, `Xitdb.Cursor`, or `Xitdb.Ash.*` APIs.

---

## 4. Acceptance Criteria

1. Full-repo `mix muex --mirror native` achieves **`>= 82.0%` overall mutation score**.
2. Each of the three engine domains achieves **`>= 75.0%` mutation score**:
   - `lib/xitdb/cursor.ex` (and extracted `lib/xitdb/cursor/access_analyzer.ex`) `>= 75.0%`
   - `lib/xitdb/ash/query.ex` (and extracted `lib/xitdb/ash/query/planner.ex`) `>= 75.0%`
   - `lib/xitdb/ash/mutator.ex` `>= 75.0%`
3. `mix precommit`, `mix credo --strict`, and both `odin check` commands pass with zero warnings/errors.
4. `./benchmarks/compare_1v1.py --runs 5 --warmup 1` confirms performance parity (or improvement on cursor enumeration).

---

## 5. Out of Scope

- Changing Muex itself or weakening Muex mutators/exclusions to artificially inflate scores.
- Refactoring the other 19 files that already score `77%–96%`.
- Modifying `native/xitdb-odin/` submodule internals.
