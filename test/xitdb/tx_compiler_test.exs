defmodule Xitdb.TxCompilerTest do
  use ExUnit.Case, async: true

  alias Xitdb.{Collection, TxCompiler}

  describe "encode_value/1" do
    test "returns plain terms unchanged and encodes structs inside maps, lists, and collections" do
      plain = %{"a" => [1, "x", MapSet.new(["m"]), Xitdb.hash_set(["s"])]}
      assert TxCompiler.encode_value(plain) == plain

      date = ~D[2026-05-01]
      encoded_date = Xitdb.Encoder.encode(date)

      assert TxCompiler.encode_value(date) == encoded_date
      assert TxCompiler.encode_value([1, date]) == [1, encoded_date]
      assert TxCompiler.encode_value(%{"d" => date}) == %{"d" => encoded_date}

      assert %Collection{kind: :counted_hash_map, data: %{"d" => ^encoded_date}} =
               TxCompiler.encode_value(Xitdb.counted_map(%{"d" => date}))

      assert %Collection{kind: :sorted_map, data: [a: 1, d: ^encoded_date]} =
               TxCompiler.encode_value(Xitdb.sorted_map(a: 1, d: date))

      assert %Collection{kind: :linked_array_list, data: [1, ^encoded_date]} =
               TxCompiler.encode_value(Xitdb.linked_list([1, date]))

      assert %Collection{kind: :array_list, data: [^encoded_date]} =
               TxCompiler.encode_value(%Collection{kind: :array_list, data: [date]})
    end
  end

  describe "compile_node/3" do
    test "handles empty maps at root vs non-root and nil with reset? false vs true" do
      assert TxCompiler.compile_node("", %{}, false) == [{:init_col, "", "hash_map"}]
      assert TxCompiler.compile_node(".sub", %{}, false) == [{:reset_col, ".sub", "hash_map"}]

      assert TxCompiler.compile_node(".k", nil, false) == [{:rm_if_exists, ".k"}]
      assert TxCompiler.compile_node(".k", nil, true) == [{:put, ".k", nil}]

      assert TxCompiler.compile_node(".m", %{"a" => nil, "b" => 1}, false) == [
               {:rm_if_exists, ".m.a"},
               {:put, ".m.b", 1}
             ]

      assert TxCompiler.compile_node(".m", %{"a" => nil, "b" => 1}, true) == [
               {:reset_col, ".m", "hash_map"},
               {:put, ".m.b", 1}
             ]
    end

    test "handles lists with nil, linked_list, sets, MapSet, and empty keyword collections" do
      assert TxCompiler.compile_node(".arr", [nil, 42], false) == [
               {:reset_col, ".arr", "array_list"},
               {:put, ".arr[0]", nil},
               {:put, ".arr[1]", 42}
             ]

      assert TxCompiler.compile_node(".ll", Xitdb.linked_list([10, nil]), false) == [
               {:reset_col, ".ll", "linked_array_list"},
               {:put, ".ll[[0]]", 10},
               {:put, ".ll[[1]]", nil}
             ]

      assert TxCompiler.compile_node(".hs", Xitdb.hash_set(["a"]), false) == [
               {:reset_col, ".hs", "hash_set"},
               {:put, ".hs%a", "a"}
             ]

      assert TxCompiler.compile_node(".ss", Xitdb.sorted_set(["b"]), false) == [
               {:reset_col, ".ss", "sorted_set"},
               {:put, ".ss^b", "b"}
             ]

      assert TxCompiler.compile_node(".ms", MapSet.new(["c"]), false) == [
               {:reset_col, ".ms", "counted_hash_set"},
               {:put, ".ms#%c", "c"}
             ]

      assert TxCompiler.compile_node(".empty_kw", Xitdb.sorted_map([]), false) == [
               {:init_col, ".empty_kw", "sorted_map"}
             ]

      assert TxCompiler.compile_node(".empty_kw", Xitdb.sorted_map([]), true) == [
               {:reset_col, ".empty_kw", "sorted_map"}
             ]

      assert TxCompiler.compile_node(".kw", Xitdb.sorted_map(a: nil, b: 2), false) == [
               {:rm_if_exists, ".kw$a"},
               {:put, ".kw$b", 2}
             ]

      date = ~D[2026-05-01]

      assert TxCompiler.compile_node(".d", date, false) == [
               {:put, ".d", Xitdb.Encoder.encode(date)}
             ]
    end
  end
end
