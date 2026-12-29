defmodule Xitdb.NIF do
  @moduledoc false
  @on_load :load_nif

  def load_nif do
    nif_path =
      :xitdb
      |> :code.priv_dir()
      |> Path.join("xitdb_nif")
      |> String.to_charlist()

    :erlang.load_nif(nif_path, 0)
  end

  def nif_open(_backend, _path, _hash), do: :erlang.nif_error(:nif_not_loaded)
  def nif_open(_backend, _path, _hash, _read_only), do: :erlang.nif_error(:nif_not_loaded)
  def nif_close(_db_ref), do: :erlang.nif_error(:nif_not_loaded)
  def nif_sync(_db_ref), do: :erlang.nif_error(:nif_not_loaded)
  def nif_info(_db_ref), do: :erlang.nif_error(:nif_not_loaded)
  def nif_moment_slot(_db_ref, _moment_idx), do: :erlang.nif_error(:nif_not_loaded)
  def nif_moment_slot(_db_ref, _moment_idx, _with_index), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_get_key(_db_ref, _tag_id, _val, _key), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_get_keys(_db_ref, _tag_id, _val, _keys), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_get_index(_db_ref, _tag_id, _val, _index), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_count(_db_ref, _tag_id, _val), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_contains(_db_ref, _tag_id, _val, _key), do: :erlang.nif_error(:nif_not_loaded)
  def nif_slot_slice(_db_ref, _tag_id, _val, _start, _len), do: :erlang.nif_error(:nif_not_loaded)

  def nif_slot_entries(_db_ref, _tag_id, _val, _offset, _limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_slot_materialize(_db_ref, _tag_id, _val, _full), do: :erlang.nif_error(:nif_not_loaded)

  def nif_slot_materialize(_db_ref, _tag_id, _val, _full, _raw_tagged),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_slot_materialize(_db_ref, _tag_id, _val, _full, _raw_tagged, _max_decompressed_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_bump_write_epoch(_db_ref), do: :erlang.nif_error(:nif_not_loaded)

  def nif_transact(_db_ref, _base_moment, _ops, _doc, _expected_epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_select(_db_ref, _moment_idx, _selector), do: :erlang.nif_error(:nif_not_loaded)

  def nif_select(_db_ref, _moment_idx, _selector, _raw_tagged),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_select(_db_ref, _moment_idx, _selector, _raw_tagged, _max_decompressed_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_pull(_db_ref, _tag_id, _val, _pattern), do: :erlang.nif_error(:nif_not_loaded)

  def nif_pull(_db_ref, _tag_id, _val, _pattern, _raw_tagged),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_pull(_db_ref, _tag_id, _val, _pattern, _raw_tagged, _max_decompressed_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_diff_moments(_db_ref, _moment_a, _moment_b), do: :erlang.nif_error(:nif_not_loaded)

  def nif_diff_moments(_db_ref, _moment_a, _moment_b, _raw_tagged),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_diff_moments(_db_ref, _moment_a, _moment_b, _raw_tagged, _max_decompressed_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_history_of(_db_ref, _selector), do: :erlang.nif_error(:nif_not_loaded)

  def nif_history_of(_db_ref, _selector, _raw_tagged),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_history_of(_db_ref, _selector, _raw_tagged, _max_decompressed_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  def nif_query_datalog(_db_ref, _moment_idx, _query_str), do: :erlang.nif_error(:nif_not_loaded)

  def nif_query_datalog(
        _db_ref,
        _moment_idx,
        _query_str,
        _raw_tagged,
        _max_decompressed_bytes,
        _predecoded
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  def nif_compact(_db_ref, _target_path), do: :erlang.nif_error(:nif_not_loaded)

  def nif_fork_file(_base_path, _fork_path, _overwrite, _relative),
    do: :erlang.nif_error(:nif_not_loaded)

  @typedoc """
  Entry shape returned by `nif_sorted_map_seek/5,6,7`:
  - `{key_bin, tag_id, slot_val}` for lazy container slots (and oversized/overflow fallback when `decode_children = true`)
  - `{key_bin, {:plain_entries, list()} | {:entries, list()}}` for fused container entries when `decode_children = true`
  - `{key_bin, scalar_val}` for scalar values
  """
  @type seek_entry ::
          {binary(), non_neg_integer(), integer()}
          | {binary(), {:plain_entries, list()} | {:entries, list()}}
          | {binary(), term()}

  @doc """
  Seeks into a `Sorted_Map` (B+Tree) starting at `prefix_bin` / `start_key_bin` and returns up to
  `limit_int` entries plus a lookahead continuation key (`next_cursor_or_nil`).

  Entry tuple shapes depend on `decode_children`:
  - `nif_sorted_map_seek/5` and `/6` (and `/7` with `decode_children = false`):
    container values are returned as compact 3-tuples `{key_bin, tag_id, slot_val}` for lazy
    cursor construction, while scalar values are returned as 2-tuples `{key_bin, scalar_val}`.
  - `nif_sorted_map_seek/7` with `decode_children = true`:
    container values within budget (`MAX_FUSED_CHILD_ENTRIES = 256` per child and
    `MAX_FUSED_TOTAL_ENTRIES = 1024` across the call) are eagerly decoded into lists in the same
    NIF call and returned as 2-tuples `{key_bin, children_list}` alongside scalar 2-tuples
    `{key_bin, scalar_val}`. Any container exceeding either budget falls back to a compact
    3-tuple `{key_bin, tag_id, slot_val}`, so callers must handle both 2-tuples and 3-tuples.
  """
  @spec nif_sorted_map_seek(
          reference(),
          non_neg_integer(),
          integer(),
          binary(),
          integer()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek(_db_ref, _slot_tag_id, _slot_val_int, _prefix_bin, _limit_int),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec nif_sorted_map_seek(
          reference(),
          non_neg_integer(),
          integer(),
          binary(),
          integer(),
          boolean()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek(
        _db_ref,
        _slot_tag_id,
        _slot_val_int,
        _start_key_bin,
        _limit_int,
        _prefix_only
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @spec nif_sorted_map_seek(
          reference(),
          non_neg_integer(),
          integer(),
          binary(),
          integer(),
          boolean(),
          boolean()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek(
        _db_ref,
        _slot_tag_id,
        _slot_val_int,
        _start_key_bin,
        _limit_int,
        _prefix_only,
        _decode_children
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Seeks in reverse order into a `Sorted_Map` (B+Tree) starting at `upper_key_or_nil` (`nil`
  starts at the greatest key) and returns up to `limit_int` entries in descending key order
  plus a lookahead continuation key (`prev_cursor_or_nil`).
  """
  @spec nif_sorted_map_seek_reverse(
          reference(),
          non_neg_integer(),
          integer(),
          binary() | nil,
          integer()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek_reverse(
        _db_ref,
        _slot_tag_id,
        _slot_val_int,
        _upper_key_or_nil,
        _limit_int
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @spec nif_sorted_map_seek_reverse(
          reference(),
          non_neg_integer(),
          integer(),
          binary() | nil,
          integer(),
          boolean()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek_reverse(
        _db_ref,
        _slot_tag_id,
        _slot_val_int,
        _upper_key_or_nil,
        _limit_int,
        _inclusive
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @spec nif_sorted_map_seek_reverse(
          reference(),
          non_neg_integer(),
          integer(),
          binary() | nil,
          integer(),
          boolean(),
          boolean()
        ) :: {:ok, [seek_entry()], binary() | nil} | {:error, term()}
  def nif_sorted_map_seek_reverse(
        _db_ref,
        _slot_tag_id,
        _slot_val_int,
        _upper_key_or_nil,
        _limit_int,
        _inclusive,
        _decode_children
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  def nif_bm25_search(
        _db_ref,
        _root_tag_id,
        _root_val_int,
        _collection_bin,
        _query_terms,
        _limit_int,
        _opts_map
      ),
      do: :erlang.nif_error(:nif_not_loaded)
end
