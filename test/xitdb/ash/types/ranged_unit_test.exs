defmodule Xitdb.Ash.Types.RangedUnitTest do
  use ExUnit.Case, async: true

  alias Xitdb.Ash.Types.RangedUnit

  describe "Ash.Type callbacks & equality" do
    test "storage_type, matches_type?, simple_equality?, and equal?" do
      assert RangedUnit.storage_type([]) == :map
      assert RangedUnit.simple_equality?() == false

      a = %RangedUnit{
        bound_kind: :exact,
        dimension: :currency,
        currency: :usd,
        min_val: Decimal.new("10.0"),
        max_val: Decimal.new("10.00")
      }

      b = %RangedUnit{
        bound_kind: :exact,
        dimension: :currency,
        currency: :usd,
        min_val: Decimal.new(10),
        max_val: Decimal.new(10)
      }

      assert RangedUnit.matches_type?(a, [])
      refute RangedUnit.matches_type?(%{}, [])

      assert RangedUnit.equal?(nil, nil)
      refute RangedUnit.equal?(nil, a)
      refute RangedUnit.equal?(a, nil)
      assert RangedUnit.equal?(a, b)
      refute RangedUnit.equal?(a, %{b | currency: :eur})
      refute RangedUnit.equal?(a, %{b | dimension: :ratio})
      refute RangedUnit.equal?(a, %{b | min_val: Decimal.new(11)})
      refute RangedUnit.equal?(a, %{b | max_val: Decimal.new(11)})
      assert RangedUnit.equal?(:x, :x)
      refute RangedUnit.equal?(:x, :y)
    end

    test "cast_input, cast_stored, and dump_to_native handle structs, maps, nil, and invalid inputs" do
      assert {:ok, nil} = RangedUnit.cast_input(nil, [])
      assert {:ok, nil} = RangedUnit.cast_stored(nil, [])
      assert {:ok, nil} = RangedUnit.dump_to_native(nil, [])

      assert :error = RangedUnit.cast_input(123, [])
      assert :error = RangedUnit.cast_stored(123, [])
      assert :error = RangedUnit.dump_to_native(123, [])
      assert :error = RangedUnit.cast_input(~D[2026-01-01], [])
      assert :error = RangedUnit.dump_to_native(~D[2026-01-01], [])

      map = %{
        "b" => "closed_range",
        "d" => "currency",
        "c" => "USD",
        "min" => "10",
        "max" => "20"
      }

      assert {:ok, %RangedUnit{bound_kind: :closed_range, dimension: :currency, currency: :usd}} =
               RangedUnit.cast_input(map, [])

      assert {:ok,
              %{
                "b" => "closed_range",
                "d" => "currency",
                "c" => "usd",
                "min" => "10",
                "max" => "20"
              }} =
               RangedUnit.dump_to_native(map, [])

      # Invalid range (min > max) and inconsistent exact
      assert :error =
               RangedUnit.cast_input(
                 %RangedUnit{bound_kind: :closed_range, min_val: 20, max_val: 10},
                 []
               )

      assert :error =
               RangedUnit.cast_input(
                 %RangedUnit{bound_kind: :exact, min_val: 10, max_val: 11},
                 []
               )

      assert :error = RangedUnit.dump_to_native(%{"b" => "bogus"}, [])
    end
  end

  describe "overlaps?/2" do
    test "handles dimensions, currencies, dirty bounds, and inclusive/exclusive boundaries" do
      dirty = %RangedUnit{bound_kind: :unparsed_dirty}

      r1 = %RangedUnit{
        bound_kind: :closed_range,
        dimension: :currency,
        currency: :usd,
        min_val: 10,
        max_val: 20
      }

      r2 = %RangedUnit{
        bound_kind: :closed_range,
        dimension: :currency,
        currency: :eur,
        min_val: 10,
        max_val: 20
      }

      r3 = %RangedUnit{bound_kind: :closed_range, dimension: :ratio, min_val: 10, max_val: 20}

      refute RangedUnit.overlaps?(dirty, r1)
      refute RangedUnit.overlaps?(r1, dirty)
      refute RangedUnit.overlaps?(r1, r2)
      refute RangedUnit.overlaps?(r1, r3)

      # Touching at 20: closed [10,20] vs greater_than (20, +inf) -> false
      gt20 = %RangedUnit{
        bound_kind: :greater_than,
        dimension: :currency,
        currency: :usd,
        min_val: 20
      }

      ge20 = %RangedUnit{bound_kind: :at_least, dimension: :currency, currency: :usd, min_val: 20}

      lt10 = %RangedUnit{
        bound_kind: :less_than,
        dimension: :currency,
        currency: :usd,
        max_val: 10
      }

      le10 = %RangedUnit{bound_kind: :at_most, dimension: :currency, currency: :usd, max_val: 10}

      refute RangedUnit.overlaps?(r1, gt20)
      assert RangedUnit.overlaps?(r1, ge20)
      refute RangedUnit.overlaps?(r1, lt10)
      assert RangedUnit.overlaps?(r1, le10)
    end
  end

  describe "to_indexed_fields/2,3" do
    test "handles nil, exact, open bounds with :sentinel (signed and unsigned)" do
      assert %{min_d64: nil, max_d64: nil, bound: nil, unit: nil} =
               RangedUnit.to_indexed_fields(nil)

      gt = %RangedUnit{bound_kind: :greater_than, dimension: :count, min_val: 5}
      lt = %RangedUnit{bound_kind: :less_than, dimension: :count, max_val: 5}

      signed_gt = RangedUnit.to_indexed_fields(gt, unbounded: :sentinel, signed?: true)
      unsigned_gt = RangedUnit.to_indexed_fields(gt, unbounded: :sentinel, signed?: false)
      assert Decimal.gt?(unsigned_gt.max_d64, signed_gt.max_d64)

      signed_lt = RangedUnit.to_indexed_fields(lt, unbounded: :sentinel, signed?: true)
      unsigned_lt = RangedUnit.to_indexed_fields(lt, unbounded: :sentinel, signed?: false)
      assert Decimal.lt?(signed_lt.min_d64, unsigned_lt.min_d64)
      assert Decimal.equal?(unsigned_lt.min_d64, Decimal.new(0))
    end
  end
end
