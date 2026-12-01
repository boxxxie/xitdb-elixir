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
end
