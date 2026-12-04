if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.MutatorPrefetchAndTelemetryTest do
    use ExUnit.Case, async: true

    require Ash.Query

    alias Xitdb.Ash.Mutator
    alias Xitdb.Ash.Store
    alias Xitdb.Ash.TestSandbox

    defmodule PrefetchStore do
      use Xitdb.Ash.Store
    end

    defmodule ParentEvent do
      use Ash.Resource,
        domain: Xitdb.Ash.MutatorPrefetchAndTelemetryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrefetchStore
        collection :pf_events
      end

      attributes do
        attribute(:id, :integer,
          primary_key?: true,
          allow_nil?: false,
          generated?: true,
          writable?: true,
          public?: true
        )

        attribute(:slug, :string, allow_nil?: false, public?: true)
        attribute(:title, :string, public?: true)
      end

      identities do
        identity(:unique_slug, [:slug])
      end

      actions do
        defaults([:read, :destroy])

        create :create do
          primary?(true)
          accept([:id, :slug, :title])
        end

        create :upsert_by_slug do
          accept([:slug, :title])
          upsert?(true)
          upsert_identity(:unique_slug)
          upsert_fields([:title])
        end

        update :update do
          primary?(true)
          accept([:slug, :title])
        end
      end
    end

    defmodule ChildSession do
      use Ash.Resource,
        domain: Xitdb.Ash.MutatorPrefetchAndTelemetryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrefetchStore
        collection :pf_sessions
        nested_in(:pf_events, foreign_key: :event_id, path: :sessions, cardinality: :many)
      end

      attributes do
        attribute(:id, :integer,
          primary_key?: true,
          allow_nil?: false,
          generated?: true,
          writable?: true,
          public?: true
        )

        attribute(:event_id, :integer, allow_nil?: false, public?: true)
        attribute(:name, :string, allow_nil?: false, public?: true)
      end

      relationships do
        belongs_to :event, ParentEvent do
          source_attribute(:event_id)
          destination_attribute(:id)
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end
      end

      actions do
        defaults([:read, :destroy])

        create :create do
          primary?(true)
          accept([:id, :event_id, :name])
        end

        update :update do
          primary?(true)
          accept([:name])
        end
      end
    end

    defmodule Domain do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource(ParentEvent)
        resource(ChildSession)
      end
    end

    def handle_telemetry_event(event, measurements, metadata, %{pid: pid, resource: res}) do
      if metadata[:resource] == res do
        send(pid, {:telemetry_event, event, measurements, metadata})
      end
    end

    setup_all do
      TestSandbox.init()
      {:ok, pid} = Store.start_link(name: PrefetchStore, path: :memory, domains: [Domain])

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
      :ok = TestSandbox.checkout([PrefetchStore])
      :ok
    end

    describe "authoritative bulk prefetching" do
      test "handles empty collections, existing PKs, allow_existing_cursor?, and DB identity collisions" do
        # 1. Empty collection fast path
        %Ash.BulkResult{status: :success, records: created} =
          Ash.bulk_create!(
            [
              %{id: 1, slug: "s-1", title: "One"},
              %{id: 2, slug: "s-2", title: "Two"}
            ],
            ParentEvent,
            :create,
            domain: Domain,
            return_records?: true
          )

        assert length(created) == 2

        # 2. Existing PK rejected via authoritative prefetched_col_entries
        pk_dup =
          Ash.bulk_create(
            [%{id: 1, slug: "s-new", title: "Dup PK"}],
            ParentEvent,
            :create,
            domain: Domain,
            return_errors?: true
          )

        assert %Ash.BulkResult{
                 status: :error,
                 errors: [
                   %Ash.Error.Invalid{
                     errors: [
                       %Ash.Error.Changes.InvalidChanges{
                         fields: [:id],
                         message: "has already been taken"
                       }
                     ]
                   }
                 ]
               } = pk_dup

        assert length(Ash.read!(ParentEvent, domain: Domain)) == 2

        # 3. Existing identity collision in DB rejected via authoritative prefetched_identities
        id_dup =
          Ash.bulk_create(
            [%{id: 99, slug: "s-2", title: "Dup Slug"}],
            ParentEvent,
            :create,
            domain: Domain,
            return_errors?: true
          )

        assert %Ash.BulkResult{
                 status: :error,
                 errors: [
                   %Ash.Error.Invalid{
                     errors: [
                       %Ash.Error.Changes.InvalidChanges{
                         fields: [:slug],
                         message: "has already been taken"
                       }
                     ]
                   }
                 ]
               } = id_dup

        assert length(Ash.read!(ParentEvent, domain: Domain)) == 2

        # 4. allow_existing_cursor?: true overwrites existing PK and releases old identity key
        %Ash.BulkResult{status: :success, records: [updated]} =
          Ash.bulk_create!(
            [%{id: 1, slug: "s-1-renamed", title: "One Updated"}],
            ParentEvent,
            :create,
            domain: Domain,
            return_records?: true,
            context: %{xitdb: %{allow_existing_cursor?: true}}
          )

        assert updated.id == 1
        assert updated.slug == "s-1-renamed"
        assert updated.title == "One Updated"

        # Old slug "s-1" was released and can now be reused by a new record
        %Ash.BulkResult{status: :success, records: [reused]} =
          Ash.bulk_create!(
            [%{id: 3, slug: "s-1", title: "Reused Slug"}],
            ParentEvent,
            :create,
            domain: Domain,
            return_records?: true
          )

        assert reused.id == 3
        assert reused.slug == "s-1"
      end

      test "handles nested parent validation, existing nested PK rejection, and allow_existing_cursor? overwrite" do
        # 1. Missing parent when parent collection is empty
        missing_empty =
          Ash.bulk_create(
            [%{id: 10, event_id: 999, name: "Orphan"}],
            ChildSession,
            :create,
            domain: Domain,
            return_errors?: true
          )

        assert %Ash.BulkResult{
                 status: :error,
                 errors: [
                   %Ash.Error.Invalid{
                     errors: [
                       %Ash.Error.Changes.InvalidChanges{
                         fields: [:event_id],
                         message: "does not exist"
                       }
                     ]
                   }
                 ]
               } = missing_empty

        assert Ash.read!(ChildSession, domain: Domain) == []

        ev = Ash.create!(ParentEvent, %{id: 100, slug: "ev-100", title: "Conf"}, domain: Domain)

        # 2. Missing parent when parent collection exists
        missing_parent =
          Ash.bulk_create(
            [%{id: 10, event_id: 999, name: "Still Orphan"}],
            ChildSession,
            :create,
            domain: Domain,
            return_errors?: true
          )

        assert %Ash.BulkResult{
                 status: :error,
                 errors: [
                   %Ash.Error.Invalid{
                     errors: [
                       %Ash.Error.Changes.InvalidChanges{
                         fields: [:event_id],
                         message: "does not exist"
                       }
                     ]
                   }
                 ]
               } = missing_parent

        assert Ash.read!(ChildSession, domain: Domain) == []

        # 3. Valid parent succeeds on empty child collection
        %Ash.BulkResult{status: :success, records: [s1, s2]} =
          Ash.bulk_create!(
            [
              %{id: 10, event_id: ev.id, name: "Keynote"},
              %{id: 11, event_id: ev.id, name: "Workshop"}
            ],
            ChildSession,
            :create,
            domain: Domain,
            return_records?: true
          )

        assert [s1.id, s2.id] == [10, 11]

        # 4. Existing nested child PK rejected via authoritative parent_locs + prefetched_parents
        dup_nested =
          Ash.bulk_create(
            [%{id: 10, event_id: ev.id, name: "Duplicate Keynote"}],
            ChildSession,
            :create,
            domain: Domain,
            return_errors?: true
          )

        assert %Ash.BulkResult{
                 status: :error,
                 errors: [
                   %Ash.Error.Invalid{
                     errors: [
                       %Ash.Error.Changes.InvalidChanges{
                         fields: [:id],
                         message: "has already been taken"
                       }
                     ]
                   }
                 ]
               } = dup_nested

        assert length(Ash.read!(ChildSession, domain: Domain)) == 2

        # 5. allow_existing_cursor?: true overwrites existing nested child cleanly
        %Ash.BulkResult{status: :success, records: [overwritten]} =
          Ash.bulk_create!(
            [%{id: 10, event_id: ev.id, name: "Updated Keynote"}],
            ChildSession,
            :create,
            domain: Domain,
            return_records?: true,
            context: %{xitdb: %{allow_existing_cursor?: true}}
          )

        assert overwritten.name == "Updated Keynote"

        sessions = Ash.read!(ChildSession, domain: Domain) |> Enum.sort_by(& &1.id)
        assert Enum.map(sessions, & &1.name) == ["Updated Keynote", "Workshop"]
      end
    end

    describe "mutation telemetry measurements" do
      test "emits accurate record_count and non-negative durations across create, bulk_create, update, update_query, upsert, destroy, and destroy_query" do
        handler_id = {__MODULE__, make_ref()}

        :ok =
          :telemetry.attach(
            handler_id,
            [:xitdb, :ash, :mutation, :stop],
            &__MODULE__.handle_telemetry_event/4,
            %{pid: self(), resource: ParentEvent}
          )

        on_exit(fn -> :telemetry.detach(handler_id) end)

        # 1. create
        e1 = Ash.create!(ParentEvent, %{slug: "t-1", title: "T1"}, domain: Domain)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_create,
                        %{action: :create, status: :ok, collection: :pf_events}}

        assert m_create.record_count == 1
        assert m_create.duration >= 0
        assert m_create.plan_duration >= 0
        assert m_create.commit_duration >= 0
        assert m_create.op_count > 0

        # 2. bulk_create
        Ash.bulk_create!(
          [
            %{slug: "t-2", title: "T2"},
            %{slug: "t-3", title: "T3"},
            %{slug: "t-4", title: "T4"}
          ],
          ParentEvent,
          :create,
          domain: Domain
        )

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_bulk,
                        %{action: :bulk_create, status: :ok}}

        assert m_bulk.record_count == 3
        assert m_bulk.duration >= 0
        assert m_bulk.op_count > 0

        # 3. atomic single update (dispatched via update_query)
        e1 = Ash.update!(e1, %{title: "T1-edited"}, domain: Domain)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_update_atomic,
                        %{action: :update_query, status: :ok}}

        assert m_update_atomic.record_count == 1
        assert m_update_atomic.duration >= 0

        # 3b. direct non-atomic Mutator.update
        cs_upd = Ash.Changeset.for_update(e1, :update, %{title: "T1-direct"})
        assert {:ok, _updated} = Mutator.update(ParentEvent, cs_upd)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_update,
                        %{action: :update, status: :ok}}

        assert m_update.record_count == 1
        assert m_update.duration >= 0

        # 4. upsert
        cs_upsert =
          Ash.Changeset.for_create(ParentEvent, :upsert_by_slug, %{
            slug: "t-1",
            title: "T1-upserted"
          })

        assert {:ok, e1} = Mutator.upsert(ParentEvent, cs_upsert, [:slug], :unique_slug)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_upsert,
                        %{action: :upsert, status: :ok}}

        assert m_upsert.record_count == 1
        assert m_upsert.duration >= 0

        # 5. update_query (multi-record)
        ParentEvent
        |> Ash.Query.filter(slug in ["t-2", "t-3"])
        |> Ash.bulk_update!(:update, %{title: "Batch Updated"}, domain: Domain)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_upd_q,
                        %{action: :update_query, status: :ok}}

        assert m_upd_q.record_count == 2
        assert m_upd_q.duration >= 0

        # 6. direct non-atomic Mutator.destroy
        cs_dest = Ash.Changeset.for_destroy(e1, :destroy)
        assert :ok = Mutator.destroy(ParentEvent, cs_dest)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_destroy,
                        %{action: :destroy, status: :ok}}

        assert m_destroy.record_count == 1
        assert m_destroy.duration >= 0

        # 7. destroy_query
        ParentEvent
        |> Ash.Query.filter(slug in ["t-2", "t-3"])
        |> Ash.bulk_destroy!(:destroy, %{}, domain: Domain)

        assert_receive {:telemetry_event, [:xitdb, :ash, :mutation, :stop], m_dest_q,
                        %{action: :destroy_query, status: :ok}}

        assert m_dest_q.record_count == 2
        assert m_dest_q.duration >= 0
      end
    end
  end
end
