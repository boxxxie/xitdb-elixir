defmodule Xitdb.CoreBoundaryTest do
  use ExUnit.Case, async: true

  test "select/3 and select!/3 on root cursors with binary, list, @0, and @-1 selectors" do
    db = Xitdb.open!(backend: :memory)
    on_exit(fn -> Xitdb.close(db) end)

    {:ok, db} = Xitdb.transact(db, %{"user" => %{"name" => "Alice", "age" => 30}})
    {:ok, db} = Xitdb.transact(db, %{"user" => %{"name" => "Bob", "age" => 31}})

    root_latest = Xitdb.db(db)
    root_m0 = Xitdb.as_of(db, 0)

    assert {:ok, "Bob"} = Xitdb.select(root_latest, "user[\"name\"]")
    assert {:ok, "Bob"} = Xitdb.select(root_latest, ["user", "name"])
    assert "Bob" = Xitdb.select!(root_latest, "user[\"name\"]")

    # @0 vs @-1 moment pinning boundary (m < 0 vs m <= 0)
    assert {:ok, "Alice"} = Xitdb.select(root_latest, "@0.user[\"name\"]")
    assert {:ok, "Bob"} = Xitdb.select(root_latest, "@-1.user[\"name\"]")
    assert {:ok, "Alice"} = Xitdb.select(root_m0, "user[\"name\"]")

    # Non-root cursor returns :non_root_cursor error
    user_cursor = root_latest["user"]
    assert {:error, %Xitdb.Error{reason: :non_root_cursor}} = Xitdb.select(user_cursor, "name")
  end

  test "pull/3 wildcard merge on latest (moment: -1) and pinned (moment: 0) root cursors" do
    db = Xitdb.open!(backend: :memory)
    on_exit(fn -> Xitdb.close(db) end)

    {:ok, db} =
      Xitdb.transact(db, %{
        "title" => "v1",
        "user" => %{"name" => "Alice", "secret" => "s1"}
      })

    {:ok, db} =
      Xitdb.transact(db, %{
        "title" => "v2",
        "user" => %{"name" => "Bob", "secret" => "s2"}
      })

    pattern = "{*, user { name }}"

    assert {:ok, %{"title" => "v2", "user" => %{"name" => "Bob"}}} =
             Xitdb.pull(Xitdb.db(db), pattern)

    assert {:ok, %{"title" => "v1", "user" => %{"name" => "Alice"}}} =
             Xitdb.pull(Xitdb.as_of(db, 0), pattern)
  end
end
