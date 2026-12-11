defmodule Xitdb.ShutdownFlusherTest do
  use ExUnit.Case, async: false

  alias Xitdb.ShutdownFlusher
  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  defp unique_name(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defmodule RaisingSpyStore do
    def running?(_server), do: true
    def flush(_server), do: raise("boom during flush")
  end

  defmodule ErrorSpyStore do
    def running?(_server), do: true
    def flush(_server), do: {:error, :disk_full}
  end

  defmodule ExitingSpyStore do
    def running?(_server), do: true
    def flush(_server), do: exit(:kaboom)
  end

  defmodule ThrowingSpyStore do
    def running?(_server), do: true
    def flush(_server), do: throw(:unexpected_throw)
  end

  defmodule RecordingSpyStore do
    def running?(pid) when is_pid(pid), do: true

    def flush(pid) when is_pid(pid) do
      send(pid, :recording_spy_flushed)
      :ok
    end
  end

  defmodule ZeroAritySpyStore do
    def running?, do: true

    def flush do
      if pid = Process.get(:zero_arity_spy_target), do: send(pid, :zero_arity_flushed)
      :ok
    end
  end

  defmodule PartialArity1Store do
    def running?(_server), do: true
  end

  defmodule ShutdownOrderSpyStore do
    def running?({_store_name, _parent}), do: true

    def flush({store_name, parent}) do
      running? =
        if Code.ensure_loaded?(Xitdb.Ash.Store),
          do: Xitdb.Ash.Store.running?(store_name),
          else: false

      send(parent, {:shutdown_flusher_ran, store_name, running?})
      :ok
    end
  end

  test "child_spec/1 configures id from :name and generous default :shutdown timeout" do
    default_spec = ShutdownFlusher.child_spec(stores: [])
    assert default_spec.id == ShutdownFlusher
    assert default_spec.shutdown == 30_000

    custom_spec = ShutdownFlusher.child_spec(name: :custom_flusher, shutdown: 45_000, stores: [])
    assert custom_spec.id == :custom_flusher
    assert custom_spec.shutdown == 45_000
  end

  test "start_link/0 and start_link/1 support default and unnamed modes" do
    {:ok, unnamed_pid} = ShutdownFlusher.start_link(name: nil, stores: [])
    assert Process.alive?(unnamed_pid)
    assert Process.whereis(ShutdownFlusher) == nil
    assert :ok = GenServer.stop(unnamed_pid)

    {:ok, default_pid} = ShutdownFlusher.start_link()
    assert Process.whereis(ShutdownFlusher) == default_pid
    assert :ok = GenServer.stop(default_pid)
  end

  test "flush_stores/1 isolates raising, erroring, exiting, and throwing stores with telemetry and logs" do
    Process.put(:zero_arity_spy_target, self())
    on_exit(fn -> Process.delete(:zero_arity_spy_target) end)

    parent = self()
    handler_id = "shutdown_flusher_err_#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:xitdb, :shutdown_flusher, :error],
        fn _event, %{count: 1}, meta, _config ->
          send(parent, {:flusher_telemetry, meta.kind, meta.reason})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    log =
      capture_log(fn ->
        assert :ok =
                 ShutdownFlusher.flush_stores([
                   {RaisingSpyStore, :s1},
                   {ErrorSpyStore, :s2},
                   {ExitingSpyStore, :s3},
                   {ThrowingSpyStore, :s4},
                   {RecordingSpyStore, self()},
                   ZeroAritySpyStore,
                   {ZeroAritySpyStore, :ignored_server},
                   {PartialArity1Store, :ignored_server},
                   {:global, :nonexistent_global_store},
                   {:via, Registry, {:nonexistent_reg, :k}},
                   {:nonexistent_remote_store, :"nonexistent@127.0.0.1"},
                   :nonexistent_atom_store
                 ])
      end)

    assert log =~ "Error flushing"
    assert log =~ "Failed flushing"
    assert log =~ "Exit flushing"
    assert log =~ "Throw flushing"

    assert_receive :recording_spy_flushed
    assert_receive :zero_arity_flushed
    assert_receive {:flusher_telemetry, :error, %RuntimeError{message: "boom during flush"}}
    assert_receive {:flusher_telemetry, :error_tuple, :disk_full}
    assert_receive {:flusher_telemetry, :exit, :kaboom}
    assert_receive {:flusher_telemetry, :throw, :unexpected_throw}
  end

  if Code.ensure_loaded?(Ash.DataLayer) do
    alias Xitdb.Ash.Store

    defmodule UsedAshStore do
      use Xitdb.Ash.Store
    end

    test "flushes buffered_file Ash.Store on supervisor shutdown while store is still running",
         %{tmp_dir: tmp_dir} do
      store_name = unique_name("shut_store")
      xit_path = Path.join(tmp_dir, "shut_store.xit")

      children = [
        {Store, name: store_name, path: xit_path, domains: []},
        {ShutdownFlusher,
         name: unique_name("flusher"),
         stores: [{ShutdownOrderSpyStore, {store_name, self()}}, store_name]}
      ]

      {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
      Process.unlink(sup)

      on_exit(fn ->
        if Process.alive?(sup), do: Supervisor.stop(sup, :normal)
      end)

      store_pid = Process.whereis(store_name)
      assert is_pid(store_pid)
      assert Store.running?(store_name)
      assert Store.running?(store_pid)
      assert Store.running?({store_name, node()})
      refute Store.running?({:via, Registry, {:nonexistent_reg, :k}})
      refute Store.running?({store_name, :"nonexistent@127.0.0.1"})

      assert {:ok, :ok} =
               Store.mutate(store_name, fn {db, _moment} ->
                 {:ok, next_db} =
                   Xitdb.transact_ops(db, [{:put, ["meta", "probe"], "flushed_ok"}],
                     doc: "shutdown flush test"
                   )

                 {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :ok}
               end)

      # Rely on ShutdownFlusher during Supervisor.stop (no manual Store.flush! before stop)
      assert :ok = Supervisor.stop(sup, :normal)
      assert_receive {:shutdown_flusher_ran, ^store_name, true}, 1_000
      refute Store.running?(store_name)

      # Stopping/flushing an already-stopped store (by name, dead PID, or unknown via) is idempotent
      assert :ok = Store.stop(store_name)
      assert :ok = Store.flush(store_name)
      assert :ok = Store.flush(store_pid)
      assert :ok = Store.flush({:via, Registry, {:nonexistent_reg, :k}})
      assert :ok = Store.stop({:via, Registry, {:nonexistent_reg, :k}})

      ro = Xitdb.open!(path: xit_path, backend: :buffered_file, read_only: true)
      on_exit(fn -> _ = Xitdb.close(ro) end)
      assert Xitdb.db(ro)["meta"]["probe"] == "flushed_ok"
    end

    test "supports use Xitdb.Ash.Store modules, {Mod, server}, flush/2 opts, and flush!/1 raising",
         %{tmp_dir: tmp_dir} do
      xit_path = Path.join(tmp_dir, "used_store.xit")
      pid = start_supervised!({UsedAshStore, path: xit_path, domains: []})

      assert UsedAshStore.running?()
      assert :ok = UsedAshStore.flush(timeout: 5_000, lease_timeout: 5_000)
      assert :ok = UsedAshStore.flush!(timeout: 5_000)

      assert :ok =
               ShutdownFlusher.flush_stores([
                 UsedAshStore,
                 {UsedAshStore, pid}
               ])

      # Unregistered PID triggers {:error, {:unregistered_store, _}} and flush!/1 raises
      {:ok, unnamed_pid} = Agent.start_link(fn -> :ok end)
      on_exit(fn -> if Process.alive?(unnamed_pid), do: Agent.stop(unnamed_pid) end)

      assert {:error, {:unregistered_store, ^unnamed_pid}} = Store.flush(unnamed_pid)

      assert_raise RuntimeError, ~r/Xitdb\.Ash\.Store flush failed/, fn ->
        Store.flush!(unnamed_pid)
      end
    end

    test "flushes {StoreModule, node()} tuples as {name, node} GenServer.server() rather than local node atom",
         %{tmp_dir: tmp_dir} do
      xit_path = Path.join(tmp_dir, "used_node_tuple.xit")
      {:ok, pid} = UsedAshStore.start_link(path: xit_path, domains: [])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      assert {:ok, :ok} =
               UsedAshStore.mutate(fn {db, _m} ->
                 {:ok, next_db} = Xitdb.transact_ops(db, [{:put, ["meta", "node_tuple"], "ok"}])
                 {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :ok}
               end)

      assert :ok = ShutdownFlusher.flush_stores([{UsedAshStore, node()}])
      Process.unlink(pid)
      Process.exit(pid, :kill)
      refute Process.alive?(pid)

      ro = Xitdb.open!(path: xit_path, backend: :buffered_file, read_only: true)
      on_exit(fn -> _ = Xitdb.close(ro) end)
      assert Xitdb.db(ro)["meta"]["node_tuple"] == "ok"
    end

    test "Store.flush/1 and Store.stop/1 accept a live store PID", %{tmp_dir: tmp_dir} do
      store_name = unique_name("pid_store")
      xit_path = Path.join(tmp_dir, "pid_store.xit")
      {:ok, pid} = Store.start_link(name: store_name, path: xit_path, domains: [])

      assert :ok = Store.flush(pid, timeout: 5_000)

      # Direct flush_stores/1 flushes live plain-atom Ash.Store before abrupt kill (no Store.stop)
      assert {:ok, :ok} =
               Store.mutate(store_name, fn {db, _m} ->
                 {:ok, next_db} = Xitdb.transact_ops(db, [{:put, ["meta", "direct"], "ok"}])
                 {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :ok}
               end)

      assert :ok = ShutdownFlusher.flush_stores([store_name])
      Process.unlink(pid)
      Process.exit(pid, :kill)
      refute Process.alive?(pid)

      ro = Xitdb.open!(path: xit_path, backend: :buffered_file, read_only: true)
      on_exit(fn -> _ = Xitdb.close(ro) end)
      assert Xitdb.db(ro)["meta"]["direct"] == "ok"
    end

    test "sanitize_timeout_opts/1 preserves non-negative timeouts (including 0), strips negatives/nil, and raises on invalid types" do
      assert Store.sanitize_timeout_opts(timeout: -1, lease_timeout: -5) == []
      assert Store.sanitize_timeout_opts(timeout: nil, lease_timeout: nil) == []

      assert Keyword.equal?(
               Store.sanitize_timeout_opts(timeout: 0, lease_timeout: 0),
               timeout: 0,
               lease_timeout: 0
             )

      assert Keyword.equal?(
               Store.sanitize_timeout_opts(timeout: :infinity, lease_timeout: 5_000),
               timeout: :infinity,
               lease_timeout: 5_000
             )

      assert_raise ArgumentError, ~r/:timeout/, fn ->
        Store.sanitize_timeout_opts(timeout: "5000")
      end

      assert_raise ArgumentError, ~r/:lease_timeout/, fn ->
        Store.sanitize_timeout_opts(lease_timeout: :bad)
      end
    end
  end
end
