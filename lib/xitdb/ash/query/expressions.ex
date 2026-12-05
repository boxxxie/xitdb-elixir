if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.Expressions do
    @moduledoc false

    alias Ash.Query.Aggregate
    alias Ash.Query.Calculation
    alias Ash.Query.Parent

    @spec find_in_current_scope?(term(), (term() -> boolean())) :: boolean()
    def find_in_current_scope?(%Ash.Query.Exists{} = ex, pred), do: pred.(ex)
    def find_in_current_scope?(%Parent{} = p, pred), do: pred.(p)

    def find_in_current_scope?(%_{} = s, pred) do
      pred.(s) or
        s
        |> Map.from_struct()
        |> Map.values()
        |> Enum.any?(&find_in_current_scope?(&1, pred))
    end

    def find_in_current_scope?(list, pred) when is_list(list) do
      Enum.any?(list, &find_in_current_scope?(&1, pred))
    end

    def find_in_current_scope?(tuple, pred) when is_tuple(tuple) do
      tuple
      |> Tuple.to_list()
      |> Enum.any?(&find_in_current_scope?(&1, pred))
    end

    def find_in_current_scope?(map, pred) when is_map(map) do
      Enum.any?(map, fn {k, v} ->
        find_in_current_scope?(k, pred) or find_in_current_scope?(v, pred)
      end)
    end

    def find_in_current_scope?(other, pred), do: pred.(other)

    @spec map_current_scope(term(), (term() -> term())) :: term()
    def map_current_scope(%Ash.Query.Exists{} = ex, mapper), do: mapper.(ex)
    def map_current_scope(%Parent{} = p, mapper), do: mapper.(p)

    def map_current_scope(%_{} = s, mapper) do
      updated =
        s
        |> Map.from_struct()
        |> Map.new(fn {k, v} -> {k, map_current_scope(v, mapper)} end)

      mapper.(Map.merge(s, updated))
    end

    def map_current_scope(list, mapper) when is_list(list) do
      list
      |> Enum.map(&map_current_scope(&1, mapper))
      |> mapper.()
    end

    def map_current_scope(tuple, mapper) when is_tuple(tuple) do
      tuple
      |> Tuple.to_list()
      |> Enum.map(&map_current_scope(&1, mapper))
      |> List.to_tuple()
      |> mapper.()
    end

    def map_current_scope(map, mapper) when is_map(map) do
      map
      |> Map.new(fn {k, v} ->
        {map_current_scope(k, mapper), map_current_scope(v, mapper)}
      end)
      |> mapper.()
    end

    def map_current_scope(other, mapper), do: mapper.(other)

    @spec filter_uses_parent?(term()) :: boolean()
    def filter_uses_parent?(nil), do: false
    def filter_uses_parent?(%Ash.Filter{expression: expr}), do: filter_uses_parent?(expr)

    def filter_uses_parent?(expr) do
      find_in_current_scope?(expr, fn
        %Parent{} -> true
        _ -> false
      end)
    end

    @spec substitute_parent(term(), map(), module(), module() | nil) :: term()
    def substitute_parent(nil, _parent_record, _parent_resource, _domain), do: nil

    def substitute_parent(filter, parent_record, parent_resource, domain) do
      map_current_scope(filter, fn
        %Parent{expr: p_expr} ->
          case Ash.Expr.eval(p_expr,
                 record: parent_record,
                 resource: parent_resource,
                 domain: domain
               ) do
            {:ok, value} -> value
            _ -> nil
          end

        other ->
          other
      end)
    end

    @spec put_actor_in_context(map() | nil, term()) :: map()
    def put_actor_in_context(context, nil), do: context || %{}

    def put_actor_in_context(context, actor) do
      ctx = context || %{}
      private = ctx |> Map.get(:private, %{}) |> Map.put(:actor, actor)
      ctx |> Map.put(:actor, actor) |> Map.put(:private, private)
    end

    @spec get_in_query_context(map(), atom()) :: term()
    def get_in_query_context(%{context: %{private: %{actor: actor}}}, :actor), do: actor
    def get_in_query_context(%{context: %{actor: actor}}, :actor), do: actor
    def get_in_query_context(_, _), do: nil

    @spec get_in_agg_context(Aggregate.t() | term(), atom()) :: term()
    def get_in_agg_context(%Aggregate{context: %{actor: actor}}, :actor), do: actor
    def get_in_agg_context(%Aggregate{context: %{tenant: tenant}}, :tenant), do: tenant
    def get_in_agg_context(_, _), do: nil

    @spec get_in_calc_context(Calculation.t() | term(), atom()) :: term()
    def get_in_calc_context(%Calculation{context: %{actor: actor}}, :actor), do: actor
    def get_in_calc_context(%Calculation{context: %{tenant: tenant}}, :tenant), do: tenant
    def get_in_calc_context(_, _), do: nil
  end
end
