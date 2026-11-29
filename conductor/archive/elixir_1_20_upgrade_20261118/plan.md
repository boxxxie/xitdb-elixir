# Implementation Plan: Upgrade xitdb to Elixir 1.20.5 & Erlang/OTP 29.1.2

> [!IMPORTANT]
> **Track Metadata:**
> - **Track ID:** `elixir_1_20_upgrade_20261118`
> - **Specification:** [`./spec.md`](./spec.md)

---

## Phase 1: Toolchain Pins, `mix.exs` & Dependency Verification

- [x] Task: Update toolchain version pins and `mix.exs`
    - [x] Set `erlang 29.1.2` and `elixir 1.20.5-otp-29` in `.tool-versions`
    - [x] Update `:elixir` in `mix.exs` (`~> 1.19` preserved for downstream compatibility while pinning `1.20.5-otp-29`, plus `priv/xitdb_nif.erts` stamp tracking in `Mix.Tasks.Compile.OdinNif`)
    - [x] Move `preferred_envs` from `def project` to `def cli` in `mix.exs` (already in `def cli`)
    - [x] Update Elixir/OTP versions (and `dialyzer-plt` cache keys if applicable) in `.github/workflows/ci.yml`
- [x] Task: Verify dependency compatibility under Elixir `1.20.5-otp-29`
    - [x] Clean build (`rm -rf _build/dev _build/test`) and run `mix deps.get && mix deps.compile`
    - [x] Update any Hex deps in `mix.lock` that fail to compile on Erlang/OTP 29 / Elixir 1.20 (none needed; all compiled cleanly)
- [x] Task: Conductor - User Manual Verification 'Phase 1: Toolchain Pins & Dependency Verification' (Protocol in workflow.md)

---

## Phase 2: Compiler, Type-System & Deprecation Remediation

- [x] Task: Apply mechanical migrations and compile with `--warnings-as-errors`
    - [x] Run `mix format --migrate` and review AST diff
    - [x] Run `MIX_ENV=test mix compile --warnings-as-errors` and catalog all Elixir 1.19/1.20 warnings
- [x] Task: Resolve type-checker, bitstring, struct-update, and OTP 28/29 regex warnings
    - [x] Ensure `%Struct{} = var` pattern matches precede struct updates (`%Struct{var | ...}`)
    - [x] Pin dynamic bitstring size variables (`<<x::size(^len), ...>>`)
    - [x] Replace any `@attr ~r/.../` or `defstruct` regex defaults with runtime `~r/.../` or `~r/.../E`
    - [x] Resolve any Elixir 1.20 guard/whole-body/map typing or unreachable-clause warnings (replaced `unless` with `if not` and resolved 2 test `none()` binary-construction warnings)
- [x] Task: Conductor - User Manual Verification 'Phase 2: Compiler & Type-System Remediation' (Protocol in workflow.md)

---

## Phase 3: Full Verification Suite

- [x] Task: Run all project verification gates on Elixir `1.20.5-otp-29`
    - [x] Run `mix precommit` and confirm exit status 0
- [x] Task: Conductor - User Manual Verification 'Phase 3: Full Verification Suite' (Protocol in workflow.md)
