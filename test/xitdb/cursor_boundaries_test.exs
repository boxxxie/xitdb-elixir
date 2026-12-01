defmodule Xitdb.CursorBoundariesTest do
  use ExUnit.Case, async: true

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
end
