defmodule Xitdb.CASTest do
  use ExUnit.Case, async: true

  alias Xitdb.CAS

  test "slot_id/2 and snapshot_slots/2 track container and scalar slots" do
    {:ok, db} = Xitdb.open(backend: :memory)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["orgs", "1", "name"], "Alpha"}])

    assert CAS.cas_opt_keys() == [
             :expected_moment,
             :expected_slots,
             :on_conflict,
             :max_cas_retries
           ]

    assert CAS.slot_id(db, ["orgs", "1", "name"]) == {:scalar, "Alpha"}
    assert {tag_id, _val} = CAS.slot_id(db, ["orgs", "1"])
    assert is_integer(tag_id)
    assert CAS.slot_id(db, ["orgs", "missing"]) == nil
    assert CAS.slot_id(nil, ["orgs", "1"]) == nil

    snap = CAS.snapshot_slots(db, [["orgs", "1"], "orgs.1.name", ["orgs", "2"]])
    assert Map.has_key?(snap, ["orgs", "1"])
    assert snap[["orgs", "1", "name"]] == {:scalar, "Alpha"}
    assert snap[["orgs", "2"]] == nil

    # Cursor and nil inputs to snapshot_slots/2
    cursor_snap = CAS.snapshot_slots(Xitdb.db(db), ["orgs.1.name"])
    assert cursor_snap == %{["orgs", "1", "name"] => {:scalar, "Alpha"}}
    assert CAS.snapshot_slots(nil, ["orgs.1.name"]) == %{["orgs", "1", "name"] => nil}
  end

  test "check_preconditions/3 validates expected_moment and expected_slots" do
    {:ok, db} = Xitdb.open(backend: :memory)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["orgs", "0", "name"], "Zero"}])
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["orgs", "1", "name"], "Alpha"}])
    m1 = Xitdb.moment_count(db) - 1
    assert m1 == 1
    slots = CAS.snapshot_slots(db, [["orgs", "1"]])

    assert :ok = CAS.check_preconditions(db, m1, expected_moment: m1, expected_slots: slots)

    assert :ok =
             CAS.check_preconditions(db, m1,
               expected_slots: [{"orgs.1.name", {:scalar, "Alpha"}}]
             )

    assert :ok = CAS.check_preconditions(db, m1, expected_slots: %{})

    assert {:error,
            {:cas_conflict, %{reason: :moment_mismatch, expected_moment: 0, actual_moment: ^m1}}} =
             CAS.check_preconditions(db, m1, expected_moment: 0)

    {:ok, db2} = Xitdb.transact_ops(db, [{:put, ["orgs", "1", "name"], "Beta"}])
    m2 = Xitdb.moment_count(db2) - 1

    assert {:error,
            {:cas_conflict,
             %{reason: :slot_mismatch, actual_moment: ^m2, conflicts: [%{path: ["orgs", "1"]}]}}} =
             CAS.check_preconditions(db2, m2, expected_slots: slots)
  end

  test "run_with_retry/5 retries via on_conflict, emits telemetry, and respects max_cas_retries" do
    {:ok, db} = Xitdb.open(backend: :memory)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v1"}])
    ref = make_ref()
    parent = self()
    event = [:xitdb, :test_cas, :conflict]

    :telemetry.attach(
      ref,
      event,
      fn _ev, measurements, metadata, _ ->
        send(parent, {:cas_telemetry, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    res =
      CAS.run_with_retry(
        :tx_v1,
        [
          expected_moment: 0,
          max_cas_retries: 2,
          on_conflict: fn _details, attempt, _latest_db ->
            {:retry, {:tx_retry, attempt}, [expected_moment: attempt + 1]}
          end
        ],
        fn tx, opts ->
          n = Agent.get_and_update(counter, &{&1, &1 + 1})

          if n < 2 do
            {:error, {:cas_conflict, %{reason: :moment_mismatch, attempt: n}}}
          else
            {:ok, {tx, opts[:expected_moment]}}
          end
        end,
        fn -> db end,
        event
      )

    assert res == {:ok, {{:tx_retry, 1}, 2}}
    assert_receive {:cas_telemetry, %{attempt: 0}, %{reason: :moment_mismatch}}
    assert_receive {:cas_telemetry, %{attempt: 1}, %{reason: :moment_mismatch}}

    # Retries exhausted: verify exact attempt count (1 initial + 1 retry = 2 calls)
    {:ok, retry_calls} = Agent.start_link(fn -> 0 end)

    assert {:error, {:cas_conflict, %{retries_exhausted: 1}}} =
             CAS.run_with_retry(
               :tx,
               [
                 expected_moment: 0,
                 max_cas_retries: 1,
                 on_conflict: fn _details, _db -> {:retry, :tx2, [expected_moment: 0]} end
               ],
               fn _tx, _opts ->
                 Agent.update(retry_calls, &(&1 + 1))
                 {:error, {:cas_conflict, %{reason: :moment_mismatch}}}
               end,
               fn -> db end,
               event
             )

    assert Agent.get(retry_calls, & &1) == 2
    assert_receive {:cas_telemetry, %{attempt: 0}, %{reason: :moment_mismatch}}
    assert_receive {:cas_telemetry, %{attempt: 1}, %{reason: :moment_mismatch}}

    # max_cas_retries: 0 performs 0 retries (1 attempt only)
    {:ok, zero_retry_calls} = Agent.start_link(fn -> 0 end)

    assert {:error, {:cas_conflict, %{retries_exhausted: 0}}} =
             CAS.run_with_retry(
               :tx,
               [
                 expected_moment: 0,
                 max_cas_retries: 0,
                 on_conflict: fn _details, _db -> {:retry, :tx2, [expected_moment: 0]} end
               ],
               fn _tx, _opts ->
                 Agent.update(zero_retry_calls, &(&1 + 1))
                 {:error, {:cas_conflict, %{reason: :moment_mismatch}}}
               end,
               fn -> db end,
               event
             )

    assert Agent.get(zero_retry_calls, & &1) == 1
    assert_receive {:cas_telemetry, %{attempt: 0}, %{reason: :moment_mismatch}}

    # expected_slots alone triggers CAS telemetry; empty opts skips CAS loop (no telemetry)
    assert {:error, {:cas_conflict, %{reason: :slot_mismatch}}} =
             CAS.run_with_retry(
               :tx,
               [expected_slots: %{"orgs.1.name" => {:scalar, "Other"}}],
               fn _tx, _opts -> {:error, {:cas_conflict, %{reason: :slot_mismatch}}} end,
               fn -> db end,
               event
             )

    assert_receive {:cas_telemetry, %{attempt: 0}, %{reason: :slot_mismatch}}

    assert {:error, {:cas_conflict, %{reason: :no_cas_opts}}} =
             CAS.run_with_retry(
               :tx,
               [],
               fn _tx, _opts -> {:error, {:cas_conflict, %{reason: :no_cas_opts}}} end,
               fn -> db end,
               event
             )

    refute_receive {:cas_telemetry, _, %{reason: :no_cas_opts}}

    # on_conflict alone (without expected_moment or expected_slots) still runs retry loop
    assert {:ok, :halted_alone} =
             CAS.run_with_retry(
               :tx,
               [on_conflict: fn _, _ -> {:halt, {:ok, :halted_alone}} end],
               fn _, _ -> {:error, {:cas_conflict, %{reason: :alone}}} end,
               fn -> db end,
               event
             )

    assert_receive {:cas_telemetry, %{attempt: 0}, %{reason: :alone}}

    # Halt & abort
    assert {:ok, :halted} =
             CAS.run_with_retry(
               :tx,
               [expected_moment: 0, on_conflict: fn _, _ -> {:halt, {:ok, :halted}} end],
               fn _, _ -> {:error, {:cas_conflict, %{reason: :moment_mismatch}}} end,
               fn -> db end,
               event
             )

    assert {:error, {:cas_conflict, %{reason: :moment_mismatch}}} =
             CAS.run_with_retry(
               :tx,
               [expected_moment: 0, on_conflict: fn _, _ -> :abort end],
               fn _, _ -> {:error, {:cas_conflict, %{reason: :moment_mismatch}}} end,
               fn -> db end,
               event
             )
  end

  test "run_with_retry/5 bounds max_cas_retries: nil to default and rejects invalid values" do
    {:ok, db} = Xitdb.open(backend: :memory)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v1"}])

    assert {:error, {:cas_conflict, %{retries_exhausted: 3}}} =
             CAS.run_with_retry(
               :tx,
               [
                 expected_moment: 0,
                 max_cas_retries: nil,
                 on_conflict: fn _details, _db -> {:retry, :tx2, [expected_moment: 0]} end
               ],
               fn _tx, _opts -> {:error, {:cas_conflict, %{reason: :moment_mismatch}}} end,
               fn -> db end
             )

    assert_raise ArgumentError, ~r/:max_cas_retries/, fn ->
      CAS.run_with_retry(
        :tx,
        [expected_moment: 0, max_cas_retries: -1],
        fn _tx, _opts -> {:ok, :never} end,
        fn -> db end
      )
    end

    assert_raise ArgumentError, ~r/:max_cas_retries/, fn ->
      CAS.run_with_retry(
        :tx,
        [max_cas_retries: :infinity],
        fn _tx, _opts -> {:ok, :never} end,
        fn -> db end
      )
    end
  end

  test "slot_id/2 resolves lazy root cursors ([]) and preserves integer indices for array_list" do
    {:ok, db} = Xitdb.open(backend: :memory)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["items"], ["first", "second"]}])
    m0 = Xitdb.moment_count(db) - 1

    # Root path [] resolves lazy cursor so snapshot_slots and check_preconditions agree
    root_slots = CAS.snapshot_slots(db, [[]])
    assert {tag_id, _val} = root_slots[[]]
    assert tag_id != -1
    assert :ok = CAS.check_preconditions(db, m0, expected_slots: root_slots)

    # Integer indices on array_list are preserved rather than stringified
    assert CAS.slot_id(db, ["items", 0]) == {:scalar, "first"}
    assert CAS.slot_id(db, ["items", 1]) == {:scalar, "second"}

    elem_slots = CAS.snapshot_slots(db, [["items", 0]])
    assert :ok = CAS.check_preconditions(db, m0, expected_slots: elem_slots)

    {:ok, db2} = Xitdb.transact_ops(db, [{:put, ["items", 0], "updated"}])
    m1 = Xitdb.moment_count(db2) - 1

    assert {:error,
            {:cas_conflict, %{reason: :slot_mismatch, conflicts: [%{path: ["items", 0]}]}}} =
             CAS.check_preconditions(db2, m1, expected_slots: elem_slots)
  end

  test "run_with_retry/5 enforces function-head argument guards" do
    {:ok, db} = Xitdb.open(backend: :memory)
    ok_commit = fn _tx, _opts -> {:ok, :ok} end
    ok_db = fn -> db end

    assert_raise FunctionClauseError, fn ->
      apply(CAS, :run_with_retry, [:tx, :not_a_list, ok_commit, ok_db, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(CAS, :run_with_retry, [:tx, [], fn _tx -> {:ok, :bad_arity} end, ok_db, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(CAS, :run_with_retry, [:tx, [], ok_commit, fn _arg -> db end, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(CAS, :run_with_retry, [:tx, [], ok_commit, ok_db, :not_a_list])
    end
  end
end
