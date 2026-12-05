if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.Aggregates do
    @moduledoc false

    alias Ash.Query.Aggregate
    alias Ash.Resource.Attribute
    alias Xitdb.Ash.Codec

    @spec default_value(Aggregate.t()) :: term()
    def default_value(%Aggregate{kind: :count}), do: 0
    def default_value(%Aggregate{kind: :exists}), do: false

    def default_value(%Aggregate{kind: :list, default_value: default_value}) do
      if is_list(default_value), do: default_value, else: []
    end

    def default_value(%Aggregate{} = agg), do: Map.get(agg, :default_value)

    @spec get_filter(term()) :: term()
    def get_filter(%Aggregate{query: %{filter: filter}}), do: filter
    def get_filter(_), do: nil

    @spec get_sort(term()) :: term()
    def get_sort(%Aggregate{query: %{sort: sort}}), do: sort
    def get_sort(_), do: nil

    @spec compute([map()], Aggregate.t(), module()) :: term()
    def compute(records, %Aggregate{} = agg, target_resource) do
      pk_fields = Ash.Resource.Info.primary_key(target_resource)
      field = agg.field || List.first(pk_fields)
      field_attr = Ash.Resource.Info.attribute(target_resource, field)
      kind = agg.kind
      uniq? = Map.get(agg, :uniq?, false)
      include_nil? = Map.get(agg, :include_nil?, false)
      default_val = Map.get(agg, :default_value)

      case kind do
        :count ->
          if is_nil(agg.field) and not uniq? do
            length(records)
          else
            values =
              records
              |> Enum.map(&field_value(&1, field))
              |> Enum.reject(&is_nil/1)

            if uniq?,
              do: values |> Enum.uniq_by(&uniq_key(&1, field_attr)) |> length(),
              else: length(values)
          end

        :exists ->
          records != []

        :first ->
          values =
            records
            |> Enum.map(&field_value(&1, field))
            |> then(fn vals -> if include_nil?, do: vals, else: Enum.reject(vals, &is_nil/1) end)

          case values do
            [first | _] -> first
            [] -> default_val
          end

        :list ->
          values =
            records
            |> Enum.map(&field_value(&1, field))
            |> then(fn vals -> if include_nil?, do: vals, else: Enum.reject(vals, &is_nil/1) end)
            |> then(fn vals ->
              if uniq?, do: Enum.uniq_by(vals, &uniq_key(&1, field_attr)), else: vals
            end)

          if values == [] and is_list(default_val), do: default_val, else: values

        :sum ->
          values = extract_non_nil_values(records, field, field_attr, uniq?)

          case values do
            [] ->
              default_val

            [%Decimal{} = first | rest] ->
              Enum.reduce(rest, first, &Decimal.add(&2, &1))

            [first | rest] ->
              Enum.reduce(rest, first, &(&2 + &1))
          end

        :min ->
          case extract_non_nil_values(records, field, field_attr, uniq?) do
            [] -> default_val
            [first | rest] -> Enum.reduce(rest, first, &min_value/2)
          end

        :max ->
          case extract_non_nil_values(records, field, field_attr, uniq?) do
            [] -> default_val
            [first | rest] -> Enum.reduce(rest, first, &max_value/2)
          end

        :avg ->
          values = extract_non_nil_values(records, field, field_attr, uniq?)

          case values do
            [] ->
              default_val

            [%Decimal{} = first | rest] ->
              total = Enum.reduce(rest, first, &Decimal.add(&2, &1))
              Decimal.div(total, Decimal.new(length(values)))

            [first | rest] ->
              total = Enum.reduce(rest, first, &(&2 + &1))
              total / length(values)
          end
      end
    end

    @spec put_result(map(), Aggregate.t(), term()) :: map()
    def put_result(record, %Aggregate{load: load_key, name: name}, value) do
      aggs = record |> Map.get(:aggregates, %{}) |> Map.put(name, value)
      record = Map.put(record, :aggregates, aggs)

      if not is_nil(load_key) and is_atom(load_key) do
        Map.put(record, load_key, value)
      else
        record
      end
    end

    @spec field_value(map(), atom()) :: term()
    def field_value(record, field) do
      cond do
        Map.has_key?(record, field) and not match?(%Ash.NotLoaded{}, Map.get(record, field)) ->
          Map.get(record, field)

        Map.has_key?(Map.get(record, :calculations, %{}), field) ->
          record.calculations[field]

        Map.has_key?(Map.get(record, :aggregates, %{}), field) ->
          record.aggregates[field]

        true ->
          nil
      end
    end

    @spec min_value(term(), term()) :: term()
    def min_value(val, acc), do: if(compare_values(val, acc) == :lt, do: val, else: acc)

    @spec max_value(term(), term()) :: term()
    def max_value(val, acc), do: if(compare_values(val, acc) == :gt, do: val, else: acc)

    @spec compare_values(term(), term()) :: :lt | :eq | :gt
    def compare_values(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b)
    def compare_values(%Date{} = a, %Date{} = b), do: Date.compare(a, b)
    def compare_values(%Time{} = a, %Time{} = b), do: Time.compare(a, b)

    def compare_values(%NaiveDateTime{} = a, %NaiveDateTime{} = b),
      do: NaiveDateTime.compare(a, b)

    def compare_values(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b)

    def compare_values(%Ash.CiString{} = a, %Ash.CiString{} = b) do
      Ash.CiString.compare(a, b)
    end

    def compare_values(a, b) do
      cond do
        a < b -> :lt
        a > b -> :gt
        true -> :eq
      end
    end

    @spec uniq_key(term(), Attribute.t() | nil) :: term()
    def uniq_key(nil, _attr), do: nil
    def uniq_key(val, %Attribute{} = attr), do: Codec.encode_scalar_key(attr, val)
    def uniq_key(%Decimal{} = dec, nil), do: {:decimal, Codec.encode_decimal_key(dec)}
    def uniq_key(%Ash.CiString{string: s}, nil), do: {:ci_string, String.downcase(s)}
    def uniq_key(val, nil), do: val

    defp extract_non_nil_values(records, field, field_attr, uniq?) do
      records
      |> Enum.map(&field_value(&1, field))
      |> Enum.reject(&is_nil/1)
      |> then(fn vals ->
        if uniq?, do: Enum.uniq_by(vals, &uniq_key(&1, field_attr)), else: vals
      end)
    end
  end
end
