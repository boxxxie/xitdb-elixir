defmodule Xitdb.DSLTest do
  use ExUnit.Case, async: true

  describe "pull_pattern/1 macro expansion at runtime" do
    test "folds static patterns (ranges, stepped ranges, slices, nested tuples) and falls back for dynamic" do
      env = __ENV__

      {static_res, _} =
        Code.eval_quoted(
          quote do
            require Xitdb.DSL

            Xitdb.DSL.pull_pattern([
              :a,
              "b",
              c: 0..2,
              d: 0..2//1,
              e: {:slice, 1, 3},
              f: {0..1, [:x]}
            ])
          end,
          [],
          env
        )

      assert static_res == "{a, b, c[0..3], d[0..3], e[1..4], f[0..2]{x}}"

      # Dynamic element in list falls back to runtime Pull.compile!/1
      {dyn_res, _} =
        Code.eval_quoted(
          quote do
            require Xitdb.DSL
            field = :name
            Xitdb.DSL.pull_pattern([field, todos: 0..1])
          end,
          [],
          env
        )

      assert dyn_res == "{name, todos[0..2]}"

      # Non-list expression falls back to runtime Pull.compile!/1
      {non_list_res, _} =
        Code.eval_quoted(
          quote do
            require Xitdb.DSL
            pat = [:id]
            Xitdb.DSL.pull_pattern(pat)
          end,
          [],
          env
        )

      assert non_list_res == "{id}"

      # Negative int in static range triggers compile-time ArgumentError
      assert_raise ArgumentError, fn ->
        Code.eval_quoted(
          quote do
            require Xitdb.DSL
            Xitdb.DSL.pull_pattern(todos: -1..2)
          end,
          [],
          env
        )
      end
    end
  end

  describe "tx/2 and tx!/2 macro expansion at runtime" do
    test "raises ArgumentError when :do block is missing from options" do
      for fun <- [:tx, :tx!] do
        assert_raise ArgumentError, ~r/expected a :do block/, fn ->
          Code.eval_quoted(
            quote do
              require Xitdb.DSL
              Xitdb.DSL.unquote(fun)(db, doc: "missing do")
            end
          )
        end
      end
    end

    test "expands tx/2 and tx!/2 with :do block" do
      {:ok, db} = Xitdb.open(backend: :memory)

      try do
        {{:ok, db}, _} =
          Code.eval_string(
            """
            use Xitdb.DSL

            tx db, doc: "test" do
              put a, 1
            end
            """,
            db: db
          )

        assert Xitdb.db(db)["a"] == 1

        {db, _} =
          Code.eval_string(
            """
            use Xitdb.DSL

            tx! db do
              put b, 2
            end
            """,
            db: db
          )

        assert Xitdb.db(db)["b"] == 2
      after
        :ok = Xitdb.close(db)
      end
    end
  end

  describe "query/2,3 and query!/2,3 macro expansion at runtime" do
    test "supports both block form and string form" do
      {:ok, db} = Xitdb.open(backend: :memory)

      try do
        {:ok, db} = Xitdb.transact(db, %{"users" => %{"u1" => %{"name" => "Ada"}}})

        {{:ok, res1}, _} =
          Code.eval_string(
            """
            use Xitdb.DSL

            query db, from: users do
              find {name}
              where [e.name == name]
            end
            """,
            db: db
          )

        assert res1.rows == [["Ada"]]

        {res2, _} =
          Code.eval_string(
            """
            use Xitdb.DSL

            query! db, from: users do
              find {name}
              where [e.name == name]
            end
            """,
            db: db
          )

        assert res2.rows == [["Ada"]]

        {q_str, _} =
          Code.eval_string("""
          use Xitdb.DSL

          datalog do
            find {name}
            from users
            where [e.name == name]
          end
          """)

        {{:ok, res3}, _} =
          Code.eval_string(
            """
            use Xitdb.DSL
            query(db, q_str)
            """,
            db: db,
            q_str: q_str
          )

        assert res3.rows == [["Ada"]]

        {res4, _} =
          Code.eval_string(
            """
            use Xitdb.DSL
            query!(db, q_str, [])
            """,
            db: db,
            q_str: q_str
          )

        assert res4.rows == [["Ada"]]
      after
        :ok = Xitdb.close(db)
      end
    end
  end
end
