if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.ReconcileSerializer do
    @moduledoc """
    Per-key OTP serializer supervising ephemeral `Worker` GenServers via
    `Registry` and `DynamicSupervisor`.

    Callers acquire a monitored FIFO turn lease from the key's serializer
    process and execute `fun.()` directly inside the caller process, so
    `self()`, `:"$callers"`, `Xitdb.current_tx_context()`, `group_leader`,
    `Xitdb.Ash.TestSandbox` checkouts, and caller-held store transactions are
    preserved automatically without spawning auxiliary worker processes.

    When keys are `{kind, store, scope}` tuples (with `scope` set to the
    `Xitdb.Ash.TestSandbox` owner PID in tests), `async: true` tests never
    serialize behind each other and idle workers stop automatically when the
    owner exits.
    """

    use Supervisor

    @default_registry Xitdb.Ash.ReconcileSerializer.Registry
    @default_supervisor Xitdb.Ash.ReconcileSerializer.Supervisor

    @doc false
    @spec registry_name(module()) :: module()
    def registry_name(name \\ __MODULE__)
    def registry_name(__MODULE__), do: @default_registry
    def registry_name(name) when is_atom(name), do: Module.concat(name, Registry)

    @doc false
    @spec supervisor_name(module()) :: module()
    def supervisor_name(name \\ __MODULE__)
    def supervisor_name(__MODULE__), do: @default_supervisor
    def supervisor_name(name) when is_atom(name), do: Module.concat(name, Supervisor)

    @doc """
    Starts the serializer `Registry` and `DynamicSupervisor`.
    """
    @spec start_link(keyword()) :: Supervisor.on_start()
    def start_link(opts \\ []) when is_list(opts) do
      name = Keyword.get(opts, :name, __MODULE__)
      Supervisor.start_link(__MODULE__, name, name: name)
    end

    @impl Supervisor
    def init(name) do
      children = [
        {Registry, keys: :unique, name: registry_name(name)},
        {DynamicSupervisor, name: supervisor_name(name), strategy: :one_for_one}
      ]

      Supervisor.init(children, strategy: :one_for_all)
    end

    @doc """
    Executes `fun.()` serialized per `key` within `timeout` waiting for turn start.

    A `timeout` of `0` performs an immediate non-blocking try-lock: it succeeds
    when the serializer for `key` is idle and returns `{:error, :timeout}` when
    busy.

    Re-entrant both directly in the active caller process and across descendant
    `Task`s whose `:"$callers"` includes that active caller while the lease is
    held. Exits `{:noproc, {__MODULE__, :run, [key]}}` if the serializer
    supervisor/registry is not running. Returns `{:ok, result}` or
    `{:error, :timeout}`.

    ## Options (when calling `run/4`)
    - `:name` — serializer supervisor name (default: `Xitdb.Ash.ReconcileSerializer`).
    - `:propagate_keys` — accepted for backwards compatibility (preserved automatically
      because `fun.()` runs directly in the caller process).
    """
    @spec run(term(), (-> result)) :: {:ok, result} | {:error, :timeout} when result: var
    def run(key, fun) when is_function(fun, 0) do
      run(key, :infinity, fun, [])
    end

    @spec run(term(), (-> result), keyword()) :: {:ok, result} | {:error, :timeout}
          when result: var
    def run(key, fun, opts) when is_function(fun, 0) and is_list(opts) do
      run(key, :infinity, fun, opts)
    end

    @spec run(term(), non_neg_integer() | :infinity, (-> result)) ::
            {:ok, result} | {:error, :timeout}
          when result: var
    def run(key, timeout, fun)
        when (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) and
               is_function(fun, 0) do
      run(key, timeout, fun, [])
    end

    @spec run(term(), non_neg_integer() | :infinity, (-> result), keyword()) ::
            {:ok, result} | {:error, :timeout}
          when result: var
    def run(key, timeout, fun, opts)
        when (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) and
               is_function(fun, 0) and is_list(opts) do
      name = Keyword.get(opts, :name, __MODULE__)
      registry = registry_name(name)
      supervisor = supervisor_name(name)

      if Process.whereis(registry) == nil do
        exit({:noproc, {__MODULE__, :run, [key]}})
      end

      if in_active_caller_context?(registry, key) do
        {:ok, fun.()}
      else
        ctx = %{
          try_lock?: timeout == 0,
          deadline_mono: compute_deadline_mono(timeout)
        }

        dispatch_run(registry, supervisor, key, fun, ctx, 50)
      end
    end

    defp in_active_caller_context?(registry, key) do
      active_keys = Process.get(active_keys_key(registry), MapSet.new())
      MapSet.member?(active_keys, key) or ancestor_is_active_caller?(registry, key)
    end

    defp active_keys_key(registry), do: {__MODULE__, registry, :active_keys}

    defp ancestor_is_active_caller?(registry, key) do
      callers = Process.get(:"$callers", [])

      if callers == [] do
        false
      else
        case Registry.lookup(registry, key) do
          [{_server_pid, active_caller}] when is_pid(active_caller) ->
            active_caller in callers

          _ ->
            false
        end
      end
    end

    defp compute_deadline_mono(:infinity), do: :infinity

    defp compute_deadline_mono(ms) when is_integer(ms),
      do: System.monotonic_time(:millisecond) + ms

    defp dispatch_run(registry, supervisor, key, fun, ctx, attempts_left) do
      case ensure_serializer(registry, supervisor, key) do
        {:ok, pid} ->
          handle_acquire_result(
            acquire_turn(pid, key, ctx),
            registry,
            supervisor,
            key,
            fun,
            ctx,
            attempts_left
          )

        :retry ->
          retry_dispatch(registry, supervisor, key, fun, ctx, attempts_left)

        {:error, reason} ->
          exit({reason, {__MODULE__, :run, [key]}})
      end
    end

    defp handle_acquire_result(
           {:granted, pid, lease_ref},
           registry,
           _supervisor,
           key,
           fun,
           _ctx,
           _attempts_left
         ) do
      run_with_lease(registry, key, pid, lease_ref, fun)
    end

    defp handle_acquire_result(:retry, registry, supervisor, key, fun, ctx, attempts_left) do
      retry_dispatch(registry, supervisor, key, fun, ctx, attempts_left)
    end

    defp handle_acquire_result(
           {:error, :timeout} = err,
           _registry,
           _supervisor,
           _key,
           _fun,
           _ctx,
           _attempts_left
         ) do
      err
    end

    defp retry_dispatch(registry, supervisor, key, fun, ctx, attempts_left) do
      if attempts_left > 1 and (ctx.try_lock? or remaining_timeout(ctx.deadline_mono) != 0) do
        Process.sleep(1)
        dispatch_run(registry, supervisor, key, fun, ctx, attempts_left - 1)
      else
        {:error, :timeout}
      end
    end

    defp ensure_serializer(registry, supervisor, key) do
      case Registry.lookup(registry, key) do
        [{pid, _}] when is_pid(pid) -> ensure_alive_or_retry(pid)
        [] -> start_serializer_worker(registry, supervisor, key)
      end
    end

    defp ensure_alive_or_retry(pid) do
      if Process.alive?(pid), do: {:ok, pid}, else: :retry
    end

    defp start_serializer_worker(registry, supervisor, key) do
      spec = {Xitdb.Ash.ReconcileSerializer.Worker, key: key, registry: registry}

      case DynamicSupervisor.start_child(supervisor, spec) do
        {:ok, pid} -> {:ok, pid}
        {:error, {:already_started, pid}} -> ensure_alive_or_retry(pid)
        {:error, reason} -> {:error, reason}
      end
    end

    defp acquire_turn(pid, key, ctx) do
      reply_alias = :erlang.alias([:explicit_unalias])
      server_mref = Process.monitor(pid)
      send(pid, {:acquire, reply_alias, self(), ctx.try_lock?, ctx.deadline_mono})

      wait_timeout =
        if ctx.try_lock?, do: :infinity, else: remaining_timeout(ctx.deadline_mono)

      await_grant(reply_alias, server_mref, pid, key, wait_timeout)
    end

    defp remaining_timeout(:infinity), do: :infinity

    defp remaining_timeout(deadline_mono),
      do: max(deadline_mono - System.monotonic_time(:millisecond), 0)

    defp await_grant(reply_alias, server_mref, pid, key, timeout) do
      receive do
        {^reply_alias, {:granted, ^pid, lease_ref}} ->
          cleanup_refs(reply_alias, server_mref)
          {:granted, pid, lease_ref}

        {^reply_alias, :busy} ->
          cleanup_refs(reply_alias, server_mref)
          {:error, :timeout}

        {:DOWN, ^server_mref, :process, ^pid, reason} ->
          cleanup_refs(reply_alias, server_mref)
          handle_early_server_down(reason, key)
      after
        timeout ->
          send(pid, {:cancel, reply_alias})
          cleanup_refs(reply_alias, server_mref)
          {:error, :timeout}
      end
    end

    defp handle_early_server_down(reason, _key) when reason in [:normal, :noproc], do: :retry
    defp handle_early_server_down(reason, key), do: exit({reason, {__MODULE__, :run, [key]}})

    defp run_with_lease(registry, key, pid, lease_ref, fun) do
      dict_key = active_keys_key(registry)
      prev_keys = Process.get(dict_key, MapSet.new())
      Process.put(dict_key, MapSet.put(prev_keys, key))

      try do
        {:ok, fun.()}
      after
        if MapSet.size(prev_keys) == 0 do
          Process.delete(dict_key)
        else
          Process.put(dict_key, prev_keys)
        end

        release_lease(pid, lease_ref)
      end
    end

    defp release_lease(pid, lease_ref) do
      ack_alias = :erlang.alias([:explicit_unalias])
      server_mref = Process.monitor(pid)
      send(pid, {:release, lease_ref, ack_alias})

      receive do
        {^ack_alias, :released} ->
          cleanup_refs(ack_alias, server_mref)
          :ok

        {:DOWN, ^server_mref, :process, ^pid, _reason} ->
          cleanup_refs(ack_alias, server_mref)
          :ok
      end
    end

    defp cleanup_refs(reply_alias, server_mref) do
      :erlang.unalias(reply_alias)
      flush_alias(reply_alias)
      Process.demonitor(server_mref, [:flush])
    end

    defp flush_alias(reply_alias) do
      receive do
        {^reply_alias, _} -> flush_alias(reply_alias)
      after
        0 -> :ok
      end
    end
  end

  defmodule Xitdb.Ash.ReconcileSerializer.Worker do
    @moduledoc false
    use GenServer, restart: :temporary

    @idle_timeout_ms 60_000

    @doc false
    def start_link(opts) do
      key = Keyword.fetch!(opts, :key)
      registry = Keyword.fetch!(opts, :registry)
      name = {:via, Registry, {registry, key}}
      GenServer.start_link(__MODULE__, {key, registry}, name: name)
    end

    @impl GenServer
    def init({key, registry}) do
      owner_mref = maybe_monitor_owner(key)

      state = %{
        key: key,
        registry: registry,
        owner_mref: owner_mref,
        owner_down?: false,
        active: nil,
        queue: :queue.new()
      }

      {:ok, state, @idle_timeout_ms}
    end

    @impl GenServer
    def handle_info({:acquire, reply_alias, caller_pid, try_lock?, deadline_mono}, state) do
      cond do
        not Process.alive?(caller_pid) or (not try_lock? and expired?(deadline_mono)) ->
          noreply_with_idle(state)

        state.active == nil ->
          {:noreply, grant_lease(state, reply_alias, caller_pid)}

        try_lock? ->
          send(reply_alias, {reply_alias, :busy})
          {:noreply, state}

        true ->
          item = %{
            reply_alias: reply_alias,
            caller_pid: caller_pid,
            deadline_mono: deadline_mono
          }

          {:noreply, %{state | queue: :queue.in(item, state.queue)}}
      end
    end

    def handle_info(
          {:release, lease_ref, ack_alias},
          %{active: %{lease_ref: lease_ref}} = state
        ) do
      result = release_active_and_advance(state)
      send(ack_alias, {ack_alias, :released})
      result
    end

    def handle_info({:cancel, reply_alias}, %{active: %{reply_alias: reply_alias}} = state) do
      release_active_and_advance(state)
    end

    def handle_info({:cancel, reply_alias}, state) do
      next_queue = :queue.filter(fn item -> item.reply_alias != reply_alias end, state.queue)
      noreply_with_idle(%{state | queue: next_queue})
    end

    def handle_info(
          {:DOWN, mref, :process, _pid, _reason},
          %{active: %{caller_mref: mref}} = state
        ) do
      release_active_and_advance(state)
    end

    def handle_info({:DOWN, mref, :process, _pid, _reason}, %{owner_mref: mref} = state) do
      next_state = %{state | owner_mref: nil, owner_down?: true}

      if next_state.active == nil and :queue.is_empty(next_state.queue) do
        {:stop, :normal, next_state}
      else
        {:noreply, next_state}
      end
    end

    def handle_info(:timeout, %{active: nil} = state) do
      if :queue.is_empty(state.queue) do
        {:stop, :normal, state}
      else
        grant_next_waiter(state)
      end
    end

    def handle_info(_other, state) do
      noreply_with_idle(state)
    end

    defp maybe_monitor_owner({_kind, _store, scope}) when is_pid(scope) do
      if node(scope) == node() and not Process.alive?(scope) do
        nil
      else
        Process.monitor(scope)
      end
    end

    defp maybe_monitor_owner(_key), do: nil

    defp expired?(:infinity), do: false
    defp expired?(deadline_mono), do: System.monotonic_time(:millisecond) >= deadline_mono

    defp grant_lease(state, reply_alias, caller_pid) do
      lease_ref = make_ref()
      caller_mref = Process.monitor(caller_pid)
      register_active_caller(state.registry, state.key, caller_pid)
      send(reply_alias, {reply_alias, {:granted, self(), lease_ref}})

      %{
        state
        | active: %{
            lease_ref: lease_ref,
            reply_alias: reply_alias,
            caller_pid: caller_pid,
            caller_mref: caller_mref
          }
      }
    end

    defp release_active_and_advance(%{active: active} = state) do
      Process.demonitor(active.caller_mref, [:flush])
      register_active_caller(state.registry, state.key, nil)
      grant_next_waiter(%{state | active: nil})
    end

    defp grant_next_waiter(state) do
      case :queue.out(state.queue) do
        {{:value, item}, rest} ->
          next_state = %{state | queue: rest}

          if Process.alive?(item.caller_pid) and not expired?(item.deadline_mono) do
            {:noreply, grant_lease(next_state, item.reply_alias, item.caller_pid)}
          else
            grant_next_waiter(next_state)
          end

        {:empty, _} ->
          if state.owner_down? do
            {:stop, :normal, state}
          else
            {:noreply, state, @idle_timeout_ms}
          end
      end
    end

    defp noreply_with_idle(%{active: nil} = state) do
      if :queue.is_empty(state.queue) do
        {:noreply, state, @idle_timeout_ms}
      else
        {:noreply, state}
      end
    end

    defp noreply_with_idle(state), do: {:noreply, state}

    defp register_active_caller(registry, key, caller_pid) do
      _ = Registry.update_value(registry, key, fn _ -> caller_pid end)
      :ok
    end
  end
end
