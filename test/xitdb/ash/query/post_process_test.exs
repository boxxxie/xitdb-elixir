if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.PostProcessTest do
    use ExUnit.Case, async: true

    alias Ash.Query.Calculation
    alias Xitdb.Ash.Query.PostProcess

    defmodule Entry do
      use Ash.Resource, domain: nil

      attributes do
        integer_primary_key(:id)
        attribute(:group, :string, public?: true)
        attribute(:score, :integer, public?: true)
        attribute(:secret, :string, public?: true)
        attribute(:always_col, :string, public?: true, always_select?: true)
      end
    end

    test "cast_calculation_output/2 handles nil, untyped, valid cast, and invalid fallback" do
      int_calc = %Calculation{name: :c, type: Ash.Type.Integer, constraints: []}
      untyped = %Calculation{name: :c, type: nil}

      assert PostProcess.cast_calculation_output(int_calc, nil) == {:ok, nil}
      assert PostProcess.cast_calculation_output(untyped, "raw") == {:ok, "raw"}
      assert PostProcess.cast_calculation_output(int_calc, "42") == {:ok, 42}
      assert PostProcess.cast_calculation_output(int_calc, "not_an_int") == {:ok, "not_an_int"}
    end

    test "zip_calculation_values/3 and put_calculation_result/3 handle load, existing key, and calc-only" do
      r1 = %{id: 1, existing: nil}
      r2 = %{id: 2}

      loaded_calc = %Calculation{name: :c1, load: :c1}
      [res1] = PostProcess.zip_calculation_values([r1], loaded_calc, [10])
      assert res1.c1 == 10
      assert res1.calculations.c1 == 10

      existing_key_calc = %Calculation{name: :existing, load: nil}
      res_existing = PostProcess.put_calculation_result(r1, existing_key_calc, 20)
      assert res_existing.existing == 20
      assert res_existing.calculations.existing == 20

      calc_only = %Calculation{name: :virtual_c, load: nil}
      res_only = PostProcess.put_calculation_result(r2, calc_only, 30)
      refute Map.has_key?(res_only, :virtual_c)
      assert res_only.calculations.virtual_c == 30
    end

    test "order_and_slice/3 handles empty, sort, distinct, distinct_sort, offset, and limit" do
      assert PostProcess.order_and_slice([], %{}, Entry) == []

      recs = [
        %Entry{id: 1, group: "a", score: 10},
        %Entry{id: 2, group: "a", score: 30},
        %Entry{id: 3, group: "b", score: 20}
      ]

      base_q = %{
        domain: nil,
        tenant: nil,
        context: %{},
        sort: nil,
        distinct: nil,
        distinct_sort: nil,
        offset: nil,
        limit: nil
      }

      sorted = PostProcess.order_and_slice(recs, %{base_q | sort: [score: :desc]}, Entry)
      assert Enum.map(sorted, & &1.id) == [2, 3, 1]

      dist =
        PostProcess.order_and_slice(
          recs,
          %{base_q | sort: [score: :desc], distinct: [group: :asc]},
          Entry
        )

      assert Enum.map(dist, & &1.id) == [2, 3]

      dist_sorted =
        PostProcess.order_and_slice(
          recs,
          %{base_q | distinct: [group: :asc], distinct_sort: [score: :asc], sort: [id: :desc]},
          Entry
        )

      assert Enum.map(dist_sorted, & &1.id) == [3, 1]

      sliced =
        PostProcess.order_and_slice(
          recs,
          %{base_q | sort: [id: :asc], offset: 1, limit: 1},
          Entry
        )

      assert Enum.map(sliced, & &1.id) == [2]
    end

    test "project/4 masks unselected hydrated attributes while keeping pk and always_select?" do
      assert PostProcess.project([], %{select: [:group]}, Entry, :all) == []

      rec = %Entry{id: 1, group: "a", score: 10, secret: "s", always_col: "keep"}
      assert PostProcess.project([rec], %{select: nil}, Entry, :all) == [rec]

      [masked_all] = PostProcess.project([rec], %{select: [:group]}, Entry, :all)
      assert masked_all.id == 1
      assert masked_all.group == "a"
      assert masked_all.always_col == "keep"
      assert %Ash.NotLoaded{field: :score} = masked_all.score
      assert %Ash.NotLoaded{field: :secret} = masked_all.secret

      [masked_subset] =
        PostProcess.project([rec], %{select: [:group]}, Entry, MapSet.new([:id, :group, :score]))

      assert %Ash.NotLoaded{field: :score} = masked_subset.score
      assert masked_subset.secret == "s"
    end
  end
end
