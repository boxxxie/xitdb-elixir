defmodule Xitdb.CLI.WriteAccess do
  @moduledoc """
  Single-writer coordination layer for CLI write tasks (`Mix` tasks, release
  eval scripts) targeting file-backed XitDB stores.

  Prevents standalone CLI processes from booting an application and crashing or
  contending on exclusively locked `.xit` files (`Xitdb.Error{reason: :file_locked}`):

  1. **In-VM fast path:** When all target stores are already running locally,
     executes `{mod, fun, args}` directly in-process.
  2. **Distributed RPC path:** When `:rpc_node` (or `RELEASE_NODE`) points to a
     reachable writer node running the target store processes, routes the write
     MFA through `:erpc.call/5` without opening `.xit` files locally.
  3. **Fail-closed lock probe:** When RPC is unconfigured or unreachable, probes
     configured `.xit` paths without creating or mutating files. Missing files,
     `nil`, and `:memory` pass; non-empty regular files are opened non-mutatingly,
     0-byte regular files are probed with `flock -s -n -E 75`, and non-regular
     files, stat errors, or invalid paths fail closed with
     `{:error, {:store_open_failed, kind, path, reason}}`. If any `.xit` file is
     exclusively locked (`:file_locked`), returns
     `{:error, {:store_locked, kind, path, rpc_node}}` before booting the app.
  """

  @default_rpc_timeout_ms 60_000
  @probe_rpc_timeout_ms 5_000

  @type store_path :: String.t() | :memory | nil
  @type store_spec :: {atom(), atom(), store_path()} | {atom(), store_path()}
  @type lock_error ::
          {:store_locked, atom(), String.t(), String.t() | nil}
          | {:store_open_failed, atom(), term(), term()}
  @type rpc_error :: {:rpc_failed, node(), term()}

  @doc """
  Dispatches a write MFA `{mod, fun, args}` either directly in-VM, over `:erpc`
  to a running writer node, or after booting locally via `:local_boot` once
  exclusive `.xit` file locks are verified free.

  ## Options
  - `:stores` — list of `{kind, store_server, path}` tuples (default: `[]`).
  - `:rpc_node` — target writer node string (`"app@host"`), falls back to `RELEASE_NODE`.
  - `:rpc_cookie` — Erlang distribution cookie string, falls back to `RELEASE_COOKIE`.
  - `:rpc_node_prefix` — prefix for ephemeral CLI node name (default: `"xitdb_cli"`).
  - `:allow_rpc?` — whether RPC routing is enabled (default: `true`).
  - `:rpc_timeout` — `:erpc.call/5` timeout in ms (default: `60_000`).
  - `:local_boot` — 0-arity callback invoked before local execution (default: no-op).
  - `:before_cli` — optional 0-arity callback invoked before RPC/probe in CLI mode.
  """
  @spec dispatch({module(), atom(), [term()]}, keyword()) ::
          {:ok, {:local | :rpc, term()}} | {:error, lock_error() | rpc_error()}
  def dispatch({mod, fun, args}, opts \\ [])
      when is_atom(mod) and is_atom(fun) and is_list(args) and is_list(opts) do
    stores = Keyword.get(opts, :stores, [])

    if local_stores_running?(stores) do
      {:ok, {:local, apply(mod, fun, args)}}
    else
      dispatch_from_cli({mod, fun, args}, stores, opts)
    end
  end

  @doc """
  Checks configured `.xit` paths for exclusive OS locks without creating
  missing files or modifying existing files.

  Accepts a list of `{kind, path}` or `{kind, store_server, path}` tuples.

  ## Options
  - `:rpc_node` — optional writer node string included in `:store_locked` errors,
    falls back to `RELEASE_NODE`.
  - `:hash` — XitDB hash algorithm for opening existing `.xit` files (default: `:sha1`).
  """
  @spec probe_locks([store_spec()], keyword()) :: :ok | {:error, lock_error()}
  def probe_locks(stores, opts \\ []) when is_list(stores) and is_list(opts) do
    rpc_node = resolve_rpc_node(opts)
    hash = Keyword.get(opts, :hash, :sha1)

    Enum.reduce_while(stores, :ok, fn spec, :ok ->
      {kind, path} = extract_kind_and_path(spec)

      case probe_single_store_lock(kind, path, rpc_node, hash) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp dispatch_from_cli(mfa, stores, opts) do
    if is_function(opts[:before_cli], 0), do: opts[:before_cli].()

    rpc_node = resolve_rpc_node(opts)
    rpc_cookie = resolve_rpc_cookie(opts)
    allow_rpc? = Keyword.get(opts, :allow_rpc?, true)
    rpc_timeout = Keyword.get(opts, :rpc_timeout, @default_rpc_timeout_ms)
    node_prefix = Keyword.get(opts, :rpc_node_prefix, "xitdb_cli")

    case maybe_call_remote(
           allow_rpc?,
           rpc_node,
           rpc_cookie,
           node_prefix,
           stores,
           mfa,
           rpc_timeout
         ) do
      {:ok, result} ->
        {:ok, {:rpc, result}}

      {:error, _} = err ->
        err

      :unreachable ->
        boot_and_run_locally(mfa, stores, opts)
    end
  end

  defp boot_and_run_locally({mod, fun, args}, stores, opts) do
    with :ok <- probe_locks(stores, opts) do
      if is_function(opts[:local_boot], 0), do: opts[:local_boot].()
      {:ok, {:local, apply(mod, fun, args)}}
    end
  end

  defp maybe_call_remote(false, _rpc_node, _rpc_cookie, _prefix, _stores, _mfa, _timeout),
    do: :unreachable

  defp maybe_call_remote(true, nil, _rpc_cookie, _prefix, _stores, _mfa, _timeout),
    do: :unreachable

  defp maybe_call_remote(true, rpc_node, rpc_cookie, prefix, stores, mfa, timeout)
       when is_binary(rpc_node) do
    with {:ok, mode} <- parse_node_mode(rpc_node),
         target_node = String.to_atom(rpc_node),
         :ok <- ensure_cli_distribution(prefix, mode),
         :ok <- connect_remote_writer(target_node, rpc_cookie, stores) do
      execute_erpc(target_node, mfa, timeout)
    end
  end

  defp parse_node_mode(rpc_node) do
    case String.split(rpc_node, "@", parts: 2) do
      [name, host] when name != "" and host != "" ->
        longnames? = String.contains?(host, ".") or String.contains?(host, ":")
        {:ok, if(longnames?, do: :longnames, else: :shortnames)}

      _ ->
        :unreachable
    end
  end

  defp ensure_cli_distribution(prefix, mode) do
    if Node.alive?() do
      :ok
    else
      case Node.start(build_ephemeral_node_name(prefix, mode), mode) do
        {:ok, _pid} -> :ok
        {:error, _reason} -> :unreachable
      end
    end
  end

  defp build_ephemeral_node_name(prefix, :longnames) do
    :"#{prefix}_#{ephemeral_node_suffix()}@127.0.0.1"
  end

  defp build_ephemeral_node_name(prefix, :shortnames) do
    :"#{prefix}_#{ephemeral_node_suffix()}"
  end

  defp ephemeral_node_suffix do
    nonce = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "#{System.pid()}_#{nonce}"
  end

  defp connect_remote_writer(target_node, rpc_cookie, stores) do
    if target_node == node() do
      :unreachable
    else
      if is_binary(rpc_cookie) and rpc_cookie != "" do
        Node.set_cookie(target_node, String.to_atom(rpc_cookie))
      end

      connect_and_verify_remote_stores(target_node, stores)
    end
  end

  defp connect_and_verify_remote_stores(target_node, stores) do
    if Node.connect(target_node) == true do
      if remote_stores_running?(target_node, stores) do
        :ok
      else
        _ = Node.disconnect(target_node)
        :unreachable
      end
    else
      :unreachable
    end
  end

  defp remote_stores_running?(target_node, stores) do
    target_node != node() and stores != [] and
      Enum.all?(stores, fn
        {_kind, store_server, _path} when is_atom(store_server) and not is_nil(store_server) ->
          is_pid(:rpc.call(target_node, Process, :whereis, [store_server], @probe_rpc_timeout_ms))

        _ ->
          false
      end)
  end

  defp execute_erpc(target_node, {mod, fun, args}, timeout) do
    {:ok, :erpc.call(target_node, mod, fun, args, timeout)}
  catch
    :error, {:erpc, reason} ->
      {:error, {:rpc_failed, target_node, reason}}

    :error, {:exception, reason, _stacktrace} ->
      {:error, {:rpc_failed, target_node, reason}}

    :exit, {:exception, reason} ->
      {:error, {:rpc_failed, target_node, reason}}

    :exit, {:signal, reason} ->
      {:error, {:rpc_failed, target_node, reason}}

    :throw, value ->
      {:error, {:rpc_failed, target_node, {:throw, value}}}
  end

  defp extract_kind_and_path({kind, _server, path}), do: {kind, path}
  defp extract_kind_and_path({kind, path}), do: {kind, path}

  defp probe_single_store_lock(_kind, nil, _rpc_node, _hash), do: :ok
  defp probe_single_store_lock(_kind, :memory, _rpc_node, _hash), do: :ok

  defp probe_single_store_lock(kind, path, rpc_node, hash)
       when is_binary(path) and byte_size(path) > 0 do
    case File.stat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 ->
        open_and_probe_xitdb(kind, path, rpc_node, hash)

      {:ok, %File.Stat{type: :regular, size: 0}} ->
        probe_empty_file_lock(kind, path, rpc_node)

      {:ok, %File.Stat{type: type}} ->
        {:error, {:store_open_failed, kind, path, {:not_regular_file, type}}}

      {:error, reason} ->
        {:error, {:store_open_failed, kind, path, reason}}
    end
  end

  defp probe_single_store_lock(kind, path, _rpc_node, _hash) do
    {:error, {:store_open_failed, kind, path, :invalid_path}}
  end

  defp open_and_probe_xitdb(kind, path, rpc_node, hash) do
    case Xitdb.open(path: path, backend: :file, hash: hash) do
      {:ok, probe_db} ->
        :ok = Xitdb.close(probe_db)
        :ok

      {:error, %Xitdb.Error{reason: :file_locked}} ->
        {:error, {:store_locked, kind, path, rpc_node}}

      {:error, reason} ->
        {:error, {:store_open_failed, kind, path, reason}}
    end
  end

  defp probe_empty_file_lock(kind, path, rpc_node) do
    case System.find_executable("flock") do
      nil ->
        {:error, {:store_open_failed, kind, path, :flock_unavailable}}

      flock_bin ->
        run_empty_file_flock(flock_bin, kind, path, rpc_node)
    end
  end

  defp run_empty_file_flock(flock_bin, kind, path, rpc_node) do
    case System.cmd(flock_bin, ["-s", "-n", "-E", "75", path, "true"], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {_, 75} ->
        {:error, {:store_locked, kind, path, rpc_node}}

      {output, status} ->
        {:error, {:store_open_failed, kind, path, {:flock_failed, status, String.trim(output)}}}
    end
  end

  defp local_stores_running?(stores) do
    stores != [] and
      Enum.all?(stores, fn
        {_kind, store_server, _path} when is_atom(store_server) and not is_nil(store_server) ->
          Process.whereis(store_server) != nil

        _ ->
          false
      end)
  end

  defp resolve_rpc_node(opts) do
    normalize_non_empty(Keyword.get(opts, :rpc_node)) || non_empty_env("RELEASE_NODE")
  end

  defp resolve_rpc_cookie(opts) do
    normalize_non_empty(Keyword.get(opts, :rpc_cookie)) || non_empty_env("RELEASE_COOKIE")
  end

  defp normalize_non_empty(nil), do: nil
  defp normalize_non_empty(val) when is_atom(val), do: normalize_non_empty(Atom.to_string(val))

  defp normalize_non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_non_empty(_), do: nil

  defp non_empty_env(name), do: normalize_non_empty(System.get_env(name))
end
