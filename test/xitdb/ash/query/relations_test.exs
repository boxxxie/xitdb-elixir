if Code.ensure_loaded?(Ash) do
  defmodule Xitdb.Ash.Query.RelationsTest do
    use ExUnit.Case, async: true

    alias Ash.Resource.Attribute
    alias Xitdb.Ash.Query.Relations

    defmodule Node do
      use Ash.Resource, domain: nil

      attributes do
        integer_primary_key(:id)
        attribute(:code, :ci_string, public?: true)
        attribute(:label, :string, public?: true)
      end
    end

    test "ci_string_attr?/1 and join_attr_for_pair/2 prefer ci_string and handle nils" do
      ci = Ash.Resource.Info.attribute(Node, :code)
      str = Ash.Resource.Info.attribute(Node, :label)

      assert Relations.ci_string_attr?(ci) == true
      assert Relations.ci_string_attr?(str) == false
      assert Relations.ci_string_attr?(nil) == false
      assert Relations.ci_string_attr?(:other) == false

      assert Relations.join_attr_for_pair(ci, str) == ci
      assert Relations.join_attr_for_pair(str, ci) == ci
      assert Relations.join_attr_for_pair(str, str) == str
      assert Relations.join_attr_for_pair(ci, nil) == ci
      assert Relations.join_attr_for_pair(nil, str) == str
      assert Relations.join_attr_for_pair(nil, nil) == nil
    end

    test "join_key_value/2 encodes attribute, Decimal, CiString, nil, and raw values" do
      ci = %Attribute{name: :code, type: Ash.Type.CiString, constraints: []}

      assert Relations.join_key_value(ci, nil) == nil
      assert Relations.join_key_value(nil, nil) == nil
      assert Relations.join_key_value(ci, Ash.CiString.new("AbC")) == "abc"
      assert is_binary(Relations.join_key_value(nil, Decimal.new("12.34")))
      assert Relations.join_key_value(nil, Ash.CiString.new("HeLLo")) == "hello"
      assert Relations.join_key_value(nil, 42) == 42
    end

    test "index_records_by_pk/2 indexes records by primary key map" do
      r1 = %{id: 1, label: "a"}
      r2 = %{id: 2, label: "b"}
      assert Relations.index_records_by_pk([r1, r2], Node) == %{%{id: 1} => r1, %{id: 2} => r2}
    end
  end
end
