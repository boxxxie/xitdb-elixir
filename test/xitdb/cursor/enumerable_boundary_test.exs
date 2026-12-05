defmodule Xitdb.Cursor.EnumerableBoundaryTest do
  use ExUnit.Case, async: true

  alias Xitdb.Cursor

  setup do
    {:ok, db} = Xitdb.open(backend: :memory)

    {:ok, _} =
      Xitdb.transact(db, fn root ->
        root
        |> put_in(["items"], [10, 20, 30, 40])
        |> put_in(["tags"], Xitdb.hash_set(["alpha", "beta"]))
        |> put_in(["meta"], %{"a" => 1, "b" => 2})
      end)

    on_exit(fn -> Xitdb.close(db) end)
    %{db: db}
  end

  test "empty root cursor returns fast-path Enumerable results" do
    {:ok, empty_db} = Xitdb.open(backend: :memory)
    on_exit(fn -> Xitdb.close(empty_db) end)

    %Cursor{} = empty = Cursor.empty_root(empty_db.db_ref)
    assert Enumerable.count(empty) == {:ok, 0}
    assert Enumerable.member?(empty, "anything") == {:ok, false}
    assert {:ok, 0, slice_fun} = Enumerable.slice(empty)
    assert slice_fun.(0, 5, 1) == []
  end

  test "tx_mode cursor falls back to Enumerable reducer when any staged edit is present", %{
    db: db
  } do
    base = %{Xitdb.db(db)["items"] | tx_mode: true}
    assert {:ok, 4} = Enumerable.count(base)
    assert {:ok, 4, _fun} = Enumerable.slice(base)

    for {field, value} <- [
          {:staged_overrides, %{["x"] => 1}},
          {:deleted_paths, MapSet.new([["x"]])},
          {:staged_list_edits, %{["items"] => [{:append, 50}]}},
          {:fork_aliases, [{["a"], ["b"]}]}
        ] do
      staged = Map.put(base, field, value)
      assert Enumerable.count(staged) == {:error, Enumerable.Xitdb.Cursor}
      assert Enumerable.member?(staged, 10) == {:error, Enumerable.Xitdb.Cursor}
      assert Enumerable.slice(staged) == {:error, Enumerable.Xitdb.Cursor}
    end
  end

  test "member? handles sets, maps, non-binary candidates, and __tx keys", %{db: db} do
    snap = Xitdb.db(db)
    assert Enumerable.member?(snap, {"__tx", %{}}) == {:ok, false}
    assert Enumerable.member?(snap["tags"], "alpha") == {:ok, true}
    assert Enumerable.member?(snap["tags"], "missing") == {:ok, false}
    assert Enumerable.member?(snap["tags"], 123) == {:ok, false}

    tx_tags = %{snap["tags"] | tx_mode: true}
    assert Enumerable.member?(tx_tags, "alpha") == {:ok, true}
    assert Enumerable.member?(tx_tags, 123) == {:ok, false}

    assert Enumerable.member?(snap["meta"], {"a", 1}) == {:ok, true}
    assert Enumerable.member?(snap["meta"], {"a", 2}) == {:ok, false}
    assert Enumerable.member?(snap["meta"], {:non_binary, 1}) == {:ok, false}
  end

  test "pop_in on array_list handles single-element tail pop, out-of-bounds, and middle pop", %{
    db: db
  } do
    {:ok, _} =
      Xitdb.transact(db, fn root ->
        put_in(root, ["single"], [99])
      end)

    {:ok, _} =
      Xitdb.transact(db, fn root ->
        {popped, root} = pop_in(root, ["single", 0])
        assert popped == 99
        assert Enum.to_list(root["single"]) == []

        {oob_hi, root} = pop_in(root, ["items", 99])
        assert oob_hi == nil

        {oob_lo, root} = pop_in(root, ["items", -99])
        assert oob_lo == nil

        assert_raise ArgumentError, ~r/cannot pop middle index/, fn ->
          pop_in(root, ["items", 1])
        end

        root
      end)

    assert Enum.to_list(Xitdb.db(db)["single"]) == []
    assert {:ok, 4, slice_fun} = Enumerable.slice(Xitdb.db(db)["items"])
    assert slice_fun.(0, 0, 1) == []
    assert slice_fun.(0, 2, 2) == [10, 30]
  end
end
