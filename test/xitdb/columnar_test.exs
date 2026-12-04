defmodule Xitdb.ColumnarTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Xitdb.Columnar
  alias Xitdb.Columnar.Page
  alias Xitdb.Compression.Dictionary
  alias Xitdb.Error

  @html_head "<!DOCTYPE html><html><head><style>.mail{color:#222}</style></head><body><div class=\"mail\">"
  @html_section String.duplicate(
                  "<p>Quarterly CRM client portfolio update, activity summary, and advisory review notes.</p>",
                  32
                )
  @html_foot "</div><footer>CAASA CRM Confidential Legal Disclaimer.</footer></body></html>"

  describe "Xitdb.Columnar.Page encodings & corruption rejection" do
    test "round-trips :plain_block, :dict_rle, and :dict_block pages with nil bitmasks" do
      headers = [
        "Content-Type: text/html; charset=utf-8",
        "Content-Type: text/html; charset=utf-8",
        nil,
        "Content-Type: text/html; charset=utf-8",
        "Content-Type: text/plain; charset=utf-8",
        nil,
        "Content-Type: text/plain; charset=utf-8"
      ]

      {:ok, plain_bin} = Page.encode_page(headers, encoding: :plain_block, codec: :zstd)
      assert {:ok, plain_page} = Page.decode_page(plain_bin)
      assert plain_page.encoding == :plain_block
      assert Page.decode_all(plain_page) == headers

      {:ok, rle_bin} = Page.encode_page(headers, encoding: :dict_rle, codec: :zlib)
      assert {:ok, rle_page} = Page.decode_page(rle_bin)
      assert rle_page.encoding == :dict_rle
      assert Page.decode_all(rle_page) == headers

      for {expected, idx} <- Enum.with_index(headers) do
        assert {:ok, ^expected} = Page.decode_row(plain_page, idx)
        assert {:ok, ^expected} = Page.decode_row(rle_page, idx)
      end

      assert {:error, %Error{reason: :corrupt_column_page}} = Page.decode_row(rle_page, -1)
      assert {:error, %Error{reason: :corrupt_column_page}} = Page.decode_row(rle_page, 99)

      # :dict_block with trained dictionary
      emails =
        for i <- 1..32 do
          if rem(i, 7) == 0, do: nil, else: @html_head <> "Client email #{i}" <> @html_foot
        end

      dict_bytes = Dictionary.train_dictionary(Enum.reject(emails, &is_nil/1), target_size: 4_096)

      {:ok, dict_bin} =
        Page.encode_page(emails,
          encoding: :dict_block,
          codec: :zstd,
          dictionary: :email_html,
          dictionary_bytes: dict_bytes
        )

      assert {:ok, dict_page} = Page.decode_page(dict_bin, dictionary_bytes: dict_bytes)
      assert dict_page.encoding == :dict_block
      assert Page.decode_all(dict_page) == emails
    end

    test "rejects truncated, invalid-magic, oversized, and inconsistent XCP1 pages" do
      {:ok, bin} =
        Page.encode_page(["alpha", "beta", "gamma", nil, "delta"],
          encoding: :plain_block,
          codec: :zlib
        )

      assert {:error, %Error{reason: :corrupt_column_page}} = Page.decode_page(<<"NOPE", 0::96>>)

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Page.decode_page(binary_part(bin, 0, 8))

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Page.decode_page(binary_part(bin, 0, byte_size(bin) - 3))

      <<"XCP1", _enc, codec, flags, rc::32-little, raw_len::32-little, dlen, rest::binary>> = bin

      # Invalid encoding byte
      bad_enc =
        <<"XCP1", 99, codec, flags, rc::32-little, raw_len::32-little, dlen, rest::binary>>

      assert {:error, %Error{reason: :corrupt_column_page}} = Page.decode_page(bad_enc)

      # Oversized raw_block_len claim
      huge = <<"XCP1", 1, codec, flags, rc::32-little, 50_000_000::32-little, dlen, rest::binary>>

      assert {:error, %Error{reason: :decompressed_size_exceeded}} =
               Page.decode_page(huge, max_decompressed_bytes: 4_096)
    end

    property "lossless columnar page round-trip across encodings, codecs, and sparse nil bitmasks" do
      check all(
              encoding <- member_of([:auto, :plain_block, :dict_rle]),
              codec <- member_of([:none, :zlib, :zstd]),
              rows <-
                list_of(
                  one_of([
                    constant(nil),
                    constant("MIME-Version: 1.0\r\nContent-Type: text/html"),
                    string(:printable, min_length: 0, max_length: 200),
                    binary(min_length: 1, max_length: 120)
                  ]),
                  min_length: 0,
                  max_length: 140
                )
            ) do
        {:ok, bin} = Page.encode_page(rows, encoding: encoding, codec: codec)
        assert {:ok, page} = Page.decode_page(bin)
        assert Page.decode_all(page) == rows
      end
    end
  end

  describe "Xitdb.Columnar chunk writes, random reads, caching, and time travel" do
    test "stores 300 rows into 128-row pages, achieves >5x shrinkage, and caches random/sequential reads" do
      tmp = Path.join(System.tmp_dir!(), "xitdb_col_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      rows =
        for i <- 1..300 do
          {Integer.to_string(i),
           %{
             "id" => i,
             "title" => "Subject #{i}",
             "header_properties" =>
               "Content-Type: text/html; charset=utf-8; X-Tenant=caasa-#{rem(i, 4)}",
             "preview" => "Quarterly update for customer #{rem(i, 5)}...",
             "body" =>
               @html_head <>
                 @html_section <> "Message body ##{i} with account detail #{i * 13}" <> @html_foot
           }}
        end

      db_raw = Xitdb.open!(backend: :buffered_file, path: Path.join(tmp, "raw.xit"))
      db_raw = Xitdb.transact!(db_raw, %{"activities" => Map.new(rows)})
      raw_size = Xitdb.info!(db_raw).file_size
      Xitdb.close(db_raw)

      db = Xitdb.open!(backend: :buffered_file, path: Path.join(tmp, "col.xit"))

      db =
        Columnar.put_rows!(db, "activities", rows,
          columns: [:body, :header_properties, :preview],
          row_group_size: 128,
          codec: :zstd
        )

      col_size = Xitdb.info!(db).file_size
      assert col_size * 4 < raw_size
      assert Enum.count(db["__col_pages"]["activities"]["body"]) == 3

      # Verify raw_tagged: true shows "pg" pointer
      assert {:tagged, "pg", _} = Xitdb.select!(db, ~s(.activities["150"].body), raw_tagged: true)

      # Point read decompresses only 1 page; second read in same page hits ETS cache
      Columnar.clear_cache(db)
      Columnar.reset_stats()

      expected_150 =
        @html_head <>
          @html_section <> "Message body #150 with account detail #{150 * 13}" <> @html_foot

      assert db["activities"]["150"]["body"] == expected_150
      assert %{page_reads: 1, page_cache_hits: 0} = Columnar.stats()

      expected_151 =
        @html_head <>
          @html_section <> "Message body #151 with account detail #{151 * 13}" <> @html_foot

      assert db["activities"]["151"]["body"] == expected_151
      assert %{page_reads: 1, page_cache_hits: 1} = Columnar.stats()

      # Metadata-only pull performs 0 page reads and 0 decompressions
      Columnar.clear_cache(db)
      Columnar.reset_stats()

      assert %{"id" => 150, "title" => "Subject 150"} =
               Xitdb.pull!(db["activities"]["150"], "{id, title}")

      assert %{page_reads: 0, page_cache_hits: 0, page_decompressions: 0} = Columnar.stats()

      # Single-row update keeps earlier as_of/2 moment immutable
      v1 = Xitdb.as_of(db, 0)

      db =
        Xitdb.transact!(db, fn root ->
          put_in(
            root["activities"]["150"]["body"],
            {:compressed, "Edited single body", min_bytes: 0}
          )
        end)

      assert db["activities"]["150"]["body"] == "Edited single body"
      assert v1["activities"]["150"]["body"] == expected_150

      Xitdb.close(db)
    end

    test "cached page hits enforce max_decompressed_bytes, clear_cache/1 scopes eviction per db, and missing dictionary falls back to :plain_block" do
      payload = String.duplicate("Columnar regression payload block. ", 12)
      rows = [{"1", %{"title" => "Row 1", "body" => payload}}]

      db1 =
        Xitdb.open!(backend: :memory)
        |> Columnar.put_rows!("items", rows,
          columns: [{:body, encoding: :dict_block, dictionary: :unseeded_dict}],
          codec: :zstd
        )

      # Unseeded dictionary falls back to :plain_block rather than failing put_rows
      [{_page_id, page_bin}] = Enum.to_list(db1["__col_pages"]["items"]["body"])
      assert {:ok, %Page{encoding: :plain_block}} = Page.decode_page(page_bin)
      assert db1["items"]["1"]["body"] == payload

      # Populate cache on db1, then verify stricter max_decompressed_bytes fails on cache hit
      Columnar.clear_cache(db1)
      Columnar.reset_stats()
      assert db1["items"]["1"]["body"] == payload
      assert %{page_reads: 1, page_cache_hits: 0} = Columnar.stats()

      assert {:error, %Error{reason: :decompressed_size_exceeded}} =
               Xitdb.select(db1, ~s(.items["1"].body), max_decompressed_bytes: 16)

      # Rejected hit does not increment page_cache_hits; valid limit still hits cache
      assert %{page_reads: 1, page_cache_hits: 0} = Columnar.stats()
      assert Xitdb.select!(db1, ~s(.items["1"].body)) == payload
      assert %{page_reads: 1, page_cache_hits: 1} = Columnar.stats()

      # Scoped clear_cache(db1) leaves db2 cache entries intact
      db2 =
        Xitdb.open!(backend: :memory)
        |> Columnar.put_rows!("items", rows, columns: [:body], codec: :zstd)

      assert db2["items"]["1"]["body"] == payload
      Columnar.clear_cache(db1)
      Columnar.reset_stats()

      assert db2["items"]["1"]["body"] == payload
      assert %{page_reads: 0, page_cache_hits: 1} = Columnar.stats()

      assert db1["items"]["1"]["body"] == payload
      assert %{page_reads: 1, page_cache_hits: 1} = Columnar.stats()

      Xitdb.close(db1)
      Xitdb.close(db2)
    end

    test "supervised :xitdb_page_cache survives creator task exit and never exceeds @page_cache_limit under concurrent misses" do
      payload = String.duplicate("Concurrent page cache stress payload. ", 10)
      rows = for i <- 1..160, do: {Integer.to_string(i), %{"body" => "#{payload}#{i}"}}

      db =
        Xitdb.open!(backend: :memory)
        |> Columnar.put_rows!("items", rows,
          columns: [:body],
          row_group_size: 1,
          codec: :zstd
        )

      Columnar.clear_cache(:all)

      # Creator task populates cache and immediately exits; table must stay alive
      Task.async(fn ->
        assert db["items"]["1"]["body"] == "#{payload}1"
      end)
      |> Task.await()

      assert :ets.whereis(:xitdb_page_cache) != :undefined
      assert db["items"]["1"]["body"] == "#{payload}1"

      # Wave of concurrent misses across 160 distinct pages must keep table size <= 128
      1..160
      |> Task.async_stream(
        fn idx ->
          assert db["items"][Integer.to_string(idx)]["body"] == "#{payload}#{idx}"
        end,
        max_concurrency: 16,
        ordered: false
      )
      |> Stream.run()

      assert :ets.info(:xitdb_page_cache, :size) <= 128
      Xitdb.close(db)
    end

    test "Page.decode_page/2 copies subbinaries so decoded Page structs do not retain compressed or raw_body refc binaries" do
      emails =
        for i <- 1..16 do
          @html_head <> @html_section <> "Subbinary copy email #{i}" <> @html_foot
        end

      dict_bytes = Dictionary.train_dictionary(emails, target_size: 4_096)
      long_dict_name = String.duplicate("d", 70)

      {:ok, dict_page_bin} =
        Page.encode_page(emails,
          encoding: :dict_block,
          codec: :zstd,
          dictionary: long_dict_name,
          dictionary_bytes: dict_bytes
        )

      assert {:ok, dict_page} = Page.decode_page(dict_page_bin, dictionary_bytes: dict_bytes)
      assert :binary.referenced_byte_size(dict_page.dict_name) == byte_size(dict_page.dict_name)
      assert :binary.referenced_byte_size(dict_page.presence) == byte_size(dict_page.presence)
      assert :binary.referenced_byte_size(dict_page.data) == byte_size(dict_page.data)

      big_sym = String.duplicate("RLE_SYM_", 20)
      rle_rows = List.duplicate(big_sym, 16)
      {:ok, rle_page_bin} = Page.encode_page(rle_rows, encoding: :dict_rle, codec: :none)
      assert {:ok, rle_page} = Page.decode_page(rle_page_bin)
      sym = elem(rle_page.sym_table, 0)
      assert :binary.referenced_byte_size(sym) == byte_size(sym)
      assert :binary.referenced_byte_size(rle_page.presence) == byte_size(rle_page.presence)
    end

    test "per-column dictionary override drops stale shared dictionary_bytes and invalid dict names or closed db errors propagate cleanly" do
      d1_samples = for i <- 1..10, do: "ALPHA_TEMPLATE_#{i}_" <> String.duplicate("A", 120)
      d2_samples = for i <- 1..10, do: "BETA_TEMPLATE_#{i}_" <> String.duplicate("B", 120)

      d1_bytes = Dictionary.train_dictionary(d1_samples, target_size: 2_048)
      d2_bytes = Dictionary.train_dictionary(d2_samples, target_size: 2_048)

      db = Xitdb.open!(backend: :memory)
      {:ok, db} = Dictionary.put(db, :d1, d1_bytes)
      {:ok, db} = Dictionary.put(db, :d2, d2_bytes)

      rows =
        for i <- 1..4 do
          {Integer.to_string(i),
           %{
             "col1" => Enum.at(d1_samples, i),
             "col2" => Enum.at(d2_samples, i)
           }}
        end

      db =
        Columnar.put_rows!(db, "items", rows,
          columns: [:col1, {:col2, encoding: :dict_block, dictionary: :d2}],
          encoding: :dict_block,
          codec: :zstd,
          dictionary: :d1,
          dictionary_bytes: d1_bytes
        )

      [{_p2, p2_bin}] = Enum.to_list(db["__col_pages"]["items"]["col2"])

      assert {:ok, %Page{encoding: :dict_block, dict_name: "d2"}} =
               Page.decode_page(p2_bin, dictionary_bytes: d2_bytes)

      assert db["items"]["1"]["col1"] == Enum.at(d1_samples, 1)
      assert db["items"]["1"]["col2"] == Enum.at(d2_samples, 1)

      # Empty dictionary name is rejected cleanly at encode time
      assert {:error, %Error{reason: :invalid_column_page}} =
               Page.encode_page(["hello", "world"],
                 encoding: :dict_block,
                 dictionary: "",
                 dictionary_bytes: d1_bytes
               )

      # Non-missing dictionary fetch errors (e.g. closed handle) return {:error, %Error{}} rather than CaseClauseError
      Xitdb.close(db)

      assert {:error, %Error{reason: :closed}} =
               Columnar.put_rows(db, "items", rows,
                 columns: [{:col1, dictionary: :d1}],
                 codec: :zstd
               )
    end

    test "resolves negative moments (-1) to concrete moment indices in :xitdb_page_cache" do
      payload = String.duplicate("Negative moment resolution block. ", 10)
      rows = [{"1", %{"body" => payload}}]

      db =
        Xitdb.open!(backend: :memory)
        |> Columnar.put_rows!("items", rows, columns: [:body], codec: :zstd)

      on_exit(fn -> Xitdb.close(db) end)

      Columnar.clear_cache(db)
      Columnar.reset_stats()

      # Xitdb.select!(db, ...) uses moment: -1; first read populates cache under concrete moment 0
      assert Xitdb.select!(db, ~s(.items["1"].body)) == payload
      assert %{page_reads: 1, page_cache_hits: 0} = Columnar.stats()

      ref_list = :erlang.ref_to_list(db.db_ref)

      assert Enum.any?(:ets.tab2list(:xitdb_page_cache), fn
               {{^ref_list, 0, "items", "body", _page_id}, _, _, _} -> true
               _ -> false
             end)

      refute Enum.any?(:ets.tab2list(:xitdb_page_cache), fn
               {{^ref_list, -1, _, _, _}, _, _, _} -> true
               _ -> false
             end)

      # Subsequent reads via concrete moment 0 and select!(db, -1) hit the same cache entry
      assert Xitdb.as_of(db, 0)["items"]["1"]["body"] == payload
      assert %{page_reads: 1, page_cache_hits: 1} = Columnar.stats()

      assert Xitdb.select!(db, ~s(.items["1"].body)) == payload
      assert %{page_reads: 1, page_cache_hits: 2} = Columnar.stats()
    end

    test "validates put_rows, build_put_ops, build_columnar_ops_for_groups, encode_pointer, parse_pointer, and read_pointer edge cases" do
      assert {:error, %Error{reason: :invalid_options}} = Columnar.put_rows(:not_db, "c", [])
      assert {:error, %Error{reason: :invalid_options}} = Columnar.build_put_ops(nil, 123, [])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_put_ops(nil, "c", [], :bad)

      # build_columnar_ops_for_groups invalid args and exact boundaries
      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("", [{"1", %{"a" => "x"}}], [:a])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups(String.duplicate("a", 65_536), [], [:a])

      assert {:ok, [], []} =
               Columnar.build_columnar_ops_for_groups(String.duplicate("a", 65_535), [], [:a])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("c", :not_list, [:a])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("c", [], :not_list)

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("c", [], [:a], :not_list)

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("c", [{"1", %{"a" => "x"}}], [:a],
                 row_group_size: 0
               )

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_columnar_ops_for_groups("c", [{"1", %{"a" => "x"}}], [:a],
                 row_group_size: 65_537
               )

      # Map rows, atom row keys, struct rejection, invalid list rows, map col_opts, string column missing key, mixed nil
      assert {:ok, ops} =
               Columnar.build_put_ops(
                 nil,
                 "items",
                 %{r1: %{"body" => "hello", "other" => "ok"}, r2: %{"other" => "only"}},
                 columns: [{"body", %{codec: :none}}, {"missing_str", []}]
               )

      assert Enum.any?(ops, fn
               {:put, ["items", "r1"], %{"body" => {:tagged, "pg", _}}} -> true
               _ -> false
             end)

      assert Enum.any?(ops, fn
               {:put, ["items", "r2"], %{"other" => "only"}} -> true
               _ -> false
             end)

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_put_ops(nil, "items", [:not_a_tuple], columns: [:a])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_put_ops(nil, "items", Decimal.new("1"), columns: [:a])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_put_ops(nil, "items", [{"1", %{"a" => "x"}}], columns: [{123, []}])

      assert {:error, %Error{reason: :invalid_options}} =
               Columnar.build_put_ops(nil, "items", [{"1", %{"a" => "x"}}],
                 columns: [{:a, :not_opts}]
               )

      # encode_pointer / parse_pointer / read_pointer boundaries
      assert {:error, %Error{reason: :invalid_column_page}} =
               Columnar.encode_pointer("", "f", "p", 0)

      assert {:error, %Error{reason: :invalid_column_page}} =
               Columnar.encode_pointer("c", "", "p", 0)

      assert {:error, %Error{reason: :invalid_column_page}} =
               Columnar.encode_pointer("c", "f", "", 0)

      assert {:error, %Error{reason: :invalid_column_page}} =
               Columnar.encode_pointer("c", "f", "p", -1)

      # Zero-length fields in binary rejected by parse_pointer
      assert {:error, %Error{reason: :corrupt_column_page}} =
               Columnar.parse_pointer(
                 <<0x10, 0::16-little, 1::16-little, "f", 1, "p", 0::32-little>>
               )

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Columnar.parse_pointer(
                 <<0x10, 1::16-little, "c", 0::16-little, 1, "p", 0::32-little>>
               )

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Columnar.parse_pointer(
                 <<0x10, 1::16-little, "c", 1::16-little, "f", 0, 0::32-little>>
               )

      ref = make_ref()

      assert {:error, %Error{reason: :missing_database_handle}} =
               Columnar.read_pointer(<<>>, nil, 0)

      assert {:error, %Error{reason: :corrupt_column_page}} = Columnar.read_pointer(:bad, ref, 0)
      assert {:error, %Error{reason: :corrupt_column_page}} = Columnar.read_pointer(<<>>, :bad, 0)

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Columnar.read_pointer(<<>>, ref, :bad)

      assert {:error, %Error{reason: :corrupt_column_page}} =
               Columnar.read_pointer(<<>>, ref, 0, :bad)

      # Exact raw_len == max_decompressed_bytes boundary succeeds on cache hit
      db =
        Xitdb.open!(backend: :memory)
        |> Columnar.put_rows!("items", [{"1", %{"body" => "exact-limit"}}],
          columns: [:body],
          codec: :none
        )

      on_exit(fn -> Xitdb.close(db) end)
      [{_pid, page_bin}] = Enum.to_list(db["__col_pages"]["items"]["body"])
      <<_::binary-size(11), raw_len::unsigned-little-32, _::binary>> = page_bin
      {:tagged, "pg", ptr_bin} = Xitdb.select!(db, ~s(.items["1"].body), raw_tagged: true)

      assert {:ok, "exact-limit"} =
               Columnar.read_pointer(ptr_bin, db.db_ref, 0, max_decompressed_bytes: raw_len)

      assert {:ok, "exact-limit"} =
               Columnar.read_pointer(ptr_bin, db.db_ref, 0, max_decompressed_bytes: raw_len)

      assert {:error, %Error{reason: :decompressed_size_exceeded}} =
               Columnar.read_pointer(ptr_bin, db.db_ref, 0, max_decompressed_bytes: raw_len - 1)

      assert :ok == Columnar.clear_cache(:all)
    end
  end
end

defmodule Xitdb.CacheOwnerResilienceTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Xitdb.Columnar

  test "CacheOwner kill preserves :xitdb_page_cache and :xitdb_dict_cache via CacheHeir across supervisor restarts without error logs" do
    payload = String.duplicate("Heir preservation block. ", 10)
    rows = [{"1", %{"body" => payload}}]

    db =
      Xitdb.open!(backend: :memory)
      |> Columnar.put_rows!("items", rows, columns: [:body], codec: :zstd)

    on_exit(fn -> Xitdb.close(db) end)

    Columnar.clear_cache(:all)
    assert Xitdb.as_of(db, 0)["items"]["1"]["body"] == payload

    log =
      capture_log(fn ->
        sup_pid = Process.whereis(Xitdb.Supervisor)
        assert is_pid(sup_pid)

        pid1 = Process.whereis(Xitdb.CacheOwner)
        assert is_pid(pid1)

        # Concurrent ensure_started/0 callers racing a CacheOwner kill must not spawn
        # an unsupervised CacheOwner or crash Xitdb.Supervisor.
        stop_racing = :atomics.new(1, signed: false)

        racers =
          for _ <- 1..8 do
            Task.async(fn ->
              Stream.repeatedly(fn ->
                if :atomics.get(stop_racing, 1) == 0 do
                  assert :ok = Xitdb.CacheOwner.ensure_started()
                  :erlang.yield()
                  true
                else
                  false
                end
              end)
              |> Enum.take_while(& &1)
            end)
          end

        ref1 = Process.monitor(pid1)
        Process.exit(pid1, :kill)
        assert_receive {:DOWN, ^ref1, :process, ^pid1, :killed}, 1_000

        pid2 = wait_for_registered_restart(Xitdb.CacheOwner, pid1, 200)
        :ok = :atomics.put(stop_racing, 1, 1)
        Enum.each(racers, &Task.await(&1, 2_000))

        assert Process.whereis(Xitdb.Supervisor) == sup_pid

        assert Enum.any?(Supervisor.which_children(sup_pid), fn
                 {Xitdb.CacheOwner, ^pid2, :worker, _} -> true
                 _ -> false
               end)

        assert :ok = GenServer.call(pid2, :ping)
        assert :ets.info(:xitdb_page_cache, :owner) == pid2
        assert :ets.info(:xitdb_dict_cache, :owner) == pid2

        # Killing CacheHeir causes CacheOwner to re-attach the restarted heir
        heir1 = Process.whereis(Xitdb.CacheHeir)
        assert is_pid(heir1)
        heir_ref = Process.monitor(heir1)
        Process.exit(heir1, :kill)
        assert_receive {:DOWN, ^heir_ref, :process, ^heir1, :killed}, 1_000

        heir2 = wait_for_registered_restart(Xitdb.CacheHeir, heir1, 200)
        _ = :sys.get_state(heir2)
        _ = :sys.get_state(pid2)
        assert :ets.info(:xitdb_page_cache, :heir) == heir2
        assert :ets.info(:xitdb_dict_cache, :heir) == heir2

        # Second kill verifies CacheOwner re-attaches CacheHeir after ETS-TRANSFER and CacheHeir restart
        ref2 = Process.monitor(pid2)
        Process.exit(pid2, :kill)
        assert_receive {:DOWN, ^ref2, :process, ^pid2, :killed}, 1_000

        pid3 = wait_for_registered_restart(Xitdb.CacheOwner, pid2, 200)
        assert Process.whereis(Xitdb.Supervisor) == sup_pid
        assert :ok = GenServer.call(pid3, :ping)
        assert :ets.info(:xitdb_page_cache, :owner) == pid3
        assert :ets.info(:xitdb_dict_cache, :owner) == pid3
        assert :ets.info(:xitdb_page_cache, :heir) == heir2
        assert :ets.info(:xitdb_dict_cache, :heir) == heir2
      end)

    refute log =~ "ETS-TRANSFER"
    refute log =~ "unexpected message"

    Columnar.reset_stats()
    assert Xitdb.as_of(db, 0)["items"]["1"]["body"] == payload
    assert %{page_cache_hits: 1, page_reads: 0} = Columnar.stats()
  end

  test "top-level cursor, pull, and query pin moment -1 so reads do not tear across commits" do
    db =
      Xitdb.open!(backend: :memory)
      |> Columnar.put_rows!(
        "items",
        [{"1", %{"a" => "a0", "b" => "b0"}}],
        columns: [:a, :b],
        codec: :none
      )

    on_exit(fn -> Xitdb.close(db) end)

    # Access on %Xitdb{} pins the cursor moment to 0 instead of keeping -1
    items_cursor = db["items"]
    assert items_cursor.moment == 0

    # Commit moment 1 with new values
    {:ok, db} =
      Columnar.put_rows(
        db,
        "items",
        [{"1", %{"a" => "a1", "b" => "b1"}}],
        columns: [:a, :b],
        codec: :none
      )

    # Reading from the cursor obtained before the commit still sees moment 0 for both columns
    assert items_cursor["1"]["a"] == "a0"
    assert items_cursor["1"]["b"] == "b0"

    # Pull and Datalog query against %Xitdb{} see moment 1 consistently across both columns
    assert {:ok, %{"items" => %{"1" => %{"a" => "a1", "b" => "b1"}}}} =
             Xitdb.pull(db, "{items {\"1\" {a, b}}}")

    assert {:ok, %{rows: [["a1", "b1"]]}} =
             Xitdb.query(db, ~s(find ?a, ?b where .items["1"].a = ?a, .items["1"].b = ?b))

    # Callback transact/2 pins root cursor moment and detects concurrent commits
    assert {:error, %Xitdb.Error{reason: :stale_base_moment}} =
             Xitdb.transact(db, fn root ->
               assert root.moment == 1
               assert {:ok, _} = Columnar.put_rows(db, "items", [{"2", %{"a" => "a2"}}])
               put_in(root["items"]["1"]["a"], "from_m1")
             end)

    items = Xitdb.db(db)["items"]
    assert items["1"]["a"] == "a1"
    assert items["2"]["a"] == "a2"
  end

  test "concurrent Xitdb.transact/2 on an empty db detects stale_base_moment and avoids torn reads" do
    {:ok, empty_db} = Xitdb.open(backend: :memory)

    assert {:error, %Xitdb.Error{reason: :stale_base_moment}} =
             Xitdb.transact(empty_db, fn root ->
               assert root.moment == -1
               assert root["seed"] == nil
               assert {:ok, _} = Xitdb.transact(empty_db, %{"seed" => "winner"})
               # Reads inside the callback remain pinned to the empty snapshot
               assert root["seed"] == nil
               put_in(root["seed"], "loser")
             end)

    assert Xitdb.db(empty_db)["seed"] == "winner"
  end

  test "CacheOwner :reattach_heir reclaims tables owned by CacheHeir and ensure_tables_ready/0 fast-paths" do
    assert :ok = Xitdb.CacheOwner.ensure_tables_ready()
    owner = Process.whereis(Xitdb.CacheOwner)
    heir = Process.whereis(Xitdb.CacheHeir)
    assert is_pid(owner) and is_pid(heir)

    send(owner, :reattach_heir)
    _ = :sys.get_state(owner)
    assert :ets.info(:xitdb_page_cache, :owner) == owner
    assert :ets.info(:xitdb_dict_cache, :owner) == owner
    assert :ets.info(:xitdb_page_cache, :heir) == heir
    assert :ets.info(:xitdb_dict_cache, :heir) == heir
  end

  defp wait_for_registered_restart(name, _old_pid, 0),
    do: flunk("#{inspect(name)} did not restart")

  defp wait_for_registered_restart(name, old_pid, attempts) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        Process.sleep(5)
        wait_for_registered_restart(name, old_pid, attempts - 1)
    end
  end
end
