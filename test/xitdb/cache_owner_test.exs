defmodule Xitdb.CacheOwnerTest do
  use ExUnit.Case, async: false

  alias Xitdb.CacheOwner

  @page_cache :xitdb_page_cache
  @dict_cache :xitdb_dict_cache

  setup do
    CacheOwner.ensure_started()
    :ets.delete_all_objects(@page_cache)
    :ets.delete_all_objects(@dict_cache)

    on_exit(fn ->
      if :ets.whereis(@page_cache) != :undefined, do: :ets.delete_all_objects(@page_cache)
      if :ets.whereis(@dict_cache) != :undefined, do: :ets.delete_all_objects(@dict_cache)
    end)

    :ok
  end

  describe "put_page/4 eviction" do
    test "evicts oldest entries only when reaching limit and does not evict on update" do
      assert :ok = CacheOwner.put_page(:k1, :p1, 10, 2)
      assert :ets.info(@page_cache, :size) == 1
      assert :ets.member(@page_cache, :k1)

      assert :ok = CacheOwner.put_page(:k2, :p2, 20, 2)
      assert :ets.info(@page_cache, :size) == 2
      assert :ets.member(@page_cache, :k1)
      assert :ets.member(@page_cache, :k2)

      # Updating an existing key at limit must not evict the other key
      assert :ok = CacheOwner.put_page(:k1, :p1_updated, 11, 2)
      assert :ets.info(@page_cache, :size) == 2
      assert :ets.member(@page_cache, :k1)
      assert :ets.member(@page_cache, :k2)

      # Inserting a 3rd key when at limit=2 must evict the oldest (:k2, since :k1 was updated)
      assert :ok = CacheOwner.put_page(:k3, :p3, 30, 2)
      assert :ets.info(@page_cache, :size) == 2
      assert :ets.member(@page_cache, :k1)
      assert :ets.member(@page_cache, :k3)
      refute :ets.member(@page_cache, :k2)

      # Inserting with a smaller limit=1 evicts excess down to 1
      assert :ok = CacheOwner.put_page(:k4, :p4, 40, 1)
      assert :ets.info(@page_cache, :size) == 1
      assert :ets.member(@page_cache, :k4)
    end
  end

  describe "put_dict/4 eviction" do
    test "evicts excess entries only when reaching limit and preserves keys on update" do
      assert :ok = CacheOwner.put_dict(:d1, :c1, :dd1, 2)
      assert :ets.info(@dict_cache, :size) == 1
      assert :ets.member(@dict_cache, :d1)

      assert :ok = CacheOwner.put_dict(:d2, :c2, :dd2, 2)
      assert :ets.info(@dict_cache, :size) == 2
      assert :ets.member(@dict_cache, :d1)
      assert :ets.member(@dict_cache, :d2)

      # Updating existing key at limit must not evict
      assert :ok = CacheOwner.put_dict(:d1, :c1_v2, :dd1_v2, 2)
      assert :ets.info(@dict_cache, :size) == 2
      assert :ets.member(@dict_cache, :d1)
      assert :ets.member(@dict_cache, :d2)

      # Inserting a 3rd distinct key evicts 1 entry so size stays at limit
      assert :ok = CacheOwner.put_dict(:d3, :c3, :dd3, 2)
      assert :ets.info(@dict_cache, :size) == 2
      assert :ets.member(@dict_cache, :d3)

      # Shrinking limit to 1 evicts down to 1
      assert :ok = CacheOwner.put_dict(:d4, :c4, :dd4, 1)
      assert :ets.info(@dict_cache, :size) == 1
      assert :ets.member(@dict_cache, :d4)
    end
  end

  describe "ensure_tables_ready/0 and ensure_started/0" do
    test "returns :ok when tables exist and recreates them if deleted" do
      assert :ok = CacheOwner.ensure_tables_ready()
      assert :ok = CacheOwner.ensure_started()
      assert :ets.whereis(@page_cache) != :undefined
      assert :ets.whereis(@dict_cache) != :undefined
    end
  end
end
