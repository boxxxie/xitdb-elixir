if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.MutatorAndQueryHardeningTest do
    use ExUnit.Case, async: true

    require Ash.Query
    import Ash.Expr

    alias Xitdb.Ash.DataLayer
    alias Xitdb.Ash.Mutator
    alias Xitdb.Ash.Store
    alias Xitdb.Ash.TestSandbox

    defmodule HardeningStore do
      use Xitdb.Ash.Store
    end

    defmodule Item do
      use Ash.Resource,
        domain: Xitdb.Ash.MutatorAndQueryHardeningTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store HardeningStore
        collection :h_items
        index([:category, :priority])
        index([:status])
      end

      attributes do
        attribute(:id, :integer,
          primary_key?: true,
          allow_nil?: false,
          generated?: true,
          writable?: true,
          public?: true
        )

        attribute(:code, :ci_string, allow_nil?: false, public?: true)
        attribute(:category, :string, default: "general", public?: true)
        attribute(:priority, :integer, default: 0, public?: true)
        attribute(:status, :atom, default: :active, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity :unique_active_code, [:code] do
          where expr(status == :active)
        end
      end

      actions do
        defaults([:read, :destroy])

        create :create do
          primary?(true)
          accept([:id, :code, :category, :priority, :status, :label])
        end

        create :upsert_by_id do
          accept([:id, :code, :category, :priority, :status, :label])
          upsert?(true)
          upsert_fields([:label, :priority])
        end

        create :upsert_by_code do
          accept([:code, :category, :priority, :status, :label])
          upsert?(true)
          upsert_identity(:unique_active_code)
          upsert_fields([:label, :priority])
        end

        update :update do
          primary?(true)
          accept([:label, :priority, :status, :category])
        end
      end
    end

    defmodule Domain do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource(Item)
      end
    end

    setup_all do
      TestSandbox.init()
      {:ok, pid} = Store.start_link(name: HardeningStore, path: :memory, domains: [Domain])

      on_exit(fn ->
        if Process.alive?(pid) do
          try do
            GenServer.stop(pid, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      :ok
    end

    setup do
      :ok = TestSandbox.checkout([HardeningStore])
      :ok
    end

    test "Mutator.upsert/4 directly handles PK upsert, identity upsert, and arbitrary key upsert" do
      cs1 =
        Ash.Changeset.for_create(Item, :create, %{id: 1, code: "A1", label: "v1", priority: 1})

      assert {:ok, rec1} = Mutator.upsert(Item, cs1, [:id])
      assert rec1.id == 1
      assert rec1.label == "v1"

      # Upsert by PK updates existing record
      cs2 =
        Ash.Changeset.for_create(Item, :upsert_by_id, %{
          id: 1,
          code: "A1",
          label: "v2",
          priority: 2
        })

      assert {:ok, rec2} = Mutator.upsert(Item, cs2, [:id])
      assert rec2.id == 1
      assert rec2.label == "v2"
      assert rec2.priority == 2

      # Upsert by identity name atom
      cs3 =
        Ash.Changeset.for_create(Item, :upsert_by_code, %{
          code: "a1",
          label: "v3",
          priority: 3
        })

      assert {:ok, rec3} = Mutator.upsert(Item, cs3, [:code], :unique_active_code)
      assert rec3.id == 1
      assert rec3.label == "v3"

      # Upsert by arbitrary non-identity key [:category, :label]
      cs4 =
        Ash.Changeset.for_create(Item, :upsert_by_id, %{
          code: "A1",
          category: "general",
          label: "v3",
          priority: 99
        })

      assert {:ok, rec4} = Mutator.upsert(Item, cs4, [:category, :label])
      assert rec4.id == 1
      assert rec4.priority == 99
    end

    test "bulk_create with conditional identities and staged upserts handles skip, collision, and intra-batch updates" do
      # Inactive records skip the conditional :unique_active_code identity
      %Ash.BulkResult{status: :success, records: inactive} =
        Ash.bulk_create!(
          [
            %{code: "DUP", status: :inactive, label: "i1"},
            %{code: "DUP", status: :inactive, label: "i2"}
          ],
          Item,
          :create,
          domain: Domain,
          return_records?: true
        )

      assert length(inactive) == 2

      # Active records with duplicate code fail intra-batch identity tracking
      err_res =
        Ash.bulk_create(
          [
            %{code: "ACT", status: :active, label: "a1"},
            %{code: "act", status: :active, label: "a2"}
          ],
          Item,
          :create,
          domain: Domain,
          return_errors?: true
        )

      assert err_res.status == :error

      # Bulk upsert by PK with intra-batch duplicate PK updates staged record
      %Ash.BulkResult{status: :success, records: upserted} =
        Ash.bulk_create!(
          [
            %{id: 10, code: "U10", label: "first", priority: 1},
            %{id: 10, code: "U10", label: "second", priority: 2},
            %{id: 11, code: "U11", label: "other", priority: 3}
          ],
          Item,
          :upsert_by_id,
          domain: Domain,
          upsert_fields: [:label, :priority],
          return_records?: true
        )

      assert length(upserted) == 3
      assert Ash.get!(Item, 10, domain: Domain).label == "second"
      assert Ash.get!(Item, 10, domain: Domain).priority == 2
      assert Ash.get!(Item, 11, domain: Domain).label == "other"
    end

    test "Query limit/offset/sort/filter boundaries and DataLayer.calculate with/without record and time-travel context" do
      # Empty collection aggregates
      assert Ash.count!(Item, domain: Domain) == 0

      items =
        for i <- 1..5 do
          Ash.create!(
            Item,
            %{
              code: "C#{i}",
              category: if(rem(i, 2) == 0, do: "even", else: "odd"),
              priority: i * 10,
              label: "Item #{i}"
            },
            domain: Domain
          )
        end

      m_after_seed = Store.root(HardeningStore).moment
      assert length(items) == 5

      # Exact limit / offset boundaries: 0, 1, n - 1, n, n + 1
      assert [] ==
               Item
               |> Ash.Query.sort(priority: :asc)
               |> Ash.Query.limit(0)
               |> Ash.read!(domain: Domain)

      assert [10] ==
               Item
               |> Ash.Query.sort(priority: :asc)
               |> Ash.Query.limit(1)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [50] ==
               Item
               |> Ash.Query.sort(priority: :asc)
               |> Ash.Query.offset(4)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [] ==
               Item
               |> Ash.Query.sort(priority: :asc)
               |> Ash.Query.offset(5)
               |> Ash.read!(domain: Domain)

      assert [] ==
               Item
               |> Ash.Query.sort(priority: :asc)
               |> Ash.Query.offset(6)
               |> Ash.read!(domain: Domain)

      # Desc sort + range filter boundaries (>, >=, <, <=)
      assert [40, 30, 20] ==
               Item
               |> Ash.Query.filter(priority >= 20 and priority <= 40)
               |> Ash.Query.sort(priority: :desc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [30] ==
               Item
               |> Ash.Query.filter(priority > 20 and priority < 40)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      # Update one item and verify time-travel context overrides (data_layer: %{as_of: m} and xitdb: %{moment: m})
      first = hd(items)
      Ash.update!(first, %{priority: 999}, domain: Domain)

      assert [10] ==
               Item
               |> Ash.Query.filter(id == ^first.id)
               |> Ash.Query.set_context(%{data_layer: %{as_of: m_after_seed}})
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [10] ==
               Item
               |> Ash.Query.filter(id == ^first.id)
               |> Ash.Query.set_context(%{xitdb: %{moment: m_after_seed}})
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      # DataLayer.calculate/3 without record (pure expression) and with record
      assert {:ok, [3]} == DataLayer.calculate(Item, [expr(1 + 2)], %{})
      assert {:ok, [true]} == DataLayer.calculate(Item, [expr(priority == 10)], %{record: first})
      assert {:ok, [false]} == DataLayer.calculate(Item, [expr(priority == 20)], %{record: first})
    end

    test "indexed range tightening (inclusive vs exclusive), contradictions, MapSet IN, and bulk_create with existing collection" do
      for {code, prio, status} <- [
            {"r1", 10, :active},
            {"r2", 20, :active},
            {"r3", 30, :active},
            {"r4", 40, :archived}
          ] do
        Item
        |> Ash.Changeset.for_create(:create, %{
          code: code,
          category: "rng",
          priority: prio,
          status: status
        })
        |> Ash.create!(domain: Domain)
      end

      # tighter_min & tighter_max: both orders of inclusive vs exclusive at same boundary
      assert [20, 30, 40] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 10 and priority > 10)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [20, 30, 40] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority > 10 and priority >= 10)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [10, 20] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority <= 30 and priority < 30)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [10, 20] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority < 30 and priority <= 30)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      # Tighter numeric bound overrides looser bound in both orders
      assert [30, 40] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 10 and priority >= 30)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [30, 40] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 30 and priority >= 10)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [10, 20] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority <= 40 and priority <= 20)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [10, 20] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority <= 20 and priority <= 40)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      # range_contradiction? vs inclusive point equality
      assert [20] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 20 and priority <= 20)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      assert [] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority > 20 and priority <= 20)
               |> Ash.read!(domain: Domain)

      assert [] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 20 and priority < 20)
               |> Ash.read!(domain: Domain)

      assert [] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority >= 30 and priority <= 20)
               |> Ash.read!(domain: Domain)

      # merge_eq intersection & MapSet literal IN
      assert [] ==
               Item
               |> Ash.Query.filter(
                 category == "rng" and priority in [10, 20] and priority in [30, 40]
               )
               |> Ash.read!(domain: Domain)

      assert [20] ==
               Item
               |> Ash.Query.filter(
                 category == "rng" and priority in [10, 20] and priority in [20, 30]
               )
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      set_filter = MapSet.new([10, 30])

      assert [10, 30] ==
               Item
               |> Ash.Query.filter(category == "rng" and priority in ^set_filter)
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      # Bulk create into existing collection with identity index & duplicate conflict check
      res =
        Ash.bulk_create!(
          [
            %{code: "b1", category: "bulk", priority: 1, status: :active},
            %{code: "b2", category: "bulk", priority: 2, status: :archived}
          ],
          Item,
          :create,
          domain: Domain,
          return_records?: true
        )

      assert length(res.records) == 2

      # Bulk create colliding with existing active identity raises/returns error
      err_res =
        Ash.bulk_create(
          [%{code: "b1", category: "bulk", priority: 3, status: :active}],
          Item,
          :create,
          domain: Domain
        )

      assert err_res.status == :error

      # track_batch_identities: partial identity `where status == :active` allows duplicate :archived in same batch (kills L3557)
      archived_ok =
        Ash.bulk_create!(
          [
            %{code: "dup-arch", category: "bulk", priority: 1, status: :archived},
            %{code: "dup-arch", category: "bulk", priority: 2, status: :archived}
          ],
          Item,
          :create,
          domain: Domain,
          return_records?: true
        )

      assert length(archived_ok.records) == 2

      # Same-batch active duplicate fails with Invalid error citing :code (kills L3577)
      dup_active =
        Ash.bulk_create(
          [
            %{code: "dup-act", category: "bulk", priority: 1, status: :active},
            %{code: "dup-act", category: "bulk", priority: 2, status: :active}
          ],
          Item,
          :create,
          domain: Domain,
          return_errors?: true
        )

      assert dup_active.status == :error

      assert Enum.any?(dup_active.errors, fn err ->
               :code in Map.get(err, :fields, []) or
                 Enum.any?(Map.get(err, :errors, []), &(:code in Map.get(&1, :fields, [])))
             end)
    end

    test "upsert key matching (identity keys, arbitrary keys, nil-key guard), Sequences.plan_pk boundary, and update_query return_records?" do
      # Seed an item with unique label and one with nil label
      labeled =
        Item
        |> Ash.Changeset.for_create(:create, %{
          code: "u1",
          category: "up",
          priority: 10,
          status: :active,
          label: "lbl-1"
        })
        |> Ash.create!(domain: Domain)

      nil_labeled =
        Item
        |> Ash.Changeset.for_create(:create, %{
          code: "u2",
          category: "up",
          priority: 20,
          status: :archived,
          label: nil
        })
        |> Ash.create!(domain: Domain)

      # 1. Upsert with identity=nil and keys=[:code] matches identity :unique_active_code (kills L3603/L3605)
      cs_code =
        Item
        |> Ash.Changeset.for_create(:upsert_by_code, %{
          code: "u1",
          category: "up",
          priority: 99,
          status: :active,
          label: "lbl-updated"
        })

      {:ok, up_code} = Mutator.upsert(Item, cs_code, [:code], nil)
      assert up_code.id == labeled.id
      assert up_code.priority == 99
      assert up_code.label == "lbl-updated"

      # 2. Upsert with arbitrary non-identity keys=[:label] matches non-nil label (kills L3614)
      cs_lbl =
        Item
        |> Ash.Changeset.for_create(:create, %{
          code: "u1-newcode",
          category: "up",
          priority: 77,
          status: :archived,
          label: "lbl-updated"
        })

      {:ok, up_lbl} = Mutator.upsert(Item, cs_lbl, [:label], nil)
      assert up_lbl.id == labeled.id
      assert up_lbl.priority == 77

      # 3. Upsert with arbitrary keys=[:label] when label is nil MUST NOT match existing nil-labeled record (kills L3656)
      cs_nil_lbl =
        Item
        |> Ash.Changeset.for_create(:create, %{
          code: "u3-nil",
          category: "up",
          priority: 30,
          status: :archived,
          label: nil
        })

      {:ok, created_nil} = Mutator.upsert(Item, cs_nil_lbl, [:label], nil)
      assert created_nil.id != nil_labeled.id

      # Guard rejections on Mutator.upsert (kills L155)
      assert_raise FunctionClauseError, fn ->
        apply(Mutator, :upsert, ["not_a_module", cs_code, [:code], nil])
      end

      assert_raise FunctionClauseError, fn ->
        apply(Mutator, :upsert, [Item, cs_code, :not_a_list, nil])
      end

      # 4. Sequences.plan_pk high-water mark boundary: current_val == prev returns no sequence ops (kills L4447 > to >=)
      cursor_root =
        case HardeningStore.current_db() do
          %Xitdb.Cursor{} = c -> c
          %Xitdb{} = h -> Xitdb.db(h)
        end

      col = Xitdb.Ash.Codec.scoped_collection(Item, nil)

      assert {:ok, %{id: 50}, [], %{^col => 50}} =
               Mutator.Sequences.plan_pk(cursor_root, Item, %{id: 50}, nil, %{col => 50})

      assert {:ok, %{id: 51}, ops_51, %{^col => 51}} =
               Mutator.Sequences.plan_pk(cursor_root, Item, %{id: 50 + 1}, nil, %{col => 50})

      assert ops_51 != []

      assert_raise FunctionClauseError, fn ->
        apply(Mutator.Sequences, :plan_pk, [cursor_root, Item, :not_a_map, nil, %{}])
      end

      # 5. Mutator.update_query return_records?: false -> :ok vs return_records?: true -> {:ok, list} + telemetry (kills L122/L139)
      handler_id = {__MODULE__, make_ref()}
      parent = self()

      :telemetry.attach(
        handler_id,
        [:xitdb, :ash, :mutation, :stop],
        fn _event, meas, meta, _ -> send(parent, {:mut_tel, meta.action, meas.record_count}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, q_upd} =
        Item
        |> Ash.Query.filter(category == "up")
        |> Ash.Query.data_layer_query()

      cs_upd_1 =
        Ash.Changeset.for_update(hd(Ash.read!(Item, domain: Domain)), :update, %{priority: 55})

      assert :ok = Mutator.update_query(q_upd, cs_upd_1, Item, %{return_records?: false})
      assert_received {:mut_tel, :update_query, 3}

      assert [55, 55, 55] ==
               Item
               |> Ash.Query.filter(category == "up")
               |> Ash.read!(domain: Domain)
               |> Enum.map(& &1.priority)

      cs_upd_2 =
        Ash.Changeset.for_update(hd(Ash.read!(Item, domain: Domain)), :update, %{priority: 66})

      assert {:ok, recs} = Mutator.update_query(q_upd, cs_upd_2, Item, %{return_records?: true})
      assert length(recs) == 3
      assert Enum.all?(recs, &(&1.priority == 66))
    end
  end
end
