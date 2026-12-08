if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.Query.Planner do
    @moduledoc false

    alias Ash.Query.Aggregate
    alias Ash.Query.BooleanExpression
    alias Ash.Query.Calculation
    alias Ash.Query.Not
    alias Ash.Query.Operator.Eq
    alias Ash.Query.Operator.GreaterThan
    alias Ash.Query.Operator.GreaterThanOrEqual
    alias Ash.Query.Operator.In
    alias Ash.Query.Operator.LessThan
    alias Ash.Query.Operator.LessThanOrEqual
    alias Ash.Query.Parent
    alias Ash.Query.Ref
    alias Ash.Resource.Attribute
    alias Xitdb.Ash.Codec
    alias Xitdb.Ash.Info
    alias Xitdb.Ash.Query

    defmodule Plan do
      @moduledoc false
      defstruct [
        :strategy,
        :narrowing,
        :hydration_attrs,
        eq_map: %{},
        range_map: %{}
      ]

      @type strategy ::
              :empty
              | :pk
              | :identity
              | :nested_fk
              | :ordered_index
              | :secondary_index
              | :full_scan

      @type secondary_op ::
              {:eq, map(), [[term()]]}
              | {:range, map(), [map()]}

      @type narrowing ::
              :empty
              | :full_scan
              | {:pk, [term()]}
              | {:identity, map(), map(), term()}
              | {:nested_fk, atom(), [term()], [secondary_op()]}
              | {:ordered_index, map()}
              | {:secondary_index, [secondary_op()]}

      @type t :: %__MODULE__{
              strategy: strategy(),
              narrowing: narrowing(),
              hydration_attrs: :all | MapSet.t(atom()),
              eq_map: map(),
              range_map: map()
            }
    end

    @min_i64 -9_223_372_036_854_775_808
    @max_i64 9_223_372_036_854_775_807
    @max_u64 18_446_744_073_709_551_615

    @spec plan(Query.t(), module()) :: Plan.t()
    def plan(%Query{context: %{__stub_empty__: true}}, _resource) do
      %Plan{strategy: :empty, narrowing: :empty, hydration_attrs: :all}
    end

    def plan(%Query{filter: %Ash.Filter{expression: false}}, _resource) do
      %Plan{strategy: :empty, narrowing: :empty, hydration_attrs: :all}
    end

    def plan(%Query{limit: 0}, _resource) do
      %Plan{strategy: :empty, narrowing: :empty, hydration_attrs: :all}
    end

    def plan(%Query{filter: filter, tenant: tenant} = query, resource) when is_atom(resource) do
      tenant_attr = Ash.Resource.Info.multitenancy_attribute(resource)
      hydration_attrs = needed_attributes_for_hydration(query, resource, tenant_attr)
      conjuncts = extract_top_level_conjuncts(filter)

      cond do
        Enum.any?(conjuncts, &(&1 == false)) ->
          %Plan{strategy: :empty, narrowing: :empty, hydration_attrs: hydration_attrs}

        conjuncts == [] ->
          case plan_ordered_index(query, resource, %{}, %{}) do
            {:ok, ordered_spec} ->
              %Plan{
                strategy: :ordered_index,
                narrowing: {:ordered_index, ordered_spec},
                hydration_attrs: hydration_attrs
              }

            :no_match ->
              %Plan{strategy: :full_scan, narrowing: :full_scan, hydration_attrs: hydration_attrs}
          end

        true ->
          case collect_predicates(conjuncts, resource) do
            :contradiction ->
              %Plan{strategy: :empty, narrowing: :empty, hydration_attrs: hydration_attrs}

            {eq_map, range_map} ->
              {strategy, narrowing} =
                select_narrowing(query, resource, eq_map, range_map, tenant)

              %Plan{
                strategy: strategy,
                narrowing: narrowing,
                hydration_attrs: hydration_attrs,
                eq_map: eq_map,
                range_map: range_map
              }
          end
      end
    end

    defp select_narrowing(query, resource, eq_map, range_map, tenant) do
      [pk_name | _] = Ash.Resource.Info.primary_key(resource)
      nested_fk = nested_foreign_key(resource)

      cond do
        # 1. Primary-key equality / `in` -> O(1) cursor fetch
        Map.has_key?(eq_map, pk_name) ->
          {:pk, {:pk, Map.fetch!(eq_map, pk_name)}}

        # 2. Unconditional unique identity equality -> O(log N) B+Tree lookup
        (identity_plan = match_unique_identity(resource, eq_map, tenant)) != :no_match ->
          {:identity, identity_plan}

        # 3. `nested_in` parent FK equality -> O(1) subtree jump (+ optional secondary intersection)
        Map.has_key?(eq_map, nested_fk) ->
          parent_vals = Map.fetch!(eq_map, nested_fk)

          sec_ops =
            plan_secondary_ops(resource, Map.delete(eq_map, nested_fk), range_map, nested_fk)

          {:nested_fk, {:nested_fk, nested_fk, parent_vals, sec_ops}}

        # 4. Ordered secondary B+Tree top-K pushdown or secondary index intersection
        true ->
          sec_ops = plan_secondary_ops(resource, eq_map, range_map, nil)

          case plan_ordered_index(query, resource, eq_map, range_map) do
            {:ok, ordered_spec}
            when ordered_spec.prefix_vals != [] or ordered_spec.range_spec != nil or sec_ops == [] ->
              {:ordered_index, {:ordered_index, ordered_spec}}

            _ ->
              case sec_ops do
                [] -> {:full_scan, :full_scan}
                ops -> {:secondary_index, {:secondary_index, ops}}
              end
          end
      end
    end

    @order_preserving_kinds [
      :integer,
      :unsigned_integer,
      :boolean,
      :float,
      :decimal,
      :utc_datetime,
      :utc_datetime_usec,
      :datetime,
      :naive_datetime,
      :date,
      :time,
      :time_usec,
      :ci_string,
      :string,
      :binary,
      :uuid,
      :atom
    ]

    @doc false
    @spec plan_ordered_index(Query.t(), module(), map(), map()) :: {:ok, map()} | :no_match
    def plan_ordered_index(
          %Query{limit: limit, distinct: distinct, sort: sort},
          resource,
          eq_map,
          range_map
        )
        when is_integer(limit) and limit > 0 and distinct in [nil, []] and is_list(sort) and
               sort != [] do
      single_sort_term? = length(sort) == 1

      with {:ok, sort_field, direction} <- extract_leading_sort(sort, resource),
           false <- Map.has_key?(eq_map, sort_field),
           true <- order_preserving_attribute?(resource, sort_field) do
        candidates =
          resource
          |> Info.indexes()
          |> Enum.flat_map(fn index_spec ->
            match_ordered_index_spec(
              resource,
              index_spec,
              sort_field,
              direction,
              single_sort_term?,
              eq_map,
              range_map
            )
          end)

        case candidates do
          [] ->
            :no_match

          list ->
            # Prefer the candidate with the longest equality prefix (most selective),
            # then fewest total fields (tightest index).
            best =
              Enum.max_by(list, fn spec ->
                {length(spec.prefix_vals), -length(spec.index_spec.fields)}
              end)

            {:ok, best}
        end
      else
        _ -> :no_match
      end
    end

    def plan_ordered_index(_query, _resource, _eq_map, _range_map), do: :no_match

    defp extract_leading_sort([first | _], resource) do
      {field, raw_dir} =
        case first do
          {f, dir} when is_atom(f) -> {f, dir}
          f when is_atom(f) -> {f, :asc}
          _ -> {nil, nil}
        end

      with true <- not is_nil(field),
           %Attribute{} <- Ash.Resource.Info.attribute(resource, field),
           {:ok, norm_dir} <- normalize_sort_direction(raw_dir) do
        {:ok, field, norm_dir}
      else
        _ -> :no_match
      end
    end

    defp normalize_sort_direction(:asc), do: {:ok, :asc_nils_last}
    defp normalize_sort_direction(:desc), do: {:ok, :desc_nils_first}
    defp normalize_sort_direction(:asc_nils_first), do: {:ok, :asc_nils_first}
    defp normalize_sort_direction(:asc_nils_last), do: {:ok, :asc_nils_last}
    defp normalize_sort_direction(:desc_nils_first), do: {:ok, :desc_nils_first}
    defp normalize_sort_direction(:desc_nils_last), do: {:ok, :desc_nils_last}
    defp normalize_sort_direction(_), do: :no_match

    defp order_preserving_attribute?(resource, field) do
      case Ash.Resource.Info.attribute(resource, field) do
        %Attribute{type: type, constraints: constraints} ->
          {kind, _} = Codec.unwrap_type(type, constraints)

          kind in @order_preserving_kinds or
            (is_atom(kind) and Code.ensure_loaded?(kind) and
               function_exported?(kind, :xitdb_index_key, 2))

        _ ->
          false
      end
    end

    defp match_ordered_index_spec(
           resource,
           %{fields: fields} = index_spec,
           sort_field,
           direction,
           single_sort_term?,
           eq_map,
           range_map
         ) do
      {prefix_fields, remaining} =
        Enum.split_while(fields, fn f ->
          f != sort_field and
            case Map.get(eq_map, f) do
              [single] -> exact_index_literal?(Ash.Resource.Info.attribute(resource, f), single)
              _ -> false
            end
        end)

      case remaining do
        [^sort_field | rest] when rest == [] or single_sort_term? ->
          prefix_vals = Enum.map(prefix_fields, fn f -> hd(Map.fetch!(eq_map, f)) end)
          sort_attr = Ash.Resource.Info.attribute(resource, sort_field)
          range_spec = sanitize_ordered_range_spec(Map.get(range_map, sort_field), sort_attr)

          [
            %{
              index_spec: index_spec,
              prefix_vals: prefix_vals,
              sort_field: sort_field,
              direction: direction,
              range_spec: range_spec
            }
          ]

        _ ->
          []
      end
    end

    defp sanitize_ordered_range_spec(nil, _attr), do: nil

    defp sanitize_ordered_range_spec(%{min: min_spec, max: max_spec}, attr) do
      clean_min = if exact_bound?(attr, min_spec), do: min_spec, else: :unbounded
      clean_max = if exact_bound?(attr, max_spec), do: max_spec, else: :unbounded

      if clean_min == :unbounded and clean_max == :unbounded,
        do: nil,
        else: %{min: clean_min, max: clean_max}
    end

    defp exact_bound?(_attr, :unbounded), do: true
    defp exact_bound?(attr, {_inc, val}), do: exact_index_literal?(attr, val)

    @doc false
    @spec filter_covered_by_eq_index?(Ash.Filter.t() | nil, module(), map(), map()) :: boolean()
    def filter_covered_by_eq_index?(nil, _resource, _index_spec, _eq_map), do: false

    def filter_covered_by_eq_index?(filter, resource, %{fields: fields}, eq_map) do
      conjuncts = extract_top_level_conjuncts(filter)
      field_set = MapSet.new(fields)

      conjuncts != [] and
        Enum.all?(conjuncts, fn node ->
          case extract_predicate(node) do
            {:eq, col, val} ->
              attr = Ash.Resource.Info.attribute(resource, col)

              MapSet.member?(field_set, col) and Map.has_key?(eq_map, col) and
                exact_index_literal?(attr, val)

            {:in, col, vals} ->
              attr = Ash.Resource.Info.attribute(resource, col)

              MapSet.member?(field_set, col) and Map.has_key?(eq_map, col) and
                Enum.all?(vals, &exact_index_literal?(attr, &1))

            _ ->
              false
          end
        end)
    end

    defp exact_index_literal?(nil, _val), do: false

    defp exact_index_literal?(%Attribute{type: type, constraints: constraints} = attr, val) do
      if not indexable_literal?(attr, val) do
        false
      else
        {kind, unwrapped_constraints} = Codec.unwrap_type(type, constraints)
        precision = Keyword.get(unwrapped_constraints || [], :precision, :second)

        case {kind, val} do
          {:string, %Ash.CiString{}} ->
            false

          {:float, %Decimal{}} ->
            false

          {:float, int} when is_integer(int) and abs(int) > 9_007_199_254_740_992 ->
            false

          {:uuid, bin} when is_binary(bin) ->
            String.downcase(bin) == bin

          {k, %DateTime{microsecond: {us, _}}}
          when k in [:utc_datetime, :datetime] and precision != :microsecond and us != 0 ->
            false

          {:time, %Time{microsecond: {us, _}}}
          when precision != :microsecond and us != 0 ->
            false

          _ ->
            true
        end
      end
    end

    @spec nested_foreign_key(module()) :: atom() | nil
    def nested_foreign_key(resource) do
      case Info.nested_in(resource) do
        %{foreign_key: fk} -> fk
        _ -> nil
      end
    end

    @spec plan_secondary_ops(module(), map(), map(), atom() | nil) :: [Plan.secondary_op()]
    def plan_secondary_ops(resource, eq_map, range_map, skip_field) do
      resource
      |> Info.indexes()
      |> Enum.reject(fn %{fields: [first | _]} -> first == skip_field end)
      |> Enum.flat_map(fn index_spec ->
        case plan_index_spec(index_spec, eq_map, range_map) do
          :not_applicable -> []
          op -> [op]
        end
      end)
    end

    defp plan_index_spec(%{fields: [single_field]} = index_spec, eq_map, range_map) do
      cond do
        Map.has_key?(eq_map, single_field) ->
          val_lists = Enum.map(Map.fetch!(eq_map, single_field), &[&1])
          {:eq, index_spec, val_lists}

        Map.has_key?(range_map, single_field) ->
          {:range, index_spec, [Map.fetch!(range_map, single_field)]}

        true ->
          :not_applicable
      end
    end

    defp plan_index_spec(%{fields: fields} = index_spec, eq_map, range_map) do
      {prefix_fields, remaining} =
        Enum.split_while(fields, fn f ->
          match?([_single], Map.get(eq_map, f))
        end)

      prefix_vals = Enum.map(prefix_fields, fn f -> hd(Map.fetch!(eq_map, f)) end)

      if remaining == [] do
        {:eq, index_spec, [prefix_vals]}
      else
        next_field = hd(remaining)
        base_spec = if prefix_vals == [], do: %{}, else: %{prefix: prefix_vals}

        cond do
          Map.has_key?(eq_map, next_field) and length(remaining) == 1 ->
            val_lists = Enum.map(Map.fetch!(eq_map, next_field), &(prefix_vals ++ [&1]))
            {:eq, index_spec, val_lists}

          Map.has_key?(eq_map, next_field) ->
            range_specs =
              Enum.map(Map.fetch!(eq_map, next_field), fn val ->
                %{prefix: prefix_vals ++ [val], min: :unbounded, max: :unbounded}
              end)

            {:range, index_spec, range_specs}

          Map.has_key?(range_map, next_field) ->
            range_spec = Map.merge(base_spec, Map.fetch!(range_map, next_field))
            {:range, index_spec, [range_spec]}

          prefix_vals != [] ->
            {:range, index_spec, [%{prefix: prefix_vals, min: :unbounded, max: :unbounded}]}

          true ->
            :not_applicable
        end
      end
    end

    defp match_unique_identity(resource, eq_map, tenant) do
      effective_tenant = resolve_effective_identity_tenant(resource, eq_map, tenant)
      strategy = Ash.Resource.Info.multitenancy_strategy(resource)

      unconditional_identities =
        resource
        |> Ash.Resource.Info.identities()
        |> Enum.filter(fn id ->
          tenant_ready? =
            Map.get(id, :all_tenants?, false) or
              strategy != :attribute or
              not is_nil(effective_tenant)

          tenant_ready? and is_nil(Map.get(id, :where)) and
            Enum.all?(id.keys, fn k ->
              case Map.get(eq_map, k) do
                [single_non_nil] when not is_nil(single_non_nil) -> true
                _ -> false
              end
            end)
        end)

      case unconditional_identities do
        [] ->
          :no_match

        [identity | _] ->
          key_map = Map.new(identity.keys, fn k -> {k, hd(Map.fetch!(eq_map, k))} end)
          lookup_tenant = if strategy == :context, do: tenant, else: effective_tenant
          {:identity, identity, key_map, lookup_tenant}
      end
    end

    defp resolve_effective_identity_tenant(resource, eq_map, nil) do
      if Ash.Resource.Info.multitenancy_strategy(resource) == :attribute do
        tenant_attr = Ash.Resource.Info.multitenancy_attribute(resource)

        case Map.get(eq_map, tenant_attr) do
          [single_non_nil] when not is_nil(single_non_nil) -> single_non_nil
          _ -> nil
        end
      else
        nil
      end
    end

    defp resolve_effective_identity_tenant(_resource, _eq_map, tenant), do: tenant

    # -- Filter Conjunct & Bound Extraction Helpers --

    @spec extract_top_level_conjuncts(term()) :: [term()]
    def extract_top_level_conjuncts(nil), do: []
    def extract_top_level_conjuncts(%Ash.Filter{expression: expr}), do: split_and(expr)
    def extract_top_level_conjuncts(expr), do: split_and(expr)

    defp split_and(nil), do: []
    defp split_and(true), do: []
    defp split_and(%Ash.Filter{expression: expr}), do: split_and(expr)

    defp split_and(%BooleanExpression{op: :and, left: l, right: r}),
      do: split_and(l) ++ split_and(r)

    defp split_and(other), do: [other]

    @spec collect_predicates([term()], module()) :: {map(), map()} | :contradiction
    def collect_predicates(conjuncts, resource) do
      Enum.reduce_while(conjuncts, {%{}, %{}}, fn node, {eq_acc, range_acc} ->
        case extract_predicate(node) do
          {:eq, col, val} ->
            case merge_eq(eq_acc, col, [val], Ash.Resource.Info.attribute(resource, col)) do
              :contradiction -> {:halt, :contradiction}
              next_eq -> {:cont, {next_eq, range_acc}}
            end

          {:in, col, vals} ->
            case merge_eq(eq_acc, col, vals, Ash.Resource.Info.attribute(resource, col)) do
              :contradiction -> {:halt, :contradiction}
              next_eq -> {:cont, {next_eq, range_acc}}
            end

          {:range, col, bound_side, bound} ->
            case merge_range(
                   range_acc,
                   col,
                   bound_side,
                   bound,
                   Ash.Resource.Info.attribute(resource, col)
                 ) do
              :contradiction -> {:halt, :contradiction}
              next_range -> {:cont, {eq_acc, next_range}}
            end

          :skip ->
            {:cont, {eq_acc, range_acc}}
        end
      end)
    end

    defp extract_predicate(%Eq{left: left, right: right}) do
      cond do
        local_attr_ref?(left) and literal_value?(right) and not is_nil(right) ->
          {:eq, attr_ref_name(left), right}

        local_attr_ref?(right) and literal_value?(left) and not is_nil(left) ->
          {:eq, attr_ref_name(right), left}

        true ->
          :skip
      end
    end

    defp extract_predicate(%In{left: left, right: right}) do
      if local_attr_ref?(left) and is_enum_of_literals?(right) do
        {:in, attr_ref_name(left), Enum.reject(right, &is_nil/1)}
      else
        :skip
      end
    end

    defp extract_predicate(%GreaterThan{left: left, right: right}) do
      extract_range_predicate(left, right, :min, :max, :exclusive)
    end

    defp extract_predicate(%GreaterThanOrEqual{left: left, right: right}) do
      extract_range_predicate(left, right, :min, :max, :inclusive)
    end

    defp extract_predicate(%LessThan{left: left, right: right}) do
      extract_range_predicate(left, right, :max, :min, :exclusive)
    end

    defp extract_predicate(%LessThanOrEqual{left: left, right: right}) do
      extract_range_predicate(left, right, :max, :min, :inclusive)
    end

    defp extract_predicate(_other), do: :skip

    defp extract_range_predicate(left, right, left_side, right_side, kind) do
      cond do
        local_attr_ref?(left) and literal_value?(right) and not is_nil(right) ->
          {:range, attr_ref_name(left), left_side, {kind, right}}

        local_attr_ref?(right) and literal_value?(left) and not is_nil(left) ->
          {:range, attr_ref_name(right), right_side, {kind, left}}

        true ->
          :skip
      end
    end

    defp local_attr_ref?(%Ref{relationship_path: [], attribute: %Attribute{}}), do: true

    defp local_attr_ref?(%Ref{relationship_path: [], attribute: attr}) when is_atom(attr),
      do: true

    defp local_attr_ref?(_), do: false

    defp attr_ref_name(%Ref{attribute: %Attribute{name: name}}), do: name
    defp attr_ref_name(%Ref{attribute: name}) when is_atom(name), do: name

    defp literal_value?(%Ref{}), do: false
    defp literal_value?(%Parent{}), do: false
    defp literal_value?(%Ash.Query.Call{}), do: false
    defp literal_value?(%BooleanExpression{}), do: false
    defp literal_value?(%Not{}), do: false
    defp literal_value?(%Ash.Query.Exists{}), do: false

    defp literal_value?(val) when is_struct(val) do
      not Ash.Expr.expr?(val)
    end

    defp literal_value?(_val), do: true

    defp is_enum_of_literals?(%MapSet{} = set), do: Enum.all?(set, &literal_value?/1)
    defp is_enum_of_literals?(list) when is_list(list), do: Enum.all?(list, &literal_value?/1)
    defp is_enum_of_literals?(%Range{}), do: true
    defp is_enum_of_literals?(_), do: false

    defp indexable_literal?(%Attribute{type: type, constraints: constraints} = attr, val) do
      {kind, _} = Codec.unwrap_type(type, constraints)

      kind_compatible? =
        case kind do
          :integer ->
            is_integer(val) and val >= @min_i64 and val <= @max_i64

          :unsigned_integer ->
            is_integer(val) and val >= 0 and val <= @max_u64

          :float ->
            is_float(val) or is_integer(val) or is_struct(val, Decimal)

          :decimal ->
            is_struct(val, Decimal) or is_integer(val) or is_float(val) or is_binary(val)

          _ ->
            true
        end

      if kind_compatible? do
        Xitdb.Fallback.try_run(
          :ash_index_key_encode,
          %{attribute: attr.name},
          fn ->
            _ = Codec.encode_scalar_key(attr, val)
            true
          end,
          fn -> false end
        )
      else
        false
      end
    end

    defp merge_eq(eq_acc, _col, _vals, nil), do: eq_acc

    defp merge_eq(eq_acc, col, vals, %Attribute{} = attr) do
      clean_vals = Enum.reject(vals, &is_nil/1)

      if clean_vals != [] and not Enum.all?(clean_vals, &indexable_literal?(attr, &1)) do
        eq_acc
      else
        unique_vals = Enum.uniq_by(clean_vals, &Codec.encode_scalar_key(attr, &1))

        case Map.fetch(eq_acc, col) do
          :error ->
            if unique_vals == [], do: :contradiction, else: Map.put(eq_acc, col, unique_vals)

          {:ok, existing} ->
            existing_keys = MapSet.new(existing, &Codec.encode_scalar_key(attr, &1))

            intersected =
              Enum.filter(unique_vals, fn v ->
                MapSet.member?(existing_keys, Codec.encode_scalar_key(attr, v))
              end)

            if intersected == [], do: :contradiction, else: Map.put(eq_acc, col, intersected)
        end
      end
    end

    defp merge_range(range_acc, _col, _side, _bound, nil), do: range_acc

    defp merge_range(range_acc, col, bound_side, {_kind, bound_val} = bound, %Attribute{} = attr) do
      if not exact_index_literal?(attr, bound_val) do
        range_acc
      else
        current = Map.get(range_acc, col, %{min: :unbounded, max: :unbounded})

        tightened =
          case bound_side do
            :min -> %{current | min: tighter_min(current.min, bound, attr)}
            :max -> %{current | max: tighter_max(current.max, bound, attr)}
          end

        if range_contradiction?(tightened.min, tightened.max, attr) do
          :contradiction
        else
          Map.put(range_acc, col, tightened)
        end
      end
    end

    defp tighter_min(:unbounded, new, _attr), do: new

    defp tighter_min({k1, v1} = b1, {k2, v2} = b2, attr) do
      key1 = Codec.encode_scalar_key(attr, v1)
      key2 = Codec.encode_scalar_key(attr, v2)

      cond do
        key1 > key2 -> b1
        key2 > key1 -> b2
        k1 == :exclusive -> b1
        k2 == :exclusive -> b2
        true -> b1
      end
    end

    defp tighter_max(:unbounded, new, _attr), do: new

    defp tighter_max({k1, v1} = b1, {k2, v2} = b2, attr) do
      key1 = Codec.encode_scalar_key(attr, v1)
      key2 = Codec.encode_scalar_key(attr, v2)

      cond do
        key1 < key2 -> b1
        key2 < key1 -> b2
        k1 == :exclusive -> b1
        k2 == :exclusive -> b2
        true -> b1
      end
    end

    defp range_contradiction?(:unbounded, _max, _attr), do: false
    defp range_contradiction?(_min, :unbounded, _attr), do: false

    defp range_contradiction?({k1, v1}, {k2, v2}, attr) do
      key1 = Codec.encode_scalar_key(attr, v1)
      key2 = Codec.encode_scalar_key(attr, v2)
      key1 > key2 or (key1 == key2 and (k1 == :exclusive or k2 == :exclusive))
    end

    # -- Stage 2 Hydration Dependency Resolution --

    @spec needed_attributes_for_hydration(Query.t(), module(), atom() | nil) ::
            :all | MapSet.t(atom())
    def needed_attributes_for_hydration(%Query{select: nil}, _resource, _tenant_attr), do: :all

    def needed_attributes_for_hydration(%Query{aggregates: [_ | _]}, _resource, _tenant_attr),
      do: :all

    def needed_attributes_for_hydration(%Query{select: select} = query, resource, tenant_attr)
        when is_list(select) do
      resolve_hydration_attributes(query, select, resource, tenant_attr)
    end

    defp resolve_hydration_attributes(query, select, resource, tenant_attr) do
      has_exists_or_parent? =
        query.filter != nil and
          Ash.Filter.find(query.filter, fn
            %Ash.Query.Exists{} -> true
            %Parent{} -> true
            _ -> false
          end) != nil

      if has_exists_or_parent? do
        :all
      else
        pk_fields = Ash.Resource.Info.primary_key(resource)

        always_selected =
          resource
          |> Ash.Resource.Info.attributes()
          |> Enum.filter(&Map.get(&1, :always_select?, false))
          |> Enum.map(& &1.name)

        rel_source_attrs =
          resource
          |> Ash.Resource.Info.relationships()
          |> Enum.map(& &1.source_attribute)
          |> Enum.reject(&is_nil/1)

        tenant_attrs = if is_nil(tenant_attr), do: [], else: [tenant_attr]

        base_set =
          MapSet.new(select ++ pk_fields ++ always_selected ++ rel_source_attrs ++ tenant_attrs)
          |> collect_expr_ref_names(query.filter)
          |> collect_sort_or_distinct_names(query.sort)
          |> collect_sort_or_distinct_names(query.distinct)
          |> collect_sort_or_distinct_names(query.distinct_sort)

        {extra_calcs, has_extra_agg?} =
          collect_extra_calcs_and_aggs(query.filter, [
            query.sort,
            query.distinct,
            query.distinct_sort
          ])

        if has_extra_agg? do
          :all
        else
          expand_hydration_deps(
            query.calculations ++ extra_calcs,
            base_set,
            MapSet.new(),
            MapSet.new(),
            query,
            resource
          )
        end
      end
    end

    defp expand_hydration_deps([], acc_set, visited_calcs, checked_atoms, query, resource) do
      unchecked_atoms =
        Enum.filter(acc_set, fn item ->
          is_atom(item) and not MapSet.member?(checked_atoms, item)
        end)

      if unchecked_atoms == [] do
        acc_set
      else
        next_checked = Enum.reduce(unchecked_atoms, checked_atoms, &MapSet.put(&2, &1))

        has_agg? =
          Enum.any?(unchecked_atoms, &(Ash.Resource.Info.aggregate(resource, &1) != nil))

        if has_agg? do
          :all
        else
          atom_calcs_res =
            Enum.reduce_while(unchecked_atoms, {:ok, []}, fn atom, {:ok, acc} ->
              case Ash.Resource.Info.calculation(resource, atom) do
                nil ->
                  {:cont, {:ok, acc}}

                res_calc ->
                  case synthetic_query_calc(res_calc, query, resource) do
                    {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
                    :error -> {:halt, :error}
                  end
              end
            end)

          case atom_calcs_res do
            :error ->
              :all

            {:ok, []} ->
              acc_set

            {:ok, rev_calcs} ->
              expand_hydration_deps(
                Enum.reverse(rev_calcs),
                acc_set,
                visited_calcs,
                next_checked,
                query,
                resource
              )
          end
        end
      end
    end

    defp expand_hydration_deps(
           [entry | rest],
           acc_set,
           visited_calcs,
           checked_atoms,
           query,
           resource
         ) do
      {calc, expr} =
        case entry do
          {%Calculation{} = c, e} -> {c, e}
          %Calculation{} = c -> {c, nil}
        end

      dedup_key = {calc.name, calc.load, calc.module, calc.opts, calc.context, not is_nil(expr)}

      if MapSet.member?(visited_calcs, dedup_key) do
        expand_hydration_deps(rest, acc_set, visited_calcs, checked_atoms, query, resource)
      else
        next_visited = MapSet.put(visited_calcs, dedup_key)

        next_acc =
          acc_set
          |> add_calc_key(calc.name)
          |> add_calc_keys(List.wrap(calc.load))
          |> add_calc_keys(List.wrap(calc.required_loads))
          |> add_calc_keys(List.wrap(calc.select))
          |> add_calc_keys(calc_module_load_and_select(calc, query, resource))
          |> collect_calc_opts_expr_refs(calc.opts)

        eff_expr = resolve_calc_expr(calc, expr)

        cond do
          is_nil(eff_expr) and calc.module != Ash.Resource.Calculation.Expression ->
            :all

          is_nil(eff_expr) ->
            {opt_calcs, opt_agg?} =
              extract_expr_calcs_and_aggs(
                if(is_list(calc.opts), do: Keyword.get(calc.opts, :expr), else: nil)
              )

            if opt_agg? do
              :all
            else
              expand_hydration_deps(
                opt_calcs ++ rest,
                next_acc,
                next_visited,
                checked_atoms,
                query,
                resource
              )
            end

          true ->
            {nested_calcs, nested_agg?} = extract_expr_calcs_and_aggs(eff_expr)

            if nested_agg? do
              :all
            else
              next_acc = collect_expr_ref_names(next_acc, eff_expr)

              expand_hydration_deps(
                nested_calcs ++ rest,
                next_acc,
                next_visited,
                checked_atoms,
                query,
                resource
              )
            end
        end
      end
    end

    defp resolve_calc_expr(%Calculation{} = calc, expr) do
      cond do
        expr != nil ->
          expr

        calc.module == Ash.Resource.Calculation.Expression ->
          if is_list(calc.opts), do: Keyword.get(calc.opts, :expr), else: nil

        has_calc_expression?(calc.module) ->
          Ash.Resource.Calculation.expression(calc.module, calc.opts, calc.context)

        true ->
          nil
      end
    end

    defp has_calc_expression?(mod) when is_atom(mod) and not is_nil(mod) do
      if function_exported?(mod, :has_expression?, 0) do
        Ash.Resource.Calculation.has_expression?(mod)
      else
        function_exported?(mod, :expression, 2)
      end
    end

    defp has_calc_expression?(_mod), do: false

    defp calc_module_load_and_select(%Calculation{module: mod} = calc, query, resource)
         when is_atom(mod) and not is_nil(mod) do
      if function_exported?(mod, :load, 3) or function_exported?(mod, :select, 3) do
        ash_query = Ash.Query.new(resource) |> Ash.Query.set_tenant(query.tenant)

        loads =
          if function_exported?(mod, :load, 3) do
            Xitdb.Fallback.try_run(
              :ash_calculation_load,
              %{resource: resource, calculation: mod},
              fn ->
                mod
                |> Ash.Resource.Calculation.load(ash_query, calc.opts, calc.context)
                |> List.wrap()
              end,
              fn -> [] end
            )
          else
            []
          end

        selects =
          if function_exported?(mod, :select, 3) do
            Xitdb.Fallback.try_run(
              :ash_calculation_select,
              %{resource: resource, calculation: mod},
              fn -> mod.select(ash_query, calc.opts, calc.context) |> List.wrap() end,
              fn -> [] end
            )
          else
            []
          end

        loads ++ selects
      else
        []
      end
    end

    defp calc_module_load_and_select(_calc, _query, _resource), do: []

    defp synthetic_query_calc(%Ash.Resource.Calculation{} = res_calc, query, resource) do
      case Calculation.from_resource_calculation(
             resource,
             res_calc,
             source_context: query.context || %{}
           ) do
        {:ok, %Calculation{} = calc} ->
          updated_ctx = %{
            calc.context
            | resource: resource,
              domain: query.domain,
              tenant: query.tenant || calc.context.tenant
          }

          updated_calc = %Calculation{
            calc
            | load: res_calc.load,
              context: updated_ctx
          }

          {:ok, {updated_calc, nil}}

        {:error, _} ->
          :error
      end
    end

    defp collect_extra_calcs_and_aggs(filter, sort_lists) do
      {filter_calcs, filter_agg?} = extract_expr_calcs_and_aggs(filter)

      Enum.reduce(sort_lists, {filter_calcs, filter_agg?}, fn
        items, {calcs_acc, agg_acc?} when is_list(items) ->
          Enum.reduce(items, {calcs_acc, agg_acc?}, fn item, {c_acc, a_acc?} ->
            key =
              case item do
                {k, _dir} -> k
                k -> k
              end

            case key do
              %Calculation{} = calc -> {[{calc, nil} | c_acc], a_acc?}
              %Aggregate{} -> {c_acc, true}
              _ -> {c_acc, a_acc?}
            end
          end)

        _other, acc ->
          acc
      end)
    end

    defp extract_expr_calcs_and_aggs(nil), do: {[], false}

    defp extract_expr_calcs_and_aggs(%Ash.Filter{expression: expr}),
      do: extract_expr_calcs_and_aggs(expr)

    defp extract_expr_calcs_and_aggs(expr) do
      expr
      |> Ash.Filter.list_refs()
      |> Enum.reduce({[], false}, fn
        %Ref{attribute: %Calculation{} = calc}, {calcs, agg?} ->
          {opt_calcs, opt_agg?} =
            extract_expr_calcs_and_aggs(
              if(is_list(calc.opts), do: Keyword.get(calc.opts, :expr), else: nil)
            )

          {[{calc, nil} | opt_calcs ++ calcs], agg? or opt_agg?}

        %Ref{attribute: %Aggregate{}}, {calcs, _agg?} ->
          {calcs, true}

        _, acc ->
          acc
      end)
    end

    @spec collect_expr_ref_names(MapSet.t(), term()) :: MapSet.t()
    def collect_expr_ref_names(acc, nil), do: acc

    def collect_expr_ref_names(acc, %Ash.Filter{expression: expr}),
      do: collect_expr_ref_names(acc, expr)

    def collect_expr_ref_names(acc, expr) do
      expr
      |> Ash.Filter.list_refs()
      |> Enum.reduce(acc, fn
        %Ref{attribute: %Calculation{name: name, load: load, opts: opts}}, set ->
          set
          |> add_calc_key(name)
          |> add_calc_key(load)
          |> collect_calc_opts_expr_refs(opts)

        %Ref{attribute: %Aggregate{name: name, load: load}}, set ->
          set |> add_calc_key(name) |> add_calc_key(load)

        %Ref{relationship_path: path, attribute: %Attribute{name: name}}, set
        when path in [[], nil] ->
          MapSet.put(set, name)

        %Ref{relationship_path: path, attribute: name}, set
        when path in [[], nil] and is_atom(name) ->
          MapSet.put(set, name)

        _, set ->
          set
      end)
    end

    @spec collect_sort_or_distinct_names(MapSet.t(), list() | nil) :: MapSet.t()
    def collect_sort_or_distinct_names(acc, nil), do: acc

    def collect_sort_or_distinct_names(acc, items) when is_list(items) do
      Enum.reduce(items, acc, fn
        {key, _dir}, set -> add_sort_key_names(set, key)
        key, set -> add_sort_key_names(set, key)
      end)
    end

    defp add_sort_key_names(set, name) when is_atom(name), do: add_calc_key(set, name)
    defp add_sort_key_names(set, %Attribute{name: name}), do: MapSet.put(set, name)

    defp add_sort_key_names(set, %Calculation{name: name, load: load, opts: opts}) do
      set
      |> add_calc_key(name)
      |> add_calc_key(load)
      |> collect_calc_opts_expr_refs(opts)
    end

    defp add_sort_key_names(set, %Aggregate{name: name, load: load}) do
      set |> add_calc_key(name) |> add_calc_key(load)
    end

    defp add_sort_key_names(set, _other), do: set

    defp collect_calc_opts_expr_refs(set, opts) when is_list(opts) do
      case Keyword.get(opts, :expr) do
        nil -> set
        inner_expr -> collect_expr_ref_names(set, inner_expr)
      end
    end

    defp collect_calc_opts_expr_refs(set, _opts), do: set

    defp add_calc_keys(set, keys), do: Enum.reduce(keys, set, &add_calc_key(&2, &1))

    defp add_calc_key(set, nil), do: set
    defp add_calc_key(set, key) when is_atom(key) or is_tuple(key), do: MapSet.put(set, key)
    defp add_calc_key(set, _other), do: set
  end
end
