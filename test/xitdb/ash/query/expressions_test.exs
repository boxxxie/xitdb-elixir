if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.ExpressionsTest do
    use ExUnit.Case, async: true

    alias Ash.Query.Aggregate
    alias Ash.Query.Calculation
    alias Ash.Query.Parent
    alias Xitdb.Ash.Query.Expressions

    defmodule Box do
      defstruct [:val]
    end

    test "find_in_current_scope?/2 traverses structs, lists, tuples, maps, and stops at Exists/Parent" do
      pred = &(&1 == :needle)
      assert Expressions.find_in_current_scope?(:needle, pred) == true
      assert Expressions.find_in_current_scope?(:other, pred) == false
      assert Expressions.find_in_current_scope?([1, {:a, %{k: %Box{val: :needle}}}], pred) == true
      assert Expressions.find_in_current_scope?(%{:needle => 1}, pred) == true

      # Does not descend into Exists or Parent
      ex = %Ash.Query.Exists{expr: :needle}
      par = %Parent{expr: :needle}
      assert Expressions.find_in_current_scope?(ex, pred) == false
      assert Expressions.find_in_current_scope?(par, pred) == false
      assert Expressions.find_in_current_scope?(ex, &match?(%Ash.Query.Exists{}, &1)) == true
    end

    test "map_current_scope/2 transforms nested containers and stops at Exists/Parent" do
      mapper = fn
        :old -> :new
        other -> other
      end

      assert Expressions.map_current_scope([:old, {:old, %{:old => %Box{val: :old}}}], mapper) ==
               [:new, {:new, %{:new => %Box{val: :new}}}]

      ex = %Ash.Query.Exists{expr: :old}
      par = %Parent{expr: :old}
      assert Expressions.map_current_scope(ex, mapper) == ex
      assert Expressions.map_current_scope(par, mapper) == par
    end

    test "filter_uses_parent?/1 and substitute_parent/4 handle nil, Ash.Filter, and Parent nodes" do
      assert Expressions.filter_uses_parent?(nil) == false
      assert Expressions.filter_uses_parent?(%Ash.Filter{expression: :plain}) == false

      par = %Parent{expr: 42}
      assert Expressions.filter_uses_parent?(%Ash.Filter{expression: [par]}) == true
      assert Expressions.substitute_parent(nil, %{}, nil, nil) == nil
      assert Expressions.substitute_parent([par, :keep], %{}, nil, nil) == [42, :keep]
    end

    test "context helpers put and extract actor and tenant across query, agg, and calc" do
      assert Expressions.put_actor_in_context(nil, nil) == %{}
      assert Expressions.put_actor_in_context(%{a: 1}, nil) == %{a: 1}

      ctx = Expressions.put_actor_in_context(nil, :alice)
      assert ctx.actor == :alice
      assert ctx.private.actor == :alice

      assert Expressions.get_in_query_context(%{context: %{private: %{actor: :bob}}}, :actor) ==
               :bob

      assert Expressions.get_in_query_context(%{context: %{actor: :carol}}, :actor) == :carol
      assert Expressions.get_in_query_context(%{context: %{}}, :actor) == nil

      assert Expressions.get_in_agg_context(%Aggregate{context: %{actor: :a}}, :actor) == :a
      assert Expressions.get_in_agg_context(%Aggregate{context: %{tenant: :t}}, :tenant) == :t
      assert Expressions.get_in_agg_context(%Aggregate{context: %{}}, :actor) == nil

      assert Expressions.get_in_calc_context(%Calculation{context: %{actor: :a}}, :actor) == :a
      assert Expressions.get_in_calc_context(%Calculation{context: %{tenant: :t}}, :tenant) == :t
      assert Expressions.get_in_calc_context(%Calculation{context: %{}}, :tenant) == nil
    end
  end
end
