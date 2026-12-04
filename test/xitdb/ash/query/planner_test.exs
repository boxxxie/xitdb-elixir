if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.Query.PlannerTest do
    use ExUnit.Case, async: true

    require Ash.Query
    import Ash.Expr

    alias Xitdb.Ash.Query
    alias Xitdb.Ash.Query.Planner
    alias Xitdb.Ash.Query.Planner.Plan
    alias Xitdb.Ash.Store
    alias Xitdb.Ash.TestSandbox

    defmodule PlannerStore do
      use Xitdb.Ash.Store
    end

    defmodule DynamicCalc do
      use Ash.Resource.Calculation

      @impl true
      def load(_query, _opts, _context), do: [:label]

      @impl true
      def calculate(records, _opts, _context) do
        Enum.map(records, fn r -> "dyn:#{r.label}" end)
      end
    end

    defmodule ExprCalc do
      use Ash.Resource.Calculation

      @impl true
      def expression(_opts, _context), do: expr(score * 2)
    end

    defmodule Board do
      use Ash.Resource,
        domain: Xitdb.Ash.Query.PlannerTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PlannerStore
        collection :pl_boards
        index([:status])
        index([:score])
        index([:category, :priority])
        index([:region, :category, :priority])
      end

      attributes do
        attribute(:id, :integer,
          primary_key?: true,
          allow_nil?: false,
          generated?: true,
          writable?: true,
          public?: true
        )

        attribute(:slug, :string, allow_nil?: false, public?: true)
        attribute(:status, :atom, default: :active, public?: true)
        attribute(:score, :integer, default: 0, public?: true)
        attribute(:region, :string, default: "us", public?: true)
        attribute(:category, :string, default: "general", public?: true)
        attribute(:priority, :integer, default: 0, public?: true)
        attribute(:label, :string, public?: true)
        attribute(:notes, :string, public?: true)
        attribute(:always_col, :string, default: "kept", always_select?: true, public?: true)
      end

      identities do
        identity(:unique_slug, [:slug])

        identity :conditional_label, [:label] do
          where expr(status == :active)
        end
      end

      calculations do
        calculate(:double_score, :integer, expr(score * 2))
        calculate(:quad_score, :integer, expr(double_score * 2))
        calculate(:expr_mod_score, :integer, ExprCalc)
        calculate(:dyn_label, :string, DynamicCalc)
      end

      actions do
        defaults([:read, :destroy])

        create :create do
          primary?(true)
          accept([:id, :slug, :status, :score, :region, :category, :priority, :label, :notes])
        end
      end
    end

    defmodule Card do
      use Ash.Resource,
        domain: Xitdb.Ash.Query.PlannerTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PlannerStore
        collection :pl_cards
        nested_in(:pl_boards, foreign_key: :board_id, path: :cards, cardinality: :many)
        index([:state])
      end

      attributes do
        attribute(:id, :integer,
          primary_key?: true,
          allow_nil?: false,
          generated?: true,
          writable?: true,
          public?: true
        )

        attribute(:board_id, :integer, allow_nil?: false, public?: true)
        attribute(:state, :atom, default: :open, public?: true)
        attribute(:title, :string, public?: true)
      end

      relationships do
        belongs_to :board, Board do
          source_attribute(:board_id)
          destination_attribute(:id)
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end
      end

      actions do
        defaults([:read, :destroy])

        create :create do
          primary?(true)
          accept([:id, :board_id, :state, :title])
        end
      end
    end

    defmodule Domain do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource(Board)
        resource(Card)
      end
    end

    setup_all do
      TestSandbox.init()
      {:ok, pid} = Store.start_link(name: PlannerStore, path: :memory, domains: [Domain])

      on_exit(fn ->
        if Process.alive?(pid) do
          try do
            GenServer.stop(pid, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      :ok
    end

    setup do
      :ok = TestSandbox.checkout([PlannerStore])
      :ok
    end

    defp build_dl_query(ash_query) do
      resource = ash_query.resource
      dl = %Query{resource: resource, domain: Domain, tenant: ash_query.tenant}

      dl =
        if ash_query.filter do
          {:ok, q} = Query.filter(dl, ash_query.filter, resource)
          q
        else
          dl
        end

      dl =
        if ash_query.sort != [] do
          {:ok, q} = Query.sort(dl, ash_query.sort, resource)
          q
        else
          dl
        end

      dl =
        if ash_query.distinct != [] do
          {:ok, q} = Query.distinct(dl, ash_query.distinct, resource)
          q
        else
          dl
        end

      dl =
        if ash_query.select do
          {:ok, q} = Query.select(dl, ash_query.select, resource)
          q
        else
          dl
        end

      calcs = Map.values(ash_query.calculations)
      {:ok, dl} = Query.add_calculations(dl, calcs, resource)
      aggs = Map.values(ash_query.aggregates)
      {:ok, dl} = Query.add_aggregates(dl, aggs, resource)
      dl
    end

    describe "Planner.plan/2 Stage 1 strategy selection" do
      test "selects :empty for stub_empty, false filter, and contradictory eq/range predicates" do
        stub_q = %Query{resource: Board, context: %{__stub_empty__: true}}
        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(stub_q, Board)

        false_q = %Query{resource: Board, filter: %Ash.Filter{resource: Board, expression: false}}
        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(false_q, Board)

        eq_contra =
          Board
          |> Ash.Query.filter(id == 1 and id == 2)
          |> build_dl_query()

        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(eq_contra, Board)

        empty_in =
          Board
          |> Ash.Query.filter(id in [])
          |> build_dl_query()

        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(empty_in, Board)

        range_contra_1 =
          Board
          |> Ash.Query.filter(score > 10 and score <= 10)
          |> build_dl_query()

        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(range_contra_1, Board)

        range_contra_2 =
          Board
          |> Ash.Query.filter(score >= 10 and score < 10)
          |> build_dl_query()

        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(range_contra_2, Board)

        range_contra_3 =
          Board
          |> Ash.Query.filter(score > 20 and score < 10)
          |> build_dl_query()

        assert %Plan{strategy: :empty, narrowing: :empty} = Planner.plan(range_contra_3, Board)
      end

      test "selects :pk for primary key equality, flipped equality, and `in` enumerables" do
        q1 = Board |> Ash.Query.filter(id == 42 and slug == "x") |> build_dl_query()
        assert %Plan{strategy: :pk, narrowing: {:pk, [42]}} = Planner.plan(q1, Board)

        q2 = Board |> Ash.Query.filter(42 == id) |> build_dl_query()
        assert %Plan{strategy: :pk, narrowing: {:pk, [42]}} = Planner.plan(q2, Board)

        q3 = Board |> Ash.Query.filter(id in [1, 2, 1]) |> build_dl_query()
        assert %Plan{strategy: :pk, narrowing: {:pk, [1, 2]}} = Planner.plan(q3, Board)

        q4 = Board |> Ash.Query.filter(id in ^MapSet.new([5, 6])) |> build_dl_query()
        assert %Plan{strategy: :pk, narrowing: {:pk, vals}} = Planner.plan(q4, Board)
        assert Enum.sort(vals) == [5, 6]

        q5 = Board |> Ash.Query.filter(id in ^(1..3)) |> build_dl_query()
        assert %Plan{strategy: :pk, narrowing: {:pk, [1, 2, 3]}} = Planner.plan(q5, Board)
      end

      test "selects :identity for unconditional unique identity and skips conditional identities" do
        q_id = Board |> Ash.Query.filter(slug == "alpha") |> build_dl_query()

        assert %Plan{
                 strategy: :identity,
                 narrowing: {:identity, %{name: :unique_slug}, %{slug: "alpha"}, nil}
               } = Planner.plan(q_id, Board)

        # Multi-value `in` does not use single-key unique identity lookup
        q_in = Board |> Ash.Query.filter(slug in ["a", "b"]) |> build_dl_query()
        assert %Plan{strategy: :full_scan, narrowing: :full_scan} = Planner.plan(q_in, Board)

        # Conditional identity (with `where:`) is not used for unconditional identity narrowing
        q_cond = Board |> Ash.Query.filter(label == "special") |> build_dl_query()
        assert %Plan{strategy: :full_scan, narrowing: :full_scan} = Planner.plan(q_cond, Board)
      end

      test "selects :nested_fk with optional secondary index intersection" do
        q_only = Card |> Ash.Query.filter(board_id == 7) |> build_dl_query()

        assert %Plan{
                 strategy: :nested_fk,
                 narrowing: {:nested_fk, :board_id, [7], []}
               } = Planner.plan(q_only, Card)

        q_both =
          Card
          |> Ash.Query.filter(board_id == 7 and state == :open)
          |> build_dl_query()

        assert %Plan{
                 strategy: :nested_fk,
                 narrowing: {:nested_fk, :board_id, [7], [{:eq, %{fields: [:state]}, [[:open]]}]}
               } = Planner.plan(q_both, Card)
      end

      test "selects :secondary_index for single-field, range tightening, and composite prefix ops" do
        # Single-field equality + IN
        q_eq = Board |> Ash.Query.filter(status in [:active, :paused]) |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index, [{:eq, %{fields: [:status]}, [[:active], [:paused]]}]}
               } = Planner.plan(q_eq, Board)

        # Range tightening: exclusive beats inclusive at same bound, higher min / lower max win
        q_range =
          Board
          |> Ash.Query.filter(
            score >= 5 and score > 5 and score >= 10 and score <= 50 and score < 50 and
              score <= 40
          )
          |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index,
                    [
                      {:range, %{fields: [:score]},
                       [%{min: {:inclusive, 10}, max: {:inclusive, 40}}]}
                    ]}
               } = Planner.plan(q_range, Board)

        # Flipped range operators (10 < score and 40 >= score)
        q_flipped =
          Board
          |> Ash.Query.filter(10 < score and 40 >= score)
          |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index,
                    [
                      {:range, %{fields: [:score]},
                       [%{min: {:exclusive, 10}, max: {:inclusive, 40}}]}
                    ]}
               } = Planner.plan(q_flipped, Board)

        # Composite full equality
        q_comp_eq =
          Board
          |> Ash.Query.filter(category == "ops" and priority == 2)
          |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index, [{:eq, %{fields: [:category, :priority]}, [["ops", 2]]}]}
               } = Planner.plan(q_comp_eq, Board)

        # Composite prefix + IN on last field
        q_comp_in =
          Board
          |> Ash.Query.filter(category == "ops" and priority in [1, 3])
          |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index,
                    [{:eq, %{fields: [:category, :priority]}, [["ops", 1], ["ops", 3]]}]}
               } = Planner.plan(q_comp_in, Board)

        # Composite prefix + range on second field
        q_comp_range =
          Board
          |> Ash.Query.filter(category == "ops" and priority >= 5)
          |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index,
                    [
                      {:range, %{fields: [:category, :priority]},
                       [%{prefix: ["ops"], min: {:inclusive, 5}, max: :unbounded}]}
                    ]}
               } = Planner.plan(q_comp_range, Board)

        # 3-field composite: prefix + IN on middle field
        q_comp_mid =
          Board
          |> Ash.Query.filter(region == "eu" and category in ["a", "b"])
          |> build_dl_query()

        assert %Plan{strategy: :secondary_index, narrowing: {:secondary_index, ops}} =
                 Planner.plan(q_comp_mid, Board)

        assert Enum.any?(ops, fn
                 {:range, %{fields: [:region, :category, :priority]},
                  [
                    %{prefix: ["eu", "a"], min: :unbounded, max: :unbounded},
                    %{prefix: ["eu", "b"], min: :unbounded, max: :unbounded}
                  ]} ->
                   true

                 _ ->
                   false
               end)

        # Prefix-only scan
        q_prefix_only = Board |> Ash.Query.filter(region == "eu") |> build_dl_query()

        assert %Plan{
                 strategy: :secondary_index,
                 narrowing:
                   {:secondary_index,
                    [
                      {:range, %{fields: [:region, :category, :priority]},
                       [%{prefix: ["eu"], min: :unbounded, max: :unbounded}]}
                    ]}
               } = Planner.plan(q_prefix_only, Board)
      end

      test "selects :full_scan when no filter or non-indexable predicates" do
        q_none = Board |> Ash.Query.new() |> build_dl_query()
        assert %Plan{strategy: :full_scan, narrowing: :full_scan} = Planner.plan(q_none, Board)

        q_unindexed = Board |> Ash.Query.filter(notes == "hello") |> build_dl_query()

        assert %Plan{strategy: :full_scan, narrowing: :full_scan} =
                 Planner.plan(q_unindexed, Board)
      end
    end

    describe "Planner.plan/2 Stage 2 hydration dependency expansion" do
      test "narrows hydrated attributes for select + filter + sort + expression calculations" do
        q_all = Board |> Ash.Query.new() |> build_dl_query()
        assert Planner.plan(q_all, Board).hydration_attrs == :all

        q_sel =
          Board
          |> Ash.Query.select([:label])
          |> Ash.Query.filter(status == :active)
          |> Ash.Query.sort(priority: :desc)
          |> build_dl_query()

        attrs = Planner.plan(q_sel, Board).hydration_attrs
        assert %MapSet{} = attrs
        assert MapSet.member?(attrs, :id)
        assert MapSet.member?(attrs, :label)
        assert MapSet.member?(attrs, :always_col)
        assert MapSet.member?(attrs, :status)
        assert MapSet.member?(attrs, :priority)
        refute MapSet.member?(attrs, :notes)
        refute MapSet.member?(attrs, :region)

        # Nested expression calculation expands transitive deps (:quad_score -> :double_score -> :score)
        q_calc =
          Board
          |> Ash.Query.select([:id])
          |> Ash.Query.load([:quad_score])
          |> build_dl_query()

        calc_attrs = Planner.plan(q_calc, Board).hydration_attrs
        assert %MapSet{} = calc_attrs
        assert MapSet.member?(calc_attrs, :score)
        refute MapSet.member?(calc_attrs, :notes)

        # Module calculation with expression/2 expands its refs
        q_mod_expr =
          Board
          |> Ash.Query.select([:id])
          |> Ash.Query.load([:expr_mod_score])
          |> build_dl_query()

        mod_expr_attrs = Planner.plan(q_mod_expr, Board).hydration_attrs
        assert %MapSet{} = mod_expr_attrs
        assert MapSet.member?(mod_expr_attrs, :score)

        # Non-expression module calculation falls back safely to :all
        q_dyn =
          Board
          |> Ash.Query.select([:id])
          |> Ash.Query.load([:dyn_label])
          |> build_dl_query()

        assert Planner.plan(q_dyn, Board).hydration_attrs == :all
      end
    end

    describe "Query.execute_with_stats/3 strategy and prefilter contract" do
      test "reports accurate strategy, candidate_count, hydrated_count, prefiltered_count, and result_count" do
        b1 =
          Ash.create!(
            Board,
            %{
              id: 1,
              slug: "b-1",
              status: :active,
              score: 10,
              category: "eng",
              priority: 1,
              label: "A",
              notes: "drop"
            },
            domain: Domain
          )

        b2 =
          Ash.create!(
            Board,
            %{
              id: 2,
              slug: "b-2",
              status: :active,
              score: 25,
              category: "eng",
              priority: 2,
              label: "B",
              notes: "keep"
            },
            domain: Domain
          )

        _b3 =
          Ash.create!(
            Board,
            %{
              id: 3,
              slug: "b-3",
              status: :paused,
              score: 50,
              category: "ops",
              priority: 3,
              label: "C",
              notes: "keep"
            },
            domain: Domain
          )

        _b4 =
          Ash.create!(
            Board,
            %{
              id: 4,
              slug: "b-4",
              status: :active,
              score: 5,
              category: "eng",
              priority: 4,
              label: "D",
              notes: "keep"
            },
            domain: Domain
          )

        Ash.create!(Card, %{id: 10, board_id: b1.id, state: :open, title: "C1"}, domain: Domain)
        Ash.create!(Card, %{id: 11, board_id: b1.id, state: :done, title: "C2"}, domain: Domain)
        Ash.create!(Card, %{id: 12, board_id: b2.id, state: :open, title: "C3"}, domain: Domain)

        db = PlannerStore.current_db()

        # 1. Indexed query with unindexed pure + derived filter (Stage 3 drops b1 before Stage 4 drops b4)
        q_derived =
          Board
          |> Ash.Query.filter(status == :active and notes == "keep" and double_score >= 40)
          |> build_dl_query()

        assert {:ok, [%{id: 2}], stats_derived} = Query.execute_with_stats(db, q_derived, Board)
        assert stats_derived.narrowing_strategy == :secondary_index
        assert stats_derived.candidate_count == 3
        assert stats_derived.hydrated_count == 3
        assert stats_derived.prefiltered_count == 2
        assert stats_derived.result_count == 1

        # 2. Nested query with child secondary index intersection
        q_nested =
          Card
          |> Ash.Query.filter(board_id == ^b1.id and state == :open)
          |> build_dl_query()

        assert {:ok, [%{id: 10}], stats_nested} = Query.execute_with_stats(db, q_nested, Card)
        assert stats_nested.narrowing_strategy == :nested_fk
        assert stats_nested.candidate_count == 1
        assert stats_nested.hydrated_count == 1
        assert stats_nested.prefiltered_count == 1
        assert stats_nested.result_count == 1

        # 3. Empty/contradictory filter short-circuits with 0 candidates
        q_empty =
          Board
          |> Ash.Query.filter(score > 20 and score < 10)
          |> build_dl_query()

        assert {:ok, [], stats_empty} = Query.execute_with_stats(db, q_empty, Board)
        assert stats_empty.narrowing_strategy == :empty
        assert stats_empty.candidate_count == 0
        assert stats_empty.hydrated_count == 0
        assert stats_empty.prefiltered_count == 0
        assert stats_empty.result_count == 0
      end
    end

    defmodule SelectOnlyCalc do
      use Ash.Resource.Calculation

      def select(_query, _opts, _context), do: [:notes]

      @impl true
      def expression(_opts, _context), do: %Ash.Query.Ref{relationship_path: [], attribute: :id}

      @impl true
      def calculate(records, _opts, _context), do: Enum.map(records, & &1.notes)
    end

    defmodule LoadOnlyCalc do
      use Ash.Resource.Calculation

      @impl true
      def load(_query, _opts, _context), do: [:label]

      @impl true
      def expression(_opts, _context), do: %Ash.Query.Ref{relationship_path: [], attribute: :id}

      @impl true
      def calculate(records, _opts, _context), do: Enum.map(records, & &1.label)
    end

    describe "planner helper & hydration edge cases" do
      test "extract_top_level_conjuncts handles nil and Ash.Filter structs" do
        assert Planner.extract_top_level_conjuncts(nil) == []

        q = Board |> Ash.Query.filter(status == :active and score > 5)
        conjuncts = Planner.extract_top_level_conjuncts(q.filter)
        assert length(conjuncts) == 2
      end

      test "collect_expr_ref_names handles nil, Ash.Filter, atom refs, relationship refs, and aggregates" do
        base = MapSet.new([:id])
        assert Planner.collect_expr_ref_names(base, nil) == base

        q = Board |> Ash.Query.filter(status == :active)
        from_filter = Planner.collect_expr_ref_names(base, q.filter)
        assert MapSet.member?(from_filter, :status)

        local_ref = %Ash.Query.Ref{relationship_path: [], attribute: :score}
        rel_ref = %Ash.Query.Ref{relationship_path: [:cards], attribute: :title}

        agg_ref = %Ash.Query.Ref{
          relationship_path: [],
          attribute: %Ash.Query.Aggregate{name: :card_count, load: :label}
        }

        assert MapSet.member?(Planner.collect_expr_ref_names(base, local_ref), :score)
        refute MapSet.member?(Planner.collect_expr_ref_names(base, rel_ref), :title)

        agg_names = Planner.collect_expr_ref_names(base, agg_ref)
        assert MapSet.member?(agg_names, :card_count)
        assert MapSet.member?(agg_names, :label)
      end

      test "collect_sort_or_distinct_names handles nil, Aggregate keys, and unknown keys" do
        base = MapSet.new([:id])
        assert Planner.collect_sort_or_distinct_names(base, nil) == base

        agg = %Ash.Query.Aggregate{name: :card_count, load: :notes}
        names = Planner.collect_sort_or_distinct_names(base, [{agg, :desc}, {123, :asc}])
        assert MapSet.member?(names, :card_count)
        assert MapSet.member?(names, :notes)
        refute MapSet.member?(names, 123)
      end

      test "required_hydration_attrs returns :all when sort or calc expr references an Aggregate" do
        agg = %Ash.Query.Aggregate{name: :card_count, load: :id}

        sort_query = %Query{
          resource: Board,
          select: [:id],
          sort: [{agg, :desc}]
        }

        assert Planner.plan(sort_query, Board).hydration_attrs == :all

        calc_with_agg_expr = %Ash.Query.Calculation{
          name: :agg_calc,
          module: Ash.Resource.Calculation.Expression,
          opts: [expr: %Ash.Query.Ref{relationship_path: [], attribute: agg}],
          context: %{}
        }

        filter_agg_query = %Query{
          resource: Board,
          select: [:id],
          filter: %Ash.Query.Ref{relationship_path: [], attribute: calc_with_agg_expr}
        }

        assert Planner.plan(filter_agg_query, Board).hydration_attrs == :all

        calc_non_list_opts = %Ash.Query.Calculation{
          name: :plain_calc,
          module: SelectOnlyCalc,
          opts: :not_a_list,
          context: %{}
        }

        non_list_query = %Query{
          resource: Board,
          select: [:id],
          filter: %Ash.Query.Ref{relationship_path: [], attribute: calc_non_list_opts}
        }

        assert %MapSet{} = attrs = Planner.plan(non_list_query, Board).hydration_attrs
        assert MapSet.member?(attrs, :notes)
      end

      test "required_hydration_attrs includes calc module select/3 and load/3 dependencies" do
        select_calc = %Ash.Query.Calculation{
          name: :sel_c,
          module: SelectOnlyCalc,
          opts: [],
          context: %{}
        }

        load_calc = %Ash.Query.Calculation{
          name: :load_c,
          module: LoadOnlyCalc,
          opts: [],
          context: %{}
        }

        q = %Query{
          resource: Board,
          select: [:id],
          calculations: [{select_calc, nil}, {load_calc, nil}]
        }

        assert %MapSet{} = attrs = Planner.plan(q, Board).hydration_attrs
        assert MapSet.member?(attrs, :notes)
        assert MapSet.member?(attrs, :label)
      end
    end
  end
end
