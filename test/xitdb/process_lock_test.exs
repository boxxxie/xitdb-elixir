defmodule Xitdb.ProcessLockTest do
  use ExUnit.Case, async: true

  alias Xitdb.ProcessLock

  @moduletag :tmp_dir

  defp unique_key(prefix), do: {prefix, System.unique_integer([:positive])}

  test "enforces in-VM mutual exclusion, re-entrancy, and descendant Task re-entrancy", %{
    tmp_dir: tmp_dir
  } do
    key = unique_key(:in_vm)
    lock_file = Path.join(tmp_dir, "in_vm.lock")
    parent = self()

    refute ProcessLock.locked?(key, lock_file: lock_file)

    assert :outer_done ==
             ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
               assert ProcessLock.locked?(key, lock_file: lock_file)

               # Direct re-entrancy
               assert :inner_done ==
                        ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :inner_done end)

               # Descendant Task re-entrancy via $callers cleans up depth key when depth == 0
               assert :task_done ==
                        Task.async(fn ->
                          res =
                            ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
                              :task_done
                            end)

                          assert Process.get(
                                   {ProcessLock, :lock_depth, :xitdb_process_locks, key}
                                 ) ==
                                   nil

                          res
                        end)
                        |> Task.await()

               # Independent process is rejected
               spawn(fn ->
                 res =
                   ProcessLock.with_lock(key, [lock_file: lock_file, error_reason: :busy], fn ->
                     :should_not_run
                   end)

                 send(parent, {:other_res, res})
               end)

               assert_receive {:other_res, {:error, :busy}}, 5_000
               :outer_done
             end)

    refute ProcessLock.locked?(key, lock_file: lock_file)
  end

  test "reclaims lock after holder process crashes", %{tmp_dir: tmp_dir} do
    key = unique_key(:crash)
    lock_file = Path.join(tmp_dir, "crash.lock")
    parent = self()

    holder =
      spawn(fn ->
        ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
          send(parent, :acquired)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :acquired, 5_000
    mref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^mref, :process, ^holder, :killed}, 5_000

    assert :reclaimed ==
             ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :reclaimed end)
  end

  test "blocks external OS flock holder and detects external lock", %{tmp_dir: tmp_dir} do
    if System.find_executable("flock") do
      key = unique_key(:os_flock)
      lock_file = Path.join(tmp_dir, "external.lock")
      flock_bin = System.find_executable("flock")

      port =
        Port.open(
          {:spawn_executable, flock_bin},
          [
            :binary,
            :exit_status,
            :use_stdio,
            args: ["-n", lock_file, "/bin/sh", "-c", "printf 'LOCKED\\n'; read _"]
          ]
        )

      assert_receive {^port, {:data, "LOCKED\n"}}, 5_000

      assert ProcessLock.locked?(key, lock_file: lock_file)

      assert {:error, :locked} ==
               ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :never end)

      send(port, {self(), {:command, "\n"}})
      assert_receive {^port, {:exit_status, _}}, 5_000

      refute ProcessLock.locked?(key, lock_file: lock_file)
      assert :ok == ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :ok end)
    end
  end

  test "re-entrant with_lock enforces OS flock when outer lock had no :lock_file", %{
    tmp_dir: tmp_dir
  } do
    if System.find_executable("flock") do
      key = unique_key(:reentrant_flock)
      lock_file = Path.join(tmp_dir, "inner.lock")
      flock_bin = System.find_executable("flock")

      port =
        Port.open(
          {:spawn_executable, flock_bin},
          [
            :binary,
            :exit_status,
            :use_stdio,
            args: ["-n", lock_file, "/bin/sh", "-c", "printf 'LOCKED\\n'; read _"]
          ]
        )

      assert_receive {^port, {:data, "LOCKED\n"}}, 5_000

      assert :outer_ok ==
               ProcessLock.with_lock(key, [], fn ->
                 assert {:error, :locked} ==
                          ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :never end)

                 # Outer key lock must still be held after inner flock failure
                 assert ProcessLock.locked?(key)
                 :outer_ok
               end)

      send(port, {self(), {:command, "\n"}})
      assert_receive {^port, {:exit_status, _}}, 5_000
    end
  end

  test "releases lock on raise inside fun and leaves trap_exit mailbox clean", %{tmp_dir: tmp_dir} do
    key = unique_key(:raise_and_trap)
    lock_file = Path.join(tmp_dir, "raise_trap.lock")
    prev_trap = Process.flag(:trap_exit, true)
    on_exit(fn -> Process.flag(:trap_exit, prev_trap) end)

    assert_raise RuntimeError, "inner boom", fn ->
      ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
        raise "inner boom"
      end)
    end

    receive do
      {port, msg} when is_port(port) ->
        flunk("unexpected port message: #{inspect(msg)}")

      {:EXIT, port, reason} when is_port(port) ->
        flunk("unexpected port exit: #{inspect(reason)}")
    after
      50 -> :ok
    end

    refute ProcessLock.locked?(key, lock_file: lock_file)

    assert :after_raise ==
             ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :after_raise end)
  end

  test "$callers descendant cannot bypass an active external OS flock during parent acquisition",
       %{tmp_dir: tmp_dir} do
    if System.find_executable("flock") do
      key = unique_key(:callers_flock_bypass)
      lock_file = Path.join(tmp_dir, "callers_bypass.lock")
      flock_bin = System.find_executable("flock")

      port =
        Port.open(
          {:spawn_executable, flock_bin},
          [
            :binary,
            :exit_status,
            :use_stdio,
            args: ["-n", lock_file, "/bin/sh", "-c", "printf 'LOCKED\\n'; read _"]
          ]
        )

      assert_receive {^port, {:data, "LOCKED\n"}}, 5_000

      parent = self()

      # Start parent acquiring lock_file (fails after grace attempts while :acquiring in ETS)
      acquirer =
        spawn(fn ->
          send(parent, {:acquirer_pid, self()})

          res =
            ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
              :parent_should_not_enter
            end)

          send(parent, {:acquirer_result, res})
        end)

      assert_receive {:acquirer_pid, ^acquirer}, 5_000

      # Child with $callers pointing to acquirer must NOT see :held and bypass external flock
      child =
        spawn(fn ->
          Process.put(:"$callers", [acquirer])

          res =
            ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
              :child_should_not_enter
            end)

          send(parent, {:child_result, res})
        end)

      _ = child
      assert_receive {:child_result, {:error, :locked}}, 5_000
      assert_receive {:acquirer_result, {:error, :locked}}, 5_000

      send(port, {self(), {:command, "\n"}})
      assert_receive {^port, {:exit_status, _}}, 5_000
    end
  end

  test "raises ArgumentError on invalid non-nil :lock_file values (even when holding lock)" do
    key = unique_key(:invalid_lock_file)

    for bad_path <- ["", :invalid, 123] do
      assert_raise ArgumentError, ~r/:lock_file/, fn ->
        ProcessLock.locked?(key, lock_file: bad_path)
      end

      assert_raise ArgumentError, ~r/:lock_file/, fn ->
        ProcessLock.with_lock(key, [lock_file: bad_path], fn -> :never end)
      end
    end

    assert :ok ==
             ProcessLock.with_lock(key, [], fn ->
               assert_raise ArgumentError, ~r/:lock_file/, fn ->
                 ProcessLock.locked?(key, lock_file: "")
               end

               :ok
             end)
  end

  test "fails closed on directory and non-enoent File.stat errors for :lock_file", %{
    tmp_dir: tmp_dir
  } do
    key = unique_key(:fail_closed_path)

    # Directory path must fail closed in both locked?/2 and with_lock/3
    dir_path = Path.join(tmp_dir, "a_dir.lock")
    File.mkdir_p!(dir_path)

    assert ProcessLock.locked?(key, lock_file: dir_path)

    assert {:error, :locked} ==
             ProcessLock.with_lock(key, [lock_file: dir_path], fn -> :never end)

    # Non-:enoent stat error (:enotdir — parent component is a regular file) must fail closed
    blocker_file = Path.join(tmp_dir, "not_a_dir")
    File.write!(blocker_file, "x")
    enotdir_path = Path.join(blocker_file, "child.lock")

    assert ProcessLock.locked?(key, lock_file: enotdir_path)

    assert {:error, :locked} ==
             ProcessLock.with_lock(key, [lock_file: enotdir_path], fn -> :never end)
  end

  test "supports 2-arity with_lock/2, 3-level re-entrancy with sibling inner calls, and depth cleanup",
       %{tmp_dir: tmp_dir} do
    key = unique_key(:deep_reentrant)
    lock_file = Path.join(tmp_dir, "deep.lock")
    parent = self()

    assert :two_arity_ok == ProcessLock.with_lock(key, fn -> :two_arity_ok end)

    assert :deep_done ==
             ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
               assert :lvl2_a ==
                        ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
                          assert :lvl3 ==
                                   ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
                                     :lvl3
                                   end)

                          :lvl2_a
                        end)

               # Depth restored to 1 so another re-entrant call still works and lock_file remains held
               assert :lvl2_b ==
                        ProcessLock.with_lock(key, [lock_file: lock_file], fn -> :lvl2_b end)

               # Independent key targeting same lock_file is rejected cleanly without dropping outer lock
               assert {:error, :locked} ==
                        ProcessLock.with_lock(
                          unique_key(:other_key),
                          [lock_file: lock_file],
                          fn -> :never end
                        )

               assert ProcessLock.locked?(key, lock_file: lock_file)

               # Independent process cannot acquire same lock_file during re-entrant hold
               spawn(fn ->
                 send(
                   parent,
                   {:contend_res,
                    ProcessLock.with_lock(
                      unique_key(:indep_other),
                      [lock_file: lock_file],
                      fn -> :should_not_enter end
                    )}
                 )
               end)

               assert_receive {:contend_res, {:error, :locked}}, 5_000
               :deep_done
             end)

    refute ProcessLock.locked?(key, lock_file: lock_file)
  end

  test "handles uncreated ETS table, dead-owner ETS probe cleanup, dead $callers, and grace retries",
       %{tmp_dir: tmp_dir} do
    key = unique_key(:ets_and_dead)
    lock_file = Path.join(tmp_dir, "dead_probe.lock")
    unused_tbl = :"unused_lock_tbl_#{System.unique_integer([:positive])}"
    probe_tbl = :"probe_lock_tbl_#{System.unique_integer([:positive])}"

    # Uncreated ETS table returns false (not locked) without crashing
    refute ProcessLock.locked?(key, ets_table: unused_tbl)
    refute ProcessLock.locked?(key, ets_table: unused_tbl, lock_file: lock_file)

    # Kill holder on dedicated ETS table and verify locked?/2 cleans up dead ETS owner entry
    parent = self()

    holder =
      spawn(fn ->
        ProcessLock.with_lock(key, [lock_file: lock_file, ets_table: probe_tbl], fn ->
          send(parent, :probe_holder_in)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :probe_holder_in, 5_000
    mref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^mref, :process, ^holder, :killed}, 5_000

    assert ProcessLock.locked?(key, lock_file: lock_file, ets_table: probe_tbl) == false
    assert :ets.lookup(probe_tbl, {:lock_path, Path.expand(lock_file)}) == []

    # Dead ancestor in $callers must NOT grant re-entrant access when a live process holds key
    {dead_ancestor, dead_mref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^dead_mref, :process, ^dead_ancestor, :normal}, 5_000

    live_holder =
      spawn(fn ->
        ProcessLock.with_lock(key, [], fn ->
          send(parent, :live_holder_in)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :live_holder_in, 5_000

    child_res =
      Task.async(fn ->
        Process.put(:"$callers", [dead_ancestor])
        ProcessLock.with_lock(key, [], fn -> :never end)
      end)
      |> Task.await()

    assert child_res == {:error, :locked}
    send(live_holder, :release)

    # Guard checks on with_lock/3
    assert_raise FunctionClauseError, fn ->
      apply(ProcessLock, :with_lock, [key, :not_list, fn -> :ok end])
    end

    assert_raise FunctionClauseError, fn ->
      apply(ProcessLock, :with_lock, [key, [], fn _x -> :ok end])
    end

    # Short external flock release (~30ms) exercises grace retry loop in open_flock_port_with_grace
    if System.find_executable("flock") do
      grace_file = Path.join(tmp_dir, "grace.lock")
      flock_bin = System.find_executable("flock")

      port =
        Port.open(
          {:spawn_executable, flock_bin},
          [
            :binary,
            :exit_status,
            :use_stdio,
            args: ["-n", grace_file, "/bin/sh", "-c", "printf 'LOCKED\\n'; sleep 0.015"]
          ]
        )

      assert_receive {^port, {:data, "LOCKED\n"}}, 5_000

      assert :grace_ok ==
               ProcessLock.with_lock(unique_key(:grace), [lock_file: grace_file], fn ->
                 :grace_ok
               end)
    end
  end

  test "re-entrant file acquisition succeeds and blocks independent processes while held", %{
    tmp_dir: tmp_dir
  } do
    key = unique_key(:reentrant_file_ok)
    lock_file = Path.join(tmp_dir, "reentrant_ok.lock")
    parent = self()

    assert :outer_done ==
             ProcessLock.with_lock(key, [], fn ->
               assert :inner_file_ok ==
                        ProcessLock.with_lock(key, [lock_file: lock_file], fn ->
                          assert ProcessLock.locked?(key, lock_file: lock_file)

                          # Independent process cannot acquire lock_file while inner re-entrant hold is active
                          spawn(fn ->
                            send(
                              parent,
                              {:inner_contend,
                               ProcessLock.with_lock(
                                 unique_key(:other),
                                 [lock_file: lock_file],
                                 fn -> :should_not_enter end
                               )}
                            )
                          end)

                          assert_receive {:inner_contend, {:error, :locked}}, 5_000
                          :inner_file_ok
                        end)

               # Outer lock still held; lock_file itself is now free for another process
               assert ProcessLock.locked?(key)
               assert ProcessLock.locked?(unique_key(:other), lock_file: lock_file) == false
               :outer_done
             end)

    # Concurrent distinct keys with lock_file: nil do not collide on nil path_key
    k1 = unique_key(:nil_path_1)
    k2 = unique_key(:nil_path_2)

    t1 =
      Task.async(fn ->
        ProcessLock.with_lock(k1, [], fn ->
          send(parent, :k1_nil_locked)
          assert_receive :release_k1_nil, 5_000
          :k1_ok
        end)
      end)

    assert_receive :k1_nil_locked, 5_000
    assert :k2_ok == ProcessLock.with_lock(k2, [], fn -> :k2_ok end)
    send(t1.pid, :release_k1_nil)
    assert :k1_ok == Task.await(t1, 5_000)
  end

  test "dead ancestor holding path_key in ETS does not grant re-entrancy via $callers", %{
    tmp_dir: tmp_dir
  } do
    key = unique_key(:live_key_dead_path)
    lock_file = Path.join(tmp_dir, "dead_path.lock")
    tbl = :"dead_path_tbl_#{System.unique_integer([:positive])}"
    parent = self()

    # Live ancestor holds key without lock_file
    live_holder =
      spawn(fn ->
        ProcessLock.with_lock(key, [ets_table: tbl], fn ->
          send(parent, :live_key_held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :live_key_held, 5_000

    # Dead ancestor leaves stale path_key entry in ETS while an external flock holds lock_file
    dead_path_holder =
      spawn(fn ->
        ProcessLock.with_lock(
          unique_key(:dead_path_k),
          [lock_file: lock_file, ets_table: tbl],
          fn ->
            send(parent, :dead_path_held)
            Process.sleep(:infinity)
          end
        )
      end)

    assert_receive :dead_path_held, 5_000
    dead_mref = Process.monitor(dead_path_holder)
    Process.exit(dead_path_holder, :kill)
    assert_receive {:DOWN, ^dead_mref, :process, ^dead_path_holder, :killed}, 5_000

    # Inject a dead ETS :held entry for dead_path_holder to exercise dead-owner path_key check
    :ets.insert(tbl, {{:lock_path, Path.expand(lock_file)}, dead_path_holder, :held})

    res =
      Task.async(fn ->
        Process.put(:"$callers", [live_holder, dead_path_holder])

        ProcessLock.with_lock(key, [lock_file: lock_file, ets_table: tbl], fn ->
          assert ProcessLock.locked?(unique_key(:probe), lock_file: lock_file, ets_table: tbl)
          :reclaimed_via_file_reentrant
        end)
      end)
      |> Task.await(5_000)

    assert res == :reclaimed_via_file_reentrant
    send(live_holder, :release)
  end

  test "treats match-pattern wildcard atoms (:_, :\"$1\", composite) as literal keys on release",
       %{tmp_dir: tmp_dir} do
    outer_key = {:job, 1}
    lock_file = Path.join(tmp_dir, "wildcard_outer.lock")
    parent = self()

    assert :outer_preserved ==
             ProcessLock.with_lock(outer_key, [lock_file: lock_file], fn ->
               assert :wildcard_ok == ProcessLock.with_lock(:_, [], fn -> :wildcard_ok end)
               assert :dollar_ok == ProcessLock.with_lock(:"$1", [], fn -> :dollar_ok end)
               assert :tuple_ok == ProcessLock.with_lock({:job, :_}, [], fn -> :tuple_ok end)

               assert ProcessLock.locked?(outer_key, lock_file: lock_file)

               spawn(fn ->
                 send(
                   parent,
                   {:contend_outer,
                    ProcessLock.with_lock(outer_key, [lock_file: lock_file], fn -> :never end)}
                 )
               end)

               assert_receive {:contend_outer, {:error, :locked}}, 5_000
               :outer_preserved
             end)

    assert ProcessLock.locked?(outer_key, lock_file: lock_file) == false
  end
end
