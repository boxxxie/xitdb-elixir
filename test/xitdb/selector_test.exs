defmodule Xitdb.SelectorTest do
  use ExUnit.Case, async: true

  alias Xitdb.{Selector, TxCompiler}

  test "format_path_steps formats mixed maps, typed steps, and linked indices" do
    steps = [{:counted, :users}, "alice.liddell", :todos, [0]]
    assert Selector.format_path_steps(steps) == ~s(#users.["alice.liddell"].todos[[0]])
  end

  test "format_root_or_step preserves canonical selectors and encodes plain keys" do
    assert Selector.format_root_or_step(".users.alice") == ".users.alice"
    assert Selector.format_root_or_step("$idx") == "$idx"
    assert Selector.format_root_or_step("users") == ".users"
  end

  test "rejects nil and boolean keys in format_bracket_step/1 and format_key/1" do
    assert_raise ArgumentError, ~r/Invalid bracket path step nil/, fn ->
      Selector.format_bracket_step(nil)
    end

    assert_raise ArgumentError, ~r/Invalid bracket path step false/, fn ->
      Selector.format_bracket_step(false)
    end

    assert_raise ArgumentError, ~r/Invalid selector key nil/, fn ->
      Selector.format_key(nil)
    end

    assert_raise ArgumentError, ~r/Invalid selector key true/, fn ->
      Selector.format_key(true)
    end
  end

  test "TxCompiler.compile_node handles empty and keyword-backed Collections identically" do
    assert TxCompiler.compile_node(".org", Xitdb.counted_map(%{}), false) == [
             {:init_col, ".org", "counted_hash_map"}
           ]

    assert TxCompiler.compile_node(".cat", Xitdb.sorted_map(a: 1, b: 2), true) == [
             {:reset_col, ".cat", "sorted_map"},
             {:put, ".cat$a", 1},
             {:put, ".cat$b", 2}
           ]
  end

  test "TxCompiler.compile_moment_map emits merge_map by default and flat ops with flatten: true" do
    input = %{"users" => %{"u1" => %{"name" => "Ada"}}}
    rules = [{:index_on, :users, :name, "users_by_name"}]

    assert TxCompiler.compile_moment_map(%{}) == []
    assert TxCompiler.compile_moment_map(input) == [{:merge_map, input}]

    assert TxCompiler.compile_moment_map(input, index_rules: rules) == [
             {:index_on, "users", "name", "users_by_name"},
             {:merge_map, input}
           ]

    assert TxCompiler.compile_moment_map(%{}, index_rules: rules) == [
             {:index_on, "users", "name", "users_by_name"}
           ]

    assert TxCompiler.compile_moment_map(input, index_rules: rules, flatten: true) == [
             {:index_on, "users", "name", "users_by_name"},
             {:put, ".users.u1.name", "Ada"}
           ]
  end

  test "format_step/2, format_typed_step/2, and format_root_or_step/1 cover all collection kinds and errors" do
    assert Selector.format_step(:hash_map, :a) == ".a"
    assert Selector.format_step(:counted_hash_map, :a) == "#a"
    assert Selector.format_step(:sorted_map, :a) == "$a"
    assert Selector.format_step(:array_list, 0) == "[0]"
    assert Selector.format_step(:linked_array_list, 2) == "[[2]]"
    assert Selector.format_step(:hash_set, :x) == "%x"
    assert Selector.format_step(:counted_hash_set, :x) == "#%x"
    assert Selector.format_step(:sorted_set, :x) == "^x"

    assert_raise ArgumentError, fn -> Selector.format_step(:array_list, "bad") end
    assert_raise ArgumentError, fn -> Selector.format_step(:linked_array_list, "bad") end

    assert Selector.format_typed_step(:map, :a) == ".a"
    assert Selector.format_typed_step(:counted_map, :a) == "#a"
    assert Selector.format_typed_step(:sorted, :a) == "$a"
    assert Selector.format_typed_step(:array, 1) == "[1]"
    assert Selector.format_typed_step(:linked, [2]) == "[[2]]"
    assert Selector.format_typed_step(:linked_list, 3) == "[[3]]"
    assert Selector.format_typed_step(:set, :m) == "%m"
    assert Selector.format_typed_step(:counted_set, :m) == "#%m"
    assert Selector.format_typed_step(:sorted_set, :m) == "^m"
    assert Selector.format_typed_step(:at_moment, 5) == "@5"

    assert_raise ArgumentError, fn -> Selector.format_typed_step(:array, "bad") end
    assert_raise ArgumentError, fn -> Selector.format_typed_step(:linked, "bad") end
    assert_raise ArgumentError, fn -> Selector.format_typed_step(:at_moment, "bad") end
    assert_raise ArgumentError, fn -> Selector.format_typed_step(:unknown, :a) end

    assert Selector.format_root_or_step([:a, 0]) == ".a[0]"
    assert Selector.format_root_or_step({:sorted, :k}) == "$k"
    assert Selector.format_path_steps(".a.b") == ".a.b"
  end

  test "normalize_* functions validate and normalize all step kinds" do
    assert Selector.validate_step_key("k") == "k"
    assert Selector.validate_step_key(:k) == :k
    assert_raise ArgumentError, fn -> Selector.validate_step_key(nil) end
    assert_raise ArgumentError, fn -> Selector.validate_step_key(true) end
    assert_raise ArgumentError, fn -> Selector.validate_step_key(123) end

    assert Selector.normalize_typed_step(:at_moment, 2) == {:at_moment, 2}
    assert_raise ArgumentError, fn -> Selector.normalize_typed_step(:at_moment, "2") end
    assert Selector.normalize_typed_step(:map, :k) == {:hash_map, :k}
    assert Selector.normalize_typed_step(:counted, :k) == {:counted_hash_map, :k}
    assert Selector.normalize_typed_step(:sorted, :k) == {:sorted_map, :k}
    assert Selector.normalize_typed_step(:array, 0) == {:array_list, 0}
    assert Selector.normalize_typed_step(:linked, [1]) == {:linked_array_list, 1}
    assert Selector.normalize_typed_step(:linked, 2) == {:linked_array_list, 2}
    assert Selector.normalize_typed_step(:set, :m) == {:hash_set, :m}
    assert Selector.normalize_typed_step(:counted_set, :m) == {:counted_hash_set, :m}
    assert Selector.normalize_typed_step(:sorted_set, :m) == {:sorted_set, :m}
    assert_raise ArgumentError, fn -> Selector.normalize_typed_step(:unknown, :x) end

    assert Selector.normalize_bracket_step(0) == 0
    assert Selector.normalize_bracket_step([1]) == [1]
    assert Selector.normalize_bracket_step({:sorted, :a}) == {:sorted_map, :a}
    assert Selector.normalize_bracket_step("a") == "a"
    assert Selector.normalize_bracket_step(:a) == :a
    assert_raise ArgumentError, fn -> Selector.normalize_bracket_step(nil) end
    assert_raise ArgumentError, fn -> Selector.normalize_bracket_step(true) end

    assert Selector.normalize_root_or_steps("") == []
    assert Selector.normalize_root_or_steps("@1.a") == [{:at_moment, 1}, {:hash_map, "a"}]
    assert Selector.normalize_root_or_steps([:a, 0]) == [:a, 0]
    assert Selector.normalize_root_or_steps({:counted, :c}) == [{:counted_hash_map, :c}]
    assert Selector.normalize_root_or_steps(:root) == [:root]
  end

  test "parse_selector_steps/2 parses all sigils, quotes, escapes, and rejects malformed selectors" do
    assert Selector.parse_selector_steps("@3.a#b$c%d#%e^f[0][[1]]", true) == [
             {:at_moment, 3},
             {:hash_map, "a"},
             {:counted_hash_map, "b"},
             {:sorted_map, "c"},
             {:hash_set, "d"},
             {:counted_hash_set, "e"},
             {:sorted_set, "f"},
             {:array_list, 0},
             {:linked_array_list, 1}
           ]

    assert Selector.parse_selector_steps("@3.a", false) == [{:hash_map, "a"}]

    assert Selector.parse_selector_steps(~s(["a\\"b\\n\\r\\t\\\\"]['c\\'d\\n\\r\\t\\\\']), false) ==
             [
               {:hash_map, "a\"b\n\r\t\\"},
               {:hash_map, "c'd\n\r\t\\"}
             ]

    assert Selector.parse_selector_steps(~s(.["k1"].['k2']."k3".'k4'), false) == [
             {:hash_map, "k1"},
             {:hash_map, "k2"},
             {:hash_map, "k3"},
             {:hash_map, "k4"}
           ]

    assert Selector.parse_selector_steps("bare.next", false) == [
             {:hash_map, "bare"},
             {:hash_map, "next"}
           ]

    for bad <- [
          ".a@1",
          "[[0",
          "['abc'",
          ~s(["abc"),
          "[0",
          ".['abc'",
          ~s(.["abc"),
          ~s(."abc"bad),
          "['unclosed",
          "['trail\\",
          ~s(["unclosed),
          ~s(["trail\\),
          "[abc]"
        ] do
      assert_raise ArgumentError, fn -> Selector.parse_selector_steps(bad, true) end
    end
  end

  test "bare_key?/1 and encode_quoted/1 handle ASCII boundaries and escaping" do
    refute Selector.bare_key?("")
    refute Selector.bare_key?(123)
    refute Selector.bare_key?(<<0x20>>)
    refute Selector.bare_key?(<<0x7F>>)
    assert Selector.bare_key?("!") == false
    assert Selector.bare_key?("~") == true
    assert Selector.bare_key?("abc_123") == true

    assert Selector.encode_quoted("plain") == ~s("plain")
    assert Selector.encode_quoted("a\"b\\c\n\r\t") == ~s("a\\"b\\\\c\\n\\r\\t")
    assert Selector.format_key(42) == "42"
  end
end
