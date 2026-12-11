defmodule Xitdb.ProcessLock do
  @moduledoc """
  Re-entrant in-VM and cross-OS-process mutex coordinating long-running XitDB
  operations (syncs, imports, backups, compactions) across BEAM processes and
  independent OS processes.

  Across OS processes, holds a single non-blocking `flock(1)` file descriptor for
  the duration of the lock so abrupt `SIGKILL` / BEAM termination releases the OS
  lock in the kernel automatically without stale PID files.
  """

  require Logger

  @default_ets_table :xitdb_process_locks

  @doc """
  Returns `true` if any process (current, another BEAM process, or external OS
  process) currently holds the lock for `key`.

  ## Options
  - `:lock_file` — optional non-empty filesystem path for OS-level `flock(1)` coordination
    (raises `ArgumentError` if provided as an empty string or non-binary).
  - `:ets_table` — ETS table name for in-VM coordination (default: `:xitdb_process_locks`).
  """
  @spec locked?(term(), keyword()) :: boolean()
  def locked?(key, opts \\ []) when is_list(opts) do
    ets_table = Keyword.get(opts, :ets_table, @default_ets_table)
    lock_path = normalize_lock_path(Keyword.get(opts, :lock_file))
    in_vm_locked?(ets_table, key) or path_locked?(ets_table, lock_path)
  end

  @doc """
  Acquires the lock for `key` (re-entrant for the current BEAM process and
  descendant `Task` processes whose `:"$callers"` includes the lock owner once
  the lock, including any OS `flock(1)`, is held), executes `fun.()`, and
  releases the lock on completion or exit.

  Returns `fun.()`'s return value, or `{:error, error_reason}` (default `:locked`)
  when another independent process holds the lock.

  ## Options
  - `:lock_file` — optional non-empty filesystem path for OS-level `flock(1)` coordination
    (raises `ArgumentError` if provided as an empty string or non-binary).
  - `:ets_table` — ETS table name for in-VM coordination (default: `:xitdb_process_locks`).
  - `:error_reason` — reason atom returned in `{:error, reason}` on contention (default: `:locked`).
  """
  @spec with_lock(term(), keyword(), (-> result)) :: result | {:error, term()}
        when result: var
  def with_lock(key, opts \\ [], fun) when is_list(opts) and is_function(fun, 0) do
    ets_table = Keyword.get(opts, :ets_table, @default_ets_table)
    error_reason = Keyword.get(opts, :error_reason, :locked)
    depth_key = {__MODULE__, :lock_depth, ets_table, key}
    depth = Process.get(depth_key, 0)
    lock_path = normalize_lock_path(Keyword.get(opts, :lock_file))
    path_key = path_ets_key(lock_path)
    key_reentrant? = depth > 0 or held_by_callers?(ets_table, key, false)

    cond do
      key_reentrant? and (is_nil(path_key) or held_by_callers?(ets_table, path_key, true)) ->
        run_reentrant(depth_key, depth, fun)

      key_reentrant? ->
        acquire_file_reentrant(
          ets_table,
          path_key,
          depth_key,
          depth,
          lock_path,
          error_reason,
          fun
        )

      true ->
        acquire_and_run(ets_table, key, depth_key, lock_path, error_reason, fun)
    end
  end

  defp normalize_lock_path(nil), do: nil
  defp normalize_lock_path(path) when is_binary(path) and path != "", do: Path.expand(path)

  defp normalize_lock_path(other) do
    raise ArgumentError,
          "expected :lock_file to be a non-empty binary or nil, got: #{inspect(other)}"
  end

  defp path_locked?(_ets_table, nil), do: false

  defp path_locked?(ets_table, lock_path) do
    path_key = path_ets_key(lock_path)

    case optional_vm_lock_state(ets_table, path_key) do
      :live ->
        true

      {:dead, owner, state} ->
        probe_after_dead_owner(ets_table, lock_path, path_key, owner, state)

      :none ->
        flock_held_externally?(lock_path, false)
    end
  end

  defp probe_after_dead_owner(ets_table, lock_path, path_key, owner, state) do
    locked? = flock_held_externally?(lock_path, true)

    if :ets.whereis(ets_table) != :undefined do
      :ets.delete_object(ets_table, {path_key, owner, state})
    end

    locked?
  end

  defp held_by_callers?(ets_table, key, include_self?) do
    if :ets.whereis(ets_table) == :undefined do
      false
    else
      callers = Process.get(:"$callers", [])

      case :ets.lookup(ets_table, key) do
        [{^key, owner, :held}] when include_self? and owner == self() ->
          true

        [{^key, owner, :held}] when is_pid(owner) ->
          owner in callers and Process.alive?(owner)

        _ ->
          false
      end
    end
  rescue
    ArgumentError -> false
  end

  defp run_reentrant(depth_key, depth, fun) do
    Process.put(depth_key, depth + 1)

    try do
      fun.()
    after
      if depth == 0 do
        Process.delete(depth_key)
      else
        Process.put(depth_key, depth)
      end
    end
  end

  defp acquire_file_reentrant(ets_table, path_key, depth_key, depth, lock_path, error_reason, fun) do
    case acquire_exclusive_ets_lock(ets_table, path_key, error_reason) do
      {:ok, ets_status} ->
        reclaimed_dead? = ets_status == :reclaimed_dead

        case acquire_flock_only_guarded(ets_table, path_key, lock_path, reclaimed_dead?) do
          {:ok, flock_port} ->
            try do
              run_reentrant(depth_key, depth, fun)
            after
              release_flock_port(flock_port)
              release_optional_ets_lock(ets_table, path_key)
            end

          {:error, :file_lock_busy} ->
            {:error, error_reason}
        end

      {:error, _} = err ->
        err
    end
  end

  defp acquire_flock_only_guarded(ets_table, path_key, lock_path, reclaimed_dead?) do
    acquired_key = {__MODULE__, :flock_acquired, make_ref()}
    Process.put(acquired_key, false)

    try do
      case acquire_flock_port(lock_path, reclaimed_dead?) do
        {:ok, _flock_port} = ok ->
          promote_ets_lock(ets_table, path_key)
          Process.put(acquired_key, true)
          ok

        other ->
          other
      end
    after
      if not Process.delete(acquired_key) do
        release_optional_ets_lock(ets_table, path_key)
      end
    end
  end

  defp acquire_and_run(ets_table, key, depth_key, lock_path, error_reason, fun) do
    path_key = path_ets_key(lock_path)

    with :ok <- acquire_ets_lock(ets_table, key, error_reason),
         {:ok, ets_status} <-
           acquire_optional_ets_lock_guarded(ets_table, key, path_key, error_reason) do
      reclaimed_dead? = ets_status == :reclaimed_dead

      acquire_file_and_run(
        ets_table,
        key,
        path_key,
        depth_key,
        lock_path,
        reclaimed_dead?,
        error_reason,
        fun
      )
    end
  end

  defp acquire_optional_ets_lock_guarded(_ets_table, _key, nil, _error_reason), do: {:ok, :none}

  defp acquire_optional_ets_lock_guarded(ets_table, key, path_key, error_reason) do
    case acquire_exclusive_ets_lock(ets_table, path_key, error_reason) do
      {:ok, _status} = ok ->
        ok

      {:error, ^error_reason} = err ->
        release_ets_lock(ets_table, key)
        err
    end
  end

  defp acquire_file_and_run(
         ets_table,
         key,
         path_key,
         depth_key,
         lock_path,
         reclaimed_dead?,
         error_reason,
         fun
       ) do
    ctx = %{
      ets_table: ets_table,
      key: key,
      path_key: path_key,
      depth_key: depth_key,
      lock_path: lock_path,
      reclaimed_dead?: reclaimed_dead?
    }

    case acquire_flock_guarded(ctx) do
      {:ok, flock_port} ->
        run_locked_with_cleanup(ctx, flock_port, fun)

      {:error, :file_lock_busy} ->
        {:error, error_reason}
    end
  end

  defp acquire_flock_guarded(ctx) do
    acquired_key = {__MODULE__, :flock_acquired, make_ref()}
    Process.put(acquired_key, false)

    try do
      case acquire_flock_port(ctx.lock_path, ctx.reclaimed_dead?) do
        {:ok, _flock_port} = ok ->
          promote_optional_ets_lock(ctx.ets_table, ctx.path_key)
          promote_ets_lock(ctx.ets_table, ctx.key)
          Process.put(acquired_key, true)
          ok

        other ->
          other
      end
    after
      if not Process.delete(acquired_key) do
        release_optional_ets_lock(ctx.ets_table, ctx.path_key)
        release_ets_lock(ctx.ets_table, ctx.key)
      end
    end
  end

  defp run_locked_with_cleanup(ctx, flock_port, fun) do
    Process.put(ctx.depth_key, 1)
    fun.()
  after
    Process.delete(ctx.depth_key)
    release_flock_port(flock_port)
    release_optional_ets_lock(ctx.ets_table, ctx.path_key)
    release_ets_lock(ctx.ets_table, ctx.key)
  end

  defp path_ets_key(nil), do: nil
  defp path_ets_key(lock_path), do: {:lock_path, Path.expand(lock_path)}

  defp release_optional_ets_lock(_ets_table, nil), do: :ok
  defp release_optional_ets_lock(ets_table, key), do: release_ets_lock(ets_table, key)

  defp promote_optional_ets_lock(_ets_table, nil), do: :ok
  defp promote_optional_ets_lock(ets_table, key), do: promote_ets_lock(ets_table, key)

  defp promote_ets_lock(ets_table, key) do
    :ets.insert(ets_table, {key, self(), :held})
    :ok
  end

  defp acquire_exclusive_ets_lock(ets_table, key, error_reason) do
    if :ets.insert_new(ets_table, {key, self(), :acquiring}) do
      {:ok, :fresh}
    else
      reclaim_or_reject_exclusive_ets_lock(ets_table, key, error_reason)
    end
  end

  defp reclaim_or_reject_exclusive_ets_lock(ets_table, key, error_reason) do
    case :ets.lookup(ets_table, key) do
      [{^key, owner, _state}] when owner == self() ->
        {:error, error_reason}

      [{^key, owner, state}] when is_pid(owner) ->
        reclaim_dead_owner(ets_table, key, owner, state, :reclaimed_dead, error_reason)

      [] ->
        try_insert_ets_lock(ets_table, key, :fresh, error_reason)
    end
  end

  defp acquire_ets_lock(ets_table, key, error_reason) do
    ensure_ets_table(ets_table)

    if :ets.insert_new(ets_table, {key, self(), :acquiring}) do
      :ok
    else
      reclaim_or_reject_ets_lock(ets_table, key, error_reason)
    end
  end

  defp reclaim_or_reject_ets_lock(ets_table, key, error_reason) do
    case :ets.lookup(ets_table, key) do
      [{^key, owner, state}] when is_pid(owner) ->
        normalize_ets_result(
          reclaim_dead_owner(ets_table, key, owner, state, :fresh, error_reason)
        )

      [] ->
        normalize_ets_result(try_insert_ets_lock(ets_table, key, :fresh, error_reason))
    end
  end

  defp normalize_ets_result({:ok, _status}), do: :ok
  defp normalize_ets_result({:error, _} = err), do: err

  defp reclaim_dead_owner(ets_table, key, owner, state, status, error_reason) do
    if Process.alive?(owner) do
      {:error, error_reason}
    else
      :ets.delete_object(ets_table, {key, owner, state})
      try_insert_ets_lock(ets_table, key, status, error_reason)
    end
  end

  defp try_insert_ets_lock(ets_table, key, status, error_reason) do
    if :ets.insert_new(ets_table, {key, self(), :acquiring}) do
      {:ok, status}
    else
      {:error, error_reason}
    end
  end

  defp release_ets_lock(ets_table, key) do
    if :ets.whereis(ets_table) != :undefined do
      case :ets.lookup(ets_table, key) do
        [{^key, owner, state}] when owner == self() ->
          :ets.delete_object(ets_table, {key, owner, state})

        _ ->
          :ok
      end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp in_vm_locked?(ets_table, key) do
    if :ets.whereis(ets_table) == :undefined do
      false
    else
      case :ets.lookup(ets_table, key) do
        [{^key, owner, _state}] when is_pid(owner) -> Process.alive?(owner)
        _ -> false
      end
    end
  end

  defp optional_vm_lock_state(ets_table, key) do
    if :ets.whereis(ets_table) == :undefined do
      :none
    else
      case :ets.lookup(ets_table, key) do
        [{^key, owner, state}] when is_pid(owner) ->
          if Process.alive?(owner), do: :live, else: {:dead, owner, state}

        _ ->
          :none
      end
    end
  end

  defp ensure_ets_table(ets_table) do
    if :ets.whereis(ets_table) == :undefined do
      heir = Process.whereis(Xitdb.CacheHeir) || Process.whereis(:init)

      :ets.new(ets_table, [
        :named_table,
        :public,
        :set,
        {:read_concurrency, true},
        {:write_concurrency, true},
        {:heir, heir, nil}
      ])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp acquire_flock_port(nil, _reclaimed_dead?), do: {:ok, nil}

  defp acquire_flock_port(lock_path, reclaimed_dead?) do
    with :ok <- ensure_regular_or_creatable_lock_path(lock_path) do
      case System.find_executable("flock") do
        nil ->
          Logger.error(
            "[Xitdb.ProcessLock] `flock` executable not found; refusing to acquire cross-OS lock for #{lock_path} (fail-closed)"
          )

          {:error, :file_lock_busy}

        flock_bin ->
          attempts = if reclaimed_dead?, do: 25, else: 3
          open_flock_port_with_grace(flock_bin, lock_path, attempts)
      end
    end
  end

  defp ensure_regular_or_creatable_lock_path(lock_path) do
    case File.stat(lock_path) do
      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:error, :enoent} ->
        case lock_path |> Path.dirname() |> File.mkdir_p() do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[Xitdb.ProcessLock] cannot create lock directory for #{lock_path}: #{inspect(reason)} (fail-closed)"
            )

            {:error, :file_lock_busy}
        end

      {:ok, %File.Stat{type: type}} ->
        Logger.warning(
          "[Xitdb.ProcessLock] lock path #{lock_path} is not a regular file (#{inspect(type)}); refusing lock (fail-closed)"
        )

        {:error, :file_lock_busy}

      {:error, reason} ->
        Logger.warning(
          "[Xitdb.ProcessLock] stat failed for #{lock_path}: #{inspect(reason)}; refusing lock (fail-closed)"
        )

        {:error, :file_lock_busy}
    end
  end

  defp open_flock_port_with_grace(flock_bin, lock_path, attempts_left) do
    case open_single_flock_port(flock_bin, lock_path) do
      {:ok, _port} = ok ->
        ok

      {:error, :file_lock_busy} when attempts_left > 1 ->
        Process.sleep(10)
        open_flock_port_with_grace(flock_bin, lock_path, attempts_left - 1)

      {:error, :file_lock_busy} = err ->
        err

      {:error, reason} ->
        Logger.warning(
          "[Xitdb.ProcessLock] flock failed for #{lock_path}: #{inspect(reason)} (fail-closed)"
        )

        {:error, :file_lock_busy}
    end
  end

  defp open_single_flock_port(flock_bin, lock_path) do
    port =
      Port.open(
        {:spawn_executable, flock_bin},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          args: ["-n", "-E", "75", lock_path, "/bin/sh", "-c", "printf 'OK\\n'; read _"]
        ]
      )

    case await_flock_grant(port, "") do
      :ok ->
        {:ok, port}

      {:error, _reason} = err ->
        release_flock_port(port)
        err
    end
  end

  defp await_flock_grant(port, buf) do
    receive do
      {^port, {:data, chunk}} ->
        next_buf = buf <> chunk

        if String.contains?(next_buf, "OK\n"),
          do: :ok,
          else: await_flock_grant(port, next_buf)

      {^port, {:exit_status, 75}} ->
        {:error, :file_lock_busy}

      {^port, {:exit_status, status}} ->
        {:error, {:flock_failed, status, String.trim(buf)}}
    after
      2_000 ->
        {:error, :flock_timeout}
    end
  end

  defp release_flock_port(nil), do: :ok

  defp release_flock_port(port) do
    Process.unlink(port)

    if Port.info(port) != nil do
      send(port, {self(), {:command, "\n"}})

      if drain_flock_port_exit(port, System.monotonic_time(:millisecond) + 500) == :timeout do
        send(port, {self(), :close})
      end
    end

    flush_port_messages(port)
    :ok
  end

  defp flush_port_messages(port) do
    receive do
      {^port, _} -> flush_port_messages(port)
      {:EXIT, ^port, _reason} -> flush_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp drain_flock_port_exit(port, deadline_ms) do
    remaining = max(deadline_ms - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, {:data, _}} -> drain_flock_port_exit(port, deadline_ms)
    after
      remaining -> :timeout
    end
  end

  defp flock_held_externally?(lock_path, reclaimed_dead?) do
    case System.find_executable("flock") do
      nil ->
        Logger.warning(
          "[Xitdb.ProcessLock] `flock` executable not found; treating #{lock_path} as locked (fail-closed)"
        )

        true

      flock_bin ->
        case File.stat(lock_path) do
          {:error, :enoent} ->
            false

          {:ok, %File.Stat{type: :regular}} ->
            attempts = if reclaimed_dead?, do: 25, else: 1
            probe_flock_held(flock_bin, lock_path, attempts)

          {:ok, %File.Stat{type: type}} ->
            Logger.warning(
              "[Xitdb.ProcessLock] lock path #{lock_path} is not a regular file (#{inspect(type)}); treating as locked (fail-closed)"
            )

            true

          {:error, reason} ->
            Logger.warning(
              "[Xitdb.ProcessLock] stat failed for #{lock_path}: #{inspect(reason)}; treating as locked (fail-closed)"
            )

            true
        end
    end
  end

  defp probe_flock_held(flock_bin, lock_path, attempts_left) do
    case System.cmd(flock_bin, ["-s", "-n", "-E", "75", lock_path, "true"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        false

      {_, 75} when attempts_left > 1 ->
        Process.sleep(10)
        probe_flock_held(flock_bin, lock_path, attempts_left - 1)

      {_, 75} ->
        true

      {output, status} ->
        Logger.warning(
          "[Xitdb.ProcessLock] flock probe failed (status=#{status}) for #{lock_path}: #{String.trim(output)}"
        )

        true
    end
  end
end
