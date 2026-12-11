# Plan: Concurrency, Optimistic CAS & OTP Store Primitives (`v2.7`)

## Phase 1: `Xitdb.CAS` & `Xitdb.Ash.Store` Flush/Stop/Timeout Hardening
- [x] Port `Xitdb.CAS` (`slot_id/2`, `snapshot_slots/2`, `check_preconditions/3`, `run_with_retry/5`, `cas_opt_keys/0`) with unit + contention tests.
- [x] Add `flush/1`, `flush!/1`, `stop/2` (`:noproc`-only catch), and non-positive timeout sanitization to `Xitdb.Ash.Store`.
- [x] Add `Xitdb.ShutdownFlusher` (`GenServer` + `flush_stores/1`) with supervisor shutdown & abrupt kill rollback tests.

## Phase 2: `Xitdb.ProcessLock` & `Xitdb.CLI.WriteAccess`
- [x] Port OS `flock` `Xitdb.ProcessLock` with cross-process contention and crash-release tests.
- [x] Port `Xitdb.CLI.WriteAccess` with configurable store path/RPC node resolution and structured lock-error payloads.

## Phase 3: `Xitdb.Ash.ReconcileSerializer` & Durable Projection Cursor
- [x] Port sandbox-aware `Xitdb.Ash.ReconcileSerializer` with FIFO fairness, monitor cleanup, and `TestSandbox` isolation tests.
- [x] Extract durable `meta.last_projected_moment` helper (`read_persisted_projected_moment/1`, `stamp_projected_moment_on_db/2`, `commit_metadata_only` callback).

## Phase 4: Release `v2.7.0` & Consumer Adoption
- [ ] Verify `mix format --check-formatted`, `mix compile --warnings-as-errors`, and full `mix test` suite.
- [ ] Update `CHANGELOG.md`, bump version to `2.7.0`, and tag release.
- [ ] Follow-up cleanup MR in `caasa/connect` replacing local duplicates with `:xitdb ~> 2.7`.
- [ ] Adopt `Xitdb.ShutdownFlusher`, `Xitdb.ProcessLock`, and `Xitdb.CAS` in `managed-agents/portal`.
