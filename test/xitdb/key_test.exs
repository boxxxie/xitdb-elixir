defmodule Xitdb.KeyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Xitdb.Key

  @min_i64 -9_223_372_036_854_775_808
  @max_i64 9_223_372_036_854_775_807
  @max_u64 18_446_744_073_709_551_615

  defp compare_values(a, b) when a < b, do: :lt
  defp compare_values(a, b) when a > b, do: :gt
  defp compare_values(_a, _b), do: :eq

  property "encode_i64_be/1 and decode_i64_be/1 preserve signed 64-bit ordering" do
    gen_i64 =
      one_of([
        integer(@min_i64..@max_i64),
        member_of([@min_i64, @min_i64 + 1, -100, -1, 0, 1, 100, @max_i64 - 1, @max_i64])
      ])

    check all(a <- gen_i64, b <- gen_i64) do
      bin_a = Key.encode_i64_be(a)
      bin_b = Key.encode_i64_be(b)

      assert byte_size(bin_a) == 8
      assert Key.decode_i64_be(bin_a) == a
      assert Key.decode_i64_be(bin_b) == b
      assert compare_values(bin_a, bin_b) == compare_values(a, b)
    end
  end

  property "encode_u64_be/1 and decode_u64_be/1 preserve full unsigned 64-bit ordering including > max(i64)" do
    gen_u64 =
      one_of([
        integer(0..@max_i64),
        integer((@max_i64 + 1)..@max_u64),
        member_of([0, 1, @max_i64, @max_i64 + 1, @max_u64 - 1, @max_u64])
      ])

    check all(a <- gen_u64, b <- gen_u64) do
      bin_a = Key.encode_u64_be(a)
      bin_b = Key.encode_u64_be(b)

      assert byte_size(bin_a) == 8
      assert Key.decode_u64_be(bin_a) == a
      assert Key.decode_u64_be(bin_b) == b
      assert compare_values(bin_a, bin_b) == compare_values(a, b)
    end
  end

  test "encode_i64_be/1 and encode_u64_be/1 reject out-of-range integers" do
    assert_raise FunctionClauseError, fn -> Key.encode_i64_be(@min_i64 - 1) end
    assert_raise FunctionClauseError, fn -> Key.encode_i64_be(@max_i64 + 1) end
    assert_raise FunctionClauseError, fn -> Key.encode_u64_be(-1) end
    assert_raise FunctionClauseError, fn -> Key.encode_u64_be(@max_u64 + 1) end
  end

  property "encode_f64_be/1 normalizes -0.0 and preserves IEEE-754 float ordering" do
    assert Key.encode_f64_be(-0.0) == Key.encode_f64_be(+0.0)

    check all(
            a <- float(min: -1.0e15, max: 1.0e15),
            b <- float(min: -1.0e15, max: 1.0e15)
          ) do
      assert compare_values(Key.encode_f64_be(a), Key.encode_f64_be(b)) == compare_values(a, b)
    end
  end

  if Code.ensure_loaded?(Decimal) do
    property "encode_decimal_key/1 is scale-invariant and order-preserving" do
      assert Key.encode_decimal_key(Decimal.new("42")) ==
               Key.encode_decimal_key(Decimal.new("42.0000"))

      assert Key.encode_decimal_key(Decimal.new("-0.00")) ==
               Key.encode_decimal_key(Decimal.new("0"))

      dec_gen =
        gen all(
              sign <- member_of(["", "-"]),
              whole <- integer(0..999_999),
              frac <- integer(0..9_999),
              trailing <- string(?0..?0, max_length: 3)
            ) do
          Decimal.new("#{sign}#{whole}.#{frac}#{trailing}")
        end

      check all(a <- dec_gen, b <- dec_gen) do
        assert compare_values(Key.encode_decimal_key(a), Key.encode_decimal_key(b)) ==
                 Decimal.compare(a, b)
      end
    end

    property "encode_fixed_decimal64_be/2 preserves signed and unsigned ordering and round-trips" do
      check all(
              raw_a <- integer(-1_000_000_000..1_000_000_000),
              raw_b <- integer(-1_000_000_000..1_000_000_000)
            ) do
        dec_a = Decimal.new("#{raw_a}") |> Decimal.div(10_000)
        dec_b = Decimal.new("#{raw_b}") |> Decimal.div(10_000)

        k_a = Key.encode_fixed_decimal64_be(dec_a)
        k_b = Key.encode_fixed_decimal64_be(dec_b)

        assert k_a == Key.encode_fixed_decimal64_be({:scaled, raw_a})
        assert compare_values(k_a, k_b) == Decimal.compare(dec_a, dec_b)
        assert Decimal.equal?(Key.decode_fixed_decimal64_be(k_a), dec_a)
      end

      check all(
              raw_a <- one_of([integer(0..1_000_000), integer((@max_i64 + 1)..@max_u64)]),
              raw_b <- one_of([integer(0..1_000_000), integer((@max_i64 + 1)..@max_u64)])
            ) do
        k_a = Key.encode_fixed_decimal64_be({:scaled, raw_a}, signed?: false)
        k_b = Key.encode_fixed_decimal64_be({:scaled, raw_b}, signed?: false)

        assert compare_values(k_a, k_b) == compare_values(raw_a, raw_b)
        assert Key.decode_fixed_decimal64_be(k_a, signed?: false, as: :scaled) == {:scaled, raw_a}
      end
    end

    test "encode_fixed_decimal64_be/2 aligns integers with Decimal equivalents and validates bounds" do
      assert Key.encode_fixed_decimal64_be(12) ==
               Key.encode_fixed_decimal64_be(Decimal.new("12.0000"))

      assert Key.encode_fixed_decimal64_be(12, scale: 100) ==
               Key.encode_fixed_decimal64_be(Decimal.new("12.00"), scale: 100)

      assert Key.encode_fixed_decimal64_be(-5) < Key.encode_fixed_decimal64_be(0)

      assert Key.encode_fixed_decimal64_be(0) <
               Key.encode_fixed_decimal64_be(Decimal.new("0.0001"))

      # Exceeds max(i64) when unscaled? Wait: scaled value > max(i64) requires signed?: false
      large_unsigned_dec = Decimal.new("1000000000000000.1234")
      k_large = Key.encode_fixed_decimal64_be(large_unsigned_dec, signed?: false)

      assert Decimal.equal?(
               Key.decode_fixed_decimal64_be(k_large, signed?: false),
               large_unsigned_dec
             )

      assert_raise ArgumentError, fn ->
        Key.encode_fixed_decimal64_be(large_unsigned_dec, signed?: true)
      end

      assert_raise ArgumentError, fn ->
        Key.encode_fixed_decimal64_be(Decimal.new("-0.0001"), signed?: false)
      end

      assert_raise ArgumentError, fn ->
        Key.encode_fixed_decimal64_be(Decimal.new("1.23456"), scale: 10_000)
      end

      assert_raise ArgumentError, fn ->
        Key.encode_fixed_decimal64_be(10, scale: 25)
      end
    end
  end

  test "stream_range/2 scans :sorted_map ranges in O(log N + K) across binary keys and pagination" do
    {:ok, db} = Xitdb.open(backend: :memory)
    on_exit(fn -> Xitdb.close(db) end)

    signed_entries =
      for v <- [-100, -1, 0, 10, 0x225C, @max_i64] do
        {Key.encode_i64_be(v), %{"val" => v}}
      end

    unsigned_entries =
      for v <- [0, 1, @max_i64, @max_i64 + 1, @max_u64] do
        {Key.encode_u64_be(v), %{"val" => Integer.to_string(v)}}
      end

    {:ok, db} =
      Xitdb.transact(db, %{
        "signed_idx" => Xitdb.sorted_map(signed_entries),
        "unsigned_idx" => Xitdb.sorted_map(unsigned_entries),
        "raw_map" => %{"a" => 1}
      })

    signed_cur = Xitdb.db(db)["signed_idx"]
    unsigned_cur = Xitdb.db(db)["unsigned_idx"]

    assert Enum.map(
             Key.stream_range(signed_cur,
               min: Key.encode_i64_be(-1),
               min_inclusive?: false,
               max: Key.encode_i64_be(0x225C),
               max_inclusive?: true,
               page_size: 2
             ),
             fn {_k, cur} -> cur["val"] end
           ) == [0, 10, 0x225C]

    assert Enum.map(
             Key.stream_range(unsigned_cur,
               min: Key.encode_u64_be(@max_i64),
               min_inclusive?: true,
               page_size: 2
             ),
             fn {k, cur} -> {Key.decode_u64_be(k), cur["val"]} end
           ) == [
             {@max_i64, Integer.to_string(@max_i64)},
             {@max_i64 + 1, Integer.to_string(@max_i64 + 1)},
             {@max_u64, Integer.to_string(@max_u64)}
           ]

    assert_raise ArgumentError, ~r/:sorted_map/, fn ->
      Key.stream_range(Xitdb.db(db)["raw_map"]) |> Enum.to_list()
    end
  end

  test "stream_range/2 with direction: :desc seeks :sorted_map in reverse across bounds, prefixes, and pagination" do
    {:ok, db} = Xitdb.open(backend: :memory)
    on_exit(fn -> Xitdb.close(db) end)

    signed_entries =
      for v <- [-100, -1, 0, 10, 0x225C, @max_i64] do
        {Key.encode_i64_be(v), %{"val" => v}}
      end

    prefixed_entries = [
      {"a:1", 1},
      {"a:2", 2},
      {"a:3", 3},
      {"b:1", 4},
      {"b:2", 5},
      {"c:1", 6}
    ]

    {:ok, db} =
      Xitdb.transact(db, %{
        "signed_idx" => Xitdb.sorted_map(signed_entries),
        "prefixed_idx" => Xitdb.sorted_map(prefixed_entries),
        "empty_idx" => Xitdb.sorted_map([])
      })

    signed_cur = Xitdb.db(db)["signed_idx"]
    prefixed_cur = Xitdb.db(db)["prefixed_idx"]
    empty_cur = Xitdb.db(db)["empty_idx"]

    # 1. Unbounded reverse with small page_size
    assert Enum.map(
             Key.stream_range(signed_cur, direction: :desc, page_size: 2),
             fn {_k, cur} -> cur["val"] end
           ) == [@max_i64, 0x225C, 10, 0, -1, -100]

    # 2. Bounded reverse with inclusive/exclusive min & max
    assert Enum.map(
             Key.stream_range(signed_cur,
               direction: :desc,
               min: Key.encode_i64_be(-1),
               min_inclusive?: false,
               max: Key.encode_i64_be(0x225C),
               max_inclusive?: true,
               page_size: 2
             ),
             fn {_k, cur} -> cur["val"] end
           ) == [0x225C, 10, 0]

    assert Enum.map(
             Key.stream_range(signed_cur,
               direction: :desc,
               min: Key.encode_i64_be(-1),
               min_inclusive?: true,
               max: Key.encode_i64_be(0x225C),
               max_inclusive?: false,
               page_size: 2
             ),
             fn {_k, cur} -> cur["val"] end
           ) == [10, 0, -1]

    # 3. Prefix reverse
    assert Enum.to_list(
             Key.stream_range(prefixed_cur, prefix: "a:", direction: :desc, page_size: 2)
           ) == [{"a:3", 3}, {"a:2", 2}, {"a:1", 1}]

    assert Enum.to_list(
             Key.stream_range(prefixed_cur, prefix: "b:", direction: :desc, page_size: 1)
           ) == [{"b:2", 5}, {"b:1", 4}]

    assert Enum.to_list(Key.stream_range(prefixed_cur, prefix: "z:", direction: :desc)) == []

    # 4. Empty sorted_map reverse
    assert Enum.to_list(Key.stream_range(empty_cur, direction: :desc)) == []

    # 4b. Reverse boundary edge cases: max < prefix, max >= prefix_successor, min > max, max: <<>>
    assert Enum.to_list(
             Key.stream_range(prefixed_cur, prefix: "b:", max: "a:9", direction: :desc)
           ) == []

    assert Enum.to_list(
             Key.stream_range(prefixed_cur, prefix: "a:", max: "c:9", direction: :desc)
           ) == [{"a:3", 3}, {"a:2", 2}, {"a:1", 1}]

    assert Enum.to_list(Key.stream_range(prefixed_cur, min: "c:1", max: "a:1", direction: :desc)) ==
             []

    assert Enum.to_list(Key.stream_range(prefixed_cur, max: <<>>, direction: :desc)) == []

    # 5. prefix_successor/1 edge cases
    assert Key.prefix_successor(<<>>) == nil
    assert Key.prefix_successor("a:") == "a;"
    assert Key.prefix_successor(<<0x01, 0xFF>>) == <<0x02>>
    assert Key.prefix_successor(<<0xFF, 0xFF>>) == nil

    # 6. Invalid :direction raises
    assert_raise ArgumentError, ~r/:direction/, fn ->
      Key.stream_range(signed_cur, direction: :sideways)
    end
  end

  property "stream_range/2 with direction: :desc always equals Enum.reverse of direction: :asc" do
    check all(
            keys <-
              uniq_list_of(
                one_of([
                  map(integer(0..25), &"a:#{String.pad_leading(Integer.to_string(&1), 2, "0")}"),
                  map(integer(0..25), &"b:#{String.pad_leading(Integer.to_string(&1), 2, "0")}"),
                  map(integer(0..25), &"c:#{String.pad_leading(Integer.to_string(&1), 2, "0")}")
                ]),
                min_length: 0,
                max_length: 30
              ),
            prefix <- member_of([nil, "a:", "b:", "c:", "z:"]),
            min_bound <- member_of([nil, "a:05", "b:00", "b:15", "c:20"]),
            max_bound <- member_of([nil, "a:10", "b:10", "b:25", "c:10"]),
            min_inc? <- boolean(),
            max_inc? <- boolean(),
            page_size <- integer(1..5),
            max_runs: 40
          ) do
      {:ok, db} = Xitdb.open(backend: :memory)

      try do
        entries = Enum.with_index(keys, fn k, i -> {k, i} end)
        {:ok, db} = Xitdb.transact(db, %{"m" => Xitdb.sorted_map(entries)})
        cur = Xitdb.db(db)["m"]

        base_opts = [
          prefix: prefix,
          min: min_bound,
          min_inclusive?: min_inc?,
          max: max_bound,
          max_inclusive?: max_inc?,
          page_size: page_size
        ]

        asc = cur |> Key.stream_range(Keyword.put(base_opts, :direction, :asc)) |> Enum.to_list()

        desc =
          cur |> Key.stream_range(Keyword.put(base_opts, :direction, :desc)) |> Enum.to_list()

        assert desc == Enum.reverse(asc)
      after
        Xitdb.close(db)
      end
    end
  end

  test "nif_sorted_map_seek_reverse/5,6,7 handles decode_children, limit <= 0, unsupported tags, badarg, and closed DB" do
    {:ok, db} = Xitdb.open(backend: :memory)

    {:ok, db} =
      Xitdb.transact(db, %{
        "sm" =>
          Xitdb.sorted_map([
            {"k1", Xitdb.counted_set(["d1"])},
            {"k2", Xitdb.counted_set(["d2a", "d2b"])},
            {"k3", 42}
          ]),
        "hm" => %{"a" => 1}
      })

    sm_cur = Xitdb.Cursor.ensure_resolved(Xitdb.db(db)["sm"])
    hm_cur = Xitdb.Cursor.ensure_resolved(Xitdb.db(db)["hm"])

    # 1. decode_children: true fuses container entries in reverse order
    assert {:ok, [{"k3", 42}, {"k2", {:plain_entries, k2_ids}}], "k1"} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               sm_cur.db_ref,
               sm_cur.tag_id,
               sm_cur.value,
               nil,
               2,
               true,
               true
             )

    assert Enum.sort(k2_ids) == ["d2a", "d2b"]

    # 2. limit <= 0 returns empty list and nil continuation
    assert {:ok, [], nil} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               sm_cur.db_ref,
               sm_cur.tag_id,
               sm_cur.value,
               nil,
               0
             )

    # 3. Non-:sorted_map returns {:error, :unsupported}
    assert {:error, :unsupported} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               hm_cur.db_ref,
               hm_cur.tag_id,
               hm_cur.value,
               nil,
               5
             )

    # 4. Invalid arguments return {:error, :badarg}
    assert {:error, :badarg} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               sm_cur.db_ref,
               sm_cur.tag_id,
               sm_cur.value,
               123,
               5
             )

    assert {:error, :badarg} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               sm_cur.db_ref,
               sm_cur.tag_id,
               sm_cur.value,
               nil,
               5,
               :not_a_bool
             )

    # 5. Closed DB returns {:error, :closed}
    :ok = Xitdb.close(db)

    assert {:error, :closed} =
             Xitdb.NIF.nif_sorted_map_seek_reverse(
               sm_cur.db_ref,
               sm_cur.tag_id,
               sm_cur.value,
               nil,
               5
             )
  end
end
