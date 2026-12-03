defmodule Xitdb.CompressionBoundariesTest do
  use ExUnit.Case, async: true

  alias Xitdb.Compression
  alias Xitdb.Compression.Dictionary
  alias Xitdb.Error

  test "default_codec/0, compression_tag?/1, and compress/2 min_bytes & empty dict boundaries" do
    expected_codec = if Compression.zstd_available?(), do: :zstd, else: :zlib
    assert Compression.default_codec() == expected_codec

    assert Compression.compression_tag?("cz")
    assert Compression.compression_tag?("zs")
    assert Compression.compression_tag?("zd")
    assert Compression.compression_tag?("bp")
    assert Compression.compression_tag?("pg")
    refute Compression.compression_tag?("xx")

    # Exact min_bytes boundary: 127 stays raw, 128 compresses
    below = String.duplicate("a", 127)
    exact = String.duplicate("a", 128)
    assert Compression.compress(below, min_bytes: 128, min_savings: 1) == below
    assert {:tagged, _tag, _payload} = Compression.compress(exact, min_bytes: 128, min_savings: 1)

    # Empty dictionary_bytes falls back to standard codec instead of "zd"
    assert {:tagged, "cz", _} =
             Compression.compress(exact,
               codec: :zlib,
               dictionary: :d1,
               dictionary_bytes: "",
               min_bytes: 128,
               min_savings: 1
             )
  end

  test "compress_block/4 and decompress_block/6 round-trip zlib/zstd with and without dict and enforce max_bytes" do
    raw = String.duplicate("hello world compression test ", 20)
    dict = String.duplicate("hello world ", 16)

    # :zlib without dict and with dict
    assert {:ok, cz} = Compression.compress_block(raw, :zlib, nil, nil)

    assert {:ok, ^raw} =
             Compression.decompress_block(:zlib, byte_size(raw), cz, nil, byte_size(raw))

    assert {:ok, cz_dict} = Compression.compress_block(raw, :zlib, dict, 6)

    assert {:ok, ^raw} =
             Compression.decompress_block(:zlib, byte_size(raw), cz_dict, dict, byte_size(raw))

    # expected_len > max_bytes fails, expected_len == max_bytes succeeds
    assert {:error, %Error{}} =
             Compression.decompress_block(:zlib, byte_size(raw), cz, nil, byte_size(raw) - 1)

    if Compression.zstd_available?() do
      assert {:ok, zs} = Compression.compress_block(raw, :zstd, nil, 3)

      assert {:ok, ^raw} =
               Compression.decompress_block(:zstd, byte_size(raw), zs, nil, byte_size(raw))

      assert {:ok, zs_dict} = Compression.compress_block(raw, :zstd, dict, 3)

      assert {:ok, ^raw} =
               Compression.decompress_block(:zstd, byte_size(raw), zs_dict, dict, byte_size(raw))
    end
  end

  test "decompress/2 and decompress!/2 pass through plain terms and reject corrupt tagged payloads" do
    assert {:ok, "plain"} = Compression.decompress("plain")
    assert {:ok, 123} = Compression.decompress(123)
    assert "plain" == Compression.decompress!("plain")

    assert {:error, %Error{}} = Compression.decompress({:tagged, "cz", <<0x10, 1, 2>>})

    assert_raise Error, fn ->
      Compression.decompress!({:tagged, "cz", <<0x10, 1, 2>>})
    end
  end

  test "prepare_write/2 default, Collection map vs kv-list, internal root skip_auto, and inline dict_bytes" do
    big = String.duplicate("compressible-payload-segment-", 40)
    dict = String.duplicate("compressible-payload-", 10)

    # 2-arity default compress_opt = false passes plain terms through unchanged
    assert {:ok, %{"a" => "hello"}, []} = Compression.prepare_write(nil, %{"a" => "hello"})

    # Xitdb.Collection map vs kv-list (kills L1175 5-mutant cluster)
    col_map = %Xitdb.Collection{kind: :sorted_map, data: %{"k" => big}}
    col_kv = %Xitdb.Collection{kind: :sorted_map, data: [{"k", big}]}

    assert {:ok, %Xitdb.Collection{kind: :sorted_map, data: %{"k" => {:tagged, _, _}}}, []} =
             Compression.prepare_write(nil, col_map, true)

    assert {:ok, %Xitdb.Collection{kind: :sorted_map, data: [{"k", {:tagged, _, _}}]}, []} =
             Compression.prepare_write(nil, col_kv, true)

    # Internal root paths (__dicts, __blobs) skip auto-compression; normal paths compress (kills L1263-1265)
    ops = [
      {:put, [{:at_moment, 0}, "__dicts", "d1"], big},
      {:put, ["__blobs", "b1"], big},
      {:put, ["users", "bio"], big}
    ]

    assert {:ok,
            [
              {:put, [{:at_moment, 0}, "__dicts", "d1"], ^big},
              {:put, ["__blobs", "b1"], ^big},
              {:put, ["users", "bio"], {:tagged, _, _}}
            ], []} = Compression.prepare_write(nil, ops, true)

    # Inline dictionary_bytes on prepare_write directive exercises resolve_dict_for_write/4
    assert {:ok, %{"body" => {:tagged, "zd", _}}, []} =
             Compression.prepare_write(
               nil,
               %{
                 "body" =>
                   {:compressed, big, dictionary: :d1, dictionary_bytes: dict, codec: :zlib}
               },
               false
             )
  end

  test "zlib_inflate_loop rejects streaming output exceeding max_bytes, expected_len, and missing dictionary" do
    # 128 KB of repeated bytes forces multi-chunk {:continue, out} in :zlib.safeInflate
    huge = String.duplicate("A", 131_072)
    {:ok, cz} = Compression.compress_block(huge, :zlib, nil, 6)

    # Normal full streaming inflate succeeds when max_bytes == expected_len == 131_072
    assert {:ok, ^huge} = Compression.decompress_block(:zlib, 131_072, cz, nil, 131_072)

    # expected_len <= max_bytes enters zlib_inflate_loop so {:continue, out} hits next_len > max_bytes
    assert {:error, %Error{reason: :decompressed_size_exceeded}} =
             Compression.decompress_block(:zlib, 65_536, cz, nil, 65_536)

    # expected_len < actual size while within max_bytes triggers corrupt_reason inside {:continue, out}
    assert {:error, %Error{reason: :corrupt_compressed_payload}} =
             Compression.decompress_block(:zlib, 32_768, cz, nil, 131_072)

    # Dictionary-compressed empty payload with max_bytes == 0 tests {:need_dictionary, ...} next_len == max_bytes
    dict = String.duplicate("dict-seed-phrase-", 20)
    {:ok, cz_empty_dict} = Compression.compress_block(<<>>, :zlib, dict, 6)

    assert {:ok, ""} =
             Compression.decompress_block(:zlib, 0, cz_empty_dict, dict, 0)

    # Dictionary-compressed zlib payload without dict_bytes returns :missing_compression_dictionary
    raw = String.duplicate("dict-seed-phrase-body-", 30)
    {:ok, cz_dict} = Compression.compress_block(raw, :zlib, dict, 6)

    assert {:error, %Error{reason: :missing_compression_dictionary}} =
             Compression.decompress_block(:zlib, byte_size(raw), cz_dict, nil, byte_size(raw))
  end

  test "Dictionary.get/2 on cursor and train_dictionary/2 fallback + >8KB sample paths (kills L515, L550, L623)" do
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db, dict_bytes} =
        Dictionary.train_and_put(db, :test_dict, [
          String.duplicate("shared-header-token-", 20),
          String.duplicate("shared-header-token-", 20)
        ])

      snap = Xitdb.db(db)
      assert Dictionary.get(snap, :test_dict) == dict_bytes
      assert Dictionary.get(snap, "test_dict") == dict_bytes
      assert Dictionary.get(snap, :missing_dict) == nil

      # Unique non-repeating samples trigger build_fallback_dictionary and hit remaining <= 0 (kills L623)
      unique_samples =
        for i <- 1..20 do
          "unique-sample-#{i}-" <> Base.encode16(:crypto.strong_rand_bytes(20))
        end

      fallback_dict = Dictionary.train_dictionary(unique_samples, target_size: 512)
      assert byte_size(fallback_dict) == 512

      # >8192-byte sample exercises adaptive step sizing in count_kmer_frequencies (kills L550)
      large_sample = String.duplicate("large-kmer-window-pattern-", 400)
      large_dict = Dictionary.train_dictionary([large_sample, large_sample], target_size: 512)
      assert byte_size(large_dict) > 0 and byte_size(large_dict) <= 512
    after
      :ok = Xitdb.close(db)
    end
  end

  test "compress/2 guards, missing dict name, dict name length bounds, and zstd windowSize check" do
    assert_raise FunctionClauseError, fn -> apply(Compression, :compress, [123, []]) end
    assert_raise FunctionClauseError, fn -> apply(Compression, :compress, ["abc", :bad_opts]) end

    raw = String.duplicate("compress-guard-and-dict-name-bound-", 20)
    dict = String.duplicate("compress-guard-", 16)

    # dictionary_bytes without :dictionary falls back to standard codec (not "zd")
    assert {:tagged, "cz", _} =
             Compression.compress(raw, codec: :zlib, dictionary_bytes: dict)

    # Empty and >255-byte dictionary names reject "zd" and fall back to uncompressed raw
    long_256 = String.duplicate("d", 256)
    exact_255 = String.duplicate("d", 255)

    for codec <- [:zlib, :zstd] do
      assert Compression.compress(raw, codec: codec, dictionary: "", dictionary_bytes: dict) ==
               raw

      assert Compression.compress(raw,
               codec: codec,
               dictionary: long_256,
               dictionary_bytes: dict
             ) == raw

      if codec == :zlib or Compression.zstd_available?() do
        assert {:tagged, "zd", _} =
                 tagged =
                 Compression.compress(raw,
                   codec: codec,
                   dictionary: exact_255,
                   dictionary_bytes: dict
                 )

        assert {:ok, ^raw} = Compression.decompress(tagged, dictionary_bytes: dict)
      end
    end

    if Compression.zstd_available?() do
      bin = String.duplicate("a", 512)
      <<magic::32, 96::8, fcs::16, body::binary>> = IO.iodata_to_binary(:zstd.compress(bin))
      forged = <<magic::32, 64::8, 0x50::8, fcs::16, body::binary>>

      # fcs <= max_bytes (512 <= 1024), win > max_bytes (1_048_576 > 1024)
      assert {:error, %Error{reason: :decompressed_size_exceeded}} =
               Compression.decompress_block(:zstd, 512, forged, nil, 1024)
    end
  end

  test "resolve_tagged/4, resolve_term/3,4 tuples/lists, corrupt zd variants, pg nil db_ref, and bp depth cycle" do
    raw = String.duplicate("resolve-term-and-depth-cycle-", 20)
    {:tagged, "cz", cz_payload} = tagged = Compression.compress(raw, codec: :zlib)

    # Default opts arities (resolve_tagged/4, resolve_term/3) and tuple/list traversal
    assert {:ok, ^raw} = Compression.resolve_tagged("cz", cz_payload, nil, -1)
    assert {:ok, {^raw, :plain_tail}} = Compression.resolve_term({tagged, :plain_tail}, nil, -1)
    assert {:ok, {:plain_head, ^raw}} = Compression.resolve_term({:plain_head, tagged}, nil, -1)
    assert {:ok, [^raw, :atom_elem]} = Compression.resolve_term([tagged, :atom_elem], nil, -1)

    # "pg" without db_ref returns :missing_database_handle
    assert {:error, %Error{reason: :missing_database_handle}} =
             Compression.decompress({:tagged, "pg", <<1, 2, 3, 4, 5, 6, 7, 8>>})

    # Malformed "zd" with valid zlib payload: dict_name_len == 0 and unknown ver_codec 0x19
    dict = String.duplicate("resolve-zd-dict-", 16)
    {:ok, cz_dict} = Compression.compress_block(raw, :zlib, dict, 6)

    assert {:error, %Error{reason: :corrupt_compressed_payload}} =
             Compression.decompress(
               {:tagged, "zd",
                <<0x12, byte_size(raw)::unsigned-little-32, 0::8, cz_dict::binary>>},
               dictionary_bytes: dict
             )

    assert {:error, %Error{reason: :corrupt_compressed_payload}} =
             Compression.decompress(
               {:tagged, "zd",
                <<0x19, byte_size(raw)::unsigned-little-32, 4::8, "html", cz_dict::binary>>},
               dictionary_bytes: dict
             )

    # Blob pointer dereference exceeding @max_dereference_depth (2) rejects with :cycle_detected
    sha_raw = :crypto.hash(:sha256, raw)
    sha_hex = Base.encode16(sha_raw, case: :lower)
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db} = Xitdb.transact(db, %{"__blobs" => %{sha_hex => tagged}})

      assert {:ok, ^raw} =
               Compression.resolve_tagged(
                 "bp",
                 <<0x10, sha_raw::binary-size(32)>>,
                 db.db_ref,
                 -1,
                 _depth: 1
               )

      assert {:error,
              %Error{reason: :corrupt_compressed_payload, details: %{reason: :cycle_detected}}} =
               Compression.resolve_tagged(
                 "bp",
                 <<0x10, sha_raw::binary-size(32)>>,
                 db.db_ref,
                 -1,
                 _depth: 2
               )
    after
      :ok = Xitdb.close(db)
    end
  end

  test "compress_for_write/4 guards, 35+min_savings boundary, targets, and prepare_write edge paths" do
    assert_raise FunctionClauseError, fn ->
      apply(Compression, :compress_for_write, [nil, 123, []])
    end

    assert_raise FunctionClauseError, fn ->
      apply(Compression, :compress_for_write, [nil, "abc", :bad])
    end

    # Exact 35 + min_savings (51) interning boundary for both intern_above and intern
    below_intern = String.duplicate("a", 50)
    at_intern = String.duplicate("a", 51)

    assert {{:tagged, "cz", _}, [], _} =
             Compression.compress_for_write(nil, below_intern,
               codec: :zlib,
               intern_above: 0,
               min_bytes: 0,
               min_savings: 16
             )

    assert {{:tagged, "bp", _}, [{:put, ["__blobs", _], _}], _} =
             Compression.compress_for_write(nil, at_intern,
               codec: :zlib,
               intern_above: 0,
               min_bytes: 0,
               min_savings: 16
             )

    assert {{:tagged, "cz", _}, [], _} =
             Compression.compress_for_write(nil, below_intern,
               codec: :zlib,
               intern: true,
               min_bytes: 0,
               min_savings: 16
             )

    assert {{:tagged, "bp", _}, [{:put, ["__blobs", _], _}], _} =
             Compression.compress_for_write(nil, at_intern,
               codec: :zlib,
               intern: true,
               min_bytes: 0,
               min_savings: 16
             )

    # needs_prepare?/2 and prepare_write/3 invalid directive guards, Collections, and string selectors
    refute Compression.needs_prepare?({:compressed, 123, [codec: :zlib]}, false)
    refute Compression.needs_prepare?({:compressed, "abc", :bad_opts}, false)

    assert {:ok, {:compressed, "abc", :bad_opts}, []} =
             Compression.prepare_write(nil, {:compressed, "abc", :bad_opts}, true)

    big = String.duplicate("prepare-edge-path-payload-", 25)

    assert {:ok, %Xitdb.Collection{kind: :linked_array_list, data: [{:tagged, _, _}]}, []} =
             Compression.prepare_write(
               nil,
               %Xitdb.Collection{kind: :linked_array_list, data: [big]},
               true
             )

    assert {:ok, %Xitdb.Collection{kind: :hash_set, data: [^big]}, []} =
             Compression.prepare_write(
               nil,
               %Xitdb.Collection{kind: :hash_set, data: [big]},
               true
             )

    assert {:ok,
            [
              {:put, ".__dicts.d1", ^big},
              {:put, ".users.bio", {:tagged, _, _}},
              {:put, "", {:tagged, _, _}},
              {:put, [], {:tagged, _, _}}
            ], []} =
             Compression.prepare_write(
               nil,
               [
                 {:put, ".__dicts.d1", big},
                 {:put, ".users.bio", big},
                 {:put, "", big},
                 {:put, [], big}
               ],
               true
             )

    # compress_for_write deduplicates existing __blobs against {db, moment} (>= 0), ignores moment < 0, and Cursor
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db} = Xitdb.transact(db, %{"doc" => big}, compress: [codec: :zlib, intern: true])
      snap = Xitdb.db(db)

      # At moment -1, existing_blobs lookup is skipped -> emits __blobs put
      assert {{:tagged, "bp", _}, [{:put, ["__blobs", _], _}], _} =
               Compression.compress_for_write({db, -1}, big, codec: :zlib, intern: true)

      # At moment 0 and via Cursor, existing blob is found -> emits empty blob ops
      assert {{:tagged, "bp", _}, [], _} =
               Compression.compress_for_write({db, 0}, big, codec: :zlib, intern: true)

      assert {{:tagged, "bp", _}, [], _} =
               Compression.compress_for_write(snap, big, codec: :zlib, intern: true)
    after
      :ok = Xitdb.close(db)
    end
  end

  test "Dictionary training thresholds, segment trimming, overlap filtering, and delegates" do
    assert Compression.train_dictionary([]) == <<>>
    assert Compression.train_dictionary(["", :not_a_binary]) == <<>>

    # freq >= 2 threshold: keep freq == 3 and freq == 2 chunks, drop unique (freq == 1) prefixes
    hot64 = :crypto.hash(:sha256, "hot") |> Base.encode16()
    pair64 = :crypto.hash(:sha256, "pair") |> Base.encode16()

    u1 =
      (:crypto.hash(:sha256, "u1a") |> Base.encode16()) <>
        (:crypto.hash(:sha256, "u1b") |> Base.encode16())

    u2 =
      (:crypto.hash(:sha256, "u2a") |> Base.encode16()) <>
        (:crypto.hash(:sha256, "u2b") |> Base.encode16())

    dict_freq =
      Dictionary.train_dictionary(
        [u1 <> hot64 <> pair64, u2 <> hot64 <> pair64, hot64],
        chunk_size: 64,
        step: 16,
        target_size: 512
      )

    assert String.contains?(dict_freq, hot64)
    assert String.contains?(dict_freq, pair64)
    refute String.contains?(dict_freq, binary_part(u1, 0, 64))
    refute String.contains?(dict_freq, binary_part(u2, 0, 64))

    # select_dictionary_segments trimming: remaining >= 16 trims to target_size; remaining < 16 halts short
    repeated_48 =
      for i <- 1..12 do
        pad = String.pad_leading(Integer.to_string(i), 2, "0")
        String.duplicate("S#{pad}-", 12)
      end

    dict_trim =
      Dictionary.train_dictionary(repeated_48 ++ repeated_48,
        chunk_size: 48,
        step: 48,
        target_size: 512
      )

    assert byte_size(dict_trim) == 512

    repeated_50 =
      for i <- 1..12 do
        pad = String.pad_leading(Integer.to_string(i), 2, "0")
        String.duplicate("P#{pad}_", 12) <> "XY"
      end

    dict_no_trim =
      Dictionary.train_dictionary(repeated_50 ++ repeated_50,
        chunk_size: 50,
        step: 50,
        target_size: 512
      )

    assert byte_size(dict_no_trim) == 500

    # overlaps_existing?/2 skips chunk whose BOTH halves appear in seen, keeps partial/disjoint matches
    p1 = String.duplicate("A", 16)
    p2 = String.duplicate("B", 16)
    p3 = String.duplicate("C", 16)
    p4 = String.duplicate("D", 16)
    p5 = String.duplicate("E", 16)
    p6 = String.duplicate("F", 16)

    overlap_samples = [
      p1 <> p2,
      p1 <> p2 <> p1,
      p1 <> p2 <> p1,
      p2 <> p3,
      p2 <> p3,
      p4 <> p1,
      p4 <> p1,
      p5 <> p6,
      p5 <> p6
    ]

    dict_overlap =
      Dictionary.train_dictionary(overlap_samples, chunk_size: 32, step: 16, target_size: 512)

    assert byte_size(dict_overlap) == 128
    assert String.contains?(dict_overlap, p1 <> p2)
    assert String.contains?(dict_overlap, p2 <> p3)
    assert String.contains?(dict_overlap, p4 <> p1)
    assert String.contains?(dict_overlap, p5 <> p6)

    # Delegates & Dictionary.put/2 guards
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      assert_raise FunctionClauseError, fn -> apply(Dictionary, :put, [db, 123, "bytes"]) end
      assert_raise FunctionClauseError, fn -> apply(Dictionary, :put, [db, :d, 123]) end

      {:ok, db} = Compression.put_dictionary(db, :delegated_dict, "dict-payload")
      assert Compression.get_dictionary(db, :delegated_dict) == "dict-payload"
    after
      :ok = Xitdb.close(db)
    end
  end

  if Code.ensure_loaded?(Ash.DataLayer) do
    test "Dictionary.put/4 and Dictionary.get/2 work directly against Xitdb.Ash.Store" do
      :ok = Xitdb.Ash.TestSandbox.checkout(Xitdb.TestSupport.AppStore)
      name = :"store_dict_#{System.unique_integer([:positive])}"
      bytes = String.duplicate("ash-store-dict-token-", 8)

      assert {:ok, _} = Dictionary.put(Xitdb.TestSupport.AppStore, name, bytes)
      assert Dictionary.get(Xitdb.TestSupport.AppStore, name) == bytes
    end
  end
end
