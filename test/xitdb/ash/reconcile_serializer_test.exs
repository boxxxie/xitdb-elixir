if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.ReconcileSerializerTest do
    use ExUnit.Case, async: true

    alias Xitdb.Ash.ReconcileSerializer
    alias Xitdb.Ash.Store
    alias Xitdb.Ash.TestSandbox

    defp start_serializer! do
      name = :"ReconcileSerializerTest_#{System.unique_integer([:positive])}"
      {:ok, _sup} = start_supervised({ReconcileSerializer, name: name})
      name
    end

    test "serializes concurrent jobs per key, supports re-entrancy, and propagates tx context + custom keys (including false)" do
      name = start_serializer!()
      key = {:reconcile, :store_a, self()}
      parent = self()

      t1 =
        Task.async(fn ->
          Process.put(:custom_flag, :enabled)
          Process.put(:false_flag, false)

          Xitdb.with_tx_context([doc: "outer_ctx"], fn ->
            ReconcileSerializer.run(
              key,
              5_000,
              fn ->
                send(parent, :t1_entered)
                assert Process.get(:custom_flag) == :enabled
                assert Process.get(:false_flag) == false
                assert Xitdb.current_tx_context()[:doc] == "outer_ctx"

                # Direct re-entrancy via 3-arity run(key, fun, opts)
                assert {:ok, :reentered} =
                         ReconcileSerializer.run(key, fn -> :reentered end, name: name)

                # Descendant Task re-entrancy
                assert {:ok, :task_reentered} =
                         Task.async(fn ->
                           ReconcileSerializer.run(key, 5_000, fn -> :task_reentered end,
                             name: name
                           )
                         end)
                         |> Task.await()

                Process.sleep(40)
                send(parent, :t1_exiting)
                :t1_done
              end,
              name: name,
              propagate_keys: [:custom_flag, :false_flag]
            )
          end)
        end)

      assert_receive :t1_entered, 5_000

      t2 =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :t2_entered)
              :t2_done
            end,
            name: name
          )
        end)

      refute_receive :t2_entered, 20
      assert_receive :t1_exiting, 5_000
      assert_receive :t2_entered, 5_000

      assert {:ok, :t1_done} = Task.await(t1)
      assert {:ok, :t2_done} = Task.await(t2)
    end

    test "supports immediate try-lock (timeout == 0) on idle and busy serializer and propagates exceptions" do
      name = start_serializer!()
      key = {:reconcile, :store_b, self()}
      parent = self()

      # Idle serializer succeeds immediately with timeout == 0
      assert {:ok, :idle_ok} = ReconcileSerializer.run(key, 0, fn -> :idle_ok end, name: name)

      holder =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :holding)
              Process.sleep(100)
              :ok
            end,
            name: name
          )
        end)

      assert_receive :holding, 5_000

      assert {:error, :timeout} =
               ReconcileSerializer.run(key, 15, fn -> :never end, name: name)

      assert {:error, :timeout} =
               ReconcileSerializer.run(key, 0, fn -> :never end, name: name)

      assert {:ok, :ok} = Task.await(holder)

      assert_raise RuntimeError, "boom", fn ->
        ReconcileSerializer.run(key, 5_000, fn -> raise "boom" end, name: name)
      end
    end

    test "handles dead owner PID in key without retry loop or timeout" do
      name = start_serializer!()
      {dead_owner, mref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^mref, :process, ^dead_owner, :normal}, 5_000

      assert {:ok, :completed} =
               ReconcileSerializer.run(
                 {:reconcile, :store_dead_owner, dead_owner},
                 fn -> :completed end,
                 name: name
               )
    end

    test "stops idle registered Worker automatically when live owner PID exits" do
      name = start_serializer!()
      registry = ReconcileSerializer.registry_name(name)
      parent = self()

      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      key = {:reconcile, :store_live_owner, owner}
      assert {:ok, :ok} = ReconcileSerializer.run(key, 5_000, fn -> :ok end, name: name)

      [{worker_pid, _}] = Registry.lookup(registry, key)
      worker_mref = Process.monitor(worker_pid)

      send(owner, :stop)
      assert_receive {:DOWN, ^worker_mref, :process, ^worker_pid, :normal}, 5_000
      assert wait_until(fn -> Registry.lookup(registry, key) == [] end)
      _ = parent
    end

    defp wait_until(fun, attempts \\ 50)
    defp wait_until(fun, 0), do: fun.()

    defp wait_until(fun, attempts) do
      if fun.() do
        true
      else
        Process.sleep(10)
        wait_until(fun, attempts - 1)
      end
    end

    test "runs in caller process and unblocks next waiter immediately when caller is killed mid-job" do
      name = start_serializer!()
      key = {:reconcile, :store_kill, self()}
      parent = self()

      caller =
        spawn(fn ->
          caller_self = self()

          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, {:job_started, self(), caller_self})
              Process.sleep(:infinity)
            end,
            name: name
          )
        end)

      assert_receive {:job_started, ^caller, ^caller}, 5_000
      caller_mref = Process.monitor(caller)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mref, :process, ^caller, :killed}, 5_000

      assert {:ok, :next_ok} =
               ReconcileSerializer.run(key, 5_000, fn -> :next_ok end, name: name)
    end

    test "Supervisor.stop/2 returns immediately (<100ms) even while a job is active" do
      name = :"ReconcileSerializerStopTest_#{System.unique_integer([:positive])}"
      {:ok, sup} = ReconcileSerializer.start_link(name: name)
      Process.unlink(sup)
      key = {:reconcile, :store_sup_stop, self()}
      parent = self()

      holder =
        spawn(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :active_job_started)

              receive do
                :release -> :ok
              end
            end,
            name: name
          )
        end)

      assert_receive :active_job_started, 5_000

      t0 = System.monotonic_time(:millisecond)
      assert :ok = Supervisor.stop(sup, :normal)
      elapsed_ms = System.monotonic_time(:millisecond) - t0
      assert elapsed_ms < 100

      send(holder, :release)
    end

    test "preserves TestSandbox checkouts and caller-held Store transactions without deadlocking" do
      name = start_serializer!()
      store_name = :"ReconcileSandboxStore_#{System.unique_integer([:positive])}"
      {:ok, _store} = start_supervised({Store, name: store_name, path: :memory, domains: []})
      :ok = TestSandbox.checkout([store_name])
      on_exit(fn -> TestSandbox.checkin([store_name]) end)

      key = {:reconcile, store_name, self()}

      assert {:ok, {:ok, :committed}} =
               Store.transact(store_name, fn ->
                 ReconcileSerializer.run(
                   key,
                   5_000,
                   fn ->
                     assert Store.in_transaction?(store_name)

                     {:ok, :committed} =
                       Store.mutate(store_name, fn {db, _m} ->
                         {:ok, next_db} = Xitdb.transact_ops(db, [{:put, ["sandbox_k"], "ok"}])
                         {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :committed}
                       end)

                     :committed
                   end,
                   name: name
                 )
               end)

      assert Store.root(store_name)["sandbox_k"] == "ok"
    end

    test "serves multiple waiting callers in strict FIFO order" do
      name = start_serializer!()
      key = {:reconcile, :store_fifo, self()}
      parent = self()

      holder =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, {:holder_in, self()})
              assert_receive :release_holder, 5_000
              :holder_done
            end,
            name: name
          )
        end)

      assert_receive {:holder_in, holder_worker}, 5_000

      waiters =
        for i <- 1..3 do
          task =
            Task.async(fn ->
              ReconcileSerializer.run(
                key,
                5_000,
                fn ->
                  send(parent, {:entered, i})
                  i
                end,
                name: name
              )
            end)

          # Allow each waiter's {:acquire, ...} message to enqueue in FIFO order
          Process.sleep(15)
          task
        end

      send(holder_worker, :release_holder)
      assert {:ok, :holder_done} = Task.await(holder)

      assert Enum.map(waiters, &Task.await/1) == [{:ok, 1}, {:ok, 2}, {:ok, 3}]

      order =
        for _ <- 1..3 do
          assert_receive {:entered, i}, 5_000
          i
        end

      assert order == [1, 2, 3]
    end

    test "distinct keys run concurrently without blocking each other" do
      name = start_serializer!()
      parent = self()

      t1 =
        Task.async(fn ->
          ReconcileSerializer.run(
            {:reconcile, :store_c, :scope_1},
            5_000,
            fn ->
              send(parent, {:k1_in, self()})
              assert_receive :k2_in, 5_000
              :k1_ok
            end,
            name: name
          )
        end)

      assert_receive {:k1_in, k1_worker}, 5_000

      assert {:ok, :k2_ok} =
               ReconcileSerializer.run(
                 {:reconcile, :store_c, :scope_2},
                 5_000,
                 fn ->
                   send(k1_worker, :k2_in)
                   :k2_ok
                 end,
                 name: name
               )

      assert {:ok, :k1_ok} = Task.await(t1)
    end

    test "supports default registry/supervisor names, fails closed with :noproc when unstarted, and enforces guards" do
      assert ReconcileSerializer.registry_name() == Xitdb.Ash.ReconcileSerializer.Registry
      assert ReconcileSerializer.supervisor_name() == Xitdb.Ash.ReconcileSerializer.Supervisor

      assert {:noproc, {ReconcileSerializer, :run, [:unstarted_key]}} ==
               catch_exit(ReconcileSerializer.run(:unstarted_key, 0, fn -> :never end))

      assert {:noproc, {ReconcileSerializer, :run, [:missing_named]}} ==
               catch_exit(
                 ReconcileSerializer.run(:missing_named, fn -> :never end, name: :missing_ser)
               )

      assert_raise FunctionClauseError, fn ->
        apply(ReconcileSerializer, :run, [:k, fn -> :ok end, :not_list])
      end

      assert_raise FunctionClauseError, fn ->
        apply(ReconcileSerializer, :run, [:k, -1, fn -> :ok end])
      end

      assert_raise FunctionClauseError, fn ->
        apply(ReconcileSerializer, :run, [:k, :bad_timeout, fn -> :ok end])
      end
    end

    test "nested re-entrancy across distinct keys preserves outer key and cleans up process dict" do
      name = start_serializer!()
      registry = ReconcileSerializer.registry_name(name)
      dict_key = {ReconcileSerializer, registry, :active_keys}
      key_a = {:reconcile, :store_nested_a, self()}
      key_b = {:reconcile, :store_nested_b, self()}

      assert Process.get(dict_key) == nil

      assert {:ok, {:inner_b, :still_active_a}} =
               ReconcileSerializer.run(
                 key_a,
                 5_000,
                 fn ->
                   {:ok, b_res} =
                     ReconcileSerializer.run(
                       key_b,
                       5_000,
                       fn -> :inner_b end,
                       name: name
                     )

                   # Outer key_a must remain active after inner key_b exits
                   {:ok, a_res} =
                     ReconcileSerializer.run(key_a, 0, fn -> :still_active_a end, name: name)

                   {b_res, a_res}
                 end,
                 name: name
               )

      assert Process.get(dict_key) == nil
    end

    test "retries acquire when worker stops :normal mid-flight, respects timeout: 1 vs 0, and exits on :kill" do
      name = start_serializer!()
      registry = ReconcileSerializer.registry_name(name)
      key = {:reconcile, :store_retry, self()}
      parent = self()

      # 1. Start holder to create worker, wait until waiter queues, then GenServer.stop(:normal)
      holder =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, {:holder_ready, self()})
              Process.sleep(150)
              :holder_done
            end,
            name: name
          )
        end)

      assert_receive {:holder_ready, _}, 5_000
      [{worker_pid, _}] = Registry.lookup(registry, key)

      waiter =
        Task.async(fn ->
          ReconcileSerializer.run(key, 5_000, fn -> :recovered_after_normal_stop end, name: name)
        end)

      # Give waiter time to enter await_grant before worker stops :normal
      Process.sleep(20)
      assert :ok = GenServer.stop(worker_pid, :normal)

      assert {:ok, :recovered_after_normal_stop} = Task.await(waiter, 5_000)
      assert {:ok, :holder_done} = Task.await(holder, 5_000)

      # 2. Abrupt :kill of worker propagates exit to queued waiter
      holder2 =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :holder2_ready)
              Process.sleep(200)
              :done2
            end,
            name: name
          )
        end)

      assert_receive :holder2_ready, 5_000
      [{worker2_pid, _}] = Registry.lookup(registry, key)

      {waiter2_pid, waiter2_mref} =
        spawn_monitor(fn ->
          ReconcileSerializer.run(key, 5_000, fn -> :never end, name: name)
        end)

      Process.sleep(20)
      Process.exit(worker2_pid, :kill)
      assert_receive {:DOWN, ^waiter2_mref, :process, ^waiter2_pid, {:killed, _}}, 5_000
      assert {:ok, :done2} = Task.await(holder2, 5_000)

      # 3. Direct handle_early_server_down / retry_dispatch under tight deadline (timeout: 1)
      # vs try_lock (timeout: 0) when worker repeatedly stops :normal
      holder3 =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :holder3_ready)
              Process.sleep(100)
              :done3
            end,
            name: name
          )
        end)

      assert_receive :holder3_ready, 5_000
      [{worker3_pid, _}] = Registry.lookup(registry, key)

      # Unlinked task with timeout: 2 so retry_dispatch hits remaining_timeout == 0
      tight_waiter =
        Task.async(fn ->
          ReconcileSerializer.run(key, 2, fn -> :never end, name: name)
        end)

      Process.sleep(1)
      GenServer.stop(worker3_pid, :normal)
      assert {:error, :timeout} = Task.await(tight_waiter, 5_000)
      assert {:ok, :done3} = Task.await(holder3, 5_000)
    end

    test "defers owner-down stop while active/queued, skips expired/dead waiters, and handles :timeout" do
      name = start_serializer!()
      registry = ReconcileSerializer.registry_name(name)
      parent = self()

      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      key = {:reconcile, :store_owner_busy, owner}

      holder =
        Task.async(fn ->
          ReconcileSerializer.run(
            key,
            5_000,
            fn ->
              send(parent, :busy_holder_started)
              assert_receive :release_busy_holder, 5_000
              :busy_done
            end,
            name: name
          )
        end)

      assert_receive :busy_holder_started, 5_000
      [{worker_pid, _}] = Registry.lookup(registry, key)
      worker_mref = Process.monitor(worker_pid)

      # Enqueue an expired waiter, a dead waiter, and a valid waiter
      expired_waiter =
        Task.async(fn ->
          ReconcileSerializer.run(key, 15, fn -> :expired_should_not_run end, name: name)
        end)

      dead_waiter =
        spawn(fn ->
          ReconcileSerializer.run(key, 5_000, fn -> :dead_should_not_run end, name: name)
        end)

      Process.sleep(10)
      Process.exit(dead_waiter, :kill)

      valid_waiter =
        Task.async(fn ->
          ReconcileSerializer.run(key, 5_000, fn -> :valid_after_owner_down end, name: name)
        end)

      # Kill owner WHILE holder is active and waiters are queued
      owner_mref = Process.monitor(owner)
      send(owner, :stop)
      assert_receive {:DOWN, ^owner_mref, :process, ^owner, :normal}, 5_000

      # Worker must stay alive until active job and queued waiters finish
      assert Process.alive?(worker_pid)
      assert {:error, :timeout} = Task.await(expired_waiter, 5_000)

      send(holder.pid, :release_busy_holder)
      assert {:ok, :busy_done} = Task.await(holder, 5_000)
      assert {:ok, :valid_after_owner_down} = Task.await(valid_waiter, 5_000)
      assert_receive {:DOWN, ^worker_mref, :process, ^worker_pid, :normal}, 5_000

      # Fresh worker handles unknown info messages and explicit :timeout stop
      idle_key = {:reconcile, :store_idle_timeout, self()}
      assert {:ok, :ok} = ReconcileSerializer.run(idle_key, 5_000, fn -> :ok end, name: name)
      [{idle_worker, _}] = Registry.lookup(registry, idle_key)
      idle_mref = Process.monitor(idle_worker)

      send(idle_worker, :unexpected_info)
      assert Process.alive?(idle_worker)

      send(idle_worker, :timeout)
      assert_receive {:DOWN, ^idle_mref, :process, ^idle_worker, :normal}, 5_000
    end

    test "synchronously clears active_caller on release so post-run Tasks cannot bypass serialization" do
      name = start_serializer!()
      registry = ReconcileSerializer.registry_name(name)
      key = {:reconcile, :store_sync_release, self()}
      parent = self()

      # 1. Immediately after run/4 returns, Registry active_caller is already nil (no async race)
      assert {:ok, :done} = ReconcileSerializer.run(key, 5_000, fn -> :done end, name: name)
      [{worker_pid, active_caller}] = Registry.lookup(registry, key)
      assert is_pid(worker_pid)
      assert active_caller == nil

      # 2. When an independent waiter is queued behind run/4, a post-run Task spawned immediately
      #    after run/4 returns must NOT inherit the caller's old lease or bypass the next waiter.
      blocker_pid =
        spawn(fn ->
          receive do
            :acquire_next ->
              res =
                ReconcileSerializer.run(
                  key,
                  5_000,
                  fn ->
                    send(parent, :blocker_acquired)
                    assert_receive :release_blocker, 5_000
                    :blocker_done
                  end,
                  name: name
                )

              send(parent, {:blocker_result, res})
          end
        end)

      assert {:ok, :first_done} =
               ReconcileSerializer.run(
                 key,
                 5_000,
                 fn ->
                   send(blocker_pid, :acquire_next)

                   assert wait_until(fn ->
                            :queue.len(:sys.get_state(worker_pid).queue) == 1
                          end)

                   :first_done
                 end,
                 name: name
               )

      # Spawn descendant Task immediately on return (0ms gap) — must see busy, NOT re-entrant!
      post_run_res =
        Task.async(fn ->
          ReconcileSerializer.run(key, 0, fn -> :should_not_bypass end, name: name)
        end)
        |> Task.await(5_000)

      assert post_run_res == {:error, :timeout}
      assert_receive :blocker_acquired, 5_000
      send(blocker_pid, :release_blocker)
      assert_receive {:blocker_result, {:ok, :blocker_done}}, 5_000
    end
  end
end
