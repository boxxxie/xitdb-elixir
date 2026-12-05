if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.Relations do
    @moduledoc false

    alias Ash.Resource.Attribute
    alias Xitdb.Ash.Codec

    @spec ci_string_attr?(term()) :: boolean()
    def ci_string_attr?(%Attribute{type: type, constraints: constraints}) do
      elem(Codec.unwrap_type(type, constraints), 0) == :ci_string
    end

    def ci_string_attr?(_), do: false

    @spec join_attr_for_pair(Attribute.t() | nil, Attribute.t() | nil) :: Attribute.t() | nil
    def join_attr_for_pair(%Attribute{} = a1, %Attribute{} = a2) do
      if ci_string_attr?(a1), do: a1, else: a2
    end

    def join_attr_for_pair(a1, a2), do: a2 || a1

    @spec join_key_value(Attribute.t() | nil, term()) :: term()
    def join_key_value(_attr, nil), do: nil
    def join_key_value(%Attribute{} = attr, val), do: Codec.encode_scalar_key(attr, val)
    def join_key_value(nil, %Decimal{} = dec), do: Codec.encode_decimal_key(dec)
    def join_key_value(nil, %Ash.CiString{string: s}), do: String.downcase(s)
    def join_key_value(nil, val), do: val

    @spec index_records_by_pk([map()], module()) :: %{map() => map()}
    def index_records_by_pk(records, resource) do
      pk_fields = Ash.Resource.Info.primary_key(resource)
      Map.new(records, fn rec -> {Map.take(rec, pk_fields), rec} end)
    end
  end
end
