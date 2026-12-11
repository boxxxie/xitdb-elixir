if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.ProjectionCursor do
    @moduledoc """
    Durable projection cursor helpers for persisting `meta.last_projected_moment`
    (or a custom path) inside a XitDB store so crash recovery never loses
    materialization progress or skips unprojected commits.
    """

    @default_path ["meta", "last_projected_moment"]

    @doc """
    Fetches the persisted projection cursor integer from `db_or_root`, returning
    `{:ok, moment}` when a non-negative integer is stored at `path`, or `:error`
    when absent or non-integer.
    """
    @spec fetch(Xitdb.t() | Xitdb.Cursor.t() | nil, [String.t()]) ::
            {:ok, non_neg_integer()} | :error
    def fetch(db_or_root, path \\ @default_path)

    def fetch(%Xitdb{} = db, path), do: db |> Xitdb.db() |> fetch(path)

    def fetch(%Xitdb.Cursor{} = root, path) when is_list(path) do
      case fetch_path(root, path) do
        m when is_integer(m) and m >= 0 -> {:ok, m}
        _ -> :error
      end
    end

    def fetch(_other, _path), do: :error

    @doc """
    Reads the persisted projection cursor integer from `db_or_root`, returning
    `0` when absent or non-integer.
    """
    @spec read(Xitdb.t() | Xitdb.Cursor.t() | nil, [String.t()]) :: non_neg_integer()
    def read(db_or_root, path \\ @default_path) do
      case fetch(db_or_root, path) do
        {:ok, m} -> m
        :error -> 0
      end
    end

    @doc """
    Computes the next caught-up projection moment (`prev_moment + 1`) if both
    the persisted cursor and `in_memory_projected` are caught up to `prev_moment`,
    or returns `nil` when unprojected commits exist ahead of the cursor.
    """
    @spec next_caught_up_moment(Xitdb.t(), non_neg_integer(), non_neg_integer(), [String.t()]) ::
            non_neg_integer() | nil
    def next_caught_up_moment(
          %Xitdb{} = db,
          prev_moment,
          in_memory_projected,
          path \\ @default_path
        )
        when is_integer(prev_moment) and prev_moment >= 0 and is_integer(in_memory_projected) do
      if Xitdb.moment_count(db) > prev_moment do
        case db |> Xitdb.as_of(prev_moment) |> fetch(path) do
          {:ok, prev_persisted}
          when prev_persisted >= prev_moment and in_memory_projected >= prev_moment ->
            prev_moment + 1

          _ ->
            nil
        end
      else
        nil
      end
    end

    @doc """
    Stamps `moment_or_self` (`:self_commit` or a non-negative integer) at `path`
    inside a single XitDB transaction on `db`.
    """
    @spec stamp_on_db(Xitdb.t(), :self_commit | non_neg_integer(), keyword()) ::
            {:ok, Xitdb.t()} | {:error, term()}
    def stamp_on_db(%Xitdb{} = db, moment_or_self, opts \\ []) when is_list(opts) do
      path = Keyword.get(opts, :path, @default_path)

      target_moment =
        case moment_or_self do
          :self_commit -> Xitdb.moment_count(db)
          m when is_integer(m) and m >= 0 -> m
        end

      doc = Keyword.get(opts, :doc, "stamp projection cursor #{target_moment}")
      meta = Keyword.get(opts, :meta, %{})

      tx_opts =
        [doc: doc, meta: meta]
        |> maybe_put_opt(:instant, Keyword.get(opts, :instant, System.os_time(:millisecond)))
        |> maybe_put_opt(:base_moment, Keyword.get(opts, :base_moment))

      Xitdb.transact_ops(db, [{:put, path, target_moment}], tx_opts)
    end

    defp maybe_put_opt(opts, _key, nil), do: opts
    defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

    defp fetch_path(cursor, []), do: cursor

    defp fetch_path(%Xitdb.Cursor{} = cursor, [seg | rest]) do
      fetch_path(cursor[seg], rest)
    end

    defp fetch_path(_other, _), do: nil
  end
end
