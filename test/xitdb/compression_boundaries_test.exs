defmodule Xitdb.CompressionBoundariesTest do
  use ExUnit.Case, async: true

  alias Xitdb.{Compression, Error}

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

    # Inline dict_bytes on prepare_write (kills L1277-1278)
    assert {:ok, %{"body" => {:tagged, _, _}}, []} =
             Compression.prepare_write(
               nil,
               %{"body" => Compression.compress(big, dict_bytes: dict, algorithm: :zlib)},
               false
             )
  end

  test "zlib_inflate_loop rejects streaming output exceeding max_bytes and missing dictionary" do
    # 128 KB of repeated bytes forces multi-chunk {:continue, out} in :zlib.safeInflate
    huge = String.duplicate("A", 131_072)
    {:ok, cz} = Compression.compress_block(huge, :zlib, nil, 6)

    assert {:error, %Error{reason: :decompressed_size_exceeded}} =
             Compression.decompress_block(:zlib, 131_072, cz, nil, 1024)

    # Dictionary-compressed zlib payload without dict_bytes returns :missing_compression_dictionary
    dict = String.duplicate("dict-seed-phrase-", 20)
    raw = String.duplicate("dict-seed-phrase-body-", 30)
    {:ok, cz_dict} = Compression.compress_block(raw, :zlib, dict, 6)

    assert {:error, %Error{reason: :missing_compression_dictionary}} =
             Compression.decompress_block(:zlib, byte_size(raw), cz_dict, nil, byte_size(raw))
  end

  test "Dictionary.get/2 on cursor and train_dictionary/2 fallback + >8KB sample paths (kills L515, L550, L623)" do
    alias Xitdb.Compression.Dictionary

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
end
