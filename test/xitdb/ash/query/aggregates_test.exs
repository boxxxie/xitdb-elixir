if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.AggregatesTest do
    use ExUnit.Case, async: true

    alias Ash.Query.Aggregate
    alias Xitdb.Ash.Query.Aggregates

    defmodule Item do
      use Ash.Resource, domain: nil

      attributes do
        integer_primary_key(:id)
        attribute(:amount, :integer, public?: true)
        attribute(:price, :decimal, public?: true)
        attribute(:tag, :ci_string, public?: true)
      end
    end

    test "default_value/1 covers count, exists, list, and fallback" do
      assert Aggregates.default_value(%Aggregate{kind: :count}) == 0
      assert Aggregates.default_value(%Aggregate{kind: :exists}) == false
      assert Aggregates.default_value(%Aggregate{kind: :list, default_value: nil}) == []
      assert Aggregates.default_value(%Aggregate{kind: :list, default_value: [1]}) == [1]
      assert Aggregates.default_value(%Aggregate{kind: :sum, default_value: 42}) == 42
    end

    test "get_filter/1 and get_sort/1 extract query fields or return nil" do
      agg = %Aggregate{query: %{filter: :my_filter, sort: [id: :asc]}}
      assert Aggregates.get_filter(agg) == :my_filter
      assert Aggregates.get_sort(agg) == [id: :asc]
      assert Aggregates.get_filter(%Aggregate{query: nil}) == nil
      assert Aggregates.get_sort(%Aggregate{query: nil}) == nil
    end

    test "compute/3 handles count, exists, first, list with uniq? and include_nil?" do
      recs = [
        %{id: 1, amount: nil, tag: Ash.CiString.new("Alpha")},
        %{id: 2, amount: 10, tag: Ash.CiString.new("alpha")},
        %{id: 3, amount: 10, tag: Ash.CiString.new("Beta")}
      ]

      assert Aggregates.compute(recs, %Aggregate{kind: :count}, Item) == 3
      assert Aggregates.compute(recs, %Aggregate{kind: :count, field: :amount}, Item) == 2

      assert Aggregates.compute(recs, %Aggregate{kind: :count, field: :amount, uniq?: true}, Item) ==
               1

      assert Aggregates.compute(recs, %Aggregate{kind: :count, field: :tag, uniq?: true}, Item) ==
               2

      assert Aggregates.compute(recs, %Aggregate{kind: :exists}, Item) == true
      assert Aggregates.compute([], %Aggregate{kind: :exists}, Item) == false

      assert Aggregates.compute(recs, %Aggregate{kind: :first, field: :amount}, Item) == 10

      assert Aggregates.compute(
               recs,
               %Aggregate{kind: :first, field: :amount, include_nil?: true},
               Item
             ) == nil

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :first, field: :amount, default_value: -1},
               Item
             ) == -1

      assert Aggregates.compute(recs, %Aggregate{kind: :list, field: :amount}, Item) == [10, 10]

      assert Aggregates.compute(
               recs,
               %Aggregate{kind: :list, field: :amount, uniq?: true},
               Item
             ) == [10]

      assert Aggregates.compute(
               recs,
               %Aggregate{kind: :list, field: :amount, include_nil?: true},
               Item
             ) == [nil, 10, 10]

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :list, field: :amount, default_value: [:fallback]},
               Item
             ) == [:fallback]
    end

    test "compute/3 handles sum, min, max, avg for integers and Decimals" do
      recs = [
        %{id: 1, amount: 10, price: Decimal.new("1.50")},
        %{id: 2, amount: 20, price: Decimal.new("2.50")},
        %{id: 3, amount: 10, price: Decimal.new("1.50")}
      ]

      assert Aggregates.compute(recs, %Aggregate{kind: :sum, field: :amount}, Item) == 40

      assert Aggregates.compute(recs, %Aggregate{kind: :sum, field: :amount, uniq?: true}, Item) ==
               30

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :sum, field: :amount, default_value: 0},
               Item
             ) == 0

      assert Decimal.equal?(
               Aggregates.compute(recs, %Aggregate{kind: :sum, field: :price}, Item),
               Decimal.new("5.50")
             )

      assert Aggregates.compute(recs, %Aggregate{kind: :min, field: :amount}, Item) == 10
      assert Aggregates.compute(recs, %Aggregate{kind: :max, field: :amount}, Item) == 20

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :min, field: :amount, default_value: 0},
               Item
             ) == 0

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :max, field: :amount, default_value: 0},
               Item
             ) == 0

      assert Aggregates.compute(recs, %Aggregate{kind: :avg, field: :amount, uniq?: true}, Item) ==
               15.0

      assert Decimal.equal?(
               Aggregates.compute(recs, %Aggregate{kind: :avg, field: :price, uniq?: true}, Item),
               Decimal.new("2.00")
             )

      assert Aggregates.compute(
               [],
               %Aggregate{kind: :avg, field: :amount, default_value: nil},
               Item
             ) == nil
    end

    test "put_result/3, field_value/2, compare_values/2, and uniq_key/2 cover all types" do
      rec = %{id: 1, calculations: %{calc_f: 7}, aggregates: %{agg_f: 9}}
      assert Aggregates.field_value(rec, :id) == 1
      assert Aggregates.field_value(Map.put(rec, :id, %Ash.NotLoaded{}), :id) == nil
      assert Aggregates.field_value(rec, :calc_f) == 7
      assert Aggregates.field_value(rec, :agg_f) == 9
      assert Aggregates.field_value(rec, :missing) == nil

      with_load = Aggregates.put_result(%{id: 1}, %Aggregate{name: :c, load: :c}, 5)
      assert with_load.c == 5
      assert with_load.aggregates.c == 5

      no_load = Aggregates.put_result(%{id: 1}, %Aggregate{name: :c, load: nil}, 5)
      refute Map.has_key?(no_load, :c)
      assert no_load.aggregates.c == 5

      assert Aggregates.compare_values(Decimal.new(1), Decimal.new(2)) == :lt
      assert Aggregates.compare_values(~D[2026-01-01], ~D[2026-01-02]) == :lt
      assert Aggregates.compare_values(~T[10:00:00], ~T[09:00:00]) == :gt
      assert Aggregates.compare_values(~N[2026-01-01 00:00:00], ~N[2026-01-01 00:00:00]) == :eq

      assert Aggregates.compare_values(
               ~U[2026-01-01 00:00:00Z],
               ~U[2026-01-02 00:00:00Z]
             ) == :lt

      assert Aggregates.compare_values(Ash.CiString.new("a"), Ash.CiString.new("A")) == :eq
      assert Aggregates.compare_values(1, 2) == :lt
      assert Aggregates.compare_values(2, 1) == :gt
      assert Aggregates.compare_values(1, 1) == :eq

      assert Aggregates.uniq_key(nil, nil) == nil
      assert {:decimal, _} = Aggregates.uniq_key(Decimal.new("1.0"), nil)
      assert Aggregates.uniq_key(Ash.CiString.new("Hi"), nil) == {:ci_string, "hi"}
      assert Aggregates.uniq_key(42, nil) == 42
    end
  end
end
