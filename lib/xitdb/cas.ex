defmodule Xitdb.CAS do
  @moduledoc """
  Optimistic Compare-And-Swap (`:expected_moment` and `:expected_slots`) checks and
  bounded conflict rebase/retry helpers for XitDB stores.

  Callers capture a snapshot of one or more cursor paths via `snapshot_slots/2` (or a
  moment integer), perform compute outside the exclusive writer lease, and validate
  preconditions inside the writer lease via `check_preconditions/3`. When combined with
  `run_with_retry/5`, conflicts invoke `:on_conflict` with the conflict details and latest
  `%Xitdb{}` handle to rebase, halt, or abort cleanly.
  """

  @cas_opt_keys [:expected_moment, :expected_slots, :on_conflict, :max_cas_retries]
  @default_max_retries 3
  @default_telemetry_event [:xitdb, :cas, :conflict]

  @type path_input :: [String.t() | atom() | integer()] | String.t() | atom()
  @type slot_id :: {integer(), term()} | {:scalar, term()} | nil

  @doc """
  Option keys forwarded to optimistic CAS commits.
  """
  @spec cas_opt_keys() :: [atom()]
  def cas_opt_keys, do: @cas_opt_keys

  @doc """
  Reads the persistent XitDB slot identifier at `path` inside `db_or_root`.

  Returns `{tag_id, value}` for containers, `{:scalar, val}` for non-nil scalars,
  or `nil` when missing.
  """
  @spec slot_id(Xitdb.t() | Xitdb.Cursor.t() | nil, path_input()) :: slot_id()
  def slot_id(%Xitdb{} = db, path) do
    slot_id(Xitdb.db(db), path)
  end

  def slot_id(%Xitdb.Cursor{} = root, path) do
    path
    |> normalize_path()
    |> traverse_cursor(root)
    |> encode_slot_id()
  end

  def slot_id(_other, _path), do: nil

  @doc """
  Captures a map of `%{normalized_path => slot_id}` for every `path` in `paths`.
  """
  @spec snapshot_slots(Xitdb.t() | Xitdb.Cursor.t() | nil, [path_input()]) :: map()
  def snapshot_slots(db_or_root, paths) when is_list(paths) do
    root = if match?(%Xitdb{}, db_or_root), do: Xitdb.db(db_or_root), else: db_or_root

    Map.new(paths, fn path ->
      norm = normalize_path(path)
      {norm, slot_id(root, norm)}
    end)
  end

  @doc """
  Validates `:expected_moment` and `:expected_slots` preconditions against `db`
  and `current_moment` inside the exclusive writer lease.
  """
  @spec check_preconditions(Xitdb.t() | Xitdb.Cursor.t(), non_neg_integer(), keyword()) ::
          :ok | {:error, {:cas_conflict, map()}}
  def check_preconditions(db, current_moment, opts) when is_list(opts) do
    expected_moment = Keyword.get(opts, :expected_moment)
    expected_slots = Keyword.get(opts, :expected_slots)

    with :ok <- check_expected_moment(expected_moment, current_moment) do
      check_expected_slots(db, current_moment, expected_slots)
    end
  end

  @doc """
  Executes `commit_once_fn.(tx_input, opts)` with bounded optimistic CAS retry
  via `:on_conflict` (default `max_cas_retries: 3`), emitting `telemetry_event` on conflicts.
  """
  @spec run_with_retry(
          term(),
          keyword(),
          (term(), keyword() -> {:ok, term()} | {:error, term()}),
          (-> Xitdb.t() | Xitdb.Cursor.t() | term()),
          [atom()]
        ) :: {:ok, term()} | {:error, term()}
  def run_with_retry(
        tx_input,
        opts,
        commit_once_fn,
        latest_db_fn,
        telemetry_event \\ @default_telemetry_event
      )
      when is_list(opts) and is_function(commit_once_fn, 2) and is_function(latest_db_fn, 0) and
             is_list(telemetry_event) do
    max_retries = normalize_max_retries(Keyword.get(opts, :max_cas_retries, @default_max_retries))

    if has_cas_preconditions?(opts) or Keyword.get(opts, :on_conflict) != nil do
      do_retry_loop(tx_input, opts, commit_once_fn, latest_db_fn, telemetry_event, 0, max_retries)
    else
      commit_once_fn.(tx_input, opts)
    end
  end

  defp normalize_max_retries(nil), do: @default_max_retries
  defp normalize_max_retries(n) when is_integer(n) and n >= 0, do: n

  defp normalize_max_retries(other) do
    raise ArgumentError,
          "expected :max_cas_retries to be a non-negative integer or nil, got: #{inspect(other)}"
  end

  defp do_retry_loop(
         tx_input,
         opts,
         commit_once_fn,
         latest_db_fn,
         telemetry_event,
         attempt,
         max_retries
       ) do
    case commit_once_fn.(tx_input, opts) do
      {:error, {:cas_conflict, details}} ->
        handle_cas_conflict(
          details,
          opts,
          commit_once_fn,
          latest_db_fn,
          telemetry_event,
          attempt,
          max_retries
        )

      other ->
        other
    end
  end

  defp handle_cas_conflict(
         details,
         opts,
         commit_once_fn,
         latest_db_fn,
         telemetry_event,
         attempt,
         max_retries
       ) do
    :telemetry.execute(telemetry_event, %{attempt: attempt}, details)
    on_conflict = Keyword.get(opts, :on_conflict)

    cond do
      is_nil(on_conflict) ->
        {:error, {:cas_conflict, details}}

      attempt >= max_retries ->
        {:error, {:cas_conflict, Map.put(details, :retries_exhausted, max_retries)}}

      true ->
        dispatch_on_conflict(
          on_conflict,
          details,
          opts,
          commit_once_fn,
          latest_db_fn,
          telemetry_event,
          attempt,
          max_retries
        )
    end
  end

  defp dispatch_on_conflict(
         on_conflict,
         details,
         opts,
         commit_once_fn,
         latest_db_fn,
         telemetry_event,
         attempt,
         max_retries
       ) do
    latest_db = latest_db_fn.()

    case invoke_on_conflict(on_conflict, details, attempt, latest_db) do
      {:retry, next_tx, next_opts} when is_list(next_opts) ->
        merged_opts = Keyword.merge(opts, next_opts)

        do_retry_loop(
          next_tx,
          merged_opts,
          commit_once_fn,
          latest_db_fn,
          telemetry_event,
          attempt + 1,
          max_retries
        )

      {:halt, result} ->
        result

      :abort ->
        {:error, {:cas_conflict, details}}
    end
  end

  defp invoke_on_conflict(fun, details, _attempt, latest_db) when is_function(fun, 2) do
    fun.(details, latest_db)
  end

  defp invoke_on_conflict(fun, details, attempt, latest_db) when is_function(fun, 3) do
    fun.(details, attempt, latest_db)
  end

  defp has_cas_preconditions?(opts) do
    Keyword.get(opts, :expected_moment) != nil or Keyword.get(opts, :expected_slots) != nil
  end

  defp check_expected_moment(nil, _actual), do: :ok
  defp check_expected_moment(expected, expected), do: :ok

  defp check_expected_moment(expected, actual) do
    {:error,
     {:cas_conflict,
      %{
        reason: :moment_mismatch,
        expected_moment: expected,
        actual_moment: actual
      }}}
  end

  defp check_expected_slots(_db, _actual_m, nil), do: :ok
  defp check_expected_slots(_db, _actual_m, %{} = slots) when map_size(slots) == 0, do: :ok

  defp check_expected_slots(db, actual_m, %{} = expected_slots) do
    root =
      case db do
        %Xitdb.Cursor{} = cursor -> cursor
        %Xitdb{} -> Xitdb.as_of(db, actual_m)
      end

    mismatches =
      Enum.reduce(expected_slots, [], fn {raw_path, expected_slot}, acc ->
        norm_path = normalize_path(raw_path)
        actual_slot = slot_id(root, norm_path)

        if actual_slot == expected_slot do
          acc
        else
          [%{path: norm_path, expected: expected_slot, actual: actual_slot} | acc]
        end
      end)

    case mismatches do
      [] ->
        :ok

      list ->
        {:error,
         {:cas_conflict,
          %{
            reason: :slot_mismatch,
            actual_moment: actual_m,
            conflicts: Enum.reverse(list)
          }}}
    end
  end

  defp check_expected_slots(db, actual_m, slots) when is_list(slots) do
    check_expected_slots(db, actual_m, Map.new(slots))
  end

  defp normalize_path(path) when is_list(path) do
    Enum.map(path, fn
      idx when is_integer(idx) -> idx
      seg -> to_string(seg)
    end)
  end

  defp normalize_path(path) when is_binary(path) do
    path
    |> String.trim_leading(".")
    |> String.split(".", trim: true)
  end

  defp normalize_path(other), do: [to_string(other)]

  defp traverse_cursor([], cursor), do: cursor
  defp traverse_cursor([_ | _], nil), do: nil

  defp traverse_cursor([seg | rest], %Xitdb.Cursor{} = cursor) do
    traverse_cursor(rest, cursor[seg])
  end

  defp traverse_cursor([_ | _], _non_cursor), do: nil

  defp encode_slot_id(%Xitdb.Cursor{} = cursor) do
    %Xitdb.Cursor{tag_id: resolved_tag, value: resolved_val} =
      Xitdb.Cursor.ensure_resolved(cursor)

    {resolved_tag, resolved_val}
  end

  defp encode_slot_id(nil), do: nil
  defp encode_slot_id(val), do: {:scalar, val}
end
