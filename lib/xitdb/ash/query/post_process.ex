if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.PostProcess do
    @moduledoc false

    alias Ash.Actions.Sort
    alias Ash.Query.Calculation
    alias Xitdb.Ash.Query.Expressions

    @spec cast_calculation_output(Calculation.t(), term()) :: {:ok, term()}
    def cast_calculation_output(_calc, nil), do: {:ok, nil}
    def cast_calculation_output(%Calculation{type: nil}, raw), do: {:ok, raw}

    def cast_calculation_output(%Calculation{type: type, constraints: constraints}, raw) do
      case Ash.Type.cast_input(type, raw, constraints || []) do
        {:ok, casted} -> {:ok, casted}
        _ -> {:ok, raw}
      end
    end

    @spec zip_calculation_values([map()], Calculation.t(), [term()]) :: [map()]
    def zip_calculation_values(records, calc, values) do
      records
      |> Enum.zip(values)
      |> Enum.map(fn {record, val} -> put_calculation_result(record, calc, val) end)
    end

    @spec put_calculation_result(map(), Calculation.t(), term()) :: map()
    def put_calculation_result(record, %Calculation{load: load_key, name: name}, value) do
      calcs = record |> Map.get(:calculations, %{}) |> Map.put(name, value)
      record = Map.put(record, :calculations, calcs)

      cond do
        not is_nil(load_key) and is_atom(load_key) ->
          Map.put(record, load_key, value)

        is_atom(name) and Map.has_key?(record, name) ->
          Map.put(record, name, value)

        true ->
          record
      end
    end

    @spec order_and_slice([map()], map(), module()) :: [map()]
    def order_and_slice([], _query, _resource), do: []

    def order_and_slice(records, query, _resource) do
      opts = [
        domain: query.domain,
        tenant: query.tenant,
        actor: Expressions.get_in_query_context(query, :actor),
        rekey?: false
      ]

      records
      |> apply_distinct_and_sort(query.sort, query.distinct, query.distinct_sort, opts)
      |> apply_offset(query.offset)
      |> apply_limit(query.limit)
    end

    @spec apply_optional_sort([map()], list() | nil, keyword()) :: [map()]
    def apply_optional_sort(records, nil, _opts), do: records

    def apply_optional_sort(records, sort, opts) do
      Sort.runtime_sort(records, sort, Keyword.put_new(opts, :rekey?, false))
    end

    @spec project([map()], map(), module(), :all | MapSet.t()) :: [map()]
    def project([], _query, _resource, _hydrated_attrs), do: []
    def project(records, %{select: nil}, _resource, _hydrated_attrs), do: records

    def project(records, %{select: select}, resource, hydrated_attrs) when is_list(select) do
      pk_fields = Ash.Resource.Info.primary_key(resource)

      always_selected =
        resource
        |> Ash.Resource.Info.attributes()
        |> Enum.filter(&Map.get(&1, :always_select?, false))
        |> Enum.map(& &1.name)

      keep_set = MapSet.new(select ++ pk_fields ++ always_selected)

      to_mask =
        resource
        |> Ash.Resource.Info.attributes()
        |> Enum.map(& &1.name)
        |> Enum.filter(fn name ->
          not MapSet.member?(keep_set, name) and
            (hydrated_attrs == :all or MapSet.member?(hydrated_attrs, name))
        end)

      Enum.map(records, fn record ->
        Enum.reduce(to_mask, record, fn field, acc ->
          Map.put(acc, field, %Ash.NotLoaded{type: :attribute, field: field})
        end)
      end)
    end

    defp apply_distinct_and_sort(records, sort, distinct, distinct_sort, opts) do
      if distinct in [nil, []] do
        apply_optional_sort(records, sort, opts)
      else
        if distinct_sort in [nil, []] do
          records
          |> apply_optional_sort(sort, opts)
          |> Sort.runtime_distinct(distinct, opts)
        else
          records
          |> apply_optional_sort(distinct_sort, opts)
          |> Sort.runtime_distinct(distinct, opts)
          |> apply_optional_sort(sort, opts)
        end
      end
    end

    defp apply_offset(records, nil), do: records
    defp apply_offset(records, offset) when is_integer(offset), do: Enum.drop(records, offset)

    defp apply_limit(records, nil), do: records
    defp apply_limit(records, limit) when is_integer(limit), do: Enum.take(records, limit)
  end
end
