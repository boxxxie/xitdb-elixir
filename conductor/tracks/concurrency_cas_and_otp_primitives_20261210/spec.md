# Spec: Concurrency, Optimistic CAS & OTP Store Primitives (`v2.7`)

## Overview
Upstream the 5 general-purpose XitDB/OTP reliability primitives proven in `caasa/connect` (MRs `!253`, `!254`, `!255`, and the CAS split) into `:xitdb` (`~> 2.7`) so both `caasa/connect` and `managed-agents/portal` (and future Elixir XitDB apps) share one battle-tested, zero-duplication implementation.

## Scope & Public Modules

1. **`Xitdb.CAS` (Optimistic Concurrency & Slot Preconditions)**
   - `slot_id/2`, `snapshot_slots/2`, `check_preconditions/3`, `run_with_retry/5`, `cas_opt_keys/0`.
   - Supports `:expected_moment`, `:expected_slots`, and `:on_conflict` callbacks (`:fail | {:retry, ...} | {:halt, ...}`).
   - Emits configurable `:telemetry` conflict events; zero app-specific module coupling.
2. **`Xitdb.ShutdownFlusher` (Graceful `:buffered_file` Flush Hook)**
   - Supervised `GenServer` (`trap_exit: true`) that flushes registered stores (`[Mod | {Mod, server}]`) during supervisor teardown and `Application.prep_stop/1`.
   - Logs warnings on individual store flush errors instead of crashing teardown so remaining stores still flush.
   - Standardizes `flush/1`, `flush!/1`, and `stop/2` (catching only `:noproc` / `{:noproc, _}`) in `Xitdb.Ash.Store`.
3. **`Xitdb.Ash.ReconcileSerializer` (Sandbox-Aware Per-Store Write/Projection Serializer)**
   - Replaces ad-hoc per-app `ReconcileLock` GenServers with a FIFO, monitor-safe, `Xitdb.Ash.TestSandbox`-aware serializer keyed by store/sandbox owner.
   - Sanitizes non-positive timeouts cleanly without raising `LeaseError`.
4. **`Xitdb.ProcessLock` (OS `flock`-Backed Multi-Process Mutual Exclusion)**
   - Generic OS-level `flock` coordination helper with stale-lock safety and deterministic `{:error, {:locked, meta}}` reporting, usable by background sync/compaction/backup workers across OS processes.
5. **`Xitdb.CLI.WriteAccess` (Single-Writer CLI Guard & Distributed RPC Routing)**
   - Probes `.xit` file lock state before local CLI writes; routes writes over Erlang distribution RPC when a live writer node owns the lock, or fails closed with structured `:file_locked` diagnostics when unreachable.
6. **Durable Projection Cursor Helper (`Xitdb.Ash.ProjectionCursor` or `Xitdb.Ash.Store` helper)**
   - Atomic `meta.last_projected_moment` persistence and `commit_metadata_only` pattern so crash recovery never loses cursor progress or skips unprojected moments.

## Non-Goals
- No CAASA-specific MDM entities, Ash domain schemas, Oban workers, or Creatio/Steward business logic.
- No Odin Mímir binary wire-format decoding (handled separately by `nvestiv/mimir`).

## Acceptance Criteria
- All 6 primitives live cleanly under `lib/xitdb/` with `@spec`s, `@moduledoc`s, and ExUnit tests (including multi-process `flock`, crash/kill rollback, CAS contention, and `TestSandbox` isolation tests).
- `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix test`, and `mix dialyzer` (if configured) pass cleanly.
- Released as `v2.7.0` with migration notes for thinning out `caasa/connect` and adopting in `managed-agents/portal`.
