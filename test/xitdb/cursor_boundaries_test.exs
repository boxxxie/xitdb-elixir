defmodule Xitdb.CursorBoundariesTest do
  use ExUnit.Case, async: true

  alias Xitdb.Cursor

  test "staged reads/writes/pops on counted_map and sorted_map canonicalize override selectors" do
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db} =
        Xitdb.transact(db, %{
          "cm" => Xitdb.counted_map(%{"a" => 1, "b" => 2}),
          "sm" => Xitdb.sorted_map(%{"x" => 10, "y" => 20})
        })

      {:ok, db} =
        Xitdb.transact(db, fn root ->
          root = put_in(root["cm"]["a"], 100)
          assert root["cm"]["a"] == 100
          assert root["cm"]["b"] == 2

          root = put_in(root["sm"]["x"], 99)
          assert root["sm"]["x"] == 99

          {popped, root} = pop_in(root["sm"]["y"])
          assert popped == 20
          assert root["sm"]["y"] == nil

          root
        end)

      snap = Xitdb.db(db)
      assert %Cursor{} = snap
      assert snap["cm"]["a"] == 100
      assert snap["sm"]["x"] == 99
      assert snap["sm"]["y"] == nil
    after
      :ok = Xitdb.close(db)
    end
  end

  test "Enumerable and Access handle empty/non-empty collections, bounds, and membership" do
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db} =
        Xitdb.transact(db, %{
          "arr" => [10, 20, 30],
          "empty_arr" => [],
          "ll" => Xitdb.linked_list(["p", "q"]),
          "hs" => Xitdb.hash_set(["m1", "m2"]),
          "cs" => Xitdb.counted_set(["c1"]),
          "ss" => Xitdb.sorted_set(["s1", "s2"])
        })

      snap = Xitdb.db(db)

      assert Enum.count(snap["arr"]) == 3
      assert Enum.count(snap["empty_arr"]) == 0
      assert Enum.slice(snap["arr"], 1, 2) == [20, 30]
      assert Enum.slice(snap["arr"], 5, 2) == []
      assert Enum.member?(snap["arr"], 20)
      refute Enum.member?(snap["arr"], 999)

      assert snap["arr"][0] == 10
      assert snap["arr"][-1] == 30
      assert snap["arr"][99] == nil

      assert Enum.to_list(snap["ll"]) == ["p", "q"]
      assert Enum.member?(snap["hs"], "m1")
      refute Enum.member?(snap["hs"], "missing")
      assert Enum.count(snap["cs"]) == 1
      assert Enum.member?(snap["cs"], "c1")
      assert Enum.member?(snap["ss"], "s2")
      refute Enum.member?(snap["ss"], "missing")
    after
      :ok = Xitdb.close(db)
    end
  end

  test "tx_mode staged edits on counted_map/sorted_map, Enum.member? with overrides/deletes, and list overlay index bounds" do
    {:ok, db} = Xitdb.open(backend: :memory)

    try do
      {:ok, db} =
        Xitdb.transact(db, %{
          "cm" => Xitdb.counted_map(%{"a" => "v1"}),
          "sm" => Xitdb.sorted_map(%{"b" => "v1"}),
          "m" => %{"k" => "v1"},
          "arr" => [%{"x" => 10}, %{"x" => 20}]
        })

      {:ok, db} =
        Xitdb.transact(db, fn root ->
          # Clean tx_mode cursor (no staged edits yet) uses fast-path Enum.member?
          assert Enum.member?(root["m"], {"k", "v1"})

          # Staging edits inside counted_map (#) and sorted_map ($) canonicalizes override selectors (kills L2658)
          root = put_in(root["cm"]["a"], "v2")
          root = put_in(root["sm"]["b"], "v2")
          assert root["cm"]["a"] == "v2"
          assert root["sm"]["b"] == "v2"

          # Enum.member? with staged_overrides non-empty (kills L2769)
          root = put_in(root["m"]["k"], "v2")
          assert Enum.member?(root["m"], {"k", "v2"})
          refute Enum.member?(root["m"], {"k", "v1"})

          # Enum.member? with deleted_paths non-empty (kills L2770)
          {popped, root_del} = pop_in(root["m"]["k"])
          assert popped == "v2"
          refute Enum.member?(root_del["m"], {"k", "v2"})

          # List overlay index bounds: idx == 0, idx == 1, idx == -1, idx == 5 (kills L2246)
          root = put_in(root["arr"], [%{"x" => 100}, %{"x" => 200}])
          assert root["arr"][0]["x"] == 100
          assert root["arr"][1]["x"] == 200
          assert root["arr"][-1]["x"] == 200
          assert root["arr"][-5] == nil
          assert root["arr"][5] == nil

          root
        end)

      snap = Xitdb.db(db)
      assert snap["cm"]["a"] == "v2"
      assert snap["sm"]["b"] == "v2"
      assert snap["m"]["k"] == "v2"
      assert snap["arr"][0]["x"] == 100
    after
      :ok = Xitdb.close(db)
    end
  end
end
