defmodule Xitdb.ColumnarValidationTest do
  use ExUnit.Case, async: true

  alias Xitdb.Columnar
  alias Xitdb.Error

  test "put_rows/4, put_rows!/4, build_put_ops/4, and build_columnar_ops_for_groups/4 validate inputs" do
    assert {:error, %Error{reason: :invalid_options}} =
             Columnar.put_rows(:not_a_db, :items, [])

    assert_raise Error, fn ->
      Columnar.put_rows!(:not_a_db, :items, [])
    end

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_put_ops, [nil, 123, [], []])

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_put_ops, [nil, :items, [], :not_opts])

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_columnar_ops_for_groups, [123, [], [], []])

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_columnar_ops_for_groups, [:items, :not_list, [], []])

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_columnar_ops_for_groups, [:items, [], :not_list, []])

    assert {:error, %Error{reason: :invalid_options}} =
             apply(Columnar, :build_columnar_ops_for_groups, [:items, [], [], :not_list])
  end

  test "read_pointer/4, encode_pointer/4, parse_pointer/1, and clear_cache/1 validate boundaries" do
    assert {:error, %Error{reason: :missing_database_handle}} =
             apply(Columnar, :read_pointer, [<<1>>, nil, 0, []])

    assert {:error, %Error{reason: :corrupt_column_page}} =
             apply(Columnar, :read_pointer, [:not_bin, make_ref(), 0, []])

    assert {:error, %Error{reason: :corrupt_column_page}} =
             apply(Columnar, :read_pointer, [<<1>>, :not_ref, 0, []])

    assert {:error, %Error{reason: :invalid_column_page}} =
             Columnar.encode_pointer("", "field", "p1", 0)

    assert {:error, %Error{reason: :invalid_column_page}} =
             Columnar.encode_pointer("col", "", "p1", 0)

    assert {:error, %Error{reason: :invalid_column_page}} =
             Columnar.encode_pointer("col", "field", "", 0)

    assert {:error, %Error{reason: :invalid_column_page}} =
             Columnar.encode_pointer("col", "field", "p1", -1)

    # Zero-length col/field/page_id in binary pointer must be rejected
    assert {:error, %Error{reason: :corrupt_column_page}} =
             Columnar.parse_pointer(
               <<1, 0::16-little, 1::16-little, "f", 1::8, "p", 0::32-little>>
             )

    assert {:error, %Error{reason: :corrupt_column_page}} =
             Columnar.parse_pointer(
               <<1, 1::16-little, "c", 0::16-little, 1::8, "p", 0::32-little>>
             )

    assert {:error, %Error{reason: :corrupt_column_page}} =
             Columnar.parse_pointer(
               <<1, 1::16-little, "c", 1::16-little, "f", 0::8, 0::32-little>>
             )

    assert :ok = Columnar.clear_cache(:all)
  end
end
