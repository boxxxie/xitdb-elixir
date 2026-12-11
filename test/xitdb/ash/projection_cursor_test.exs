if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.ProjectionCursorTest do
    use ExUnit.Case, async: true

    alias Xitdb.Ash.ProjectionCursor

    test "fetch/2, read/2, stamp_on_db/3, and next_caught_up_moment/4 track durable cursor progression" do
      {:ok, db} = Xitdb.open(backend: :memory)
      assert ProjectionCursor.fetch(db) == :error
      assert ProjectionCursor.read(db) == 0
      assert ProjectionCursor.read(nil) == 0
      # Empty DB (0 moments) must never claim moment 0 is caught up
      assert ProjectionCursor.next_caught_up_moment(db, 0, 0) == nil

      # Moment 0 committed without persisted cursor must not claim caught up
      {:ok, db} = Xitdb.transact_ops(db, [{:put, ["items", "0"], "init"}])
      assert ProjectionCursor.fetch(db) == :error
      assert ProjectionCursor.next_caught_up_moment(db, 0, 0) == nil

      {:ok, db} = Xitdb.transact_ops(db, [{:put, ["items", "1"], "a"}])
      m1 = Xitdb.moment_count(db) - 1
      assert m1 == 1
      assert ProjectionCursor.read(db) == 0
      assert ProjectionCursor.next_caught_up_moment(db, m1, m1) == nil

      {:ok, db} = ProjectionCursor.stamp_on_db(db, :self_commit, instant: 1_700_000_000_000)
      m2 = Xitdb.moment_count(db) - 1
      assert m2 == m1 + 1
      assert ProjectionCursor.fetch(db) == {:ok, m2}
      assert ProjectionCursor.read(db) == m2
      assert ProjectionCursor.next_caught_up_moment(db, m2, m2) == m2 + 1
      assert ProjectionCursor.next_caught_up_moment(db, m2, m2 - 1) == nil
      assert ProjectionCursor.next_caught_up_moment(db, m2 + 5, m2 + 5) == nil

      # Negative guard boundary checks
      assert_raise FunctionClauseError, fn ->
        apply(ProjectionCursor, :next_caught_up_moment, [db, -1, 0])
      end

      assert_raise FunctionClauseError, fn ->
        apply(ProjectionCursor, :next_caught_up_moment, [db, "0", 0])
      end

      assert_raise FunctionClauseError, fn ->
        apply(ProjectionCursor, :next_caught_up_moment, [db, 0, "0"])
      end

      # Custom path support & base_moment forwarding
      {:ok, db} =
        ProjectionCursor.stamp_on_db(db, 42,
          path: ["meta", "custom_cursor"],
          base_moment: m2
        )

      assert ProjectionCursor.fetch(db, ["meta", "custom_cursor"]) == {:ok, 42}
      assert ProjectionCursor.read(db, ["meta", "custom_cursor"]) == 42
    end

    test "next_caught_up_moment/4 returns 1 at moment 0 only when cursor 0 is explicitly persisted" do
      {:ok, db} = Xitdb.open(backend: :memory)
      {:ok, db} = ProjectionCursor.stamp_on_db(db, 0)
      assert Xitdb.moment_count(db) == 1
      assert ProjectionCursor.fetch(db) == {:ok, 0}
      assert ProjectionCursor.next_caught_up_moment(db, 0, 0) == 1
    end
  end
end
