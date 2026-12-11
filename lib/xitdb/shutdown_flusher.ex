defmodule Xitdb.ShutdownFlusher do
  @moduledoc """
  Supervised shutdown hook that flushes active `:buffered_file` XitDB stores
  before OTP tears down the store `GenServer`s.

  Place `{Xitdb.ShutdownFlusher, stores: [MyApp.Store, ...]}` **after** your
  store children in the supervision tree (so OTP terminates it first), and
  optionally call `Xitdb.ShutdownFlusher.flush_stores/1` from
  `Application.prep_stop/1`.

  Each entry in `:stores` may be:
  - A store module implementing `running?/1` and `flush/1`, or `running?/0` and
    `flush/0` (e.g. a `use Xitdb.Ash.Store` module),
  - A `{module, server}` tuple where `module` implements `running?/1` and `flush/1`
    (or a `use Xitdb.Ash.Store` module delegating to `Xitdb.Ash.Store.flush/1`), or
  - A plain `Xitdb.Ash.Store` `GenServer.server()` (registered atom, PID,
    `{:global, term}`, `{:via, module, term}`, or `{name, node}`).

  ## Telemetry

  * `[:xitdb, :shutdown_flusher, :error]` — emitted with `%{count: 1}` and metadata
    `%{store: String.t(), kind: :error_tuple | :error | :exit | :throw, reason: term()}`
    whenever flushing a store fails, raises, exits, or throws.
  """

  use GenServer
  require Logger

  @type store_entry :: module() | {module(), GenServer.server()} | GenServer.server()

  @doc """
  Builds a supervisor child specification with a generous default `:shutdown`
  timeout (`30_000` ms) so buffered store flushes finish before OTP force-kills
  the flusher.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name) || __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: Keyword.get(opts, :shutdown, 30_000)
    }
  end

  @doc """
  Starts the shutdown flusher process.

  ## Options
  - `:stores` — list of store entries to flush on `terminate/2` (default: `[]`).
  - `:name` — optional registered name (default: `__MODULE__`; pass `nil` for unnamed).
  - `:shutdown` — supervisor shutdown timeout in ms (default: `30_000`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    stores = Keyword.get(opts, :stores, [])
    {:ok, %{stores: stores}}
  end

  @impl GenServer
  def terminate(_reason, %{stores: stores}) do
    flush_stores(stores)
    :ok
  end

  @doc """
  Flushes every running store in `stores`, logging warnings instead of raising so
  all remaining stores still get flushed cleanly during VM shutdown.
  """
  @spec flush_stores([store_entry()]) :: :ok
  def flush_stores(stores) when is_list(stores) do
    Enum.each(stores, fn
      {:global, _} = server ->
        flush_ash_store(server)

      {:via, _, _} = server ->
        flush_ash_store(server)

      {name, target_node} = server when is_atom(name) and is_atom(target_node) ->
        if node_atom?(target_node) do
          flush_ash_store(server)
        else
          flush_module_and_server(name, target_node)
        end

      {mod, server} when is_atom(mod) ->
        flush_module_and_server(mod, server)

      mod when is_atom(mod) ->
        cond do
          custom_store_module_arity1?(mod) -> flush_single_store(mod, mod)
          custom_store_module_arity0?(mod) -> flush_zero_arity_store(mod)
          true -> flush_ash_store(mod)
        end

      server ->
        flush_ash_store(server)
    end)

    :ok
  end

  defp node_atom?(atom) when is_atom(atom) do
    String.contains?(Atom.to_string(atom), "@")
  end

  defp flush_module_and_server(mod, server) do
    cond do
      custom_store_module_arity1?(mod) -> flush_single_store(mod, server)
      custom_store_module_arity0?(mod) -> flush_ash_store(server)
      true -> flush_ash_store({mod, server})
    end
  end

  defp custom_store_module_arity1?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :running?, 1) and
      function_exported?(mod, :flush, 1)
  end

  defp custom_store_module_arity0?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :running?, 0) and
      function_exported?(mod, :flush, 0)
  end

  defp flush_ash_store(server) do
    if Code.ensure_loaded?(Xitdb.Ash.Store) do
      flush_single_store(Xitdb.Ash.Store, server)
    else
      :ok
    end
  end

  defp flush_single_store(mod, server) do
    safe_flush("#{inspect(mod)} (#{inspect(server)})", fn ->
      if mod.running?(server), do: mod.flush(server), else: :ok
    end)
  end

  defp flush_zero_arity_store(mod) do
    safe_flush(inspect(mod), fn ->
      if mod.running?(), do: mod.flush(), else: :ok
    end)
  end

  defp safe_flush(label, fun) do
    case fun.() do
      {:error, reason} ->
        emit_flush_error(label, :error_tuple, reason)
        Logger.warning("[Xitdb.ShutdownFlusher] Failed flushing #{label}: #{inspect(reason)}")

      _ ->
        :ok
    end

    :ok
  rescue
    err ->
      emit_flush_error(label, :error, err)
      Logger.warning("[Xitdb.ShutdownFlusher] Error flushing #{label}: #{Exception.message(err)}")
      :ok
  catch
    :exit, reason ->
      emit_flush_error(label, :exit, reason)
      Logger.warning("[Xitdb.ShutdownFlusher] Exit flushing #{label}: #{inspect(reason)}")
      :ok

    :throw, value ->
      emit_flush_error(label, :throw, value)
      Logger.warning("[Xitdb.ShutdownFlusher] Throw flushing #{label}: #{inspect(value)}")
      :ok
  end

  defp emit_flush_error(label, kind, reason) do
    :telemetry.execute(
      [:xitdb, :shutdown_flusher, :error],
      %{count: 1},
      %{store: label, kind: kind, reason: reason}
    )
  end
end
