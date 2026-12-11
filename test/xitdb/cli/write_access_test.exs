defmodule Xitdb.CLI.WriteAccessTest do
  use ExUnit.Case, async: false

  alias Xitdb.CLI.WriteAccess

  @moduletag :tmp_dir

  def echo(val), do: {:echoed, val}

  test "probe_locks/2 succeeds on missing or unlocked .xit files and never creates missing files",
       %{tmp_dir: tmp_dir} do
    missing = Path.join(tmp_dir, "missing.xit")
    assert :ok = WriteAccess.probe_locks([{:mdm, missing}])
    refute File.exists?(missing)

    unlocked = Path.join(tmp_dir, "unlocked.xit")
    {:ok, db} = Xitdb.open(path: unlocked, backend: :file)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v"}])
    :ok = Xitdb.close(db)

    assert :ok = WriteAccess.probe_locks([{:mdm, unlocked}])
  end

  test "probe_locks/2 fails closed with :store_locked on exclusively locked .xit file without mutating bytes",
       %{tmp_dir: tmp_dir} do
    locked = Path.join(tmp_dir, "locked.xit")
    {:ok, db} = Xitdb.open(path: locked, backend: :file)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v"}])
    on_exit(fn -> _ = Xitdb.close(db) end)

    before_hash = :crypto.hash(:sha256, File.read!(locked))

    assert {:error, {:store_locked, :mdm, ^locked, "writer@127.0.0.1"}} =
             WriteAccess.probe_locks([{:mdm, locked}], rpc_node: "writer@127.0.0.1")

    after_hash = :crypto.hash(:sha256, File.read!(locked))
    assert before_hash == after_hash
  end

  test "dispatch/2 runs locally when stores are unlocked and invokes local_boot", %{
    tmp_dir: tmp_dir
  } do
    unlocked = Path.join(tmp_dir, "dispatch.xit")
    parent = self()

    assert {:ok, {:local, {:echoed, :ok}}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:ok]},
               stores: [{:mdm, :nonexistent_store_proc, unlocked}],
               allow_rpc?: false,
               local_boot: fn -> send(parent, :booted) end
             )

    assert_receive :booted
  end

  test "dispatch/2 uses in-VM fast path when target store process is already running" do
    name = :"write_access_local_#{System.unique_integer([:positive])}"
    {:ok, pid} = Agent.start_link(fn -> :ok end, name: name)
    on_exit(fn -> if Process.alive?(pid), do: Agent.stop(pid) end)

    assert {:ok, {:local, {:echoed, 42}}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [42]},
               stores: [{:mdm, name, "/nonexistent/ignored.xit"}],
               allow_rpc?: false,
               local_boot: fn -> flunk("local_boot must not run in-VM") end
             )

    # nil store_server in {kind, nil, path} must not trigger Process.whereis(nil)
    assert {:error, {:store_open_failed, :mdm, "", :invalid_path}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:never]},
               stores: [{:mdm, nil, ""}],
               allow_rpc?: false
             )
  end

  test "dispatch/2 fails closed with :store_locked and skips local_boot when .xit file is locked",
       %{tmp_dir: tmp_dir} do
    locked = Path.join(tmp_dir, "dispatch_locked.xit")
    {:ok, db} = Xitdb.open(path: locked, backend: :file)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v"}])
    on_exit(fn -> _ = Xitdb.close(db) end)

    assert {:error, {:store_locked, :mdm, ^locked, "writer@127.0.0.1"}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:never]},
               stores: [{:mdm, :nonexistent_store_proc, locked}],
               allow_rpc?: false,
               rpc_node: :"writer@127.0.0.1",
               rpc_cookie: :secret,
               local_boot: fn -> flunk("local_boot must not run when locked") end
             )

    # Empty string rpc_node is treated as nil
    assert {:error, {:store_locked, :mdm, ^locked, nil}} =
             WriteAccess.probe_locks([{:mdm, locked}], rpc_node: "")
  end

  test "probe_locks/2 supports :sha256 stores for both unlocked and locked files", %{
    tmp_dir: tmp_dir
  } do
    sha256_path = Path.join(tmp_dir, "sha256.xit")
    {:ok, db} = Xitdb.open(path: sha256_path, backend: :file, hash: :sha256)
    {:ok, db} = Xitdb.transact_ops(db, [{:put, ["k"], "v"}])

    assert {:error, {:store_locked, :mdm, ^sha256_path, nil}} =
             WriteAccess.probe_locks([{:mdm, sha256_path}], hash: :sha256)

    :ok = Xitdb.close(db)
    assert :ok = WriteAccess.probe_locks([{:mdm, sha256_path}], hash: :sha256)
  end

  test "probe_locks/2 allows :memory and nil paths and fails closed on directory, 0-byte locked file, empty string, and invalid paths",
       %{tmp_dir: tmp_dir} do
    assert :ok = WriteAccess.probe_locks([{:mdm, nil}, {:app, :memory}])

    # Directory fails closed
    dir_path = Path.join(tmp_dir, "a_dir.xit")
    File.mkdir_p!(dir_path)

    assert {:error, {:store_open_failed, :mdm, ^dir_path, {:not_regular_file, :directory}}} =
             WriteAccess.probe_locks([{:mdm, dir_path}])

    # Empty string and non-string invalid paths fail closed
    assert {:error, {:store_open_failed, :mdm, "", :invalid_path}} =
             WriteAccess.probe_locks([{:mdm, ""}])

    assert {:error, {:store_open_failed, :mdm, 123, :invalid_path}} =
             WriteAccess.probe_locks([{:mdm, 123}])

    assert {:error, {:store_open_failed, :mdm, :invalid, :invalid_path}} =
             WriteAccess.probe_locks([{:mdm, :invalid}])

    # 0-byte regular file: unlocked passes, flock-locked fails closed with :store_locked
    empty_file = Path.join(tmp_dir, "empty.xit")
    File.write!(empty_file, "")

    if System.find_executable("flock") do
      assert :ok = WriteAccess.probe_locks([{:mdm, empty_file}])

      flock_bin = System.find_executable("flock")

      port =
        Port.open(
          {:spawn_executable, flock_bin},
          [
            :binary,
            :exit_status,
            :use_stdio,
            args: ["-n", empty_file, "/bin/sh", "-c", "printf 'LOCKED\\n'; read _"]
          ]
        )

      assert_receive {^port, {:data, "LOCKED\n"}}, 5_000

      assert {:error, {:store_locked, :mdm, ^empty_file, "writer@127.0.0.1"}} =
               WriteAccess.probe_locks([{:mdm, empty_file}], rpc_node: "writer@127.0.0.1")

      send(port, {self(), {:command, "\n"}})
      assert_receive {^port, {:exit_status, _}}, 5_000
    end
  end

  test "dispatch/2 enforces argument guards and normalizes env/invalid rpc_node fallbacks", %{
    tmp_dir: tmp_dir
  } do
    assert_raise FunctionClauseError, fn ->
      apply(WriteAccess, :dispatch, [{123, :echo, []}, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(WriteAccess, :dispatch, [{__MODULE__, "echo", []}, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(WriteAccess, :dispatch, [{__MODULE__, :echo, :not_list}, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(WriteAccess, :dispatch, [{__MODULE__, :echo, []}, :not_list])
    end

    unlocked = Path.join(tmp_dir, "env_fallback.xit")
    parent = self()
    prev_node = System.get_env("RELEASE_NODE")
    prev_cookie = System.get_env("RELEASE_COOKIE")

    on_exit(fn ->
      if prev_node,
        do: System.put_env("RELEASE_NODE", prev_node),
        else: System.delete_env("RELEASE_NODE")

      if prev_cookie,
        do: System.put_env("RELEASE_COOKIE", prev_cookie),
        else: System.delete_env("RELEASE_COOKIE")
    end)

    for bad_node <- ["no_at_sign", "@hostonly", "nameonly@"] do
      System.put_env("RELEASE_NODE", bad_node)
      System.put_env("RELEASE_COOKIE", "env_cookie")

      assert {:ok, {:local, {:echoed, ^bad_node}}} =
               WriteAccess.dispatch(
                 {__MODULE__, :echo, [bad_node]},
                 stores: [{:mdm, :nonexistent_store, unlocked}],
                 before_cli: fn -> send(parent, {:before_cli, bad_node}) end
               )

      assert_receive {:before_cli, ^bad_node}
    end
  end

  test "dispatch/2 starts ephemeral distribution, routes over :erpc to peer writer, and maps erpc errors",
       %{tmp_dir: tmp_dir} do
    if epmd = System.find_executable("epmd") do
      {_, 0} = System.cmd(epmd, ["-daemon"], stderr_to_stdout: true)
    end

    on_exit(fn ->
      if Node.alive?(), do: _ = Node.stop()
    end)

    unlocked = Path.join(tmp_dir, "rpc_local.xit")

    # 1. Start from non-alive node with :longnames target (unreachable -> falls back to local)
    refute Node.alive?()

    assert {:ok, {:local, {:echoed, :booted_dist}}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:booted_dist]},
               stores: [{:mdm, :nonexistent_store, unlocked}],
               rpc_node: "unreachable_writer@127.0.0.1",
               rpc_cookie: "xitdb_rpc_test_cookie",
               rpc_node_prefix: "xitdb_cli_test"
             )

    assert Node.alive?()

    # Target equal to self node() returns :unreachable -> local
    assert {:ok, {:local, {:echoed, :self_node}}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:self_node]},
               stores: [{:mdm, :nonexistent_store, unlocked}],
               rpc_node: Atom.to_string(node())
             )

    # 2. Spin up a peer node with a registered store process to exercise live :erpc routing
    true = Node.set_cookie(:xitdb_rpc_test_cookie)
    peer_name = :"xitdb_writer_#{System.unique_integer([:positive])}"

    {:ok, peer, peer_node} =
      :peer.start_link(%{
        name: peer_name,
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-setcookie", ~c"xitdb_rpc_test_cookie"]
      })

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    :ok = :erpc.call(peer_node, :code, :add_pathsa, [[:code.lib_dir(:elixir) ++ ~c"/ebin"]])
    remote_store = :"remote_store_#{System.unique_integer([:positive])}"
    remote_pid = :erpc.call(peer_node, :erlang, :spawn, [:timer, :sleep, [:infinity]])
    true = :erpc.call(peer_node, :erlang, :register, [remote_store, remote_pid])

    # Local locked file is bypassed cleanly via RPC when remote store is alive
    locked = Path.join(tmp_dir, "rpc_locked.xit")
    {:ok, db} = Xitdb.open(path: locked, backend: :file)
    on_exit(fn -> _ = Xitdb.close(db) end)

    assert {:ok, {:rpc, 42}} =
             WriteAccess.dispatch(
               {:erlang, :+, [20, 22]},
               stores: [{:mdm, remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie",
               local_boot: fn -> flunk("local_boot must not run on RPC success") end
             )

    # :erpc error mappings: exception, exit, throw, timeout
    assert {:error, {:rpc_failed, ^peer_node, :rpc_boom}} =
             WriteAccess.dispatch(
               {:erlang, :error, [:rpc_boom]},
               stores: [{:mdm, remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie"
             )

    assert {:error, {:rpc_failed, ^peer_node, :rpc_exit}} =
             WriteAccess.dispatch(
               {:erlang, :exit, [:rpc_exit]},
               stores: [{:mdm, remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie"
             )

    assert {:error, {:rpc_failed, ^peer_node, {:throw, :rpc_throw}}} =
             WriteAccess.dispatch(
               {:erlang, :throw, [:rpc_throw]},
               stores: [{:mdm, remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie"
             )

    assert {:error, {:rpc_failed, ^peer_node, :timeout}} =
             WriteAccess.dispatch(
               {:timer, :sleep, [200]},
               stores: [{:mdm, remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie",
               rpc_timeout: 5
             )

    # Missing remote store disconnects and falls back to local (which sees local lock)
    assert {:error, {:store_locked, :mdm, ^locked, _}} =
             WriteAccess.dispatch(
               {:erlang, :+, [1, 2]},
               stores: [{:mdm, :missing_remote_store, locked}],
               rpc_node: Atom.to_string(peer_node),
               rpc_cookie: "xitdb_rpc_test_cookie"
             )

    # 3. Shortnames parsing branch from non-alive node
    try do
      :peer.stop(peer)
    catch
      :exit, _ -> :ok
    end

    :ok = Node.stop()
    wait_until_not_alive(50)
    refute Node.alive?()

    assert {:ok, {:local, {:echoed, :shortname_fallback}}} =
             WriteAccess.dispatch(
               {__MODULE__, :echo, [:shortname_fallback]},
               stores: [{:mdm, :nonexistent_store, unlocked}],
               rpc_node: "nonexistent@localhost"
             )
  end

  defp wait_until_not_alive(0), do: :ok

  defp wait_until_not_alive(retries) do
    if Node.alive?() do
      Process.sleep(10)
      wait_until_not_alive(retries - 1)
    else
      :ok
    end
  end
end
