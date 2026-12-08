if Code.ensure_loaded?(Ash.DataLayer) do
  defmodule Xitdb.Ash.QueryTest do
    use ExUnit.Case, async: true
    use ExUnitProperties

    require Ash.Query

    alias Xitdb.Ash.Indexer
    alias Xitdb.Ash.Store
    alias Xitdb.Ash.TestSandbox

    # --------------------------------------------------------------------------
    # Test Stores, Domain, Calculation & Resources
    # --------------------------------------------------------------------------

    defmodule PrimaryStore do
      use Xitdb.Ash.Store
    end

    defmodule SecondaryStore do
      use Xitdb.Ash.Store
    end

    defmodule MemberBonusCalc do
      use Ash.Resource.Calculation

      @impl true
      def load(_query, _opts, _context), do: [:score, org: [:tier]]

      @impl true
      def calculate(records, _opts, _context) do
        Enum.map(records, fn record ->
          tier_bonus =
            case record.org do
              %{tier: :platinum} -> 50
              %{tier: :gold} -> 20
              _ -> 5
            end

          (record.score || 0) + tier_bonus
        end)
      end
    end

    defmodule MemberSelectOnlyCalc do
      use Ash.Resource.Calculation

      def select(_query, _opts, _context), do: [:name]

      @impl true
      def calculate(records, _opts, _context) do
        Enum.map(records, fn record -> "member:" <> record.name end)
      end
    end

    defmodule SimpleExternalRes do
      use Ash.Resource,
        domain: nil,
        data_layer: Ash.DataLayer.Simple,
        validate_domain_inclusion?: false

      attributes do
        integer_primary_key(:id)
        attribute(:name, :string, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule Tag do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_tags
      end

      attributes do
        integer_primary_key(:id)
        attribute(:name, :string, allow_nil?: false, public?: true)
        attribute(:active, :boolean, default: true, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule OrgTag do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_org_tags
      end

      attributes do
        integer_primary_key(:id)
        attribute(:weight, :integer, default: 1, public?: true)
      end

      relationships do
        belongs_to :org, Xitdb.Ash.QueryTest.Org do
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end

        belongs_to :tag, Tag do
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end
      end

      actions do
        defaults([:read])
      end
    end

    defmodule ExternalAlert do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store SecondaryStore
        collection :q_external_alerts
        index([:org_id])
      end

      attributes do
        integer_primary_key(:id)
        attribute(:org_id, :integer, allow_nil?: false, public?: true)
        attribute(:severity, :atom, allow_nil?: false, public?: true)
        attribute(:message, :string, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule Org do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_orgs
        index([:tier])
        index([:tier, :score])
      end

      attributes do
        integer_primary_key(:id)
        attribute(:name, :string, allow_nil?: false, public?: true)
        attribute(:slug, :ci_string, allow_nil?: false, public?: true)
        attribute(:tier, :atom, default: :silver, public?: true)
        attribute(:score, :integer, default: 0, public?: true)
        attribute(:threshold, :integer, default: 50, public?: true)
        attribute(:always_tag, :string, always_select?: true, public?: true)
        attribute(:secret_note, :string, public?: true)
      end

      identities do
        identity(:unique_slug, [:slug])
      end

      relationships do
        has_many(:members, Xitdb.Ash.QueryTest.Member, destination_attribute: :org_id)

        has_many(:org_tags, OrgTag, destination_attribute: :org_id)

        many_to_many :tags, Tag do
          through(OrgTag)
          source_attribute_on_join_resource(:org_id)
          destination_attribute_on_join_resource(:tag_id)
        end

        has_many(:alerts, ExternalAlert, destination_attribute: :org_id)

        has_many :all_alerts, ExternalAlert do
          no_attributes?(true)
          public?(true)
        end
      end

      aggregates do
        count(:members_count, :members)
        exists(:has_members, :members)

        first :top_member_name, :members, :name do
          sort(score: :desc)
        end

        list :member_names, :members, :name do
          sort(name: :asc)
        end

        sum(:total_member_score, :members, :score)
        min(:min_member_score, :members, :score)
        max(:max_member_score, :members, :score)
        avg(:avg_member_score, :members, :score)

        count(:tag_count, :tags)

        count :weighted_tag_count, [:org_tags, :tag] do
          join_filter([:org_tags], expr(weight >= 10))
        end

        count :qualified_members_count, :members do
          filter(expr(score >= parent(threshold)))
        end

        count :critical_external_alerts_count, ExternalAlert do
          filter(expr(org_id == parent(id) and severity == :critical))
        end
      end

      calculations do
        calculate(:has_critical_alert, :boolean, expr(exists(alerts, severity == :critical)))
      end

      actions do
        defaults([:read])
      end
    end

    defmodule Member do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_members
        index([:score])
      end

      attributes do
        integer_primary_key(:id)
        attribute(:name, :string, allow_nil?: false, public?: true)
        attribute(:score, :integer, default: 0, public?: true)
        attribute(:role, :atom, default: :analyst, public?: true)
      end

      relationships do
        belongs_to :org, Org do
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end
      end

      calculations do
        calculate(:bonus, :integer, MemberBonusCalc)
        calculate(:name_tag, :string, MemberSelectOnlyCalc)

        calculate(
          :tier_score,
          :integer,
          expr(score + if(org.tier == :platinum, do: 50, else: 20))
        )
      end

      actions do
        defaults([:read])
      end
    end

    defmodule StrictAttrTenantItem do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_strict_attr_items
      end

      multitenancy do
        strategy(:attribute)
        attribute(:org_id)
        global?(false)
      end

      attributes do
        integer_primary_key(:id)
        attribute(:org_id, :integer, allow_nil?: false, public?: true)
        attribute(:code, :string, allow_nil?: false, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule ExactLiteralSample do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_exact_literals
        index [:f]
        index [:dt]
        index [:a, :b]
        index [:b, :a]
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:f, :float, public?: true)
        attribute(:dt, :utc_datetime, public?: true)
        attribute(:a, :atom, public?: true)
        attribute(:b, :atom, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule NestedIndexedChild do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_nested_indexed_children
        nested_in(:q_orgs, foreign_key: :org_id, path: :indexed_children, cardinality: :many)
        index [:tag]
      end

      attributes do
        integer_primary_key(:id)
        attribute(:tag, :atom, allow_nil?: false, public?: true)
      end

      relationships do
        belongs_to :org, Xitdb.Ash.QueryTest.Org do
          attribute_type(:integer)
          allow_nil?(false)
          public?(true)
        end
      end

      actions do
        defaults([:read])
      end
    end

    defmodule ContextTenantNote do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_tenant_notes
      end

      multitenancy do
        strategy(:context)
      end

      attributes do
        integer_primary_key(:id)
        attribute(:code, :string, allow_nil?: false, public?: true)
        attribute(:body, :string, public?: true)
      end

      identities do
        identity(:unique_code, [:code])
      end

      actions do
        defaults([:read])
      end
    end

    defmodule AttrTenantItem do
      use Ash.Resource,
        domain: Xitdb.Ash.QueryTest.Domain,
        data_layer: Xitdb.Ash.DataLayer

      xitdb do
        store PrimaryStore
        collection :q_attr_items
      end

      multitenancy do
        strategy(:attribute)
        attribute(:org_id)
        global?(true)
      end

      attributes do
        integer_primary_key(:id)
        attribute(:org_id, :integer, allow_nil?: false, public?: true)
        attribute(:code, :string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_code, [:code])
      end

      actions do
        defaults([:read])
      end
    end

    defmodule Domain do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource(Tag)
        resource(OrgTag)
        resource(ExternalAlert)
        resource(Org)
        resource(Member)
        resource(ContextTenantNote)
        resource(AttrTenantItem)
        resource(StrictAttrTenantItem)
        resource(ExactLiteralSample)
        resource(NestedIndexedChild)
      end
    end

    # --------------------------------------------------------------------------
    # Sandbox Boot & Seeding Helpers (pre-Mutator via Indexer.put_record)
    # --------------------------------------------------------------------------

    setup_all do
      TestSandbox.init()
      {:ok, p_pid} = Store.start_link(name: PrimaryStore, path: :memory, domains: [Domain])
      {:ok, s_pid} = Store.start_link(name: SecondaryStore, path: :memory, domains: [Domain])

      on_exit(fn ->
        for pid <- [p_pid, s_pid], Process.alive?(pid) do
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
      :ok = TestSandbox.checkout([PrimaryStore, SecondaryStore])
      :ok
    end

    defp seed!(store, resource, attrs, tenant \\ nil) do
      record = struct!(resource, attrs)

      {:ok, ^record} =
        Store.mutate(store, fn snapshot ->
          {:ok, next_snapshot} = Indexer.put_record(snapshot, resource, nil, record, tenant)
          {:ok, next_snapshot, record}
        end)

      record
    end

    defp seed_orgs! do
      o1 =
        seed!(PrimaryStore, Org,
          id: 1,
          name: "Alpha Capital",
          slug: Ash.CiString.new("alpha"),
          tier: :platinum,
          score: 95,
          threshold: 80,
          always_tag: "always-alpha",
          secret_note: "classified-alpha"
        )

      o2 =
        seed!(PrimaryStore, Org,
          id: 2,
          name: "Beta Partners",
          slug: Ash.CiString.new("beta"),
          tier: :gold,
          score: 85,
          threshold: 50,
          always_tag: "always-beta",
          secret_note: "classified-beta"
        )

      o3 =
        seed!(PrimaryStore, Org,
          id: 3,
          name: "Gamma Fund",
          slug: Ash.CiString.new("gamma"),
          tier: :gold,
          score: 70,
          threshold: 60,
          always_tag: "always-gamma",
          secret_note: "classified-gamma"
        )

      o4 =
        seed!(PrimaryStore, Org,
          id: 4,
          name: "Delta Holdings",
          slug: Ash.CiString.new("delta"),
          tier: :silver,
          score: 40,
          threshold: 30,
          always_tag: "always-delta",
          secret_note: "classified-delta"
        )

      [o1, o2, o3, o4]
    end

    # --------------------------------------------------------------------------
    # Stage 1 Narrowing Tests
    # --------------------------------------------------------------------------

    describe "Stage 1 narrowing" do
      test "narrows by point PK equality and PK IN list" do
        [o1, o2, o3, _o4] = seed_orgs!()

        assert [%Org{id: 2, name: "Beta Partners"}] =
                 Org |> Ash.Query.filter(id == 2) |> Ash.read!()

        ids =
          Org
          |> Ash.Query.filter(id in [1, 3, 999])
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!()
          |> Enum.map(& &1.id)

        assert ids == [o1.id, o3.id]
        assert o2.id not in ids
      end

      test "narrows via unique identity lookup including case-insensitive slug" do
        seed_orgs!()

        # Insert an unindexed ghost row in raw collection storage to prove Stage 1 uses identity index
        {:ok, :ok} =
          Store.mutate(PrimaryStore, fn {db, moment} ->
            ops =
              Xitdb.TxCompiler.compile_moment_map(%{
                "q_orgs" => %{
                  "999" => %{
                    "id" => 999,
                    "name" => "Ghost Org",
                    "slug" => "BETA",
                    "tier" => "gold",
                    "score" => 90,
                    "threshold" => 50
                  }
                }
              })

            {:ok, next_db} = Xitdb.transact_ops(db, ops, base_moment: moment)
            {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :ok}
          end)

        # Unique identity lookup finds only indexed PK 2, NOT raw ghost PK 999
        assert [%Org{id: 2, name: "Beta Partners"}] =
                 Org |> Ash.Query.filter(slug == "BETA") |> Ash.read!()
      end

      test "isolates unique identity lookup across :context and :attribute multitenancy" do
        seed!(
          PrimaryStore,
          ContextTenantNote,
          [id: 1, code: "shared-code", body: "Tenant One Note"],
          "tenant_one"
        )

        seed!(
          PrimaryStore,
          ContextTenantNote,
          [id: 2, code: "shared-code", body: "Tenant Two Note"],
          "tenant_two"
        )

        assert [%ContextTenantNote{id: 1, body: "Tenant One Note"}] =
                 ContextTenantNote
                 |> Ash.Query.set_tenant("tenant_one")
                 |> Ash.Query.filter(code == "shared-code")
                 |> Ash.read!()

        assert [%ContextTenantNote{id: 2, body: "Tenant Two Note"}] =
                 ContextTenantNote
                 |> Ash.Query.set_tenant("tenant_two")
                 |> Ash.Query.filter(code == "shared-code")
                 |> Ash.read!()

        seed!(
          PrimaryStore,
          AttrTenantItem,
          [id: 10, org_id: 100, code: "c1", label: "Org 100"],
          100
        )

        seed!(
          PrimaryStore,
          AttrTenantItem,
          [id: 20, org_id: 200, code: "c1", label: "Org 200"],
          200
        )

        assert [%AttrTenantItem{id: 10, org_id: 100, label: "Org 100"}] =
                 AttrTenantItem
                 |> Ash.Query.set_tenant(100)
                 |> Ash.Query.filter(code == "c1")
                 |> Ash.read!()

        assert [%AttrTenantItem{id: 20, org_id: 200, label: "Org 200"}] =
                 AttrTenantItem
                 |> Ash.Query.filter(org_id == 200 and code == "c1")
                 |> Ash.read!()
      end

      test "narrows via single and composite B+Tree equality + range scans and falls back cleanly" do
        seed_orgs!()

        # Plant an unindexed ghost with tier: :gold and score: 90 in raw collection to verify B+Tree path
        {:ok, :ok} =
          Store.mutate(PrimaryStore, fn {db, moment} ->
            ops =
              Xitdb.TxCompiler.compile_moment_map(%{
                "q_orgs" => %{
                  "888" => %{
                    "id" => 888,
                    "name" => "Unindexed Gold",
                    "slug" => "unindexed",
                    "tier" => "gold",
                    "score" => 90,
                    "threshold" => 50
                  }
                }
              })

            {:ok, next_db} = Xitdb.transact_ops(db, ops, base_moment: moment)
            {:ok, {next_db, Xitdb.moment_count(next_db) - 1}, :ok}
          end)

        # Single secondary index equality
        gold_ids =
          Org
          |> Ash.Query.filter(tier == :gold)
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!()
          |> Enum.map(& &1.id)

        assert gold_ids == [2, 3]

        # Composite index prefix equality + range bound (tier == :gold and score >= 80)
        high_gold_ids =
          Org
          |> Ash.Query.filter(tier == :gold and score >= 80)
          |> Ash.read!()
          |> Enum.map(& &1.id)

        assert high_gold_ids == [2]

        # IN list over indexed column
        tier_in_ids =
          Org
          |> Ash.Query.filter(tier in [:platinum, :silver])
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!()
          |> Enum.map(& &1.id)

        assert tier_in_ids == [1, 4]

        # Unindexed attribute falls back to all_cursors scan (sees PK 888 too)
        assert [%Org{id: 888}] =
                 Org
                 |> Ash.Query.filter(name == "Unindexed Gold")
                 |> Ash.read!()
      end
    end

    # --------------------------------------------------------------------------
    # Stage 2 / 3 / 5 / 6 Pipeline Tests
    # --------------------------------------------------------------------------

    describe "Stages 3, 5, and 6 (prefilter, distinct, sort, slice, select projection)" do
      test "supports distinct, distinct_sort, sort, offset, limit, and select projection" do
        seed_orgs!()

        # Select keeps PK and always_selected? attributes while marking others NotLoaded
        [alpha] =
          Org
          |> Ash.Query.filter(id == 1)
          |> Ash.Query.select([:name])
          |> Ash.read!()

        assert alpha.id == 1
        assert alpha.name == "Alpha Capital"
        assert alpha.always_tag == "always-alpha"
        assert %Ash.NotLoaded{type: :attribute, field: :secret_note} = alpha.secret_note
        assert %Ash.NotLoaded{type: :attribute, field: :tier} = alpha.tier

        # Distinct by tier ordered by distinct_sort score: :desc picks Beta (score 85) over Gamma (70),
        # then final sort orders by name: :asc, offset/limit slices deterministically
        distinct_orgs =
          Org
          |> Ash.Query.distinct([:tier])
          |> Ash.Query.distinct_sort(score: :desc)
          |> Ash.Query.sort(name: :asc)
          |> Ash.Query.offset(1)
          |> Ash.Query.limit(2)
          |> Ash.read!()

        # Tiers ordered desc by score: Alpha (platinum, 95), Beta (gold, 85), Delta (silver, 40)
        # Sorted by name asc: Alpha, Beta, Delta -> offset 1, limit 2 -> [Beta, Delta]
        assert Enum.map(distinct_orgs, & &1.name) == ["Beta Partners", "Delta Holdings"]
      end

      test "narrows Stage 2 hydration on uncompressed select queries while preserving filter, sort, distinct, calc, and exists deps" do
        [o1, o2, _o3, _o4] = seed_orgs!()
        seed!(PrimaryStore, Member, id: 1, org_id: o1.id, name: "Alice", score: 90, role: :lead)
        seed!(PrimaryStore, Member, id: 2, org_id: o2.id, name: "Bob", score: 40, role: :analyst)

        # 1. Filter on unselected attribute (:tier) + select([:name])
        gold_orgs =
          Org
          |> Ash.Query.filter(tier == :gold)
          |> Ash.Query.sort(name: :asc)
          |> Ash.Query.select([:name])
          |> Ash.read!()

        assert Enum.map(gold_orgs, & &1.name) == ["Beta Partners", "Gamma Fund"]

        for org <- gold_orgs do
          assert %Ash.NotLoaded{type: :attribute, field: :tier} = org.tier
          assert %Ash.NotLoaded{type: :attribute, field: :score} = org.score
          assert %Ash.NotLoaded{type: :attribute, field: :secret_note} = org.secret_note
          assert is_binary(org.always_tag)
        end

        # 2. Distinct + distinct_sort on unselected attributes (:tier, :score) + select([:name])
        distinct_only =
          Org
          |> Ash.Query.distinct([:tier])
          |> Ash.Query.distinct_sort(score: :desc)
          |> Ash.Query.select([:name])
          |> Ash.read!()

        assert Enum.map(distinct_only, & &1.name) |> Enum.sort() == [
                 "Alpha Capital",
                 "Beta Partners",
                 "Delta Holdings"
               ]

        for org <- distinct_only do
          assert %Ash.NotLoaded{type: :attribute, field: :tier} = org.tier
          assert %Ash.NotLoaded{type: :attribute, field: :score} = org.score
          assert %Ash.NotLoaded{type: :attribute, field: :secret_note} = org.secret_note
        end

        # Sort on :score + select([:name]) (Ash retains :score for keysets, masks :tier/:secret_note)
        sorted_orgs =
          Org
          |> Ash.Query.sort(score: :desc)
          |> Ash.Query.select([:name])
          |> Ash.read!()

        assert Enum.map(sorted_orgs, & &1.name) == [
                 "Alpha Capital",
                 "Beta Partners",
                 "Gamma Fund",
                 "Delta Holdings"
               ]

        for org <- sorted_orgs do
          assert %Ash.NotLoaded{type: :attribute, field: :tier} = org.tier
          assert %Ash.NotLoaded{type: :attribute, field: :secret_note} = org.secret_note
        end

        # 3. Expression calculation referencing unselected attribute (:score) + related (:org.tier)
        [alice, bob] =
          Member
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.select([:name])
          |> Ash.Query.load(:tier_score)
          |> Ash.read!()

        assert alice.tier_score == 140
        assert bob.tier_score == 60
        assert %Ash.NotLoaded{type: :attribute, field: :score} = alice.score
        assert %Ash.NotLoaded{type: :attribute, field: :role} = alice.role

        # 4. exists/2 with parent(threshold) where :threshold is unselected
        qualified_orgs =
          Org
          |> Ash.Query.filter(exists(members, score >= parent(threshold)))
          |> Ash.Query.select([:name])
          |> Ash.read!()

        assert Enum.map(qualified_orgs, & &1.name) == ["Alpha Capital"]
        assert %Ash.NotLoaded{type: :attribute, field: :threshold} = hd(qualified_orgs).threshold
      end
    end

    # --------------------------------------------------------------------------
    # Stage 4 Aggregates & Query-Level execute_aggregates/4
    # --------------------------------------------------------------------------

    describe "Stage 4 aggregates and execute_aggregates/4" do
      test "computes batched related aggregates, many_to_many join_filters, parent/1, and unrelated cross-store aggregates" do
        [o1, o2, _o3, _o4] = seed_orgs!()

        # Members
        seed!(PrimaryStore, Member, id: 1, org_id: o1.id, name: "Alice", score: 90, role: :lead)
        seed!(PrimaryStore, Member, id: 2, org_id: o1.id, name: "Bob", score: 70, role: :analyst)
        seed!(PrimaryStore, Member, id: 3, org_id: o2.id, name: "Cara", score: 60, role: :lead)

        # Tags & OrgTags (for many_to_many + join_filters)
        t1 = seed!(PrimaryStore, Tag, id: 1, name: "ESG")
        t2 = seed!(PrimaryStore, Tag, id: 2, name: "Credit")
        seed!(PrimaryStore, OrgTag, id: 1, org_id: o1.id, tag_id: t1.id, weight: 15)
        seed!(PrimaryStore, OrgTag, id: 2, org_id: o1.id, tag_id: t2.id, weight: 3)
        seed!(PrimaryStore, OrgTag, id: 3, org_id: o2.id, tag_id: t1.id, weight: 20)

        # Cross-store ExternalAlerts in SecondaryStore
        seed!(SecondaryStore, ExternalAlert,
          id: 1,
          org_id: o1.id,
          severity: :critical,
          message: "c1"
        )

        seed!(SecondaryStore, ExternalAlert, id: 2, org_id: o1.id, severity: :info, message: "i1")
        seed!(SecondaryStore, ExternalAlert, id: 3, org_id: o2.id, severity: :info, message: "i2")

        [loaded1, loaded2, loaded3] =
          Org
          |> Ash.Query.filter(id in [1, 2, 3])
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.load([
            :members_count,
            :has_members,
            :top_member_name,
            :member_names,
            :total_member_score,
            :min_member_score,
            :max_member_score,
            :avg_member_score,
            :tag_count,
            :weighted_tag_count,
            :qualified_members_count,
            :critical_external_alerts_count
          ])
          |> Ash.read!()

        # Org 1 (threshold 80 -> only Alice 90 qualifies; weighted tags >= 10 -> 1; critical alert -> 1)
        assert loaded1.members_count == 2
        assert loaded1.has_members == true
        assert loaded1.top_member_name == "Alice"
        assert loaded1.member_names == ["Alice", "Bob"]
        assert loaded1.total_member_score == 160
        assert loaded1.min_member_score == 70
        assert loaded1.max_member_score == 90
        assert loaded1.avg_member_score == 80.0
        assert loaded1.tag_count == 2
        assert loaded1.weighted_tag_count == 1
        assert loaded1.qualified_members_count == 1
        assert loaded1.critical_external_alerts_count == 1

        # Org 2 (threshold 50 -> Cara 60 qualifies; weighted tags >= 10 -> 1; critical alert -> 0)
        assert loaded2.members_count == 1
        assert loaded2.has_members == true
        assert loaded2.top_member_name == "Cara"
        assert loaded2.member_names == ["Cara"]
        assert loaded2.total_member_score == 60
        assert loaded2.tag_count == 1
        assert loaded2.weighted_tag_count == 1
        assert loaded2.qualified_members_count == 1
        assert loaded2.critical_external_alerts_count == 0

        # Org 3 (zero members/tags/alerts)
        assert loaded3.members_count == 0
        assert loaded3.has_members == false
        assert loaded3.top_member_name == nil
        assert loaded3.member_names == []
        assert loaded3.qualified_members_count == 0
        assert loaded3.critical_external_alerts_count == 0

        # Query-level execute_aggregates/4 via Ash.aggregate!
        aggs =
          Org
          |> Ash.Query.filter(tier == :gold)
          |> Ash.aggregate!([
            {:count, :count},
            {:sum_score, :sum, field: :score},
            {:min_score, :min, field: :score},
            {:max_score, :max, field: :score},
            {:avg_score, :avg, field: :score},
            {:any_gold, :exists},
            {:first_name, :first, field: :name, query: Ash.Query.sort(Org, score: :desc)},
            {:all_names, :list, field: :name, query: Ash.Query.sort(Org, name: :asc)}
          ])

        assert aggs.count == 2
        assert aggs.sum_score == 155
        assert aggs.min_score == 70
        assert aggs.max_score == 85
        assert aggs.avg_score == 77.5
        assert aggs.any_gold == true
        assert aggs.first_name == "Beta Partners"
        assert aggs.all_names == ["Beta Partners", "Gamma Fund"]
      end
    end

    # --------------------------------------------------------------------------
    # Stage 4 Calculations (Cross-Store exists/2 & Module Calculations)
    # --------------------------------------------------------------------------

    describe "Stage 4 calculations" do
      test "evaluates relational exists/2 across stores via hydrated fallback and module calculate/3 + sort" do
        [o1, o2, _o3, _o4] = seed_orgs!()

        seed!(PrimaryStore, Member, id: 1, org_id: o1.id, name: "Alice", score: 90, role: :lead)
        seed!(PrimaryStore, Member, id: 2, org_id: o2.id, name: "Cara", score: 60, role: :analyst)

        seed!(SecondaryStore, ExternalAlert,
          id: 1,
          org_id: o1.id,
          severity: :critical,
          message: "breach"
        )

        seed!(SecondaryStore, ExternalAlert, id: 2, org_id: o2.id, severity: :info, message: "ok")

        # Relational expression calculation exists(alerts, ...) across PrimaryStore -> SecondaryStore
        critical_orgs =
          Org
          |> Ash.Query.filter(has_critical_alert == true)
          |> Ash.Query.load(:has_critical_alert)
          |> Ash.read!()

        assert [%Org{id: 1, has_critical_alert: true}] = critical_orgs

        [o1_loaded, o2_loaded] =
          Org
          |> Ash.Query.filter(id in [1, 2])
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.load(:has_critical_alert)
          |> Ash.read!()

        assert o1_loaded.has_critical_alert == true
        assert o2_loaded.has_critical_alert == false

        # Module calculation MemberBonusCalc (requires load/3 + calculate/3) via Ash.Query.load
        # and expression calculation sorting via DataLayer + Stage 5 runtime_sort
        members_loaded =
          Member
          |> Ash.Query.load(:bonus)
          |> Ash.Query.sort(tier_score: :desc)
          |> Ash.read!()

        # Alice: 90 + 50 (platinum) = 140; Cara: 60 + 20 (gold) = 80
        assert Enum.map(members_loaded, &{&1.name, &1.bonus}) == [{"Alice", 140}, {"Cara", 80}]

        # Directly exercise Xitdb.Ash.Query module Calculation path (load/3 + calculate/3 + sort)
        calc = %Ash.Query.Calculation{
          name: :bonus,
          module: MemberBonusCalc,
          opts: [],
          load: :bonus,
          type: :integer,
          constraints: [],
          context: %{}
        }

        {:ok, q1} =
          Member
          |> Xitdb.Ash.Query.new(Domain)
          |> Xitdb.Ash.Query.add_calculation(calc, nil, Member)

        {:ok, q2} = Xitdb.Ash.Query.sort(q1, [bonus: :desc], Member)
        {:ok, q_results} = Xitdb.Ash.Query.execute(Store.current_db(PrimaryStore), q2, Member)
        assert Enum.map(q_results, &{&1.name, &1.bonus}) == [{"Alice", 140}, {"Cara", 80}]
      end
    end

    describe "Stage 3 partial prefilter and post-slice projection enrichment" do
      defmodule TrackingCalc do
        use Ash.Resource.Calculation

        @impl true
        def calculate(records, _opts, context) do
          if pid = context.source_context[:tracking_pid] do
            send(pid, {:tracking_calc_batch, length(records), Enum.map(records, & &1.name)})
          end

          Enum.map(records, fn r -> String.upcase(r.name) end)
        end
      end

      defmodule SlicedDomain do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          allow_unregistered?(true)
        end
      end

      defmodule SlicedItem do
        use Ash.Resource,
          domain: SlicedDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:query_sliced_items)
        end

        attributes do
          attribute(:id, :integer,
            primary_key?: true,
            allow_nil?: false,
            writable?: true,
            public?: true
          )

          attribute(:name, :string, allow_nil?: false, public?: true)
          attribute(:active, :boolean, default: true, allow_nil?: false, public?: true)
          attribute(:score, :integer, default: 0, allow_nil?: false, public?: true)
        end

        calculations do
          calculate(:doubled_score, :integer, expr(score * 2))
          calculate(:upper_name, :string, {TrackingCalc, []})
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :name, :active, :score])
          end
        end
      end

      test "splits pure-attribute AND conjuncts before Stage 4 and evaluates projection-only calcs after Stage 5 limit" do
        for {id, name, active, score} <- [
              {1, "Alpha", true, 10},
              {2, "Bravo", true, 30},
              {3, "Charlie", false, 50},
              {4, "Delta", true, 20}
            ] do
          Ash.create!(SlicedItem, %{id: id, name: name, active: active, score: score},
            domain: SlicedDomain
          )
        end

        require Ash.Query

        results =
          SlicedItem
          |> Ash.Query.set_context(%{tracking_pid: self()})
          |> Ash.Query.filter(active == true and doubled_score >= 40)
          |> Ash.Query.sort(score: :desc)
          |> Ash.Query.limit(1)
          |> Ash.Query.load(:upper_name)
          |> Ash.read!(domain: SlicedDomain)

        assert [%{id: 2, name: "Bravo", upper_name: "BRAVO"}] = results

        # TrackingCalc was only invoked on the 1 post-limit record, NOT on Delta or Charlie
        assert_received {:tracking_calc_batch, 1, ["Bravo"]}
      end
    end

    describe "Query engine edge-case regressions and indexed-vs-unindexed oracle" do
      defmodule QueryRegressionsDomain do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          allow_unregistered?(true)
        end
      end

      defmodule CiJoinChild do
        use Ash.Resource,
          domain: QueryRegressionsDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:q_ci_join_children)
        end

        attributes do
          integer_primary_key(:id, writable?: true)
          attribute(:parent_slug, :string, allow_nil?: false, public?: true)
          attribute(:label, :string, allow_nil?: false, public?: true)
          attribute(:priority, :integer, default: 0, allow_nil?: false, public?: true)
          attribute(:min_score, :integer, default: 0, allow_nil?: false, public?: true)
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :parent_slug, :label, :priority, :min_score])
          end

          update :update do
            primary?(true)
            accept([:label, :priority, :min_score])
          end
        end
      end

      defmodule CiJoinParent do
        use Ash.Resource,
          domain: QueryRegressionsDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:q_ci_join_parents)
          index([:score])
        end

        attributes do
          integer_primary_key(:id, writable?: true)
          attribute(:slug, :ci_string, allow_nil?: false, public?: true)
          attribute(:score, :integer, default: 0, allow_nil?: false, public?: true)
        end

        relationships do
          has_many :children, CiJoinChild do
            source_attribute(:slug)
            destination_attribute(:parent_slug)
            validate_destination_attribute?(false)
            public?(true)
          end
        end

        aggregates do
          count(:child_count, :children)

          first :top_child_label, :children, :label do
            sort(priority: :desc)
          end

          count :eligible_child_count, :children do
            filter(expr(min_score <= parent(score)))
          end
        end

        calculations do
          calculate(:has_v1_child, :boolean, expr(exists(children, label == "v1")))
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :slug, :score])
          end
        end
      end

      defmodule IndexedOracleItem do
        use Ash.Resource,
          domain: QueryRegressionsDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:q_oracle_indexed)
          index([:tag])
          index([:score])
          index([:tag, :score])
          index([:name])
        end

        attributes do
          integer_primary_key(:id, writable?: true)
          attribute(:tag, :string, public?: true)
          attribute(:score, :integer, public?: true)
          attribute(:name, :string, public?: true)
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :tag, :score, :name])
          end
        end
      end

      defmodule UnindexedOracleItem do
        use Ash.Resource,
          domain: QueryRegressionsDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:q_oracle_unindexed)
        end

        attributes do
          integer_primary_key(:id, writable?: true)
          attribute(:tag, :string, public?: true)
          attribute(:score, :integer, public?: true)
          attribute(:name, :string, public?: true)
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :tag, :score, :name])
          end
        end
      end

      test "handles :ci_string <-> :string joins, rel.sort/parent filter aggregates, select + sum, agg sort + limit, and cross-type numeric filters" do
        p1 =
          Ash.create!(CiJoinParent, %{id: 1, slug: "Polar.CA", score: 10},
            domain: QueryRegressionsDomain
          )

        p2 =
          Ash.create!(CiJoinParent, %{id: 2, slug: "Nordic.NO", score: 25},
            domain: QueryRegressionsDomain
          )

        c1 =
          Ash.create!(
            CiJoinChild,
            %{id: 101, parent_slug: "polar.ca", label: "v1", priority: 5, min_score: 5},
            domain: QueryRegressionsDomain
          )

        _c2 =
          Ash.create!(
            CiJoinChild,
            %{id: 102, parent_slug: "POLAR.ca", label: "top-polar", priority: 20, min_score: 50},
            domain: QueryRegressionsDomain
          )

        _c3 =
          Ash.create!(
            CiJoinChild,
            %{id: 103, parent_slug: "nordic.no", label: "solo", priority: 1, min_score: 10},
            domain: QueryRegressionsDomain
          )

        loaded =
          CiJoinParent
          |> Ash.Query.load([:child_count, :top_child_label, :eligible_child_count])
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!(domain: QueryRegressionsDomain)

        assert Enum.map(
                 loaded,
                 &{&1.id, &1.child_count, &1.top_child_label, &1.eligible_child_count}
               ) ==
                 [
                   {1, 2, "top-polar", 1},
                   {2, 1, "solo", 1}
                 ]

        # Sort referencing aggregate + limit(1)
        assert [%{id: 1, child_count: 2}] =
                 CiJoinParent
                 |> Ash.Query.load(:child_count)
                 |> Ash.Query.sort(child_count: :desc)
                 |> Ash.Query.limit(1)
                 |> Ash.read!(domain: QueryRegressionsDomain)

        # Cross-type float literal vs integer attribute filter
        assert [%{id: 2}] =
                 CiJoinParent
                 |> Ash.Query.filter(score > 10.5)
                 |> Ash.read!(domain: QueryRegressionsDomain)

        assert [%{id: 1}] =
                 CiJoinParent
                 |> Ash.Query.filter(score < 10.5)
                 |> Ash.read!(domain: QueryRegressionsDomain)

        assert [] ==
                 CiJoinParent
                 |> Ash.Query.filter(score == 10.5)
                 |> Ash.read!(domain: QueryRegressionsDomain)

        assert [%{id: 1}] =
                 CiJoinParent
                 |> Ash.Query.filter(score == 10.0)
                 |> Ash.read!(domain: QueryRegressionsDomain)

        # Ash.Query.select([:id]) + Ash.sum!(query, :score)
        sum_q = Ash.Query.select(CiJoinParent, [:id])
        assert Ash.sum!(sum_q, :score, domain: QueryRegressionsDomain) == 35

        # Historical xitdb_moment in exists(...) filter and Ash.calculate!/3
        m1 = Store.root(PrimaryStore).moment
        _c1_updated = Ash.update!(c1, %{label: "v2"}, domain: QueryRegressionsDomain)

        assert [] ==
                 CiJoinParent
                 |> Ash.Query.filter(exists(children, label == "v1"))
                 |> Ash.read!(domain: QueryRegressionsDomain)

        assert [%{id: 1}] =
                 CiJoinParent
                 |> Ash.Query.set_context(%{xitdb_moment: m1})
                 |> Ash.Query.filter(exists(children, label == "v1"))
                 |> Ash.read!(domain: QueryRegressionsDomain)

        assert Ash.calculate!(p1, :has_v1_child,
                 domain: QueryRegressionsDomain,
                 context: %{xitdb_moment: m1}
               ) == true

        assert Ash.calculate!(p1, :has_v1_child, domain: QueryRegressionsDomain) == false

        assert Ash.calculate!(p2, :has_v1_child,
                 context: %{xitdb_moment: m1},
                 domain: QueryRegressionsDomain
               ) == false
      end

      test "scopes unrelated exists(ContextTenantNote, ...) to the active query tenant" do
        seed!(PrimaryStore, ContextTenantNote, [id: 1, code: "target", body: "T1"], "tenant_a")
        seed!(PrimaryStore, ContextTenantNote, [id: 2, code: "other", body: "T2"], "tenant_b")

        seed!(PrimaryStore, ContextTenantNote, [id: 10, code: "probe", body: "P1"], "tenant_a")
        seed!(PrimaryStore, ContextTenantNote, [id: 20, code: "probe", body: "P2"], "tenant_b")

        assert [%{id: 10}] =
                 ContextTenantNote
                 |> Ash.Query.set_tenant("tenant_a")
                 |> Ash.Query.filter(
                   code == "probe" and exists(ContextTenantNote, code == "target")
                 )
                 |> Ash.read!(domain: Domain)

        assert [] ==
                 ContextTenantNote
                 |> Ash.Query.set_tenant("tenant_b")
                 |> Ash.Query.filter(
                   code == "probe" and exists(ContextTenantNote, code == "target")
                 )
                 |> Ash.read!(domain: Domain)
      end

      property "indexed queries return identical IDs to unindexed full scans across filters, sorts, limits, and offsets" do
        row_gen =
          uniq_list_of(integer(1..50), min_length: 1, max_length: 8)
          |> bind(fn ids ->
            tuple_gens =
              Enum.map(ids, fn id ->
                gen all(
                      tag <- member_of(["alpha", "beta", "gamma", nil]),
                      score <- one_of([constant(nil), integer(-20..20)]),
                      name <- one_of([constant(nil), member_of(["a", "b", "c", "d"])])
                    ) do
                  %{id: id, tag: tag, score: score, name: name}
                end
              end)

            fixed_list(tuple_gens)
          end)

        op_gen =
          one_of([
            tuple({constant(:tag_eq), member_of(["alpha", "beta", "missing"])}),
            tuple(
              {constant(:tag_in),
               list_of(member_of(["alpha", "beta", "gamma"]), min_length: 1, max_length: 2)}
            ),
            tuple({constant(:tag_is_nil), boolean()}),
            tuple(
              {constant(:score_cmp), member_of([:lt, :lte, :gt, :gte, :eq]), integer(-20..20)}
            ),
            tuple({constant(:score_is_nil), boolean()}),
            tuple({constant(:combo), member_of(["alpha", "beta"]), integer(-10..10)})
          ])

        check all(
                rows <- row_gen,
                filter_spec <- op_gen,
                sort_dir <- member_of([:asc, :desc]),
                offset <- integer(0..3),
                limit <- integer(1..5),
                max_runs: 25
              ) do
          Ash.bulk_destroy!(IndexedOracleItem, :destroy, %{}, domain: QueryRegressionsDomain)
          Ash.bulk_destroy!(UnindexedOracleItem, :destroy, %{}, domain: QueryRegressionsDomain)

          for row <- rows do
            Ash.create!(IndexedOracleItem, row, domain: QueryRegressionsDomain)
            Ash.create!(UnindexedOracleItem, row, domain: QueryRegressionsDomain)
          end

          apply_oracle_query = fn resource ->
            q =
              case filter_spec do
                {:tag_eq, v} ->
                  Ash.Query.filter(resource, tag == ^v)

                {:tag_in, vs} ->
                  Ash.Query.filter(resource, tag in ^vs)

                {:tag_is_nil, true} ->
                  Ash.Query.filter(resource, is_nil(tag))

                {:tag_is_nil, false} ->
                  Ash.Query.filter(resource, not is_nil(tag))

                {:score_cmp, :lt, v} ->
                  Ash.Query.filter(resource, score < ^v)

                {:score_cmp, :lte, v} ->
                  Ash.Query.filter(resource, score <= ^v)

                {:score_cmp, :gt, v} ->
                  Ash.Query.filter(resource, score > ^v)

                {:score_cmp, :gte, v} ->
                  Ash.Query.filter(resource, score >= ^v)

                {:score_cmp, :eq, v} ->
                  Ash.Query.filter(resource, score == ^v)

                {:score_is_nil, true} ->
                  Ash.Query.filter(resource, is_nil(score))

                {:score_is_nil, false} ->
                  Ash.Query.filter(resource, not is_nil(score))

                {:combo, t, s} ->
                  Ash.Query.filter(resource, tag == ^t and score >= ^s)
              end

            q
            |> Ash.Query.sort([{:score, sort_dir}, {:id, :asc}])
            |> Ash.Query.offset(offset)
            |> Ash.Query.limit(limit)
            |> Ash.read!(domain: QueryRegressionsDomain)
            |> Enum.map(& &1.id)
          end

          assert apply_oracle_query.(IndexedOracleItem) ==
                   apply_oracle_query.(UnindexedOracleItem)
        end
      end
    end

    describe "UnsignedInteger and custom xitdb_index_key/2 Ash.Type B+Tree range queries" do
      defmodule CustomCentsType do
        use Ash.Type

        @impl true
        def storage_type(_), do: :binary

        @impl true
        def matches_type?(v, _), do: is_integer(v)

        @impl true
        def cast_input(nil, _), do: {:ok, nil}
        def cast_input(v, _) when is_integer(v), do: {:ok, v}
        def cast_input(_, _), do: :error

        @impl true
        def cast_stored(nil, _), do: {:ok, nil}
        def cast_stored({:tagged, "ct", <<v::signed-big-64>>}, _), do: {:ok, v}
        def cast_stored(v, _) when is_integer(v), do: {:ok, v}
        def cast_stored(_, _), do: :error

        @impl true
        def dump_to_native(nil, _), do: {:ok, nil}

        def dump_to_native(v, _) when is_integer(v),
          do: {:ok, {:tagged, "ct", <<v::signed-big-64>>}}

        def dump_to_native(_, _), do: :error

        def xitdb_index_key(v, _constraints) when is_integer(v),
          do: Xitdb.Key.encode_i64_be(v)

        def xitdb_fixed_width?(_constraints), do: true
      end

      defmodule UnsignedDomain do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          allow_unregistered?(true)
        end
      end

      defmodule RangeHookItem do
        use Ash.Resource,
          domain: UnsignedDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:query_range_hook_items)
          index([:big_uint])
          index([:cents])
        end

        attributes do
          integer_primary_key(:id)
          attribute(:big_uint, Xitdb.Ash.Types.UnsignedInteger, public?: true)
          attribute(:cents, CustomCentsType, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      @max_i64 9_223_372_036_854_775_807
      @max_u64 18_446_744_073_709_551_615

      test "supports <, <=, ==, >=, > range scans on UnsignedInteger (> max(i64)) and custom xitdb_index_key/2 types" do
        values = [
          {10, -500},
          {@max_i64, -1},
          {@max_i64 + 1, 0},
          {@max_u64 - 10, 250},
          {@max_u64, 1000}
        ]

        for {u, c} <- values do
          Ash.create!(RangeHookItem, %{big_uint: u, cents: c}, domain: UnsignedDomain)
        end

        above_i64 =
          RangeHookItem
          |> Ash.Query.filter(big_uint > ^@max_i64)
          |> Ash.Query.sort(big_uint: :asc)
          |> Ash.read!(domain: UnsignedDomain)

        assert Enum.map(above_i64, & &1.big_uint) == [@max_i64 + 1, @max_u64 - 10, @max_u64]

        window_u64 =
          RangeHookItem
          |> Ash.Query.filter(big_uint >= ^@max_i64 and big_uint < ^@max_u64)
          |> Ash.Query.sort(big_uint: :asc)
          |> Ash.read!(domain: UnsignedDomain)

        assert Enum.map(window_u64, & &1.big_uint) == [@max_i64, @max_i64 + 1, @max_u64 - 10]

        assert [%{big_uint: @max_u64}] =
                 RangeHookItem
                 |> Ash.Query.filter(big_uint == ^@max_u64)
                 |> Ash.read!(domain: UnsignedDomain)

        cents_window =
          RangeHookItem
          |> Ash.Query.filter(cents > -500 and cents <= 250)
          |> Ash.Query.sort(cents: :asc)
          |> Ash.read!(domain: UnsignedDomain)

        assert Enum.map(cents_window, & &1.cents) == [-1, 0, 250]
      end
    end

    describe "Chained expression calculations with read preparations (Ash 3.37.5+ recursion regression)" do
      defmodule PrepDomain do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          allow_unregistered?(true)
        end
      end

      defmodule PrepOrg do
        use Ash.Resource,
          domain: PrepDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:query_prep_orgs)
        end

        attributes do
          integer_primary_key(:id)
          attribute(:name, :string, allow_nil?: false, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      defmodule PrepAlert do
        use Ash.Resource,
          domain: PrepDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(SecondaryStore)
          collection(:query_prep_alerts)
        end

        attributes do
          integer_primary_key(:id)
          attribute(:profile_id, :integer, allow_nil?: false, public?: true)
          attribute(:severity, :atom, default: :info, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      defmodule PrepProfile do
        use Ash.Resource,
          domain: PrepDomain,
          data_layer: Xitdb.Ash.DataLayer

        require Ash.Query

        xitdb do
          store(PrimaryStore)
          collection(:query_prep_profiles)
        end

        preparations do
          prepare(build(load: [:name, :display_name]))
        end

        attributes do
          integer_primary_key(:id)
          attribute(:first_name, :string, allow_nil?: false, public?: true)
          attribute(:last_name, :string, default: "", allow_nil?: false, public?: true)
          attribute(:preferred_name, :string, public?: true)
          attribute(:score, :integer, default: 10, allow_nil?: false, public?: true)
          attribute(:org_id, :integer, public?: true)
        end

        relationships do
          belongs_to :org, PrepOrg do
            attribute_type(:integer)
            source_attribute(:org_id)
            destination_attribute(:id)
            allow_nil?(true)
            public?(true)
          end

          has_many :alerts, PrepAlert do
            destination_attribute(:profile_id)
            public?(true)
          end
        end

        calculations do
          calculate(
            :name,
            :string,
            expr(
              if is_nil(last_name) or last_name == "" do
                if is_nil(first_name), do: "", else: first_name
              else
                if is_nil(first_name) or first_name == "" do
                  last_name
                else
                  first_name <> " " <> last_name
                end
              end
            )
          )

          calculate(
            :display_name,
            :string,
            expr(
              if not is_nil(preferred_name) and preferred_name != "" do
                preferred_name
              else
                name
              end
            )
          )

          calculate(
            :org_label,
            :string,
            expr(display_name <> " @ " <> if(is_nil(org.name), do: "none", else: org.name))
          )

          calculate :scaled, :integer, expr(score * ^arg(:factor)) do
            argument(:factor, :integer, allow_nil?: false)
          end

          calculate(
            :combined_scaled,
            :integer,
            expr(scaled(factor: 2) + scaled(factor: 3))
          )

          calculate(:inner_has_alert, :boolean, expr(exists(alerts, true)))
          calculate(:outer_has_alert, :boolean, expr(inner_has_alert))
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      defmodule PrepUser do
        use Ash.Resource,
          domain: PrepDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:query_prep_users)
        end

        attributes do
          integer_primary_key(:id)
          attribute(:email, :string, allow_nil?: false, public?: true)
          attribute(:profile_id, :integer, public?: true)
        end

        relationships do
          belongs_to :profile, PrepProfile do
            attribute_type(:integer)
            source_attribute(:profile_id)
            destination_attribute(:id)
            allow_nil?(true)
            public?(true)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      defmodule PrepRelationalProfile do
        use Ash.Resource,
          domain: PrepDomain,
          data_layer: Xitdb.Ash.DataLayer

        require Ash.Query

        xitdb do
          store(PrimaryStore)
          collection(:query_prep_rel_profiles)
        end

        preparations do
          prepare(build(load: [:org_label]))
        end

        attributes do
          integer_primary_key(:id)
          attribute(:label, :string, allow_nil?: false, public?: true)
          attribute(:org_id, :integer, public?: true)
        end

        relationships do
          belongs_to :org, PrepOrg do
            attribute_type(:integer)
            source_attribute(:org_id)
            destination_attribute(:id)
            allow_nil?(true)
            public?(true)
          end
        end

        calculations do
          calculate(
            :org_label,
            :string,
            expr(label <> ":" <> if(is_nil(org.name), do: "none", else: org.name))
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end

      @tag timeout: 5_000
      test "evaluates chained expression calculations under prepare build(load: ...) without recursion" do
        org = Ash.create!(PrepOrg, %{name: "Acme Capital"}, domain: PrepDomain)

        p1 =
          Ash.create!(
            PrepProfile,
            %{first_name: "Alice", last_name: "Smith", score: 10, org_id: org.id},
            domain: PrepDomain
          )

        p2 =
          Ash.create!(
            PrepProfile,
            %{
              first_name: "Robert",
              last_name: "Jones",
              preferred_name: "Bob",
              score: 7,
              org_id: nil
            },
            domain: PrepDomain
          )

        Ash.create!(PrepUser, %{email: "alice@example.com", profile_id: p1.id},
          domain: PrepDomain
        )

        Ash.create!(PrepAlert, %{profile_id: p1.id, severity: :critical}, domain: PrepDomain)

        # 1. Direct read triggering `prepare build(load: [:name, :display_name])`
        profiles =
          PrepProfile
          |> Ash.Query.sort(display_name: :asc)
          |> Ash.read!(domain: PrepDomain)

        assert Enum.map(profiles, &{&1.name, &1.display_name}) == [
                 {"Alice Smith", "Alice Smith"},
                 {"Robert Jones", "Bob"}
               ]

        # 2. Filter on chained expression calculation
        assert [%{id: id_p1, display_name: "Alice Smith"}] =
                 PrepProfile
                 |> Ash.Query.filter(display_name == "Alice Smith")
                 |> Ash.read!(domain: PrepDomain)

        assert id_p1 == p1.id

        # 3. Loading via parent relationship
        [user] =
          PrepUser
          |> Ash.Query.load(:profile)
          |> Ash.read!(domain: PrepDomain)

        assert user.profile.display_name == "Alice Smith"

        # 4. Ash.load!/2 for chained + relational expression calcs (both populated and nil org)
        [loaded_p1, loaded_p2] =
          Ash.load!(profiles, [:display_name, :org_label], domain: PrepDomain)

        assert loaded_p1.org_label == "Alice Smith @ Acme Capital"
        assert loaded_p2.org_label == "Bob @ none"

        # 5. Ash.calculate!/2 (DataLayer.calculate/3)
        assert Ash.calculate!(p1, :display_name, domain: PrepDomain) == "Alice Smith"
        assert Ash.calculate!(p2, :display_name, domain: PrepDomain) == "Bob"

        # 6. Repeated parameterized calc (`scaled(factor: 2) + scaled(factor: 3)`) alongside
        #    explicitly loaded `scaled(factor: 10)` in the same query (must not collide)
        [calc_p1] =
          PrepProfile
          |> Ash.Query.filter(id == ^p1.id)
          |> Ash.Query.load([{:scaled, %{factor: 10}}, :combined_scaled])
          |> Ash.read!(domain: PrepDomain)

        assert calc_p1.scaled == 100
        assert calc_p1.combined_scaled == 50

        # 7. Nested exists/2 inside a chained expression calculation
        [alert_p1, alert_p2] =
          PrepProfile
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.load(:outer_has_alert)
          |> Ash.read!(domain: PrepDomain)

        assert alert_p1.outer_has_alert == true
        assert alert_p2.outer_has_alert == false
      end

      @tag timeout: 5_000
      test "evaluates preparation-loaded relationship expression calculations without re-entering read preparations" do
        org = Ash.create!(PrepOrg, %{name: "Northleaf"}, domain: PrepDomain)

        Ash.create!(PrepRelationalProfile, %{label: "Lead", org_id: org.id}, domain: PrepDomain)
        Ash.create!(PrepRelationalProfile, %{label: "Solo", org_id: nil}, domain: PrepDomain)

        rows =
          PrepRelationalProfile
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!(domain: PrepDomain)

        assert Enum.map(rows, & &1.org_label) == ["Lead:Northleaf", "Solo:none"]
      end

      @tag timeout: 5_000
      test "hardens tighter index range bounds, reversed literal comparisons, contradictions, select masking, and nested as_of" do
        org = seed!(PrimaryStore, Org, id: 901, name: "BoundOrg", slug: "bound-org", tier: :gold)

        for {{name, score}, idx} <-
              Enum.with_index(
                [{"m10", 10}, {"m20", 20}, {"m30", 30}, {"m40", 40}, {"m50", 50}],
                1
              ) do
          seed!(PrimaryStore, Member,
            id: 900 + idx,
            name: name,
            score: score,
            org_id: org.id
          )
        end

        # Tighter lower & upper bounds (kills tighter_min / tighter_max / key1 > key2)
        assert ["m30", "m40"] ==
                 Member
                 |> Ash.Query.filter(score > 10 and score > 25 and score < 100 and score < 45)
                 |> Ash.Query.sort(score: :asc)
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        # >= vs > on same bound value, <= vs < on same bound value
        assert ["m30", "m40"] ==
                 Member
                 |> Ash.Query.filter(score >= 20 and score > 20 and score <= 50 and score < 50)
                 |> Ash.Query.sort(score: :asc)
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        # Reversed literal comparisons (literal on left, attr on right)
        assert ["m30", "m40"] ==
                 Member
                 |> Ash.Query.filter(20 < score and 50 > score)
                 |> Ash.Query.sort(score: :asc)
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        # Disjoint IN contradiction and false conjunct
        assert [] ==
                 Member
                 |> Ash.Query.filter(score in [10, 20] and score in [30, 40])
                 |> Ash.read!(domain: Domain)

        assert [] ==
                 Member
                 |> Ash.Query.filter(score > 0 and false)
                 |> Ash.read!(domain: Domain)

        # select masking (to_mask != []) hides unselected attributes as %Ash.NotLoaded{}
        [masked] =
          Member
          |> Ash.Query.filter(name == "m30")
          |> Ash.Query.select([:name])
          |> Ash.read!(domain: Domain)

        assert masked.name == "m30"
        assert match?(%Ash.NotLoaded{}, masked.score)

        # Nested Store.with_as_of reuses handle (Process.get({:xitdb_as_of_db, store}) == handle)
        m_now = Xitdb.Ash.Store.root(PrimaryStore).moment

        Xitdb.Ash.Store.with_as_of(PrimaryStore, m_now, fn ->
          Xitdb.Ash.Store.with_as_of(PrimaryStore, m_now, fn ->
            assert length(Ash.read!(Member, domain: Domain)) == 5
          end)
        end)
      end

      @tag timeout: 5_000
      test "hardens unrelated exists with parent(), step join_filter without parent(), and composite/leading index hops" do
        org1 = seed!(PrimaryStore, Org, id: 911, name: "RelOrg1", slug: "rel-org-1", tier: :gold)

        org2 =
          seed!(PrimaryStore, Org, id: 912, name: "RelOrg2", slug: "rel-org-2", tier: :silver)

        seed!(PrimaryStore, Member, id: 911, name: "R1", score: 80, role: :lead, org_id: org1.id)

        seed!(PrimaryStore, Member,
          id: 912,
          name: "R2",
          score: 20,
          role: :analyst,
          org_id: org2.id
        )

        # Unrelated exists(ExternalAlert, org_id == parent(org_id)) -> exercises L1635
        seed!(SecondaryStore, ExternalAlert, id: 9901, org_id: org1.id, severity: "high")

        assert ["R1"] ==
                 Member
                 |> Ash.Query.filter(exists(ExternalAlert, org_id == parent(org_id)))
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        # Filtered relationship load without parent() -> exercises apply_step_join_filter (L2733, L2741)
        loaded =
          [org1, org2]
          |> Ash.load!([members: Ash.Query.filter(Member, score >= 50)], domain: Domain)

        assert Enum.map(Enum.at(loaded, 0).members, & &1.name) == ["R1"]
        assert Enum.at(loaded, 1).members == []

        # Filter on expression calc (:tier_score) and module calc (:bonus) (kills L1417, L3226, L1350)
        assert ["R1"] ==
                 Member
                 |> Ash.Query.filter(tier_score >= 100)
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        assert ["R1"] ==
                 Member
                 |> Ash.Query.filter(bonus > 50)
                 |> Ash.read!(domain: Domain)
                 |> Enum.map(& &1.name)

        # No select (to_mask == []) keeps all attributes loaded (kills L3777)
        [full_m] =
          Member
          |> Ash.Query.filter(name == "R1")
          |> Ash.read!(domain: Domain)

        assert full_m.score == 80

        # no_attributes? relationship load (exercises L2567)
        loaded_alerts = Ash.load!(org1, :all_alerts, domain: Domain)
        assert Enum.map(loaded_alerts.all_alerts, & &1.severity) == [:high]
      end

      defmodule AggTypesDomain do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          allow_unregistered?(true)
        end
      end

      defmodule AggTypeItem do
        use Ash.Resource,
          domain: AggTypesDomain,
          data_layer: Xitdb.Ash.DataLayer

        xitdb do
          store(PrimaryStore)
          collection(:q_agg_type_items)
        end

        attributes do
          integer_primary_key(:id, writable?: true)
          attribute(:dec_val, :decimal, public?: true)
          attribute(:date_val, :date, public?: true)
          attribute(:time_val, :time, public?: true)
          attribute(:ndt_val, :naive_datetime, public?: true)
          attribute(:dt_val, :utc_datetime, public?: true)
          attribute(:ci_val, :ci_string, public?: true)
          attribute(:int_val, :integer, public?: true)
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept([:id, :dec_val, :date_val, :time_val, :ndt_val, :dt_val, :ci_val, :int_val])
          end
        end
      end

      test "min/max aggregates compare Decimal, Date, Time, NaiveDateTime, DateTime, CiString, and equal values" do
        Ash.create!(
          AggTypeItem,
          %{
            id: 1,
            dec_val: Decimal.new("10.5"),
            date_val: ~D[2025-05-01],
            time_val: ~T[12:00:00],
            ndt_val: ~N[2025-05-01 12:00:00],
            dt_val: ~U[2025-05-01 12:00:00Z],
            ci_val: "bravo",
            int_val: 5
          },
          domain: AggTypesDomain
        )

        Ash.create!(
          AggTypeItem,
          %{
            id: 2,
            dec_val: Decimal.new("2.5"),
            date_val: ~D[2025-01-01],
            time_val: ~T[08:00:00],
            ndt_val: ~N[2025-01-01 08:00:00],
            dt_val: ~U[2025-01-01 08:00:00Z],
            ci_val: "Alpha",
            int_val: 5
          },
          domain: AggTypesDomain
        )

        Ash.create!(
          AggTypeItem,
          %{
            id: 3,
            dec_val: Decimal.new("20.0"),
            date_val: ~D[2025-12-31],
            time_val: ~T[23:59:59],
            ndt_val: ~N[2025-12-31 23:59:59],
            dt_val: ~U[2025-12-31 23:59:59Z],
            ci_val: "charlie",
            int_val: 9
          },
          domain: AggTypesDomain
        )

        aggs =
          AggTypeItem
          |> Ash.aggregate!(
            [
              {:min_dec, :min, field: :dec_val},
              {:max_dec, :max, field: :dec_val},
              {:min_date, :min, field: :date_val},
              {:max_date, :max, field: :date_val},
              {:min_time, :min, field: :time_val},
              {:max_time, :max, field: :time_val},
              {:min_ndt, :min, field: :ndt_val},
              {:max_ndt, :max, field: :ndt_val},
              {:min_dt, :min, field: :dt_val},
              {:max_dt, :max, field: :dt_val},
              {:min_ci, :min, field: :ci_val},
              {:max_ci, :max, field: :ci_val},
              {:min_int, :min, field: :int_val},
              {:max_int, :max, field: :int_val}
            ],
            domain: AggTypesDomain
          )

        assert Decimal.equal?(aggs.min_dec, Decimal.new("2.5"))
        assert Decimal.equal?(aggs.max_dec, Decimal.new("20.0"))
        assert aggs.min_date == ~D[2025-01-01]
        assert aggs.max_date == ~D[2025-12-31]
        assert aggs.min_time == ~T[08:00:00]
        assert aggs.max_time == ~T[23:59:59]
        assert NaiveDateTime.compare(aggs.min_ndt, ~N[2025-01-01 08:00:00]) == :eq
        assert NaiveDateTime.compare(aggs.max_ndt, ~N[2025-12-31 23:59:59]) == :eq
        assert DateTime.compare(aggs.min_dt, ~U[2025-01-01 08:00:00Z]) == :eq
        assert DateTime.compare(aggs.max_dt, ~U[2025-12-31 23:59:59Z]) == :eq
        assert Ash.CiString.value(aggs.min_ci) == "Alpha"
        assert Ash.CiString.value(aggs.max_ci) == "charlie"
        assert aggs.min_int == 5
        assert aggs.max_int == 9
      end

      test "indexed range tightening and contradictory bounds return exact results (kills L951-980)" do
        orgs = seed_orgs!()
        top_tier = Enum.find(orgs, &(&1.id == 1)).tier

        # Lower-bound tightening in both orders (key1 > key2 and key2 > key1) + exclusive vs inclusive
        assert [1] ==
                 Org
                 |> Ash.Query.filter(score >= 90 and score >= 70)
                 |> Ash.read!()
                 |> Enum.map(& &1.id)

        assert [1] ==
                 Org
                 |> Ash.Query.filter(score >= 70 and score >= 90)
                 |> Ash.read!()
                 |> Enum.map(& &1.id)

        assert [1] ==
                 Org
                 |> Ash.Query.filter(score > 85 and score >= 85)
                 |> Ash.read!()
                 |> Enum.map(& &1.id)

        assert [1] ==
                 Org
                 |> Ash.Query.filter(score >= 85 and score > 85)
                 |> Ash.read!()
                 |> Enum.map(& &1.id)

        # Contradictory ranges (exclusive equality and inverted bounds)
        assert [] ==
                 Org
                 |> Ash.Query.filter(score > 85 and score < 85)
                 |> Ash.read!()

        assert [] ==
                 Org
                 |> Ash.Query.filter(score >= 95 and score <= 80)
                 |> Ash.read!()

        # Verify Stage 1 index narrowing (not just Stage 4 residual filter) uses the tighter lower bound
        db = PrimaryStore.current_db()

        for q <- [
              Ash.Query.filter(Org, tier == ^top_tier and score >= 90 and score >= 70),
              Ash.Query.filter(Org, tier == ^top_tier and score >= 70 and score >= 90),
              Ash.Query.filter(Org, tier == ^top_tier and score > 85 and score >= 85),
              Ash.Query.filter(Org, tier == ^top_tier and score >= 85 and score > 85)
            ] do
          {:ok, dl_q} = Ash.Query.data_layer_query(q)
          assert {:ok, [%{id: 1}], stats} = Xitdb.Ash.Query.execute_with_stats(db, dl_q, Org)
          assert stats.narrowing_strategy == :secondary_index
          assert stats.candidate_count == 1
        end
      end

      test "preresolve_unrelated_exists leaves non-Xitdb data_layer resources untouched (kills L1635)" do
        _orgs = seed_orgs!()
        db = PrimaryStore.current_db()

        ext_exists = %Ash.Query.Exists{
          related?: false,
          at_path: [],
          resource: SimpleExternalRes,
          expr: true
        }

        assert ^ext_exists =
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db,
                   Org,
                   ext_exists,
                   nil,
                   Domain,
                   %{}
                 )

        nil_exists = %Ash.Query.Exists{
          related?: false,
          at_path: [],
          resource: nil,
          expr: true
        }

        assert ^nil_exists =
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db,
                   Org,
                   nil_exists,
                   nil,
                   Domain,
                   %{}
                 )

        # Unrelated Xitdb resource (Org) MUST be resolved to a boolean literal (not left as %Exists{})
        org_exists = %Ash.Query.Exists{
          related?: false,
          at_path: [],
          resource: Org,
          expr: Ash.Filter.parse!(Org, name: "Alpha Capital").expression
        }

        assert true ==
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db,
                   Member,
                   org_exists,
                   nil,
                   Domain,
                   %{}
                 )

        org_miss = %Ash.Query.Exists{
          related?: false,
          at_path: [],
          resource: Org,
          expr: Ash.Filter.parse!(Org, name: "No Such Org").expression
        }

        assert false ==
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db,
                   Member,
                   org_miss,
                   nil,
                   Domain,
                   %{}
                 )
      end

      test "Stage 1 range tightening/contradiction on multi-record partition, flipped operators, full select, actor context, and aggregate defaults" do
        [o1, o2, o3, _o4] = seed_orgs!()
        db = PrimaryStore.current_db()

        # tier: :gold has BOTH o2 (score: 85) and o3 (score: 70), so score bounds must tighten candidate_count from 2 to 1
        for {q, expected_id} <- [
              {Ash.Query.filter(Org, tier == :gold and score >= 70 and score > 70), o2.id},
              {Ash.Query.filter(Org, tier == :gold and score > 70 and score >= 70), o2.id},
              {Ash.Query.filter(Org, tier == :gold and score >= 70 and score >= 85), o2.id},
              {Ash.Query.filter(Org, tier == :gold and score >= 85 and score >= 70), o2.id},
              {Ash.Query.filter(Org, tier == :gold and score <= 85 and score < 85), o3.id},
              {Ash.Query.filter(Org, tier == :gold and score < 85 and score <= 85), o3.id},
              {Ash.Query.filter(Org, tier == :gold and score <= 85 and score <= 70), o3.id},
              {Ash.Query.filter(Org, tier == :gold and score <= 70 and score <= 85), o3.id},
              # Flipped literal-left comparisons + MapSet literal IN
              {Ash.Query.filter(Org, tier == :gold and 70 < score), o2.id},
              {Ash.Query.filter(Org, tier == :gold and 85 > score), o3.id},
              {Ash.Query.filter(Org, tier == :gold and score in ^MapSet.new([85, 999])), o2.id}
            ] do
          {:ok, dl_q} = Ash.Query.data_layer_query(q)

          assert {:ok, [%{id: ^expected_id}], stats} =
                   Xitdb.Ash.Query.execute_with_stats(db, dl_q, Org)

          assert stats.narrowing_strategy == :secondary_index
          assert stats.candidate_count == 1
        end

        # Boundary contradictions at equal bound with one exclusive must short-circuit to :empty
        for empty_q <- [
              Ash.Query.filter(Org, tier == :gold and score > 85 and score <= 85),
              Ash.Query.filter(Org, tier == :gold and score >= 85 and score < 85),
              Ash.Query.filter(Org, tier == :gold and score >= 90 and score <= 80),
              Ash.Query.filter(Org, tier == :gold and score in [70, 85] and score in [95, 100])
            ] do
          {:ok, dl_q} = Ash.Query.data_layer_query(empty_q)
          assert {:ok, [], stats} = Xitdb.Ash.Query.execute_with_stats(db, dl_q, Org)
          assert stats.narrowing_strategy == :empty
          assert stats.candidate_count == 0
        end

        # Inclusive equality at boundary MUST NOT be treated as a contradiction
        {:ok, eq_range_dl} =
          Org
          |> Ash.Query.filter(tier == :gold and score >= 85 and score <= 85)
          |> Ash.Query.data_layer_query()

        assert {:ok, [%{id: 2}], %{narrowing_strategy: :secondary_index, candidate_count: 1}} =
                 Xitdb.Ash.Query.execute_with_stats(db, eq_range_dl, Org)

        # Out-of-i64 integer bounds (both @max_i64 + 1 and @min_i64 / @min_i64 - 1) fall back cleanly (kills L865)
        big_i64 = 9_223_372_036_854_775_808
        min_i64 = -9_223_372_036_854_775_808
        below_min_i64 = min_i64 - 1

        assert [1, 2, 3, 4] ==
                 Org
                 |> Ash.Query.filter(
                   score < ^big_i64 and score > ^below_min_i64 and score >= ^min_i64
                 )
                 |> Ash.Query.sort(id: :asc)
                 |> Ash.read!()
                 |> Enum.map(& &1.id)

        {:ok, min_bound_dl} =
          Org
          |> Ash.Query.filter(tier == :gold and score >= ^min_i64)
          |> Ash.Query.data_layer_query()

        assert {:ok, gold_recs, %{narrowing_strategy: :secondary_index, candidate_count: 2}} =
                 Xitdb.Ash.Query.execute_with_stats(db, min_bound_dl, Org)

        assert Enum.map(gold_recs, & &1.id) |> Enum.sort() == [2, 3]

        # Selecting ALL attributes exercises to_mask == [] branch with no %Ash.NotLoaded{}
        all_attrs = Org |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

        [first_org | _] =
          Org
          |> Ash.Query.select(all_attrs)
          |> Ash.Query.sort(id: :asc)
          |> Ash.read!(actor: %{role: :admin})

        refute match?(%Ash.NotLoaded{}, first_org.secret_note)
        assert first_org.secret_note == "classified-alpha"

        # Aggregate execution on empty query result + list/first/min/max defaults
        {:ok, list_agg} =
          Ash.Query.Aggregate.new(Org, :names, :list,
            field: :name,
            default: ["none"]
          )

        {:ok, min_agg} = Ash.Query.Aggregate.new(Org, :min_s, :min, field: :score)
        {:ok, max_agg} = Ash.Query.Aggregate.new(Org, :max_s, :max, field: :score)
        {:ok, first_agg} = Ash.Query.Aggregate.new(Org, :first_note, :first, field: :secret_note)

        {:ok, empty_dl} =
          Org
          |> Ash.Query.filter(name == "does-not-exist")
          |> Ash.Query.data_layer_query()

        assert {:ok, %{names: ["none"], min_s: nil, max_s: nil, first_note: nil}} =
                 Xitdb.Ash.Query.execute_aggregates(
                   db,
                   empty_dl,
                   [list_agg, min_agg, max_agg, first_agg],
                   Org
                 )

        {:ok, all_dl} =
          Org
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.data_layer_query()

        assert {:ok, %{min_s: 40, max_s: 95, first_note: "classified-alpha"}} =
                 Xitdb.Ash.Query.execute_aggregates(
                   db,
                   all_dl,
                   [min_agg, max_agg, first_agg],
                   Org
                 )

        # Calculation module with select/3 forces :name hydration inside Stage 4 filter eval even when select omits :name (kills L1248/1252/1268)
        seed!(PrimaryStore, Member, id: 101, org_id: o1.id, name: "SelOnly", score: 10)

        assert [%{id: 101}] =
                 Member
                 |> Ash.Query.filter(id == 101 and name_tag == "member:SelOnly")
                 |> Ash.Query.select([:id])
                 |> Ash.read!()

        # Non-local relationship ref on LHS of `<` must NOT be misparsed by Stage 1 extract_predicate (kills L801)
        assert [%{id: 101}] =
                 Member
                 |> Ash.Query.filter(org.score < 100 and name == "SelOnly")
                 |> Ash.read!()

        assert [%{bonus: 60}] =
                 Member
                 |> Ash.Query.filter(id == 101)
                 |> Ash.Query.select([:id])
                 |> Ash.Query.load(:bonus)
                 |> Ash.read!()

        # Context-multitenant unrelated exists respects query tenant (kills L1674/L1677)
        seed!(PrimaryStore, ContextTenantNote, [id: 1, code: "n1", body: "t1-body"], "t1")
        seed!(PrimaryStore, ContextTenantNote, [id: 2, code: "n2", body: "t2-body"], "t2")
        db_notes = PrimaryStore.current_db()

        note_exists = %Ash.Query.Exists{
          related?: false,
          at_path: [],
          resource: ContextTenantNote,
          expr: Ash.Filter.parse!(ContextTenantNote, code: "n1").expression
        }

        assert true ==
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db_notes,
                   Org,
                   note_exists,
                   "t1",
                   Domain,
                   %{}
                 )

        assert false ==
                 Xitdb.Ash.Query.preresolve_unrelated_exists(
                   db_notes,
                   Org,
                   note_exists,
                   "t2",
                   Domain,
                   %{}
                 )

        # Attribute multitenancy with restricted select([:id]) still hydrates tenant_attr for tenant isolation (kills L1062)
        seed!(PrimaryStore, AttrTenantItem, id: 1, org_id: 1, code: "a1", label: "one")
        seed!(PrimaryStore, AttrTenantItem, id: 2, org_id: 2, code: "a2", label: "two")

        assert [%{id: 1}] =
                 AttrTenantItem
                 |> Ash.Query.select([:id])
                 |> Ash.read!(tenant: 1)

        # Restricted select([:id]) with aggregate in filter forces :all hydration so aggregate works (kills L1078)
        o1_id = o1.id

        assert [%{id: ^o1_id}] =
                 Org
                 |> Ash.Query.select([:id])
                 |> Ash.Query.filter(id == ^o1_id and members_count >= 1)
                 |> Ash.read!()

        # Restricted select([:id]) with calculation depending on relationship forces expand_hydration_deps (kills L1098)
        assert [%{id: 101}] =
                 Member
                 |> Ash.Query.select([:id])
                 |> Ash.Query.filter(id == 101 and tier_score >= 60)
                 |> Ash.read!()
      end
    end

    describe "nullable belongs_to `in` nil stripping" do
      test "strips nil from `in` predicates so `[nil]` plans :empty and `[id, nil]` narrows via :pk / :secondary_index" do
        o1 = seed!(PrimaryStore, Org, id: 1, name: "Alpha", tier: :gold, score: 10)
        o2 = seed!(PrimaryStore, Org, id: 2, name: "Beta", tier: :silver, score: 20)
        _o3 = seed!(PrimaryStore, Org, id: 3, name: "Gamma", tier: :bronze, score: 30)

        m_nil = seed!(PrimaryStore, Member, id: 10, org_id: nil, name: "Solo", score: 5)
        m_org = seed!(PrimaryStore, Member, id: 11, org_id: o1.id, name: "Attached", score: 15)

        db = PrimaryStore.current_db()

        # 1. `id in [nil]` -> :empty (0 candidates, 0 full scans)
        q_only_nil =
          %Xitdb.Ash.Query{
            resource: Org,
            domain: Domain,
            filter: Ash.Filter.parse!(Org, id: [in: [nil]])
          }

        assert {:ok, [], stats} = Xitdb.Ash.Query.execute_with_stats(db, q_only_nil, Org)
        assert stats.narrowing_strategy == :empty
        assert stats.candidate_count == 0

        # 2. `id in [1, nil, 2]` -> :pk (2 candidates, no full scan)
        q_mixed_pk =
          %Xitdb.Ash.Query{
            resource: Org,
            domain: Domain,
            filter: Ash.Filter.parse!(Org, id: [in: [o1.id, nil, o2.id]])
          }

        assert {:ok, found_orgs, pk_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_mixed_pk, Org)

        assert pk_stats.narrowing_strategy == :pk
        assert pk_stats.candidate_count == 2
        assert Enum.sort(Enum.map(found_orgs, & &1.id)) == [o1.id, o2.id]

        # 3. `tier in [:gold, nil]` -> :secondary_index (1 candidate, no full scan)
        q_mixed_sec =
          %Xitdb.Ash.Query{
            resource: Org,
            domain: Domain,
            filter: Ash.Filter.parse!(Org, tier: [in: [:gold, nil]])
          }

        assert {:ok, [%{id: 1}], sec_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_mixed_sec, Org)

        assert sec_stats.narrowing_strategy == :secondary_index
        assert sec_stats.candidate_count == 1

        # 4. Loading nullable belongs_to `:org` on nil-FK member never triggers `:full_scan`
        ref = make_ref()
        parent = self()

        :telemetry.attach(
          ref,
          [:xitdb, :ash, :query, :stop],
          &__MODULE__.handle_scoped_telemetry/4,
          %{parent: parent, tag: :query_meta}
        )

        on_exit(fn -> :telemetry.detach(ref) end)

        loaded = Ash.load!([m_nil, m_org], [:org], domain: Domain)
        assert [%{id: 10, org: nil}, %{id: 11, org: %{id: 1}}] = loaded

        # Collect telemetry events and assert zero full_scans on Org
        org_strategies =
          Stream.repeatedly(fn ->
            receive do
              {:query_meta, %{resource: Org, narrowing_strategy: s}} -> s
            after
              0 -> :done
            end
          end)
          |> Enum.take_while(&(&1 != :done))

        refute :full_scan in org_strategies

        # Loading ONLY nil-org member also triggers zero full_scans on Org
        loaded_nil_only = Ash.load!(m_nil, [:org], domain: Domain)
        assert loaded_nil_only.org == nil

        nil_only_strategies =
          Stream.repeatedly(fn ->
            receive do
              {:query_meta, %{resource: Org, narrowing_strategy: s}} -> s
            after
              0 -> :done
            end
          end)
          |> Enum.take_while(&(&1 != :done))

        refute :full_scan in nil_only_strategies
      end
    end

    describe "ordered secondary index top-K sort/limit pushdown and fast count" do
      test "pushes down composite prefix + desc/asc sort + limit/offset with bounded hydration and exact tie-breaking" do
        # Seed 8 gold orgs (including ties at score 40 and a nil score) + 3 silver orgs
        seed!(PrimaryStore, Org, id: 1, name: "G-10", tier: :gold, score: 10)
        seed!(PrimaryStore, Org, id: 2, name: "G-20", tier: :gold, score: 20)
        seed!(PrimaryStore, Org, id: 3, name: "G-30", tier: :gold, score: 30)
        seed!(PrimaryStore, Org, id: 4, name: "G-40-B", tier: :gold, score: 40)
        seed!(PrimaryStore, Org, id: 5, name: "G-40-A", tier: :gold, score: 40)
        seed!(PrimaryStore, Org, id: 6, name: "G-50", tier: :gold, score: 50)
        seed!(PrimaryStore, Org, id: 7, name: "G-60", tier: :gold, score: 60)
        seed!(PrimaryStore, Org, id: 8, name: "G-Nil", tier: :gold, score: nil)
        seed!(PrimaryStore, Org, id: 9, name: "S-100", tier: :silver, score: 100)
        seed!(PrimaryStore, Org, id: 10, name: "S-200", tier: :silver, score: 200)
        seed!(PrimaryStore, Org, id: 11, name: "S-300", tier: :silver, score: 300)

        db = PrimaryStore.current_db()

        # 1. :desc_nils_last with composite prefix [:tier, :score] + limit(2) hydrates only 2 records
        q_desc_last = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :desc_nils_last],
          limit: 2
        }

        assert {:ok, [%{id: 7}, %{id: 6}], stats_desc_last} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_desc_last, Org)

        assert stats_desc_last.narrowing_strategy == :ordered_index
        assert stats_desc_last.hydrated_count == 2

        # 2. Default :desc (= :desc_nils_first) returns nil first, then 60
        q_desc_default = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :desc],
          limit: 2
        }

        assert {:ok, [%{id: 8}, %{id: 7}], stats_desc_def} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_desc_default, Org)

        assert stats_desc_def.narrowing_strategy == :ordered_index
        assert stats_desc_def.hydrated_count == 2

        # 3. Default :asc (= :asc_nils_last) returns 10, 20 (skipping nil bucket completely)
        q_asc_default = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :asc],
          limit: 2
        }

        assert {:ok, [%{id: 1}, %{id: 2}], stats_asc_def} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_asc_default, Org)

        assert stats_asc_def.narrowing_strategy == :ordered_index
        assert stats_asc_def.hydrated_count == 2

        # 4. :asc_nils_first returns nil first, then 10
        q_asc_first = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :asc_nils_first],
          limit: 2
        }

        assert {:ok, [%{id: 8}, %{id: 1}], stats_asc_first} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_asc_first, Org)

        assert stats_asc_first.narrowing_strategy == :ordered_index
        assert stats_asc_first.hydrated_count == 2

        # 5. Tie-group boundary safety: offset 2, limit 1 on score :desc_nils_last with name :asc
        #    Must hydrate full tie bucket (both score=40 orgs) so G-40-A wins over G-40-B!
        q_tie = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :desc_nils_last, name: :asc],
          offset: 2,
          limit: 1
        }

        assert {:ok, [%{id: 5, name: "G-40-A"}], stats_tie} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_tie, Org)

        assert stats_tie.narrowing_strategy == :ordered_index
        # 60 (1) + 50 (1) + 40-bucket (2) = 4 hydrated out of 8 gold orgs (11 total)
        assert stats_tie.hydrated_count == 4

        # 6. Range bound + reverse sort: tier == :gold and score > 10 and score <= 40, desc limit 3
        q_range_desc = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold, score: [gt: 10, lte: 40]),
          sort: [score: :desc, name: :asc],
          limit: 3
        }

        assert {:ok, [%{id: 5}, %{id: 4}, %{id: 3}], stats_range} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_range_desc, Org)

        assert stats_range.narrowing_strategy == :ordered_index
        assert stats_range.hydrated_count == 3

        # 7. Zero-hydration Ash.count! fast paths (unfiltered, overlapping indexed eq, in, empty)
        count_ref = make_ref()
        count_parent = self()

        :telemetry.attach(
          count_ref,
          [:xitdb, :ash, :aggregate_query, :stop],
          &__MODULE__.handle_scoped_telemetry/4,
          %{parent: count_parent, tag: :fast_count_query}
        )

        on_exit(fn -> :telemetry.detach(count_ref) end)

        assert Ash.count!(Org, domain: Domain) == 11
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}
        assert Ash.count!(Ash.Query.filter(Org, tier == :gold), domain: Domain) == 8
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}
        assert Ash.count!(Ash.Query.filter(Org, tier in [:gold, :silver]), domain: Domain) == 11
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}
        assert Ash.count!(Ash.Query.filter(Org, tier == :platinum), domain: Domain) == 0
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}
        assert Ash.count!(Ash.Query.filter(Org, id in [1, nil, 9]), domain: Domain) == 2
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}
        assert Ash.count!(Ash.Query.filter(Org, id in [nil]), domain: Domain) == 0
        assert_received {:fast_count_query, %{resource: Org, fast_count?: true}}

        # Non-exact range filter falls back to hydrated execution (fast_count?: false)
        assert Ash.count!(Ash.Query.filter(Org, score > 10), domain: Domain) == 9
        assert_received {:fast_count_query, %{resource: Org, fast_count?: false}}

        # 8. Exact :eq on sort_field stays on :secondary_index instead of scanning :ordered_index
        q_eq_sort = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold, score: 40),
          sort: [score: :desc, name: :asc],
          limit: 2
        }

        assert {:ok, [%{id: 5}, %{id: 4}], eq_sort_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_eq_sort, Org)

        assert eq_sort_stats.narrowing_strategy == :secondary_index
        assert eq_sort_stats.hydrated_count == 2

        # 9. Trailing composite index columns do not split tie-groups on multi-key sorts
        #    `index [:tier, :score]` has trailing `:score`; sorting by `[tier: :desc, name: :asc]`
        #    must return `"S-100"` (lowest name among `:silver`), not whichever `:score` came first.
        q_trailing_tie = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          sort: [tier: :desc, name: :asc],
          limit: 1
        }

        assert {:ok, [%{id: 9, name: "S-100"}], _} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_trailing_tie, Org)

        # 10. Non-indexable extra conjunct (out-of-i64 integer) does not produce wrong fast count
        assert Ash.count!(
                 Ash.Query.filter(
                   Org,
                   tier == :gold and score == 10 and score == 99_999_999_999_999_999_999_999_999
                 ),
                 domain: Domain
               ) == 0

        # 11. Attribute multitenancy with global?: false and tenant: nil never leaks cross-tenant counts
        seed!(PrimaryStore, StrictAttrTenantItem, id: 1, org_id: 1, code: "t1")
        seed!(PrimaryStore, StrictAttrTenantItem, id: 2, org_id: 2, code: "t2")

        assert {:ok, %{count: 0}} =
                 Xitdb.Ash.Query.execute_aggregates(
                   PrimaryStore.current_db(),
                   %Xitdb.Ash.Query{resource: StrictAttrTenantItem, domain: Domain, tenant: nil},
                   [Ash.Query.Aggregate.new!(StrictAttrTenantItem, :count, :count)],
                   StrictAttrTenantItem
                 )
      end

      test "missing secondary index slots fall back safely instead of returning [] and backfill_indexes/3 restores O(log N + K) queries idempotently" do
        seed!(PrimaryStore, Org, id: 1, name: "G-10", tier: :gold, score: 10)
        seed!(PrimaryStore, Org, id: 2, name: "G-20", tier: :gold, score: 20)
        seed!(PrimaryStore, Org, id: 3, name: "G-30", tier: :gold, score: 30)
        seed!(PrimaryStore, Org, id: 4, name: "S-40", tier: :silver, score: 40)

        # Simulate a pre-existing .xit store lacking newly declared index slots
        {:ok, :removed} =
          PrimaryStore.mutate(fn {db, moment} ->
            {:ok, next_db, next_moment} =
              Xitdb.transact_ops_with_moment(
                db,
                [
                  {:rm, ".idx.q_orgs.attr_tier"},
                  {:rm, ".idx.q_orgs.idx_tier_score"}
                ],
                base_moment: moment,
                doc: "simulate missing index slots"
              )

            {:ok, {next_db, next_moment}, :removed}
          end)

        db_missing = PrimaryStore.current_db()
        missing = Indexer.missing_indexes(db_missing, Org)
        assert Enum.sort(Enum.map(missing, & &1.fields)) == [[:tier], [:tier, :score]]

        # Attach fallback telemetry listener
        ref = make_ref()
        parent = self()

        :telemetry.attach(
          ref,
          [:xitdb, :fallback, :used],
          &__MODULE__.handle_scoped_telemetry/4,
          %{parent: parent, tag: :fallback}
        )

        on_exit(fn -> :telemetry.detach(ref) end)

        # 1. Ordered index query falls back safely instead of returning []
        q_ord = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold),
          sort: [score: :desc],
          limit: 2
        }

        assert {:ok, [%{id: 3}, %{id: 2}], ord_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db_missing, q_ord, Org)

        assert ord_stats.narrowing_strategy == :full_scan
        assert_received {:fallback, %{reason: :ash_missing_secondary_index, resource: Org}}

        # 2. Secondary index eq query falls back safely instead of returning []
        q_sec = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold)
        }

        assert {:ok, gold_orgs, sec_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db_missing, q_sec, Org)

        assert sec_stats.narrowing_strategy == :full_scan
        assert Enum.sort(Enum.map(gold_orgs, & &1.id)) == [1, 2, 3]
        assert_received {:fallback, %{reason: :ash_missing_secondary_index, resource: Org}}

        # 3. Fast count falls back safely instead of returning 0
        assert Ash.count!(Ash.Query.filter(Org, tier == :gold), domain: Domain) == 3

        # 4. Backfill missing indexes in one atomic commit
        assert {:ok,
                %{
                  backfilled_indexes: slots,
                  records_scanned: 4,
                  skipped?: false
                }} = Indexer.backfill_indexes(PrimaryStore, Org)

        assert Enum.sort(slots) == ["attr_tier", "idx_tier_score"]

        # 5. Second backfill call is an idempotent no-op
        assert {:ok, %{backfilled_indexes: [], records_scanned: 0, skipped?: true}} =
                 Indexer.backfill_indexes(PrimaryStore, Org)

        assert Indexer.missing_indexes(PrimaryStore.current_db(), Org) == []

        # Drain any prior fallback messages
        Stream.repeatedly(fn ->
          receive do
            {:fallback, _} -> :drained
          after
            0 -> :done
          end
        end)
        |> Enum.take_while(&(&1 != :done))

        # 6. Ordered index query now runs in O(log N + K) with bounded hydration and zero fallbacks
        db_backfilled = PrimaryStore.current_db()

        assert {:ok, [%{id: 3}, %{id: 2}], post_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db_backfilled, q_ord, Org)

        assert post_stats.narrowing_strategy == :ordered_index
        assert post_stats.hydrated_count == 2
        refute_received {:fallback, _}

        # 7. Forced targeted rebuild works cleanly
        assert {:ok,
                %{backfilled_indexes: ["idx_tier_score"], records_scanned: 4, skipped?: false}} =
                 Indexer.backfill_indexes(PrimaryStore, Org,
                   force?: true,
                   only: [[:tier, :score]],
                   timeout: 30_000,
                   lease_timeout: 30_000
                 )

        assert {:ok, [%{id: 3}, %{id: 2}], _} =
                 Xitdb.Ash.Query.execute_with_stats(PrimaryStore.current_db(), q_ord, Org)

        # 8. Partial missing index (drop ONLY idx_tier_score while keeping attr_tier):
        #    preserves :secondary_index narrowing from attr_tier and emits fallback for [:tier, :score]
        {:ok, :removed_one} =
          PrimaryStore.mutate(fn {db, moment} ->
            {:ok, next_db, next_moment} =
              Xitdb.transact_ops_with_moment(
                db,
                [{:rm, ".idx.q_orgs.idx_tier_score"}],
                base_moment: moment,
                doc: "drop only composite index"
              )

            {:ok, {next_db, next_moment}, :removed_one}
          end)

        assert {:ok, partial_orgs, partial_stats} =
                 Xitdb.Ash.Query.execute_with_stats(PrimaryStore.current_db(), q_sec, Org)

        assert partial_stats.narrowing_strategy == :secondary_index
        assert Enum.sort(Enum.map(partial_orgs, & &1.id)) == [1, 2, 3]

        assert_received {:fallback,
                         %{
                           reason: :ash_missing_secondary_index,
                           resource: Org,
                           fields: [:tier, :score]
                         }}
      end

      test "multi-bucket residual filtering, unfiltered :ordered_index, lossy literal fast-count rejection, raw %Xitdb{} backfill, and context-tenant backfill" do
        seed!(PrimaryStore, Org, id: 1, name: "G-10-keep", tier: :gold, score: 10)
        seed!(PrimaryStore, Org, id: 2, name: "G-20-keep", tier: :gold, score: 20)
        seed!(PrimaryStore, Org, id: 3, name: "G-30-skip", tier: :gold, score: 30)
        seed!(PrimaryStore, Org, id: 4, name: "G-40-skip", tier: :gold, score: 40)
        seed!(PrimaryStore, Org, id: 5, name: "S-50-skip", tier: :silver, score: 50)

        db = PrimaryStore.current_db()

        # 1. Multi-bucket residual filter: skips score=40 and score=30 buckets, stops at score=20
        q_residual = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          filter: Ash.Filter.parse!(Org, tier: :gold, name: [contains: "keep"]),
          sort: [score: :desc_nils_last],
          limit: 1
        }

        assert {:ok, [%{id: 2, name: "G-20-keep"}], res_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_residual, Org)

        assert res_stats.narrowing_strategy == :ordered_index
        # Hydrated 40, 30, 20 (= 3) and stopped before touching score=10 or silver!
        assert res_stats.hydrated_count == 3

        # 2. Unfiltered single-field :ordered_index (filter: nil)
        q_unfiltered = %Xitdb.Ash.Query{
          resource: Org,
          domain: Domain,
          sort: [tier: :desc],
          limit: 1
        }

        assert {:ok, [%{id: 5, tier: :silver}], unf_stats} =
                 Xitdb.Ash.Query.execute_with_stats(db, q_unfiltered, Org)

        assert unf_stats.narrowing_strategy == :ordered_index
        assert unf_stats.hydrated_count == 1

        # 3. Lossy literal fast-count rejection (%Ash.CiString{} on :string attribute)
        ci_filter = Ash.Filter.parse!(Org, name: Ash.CiString.new("g-10-keep"))

        refute Xitdb.Ash.Query.Planner.filter_covered_by_eq_index?(
                 ci_filter,
                 Org,
                 %{fields: [:name]},
                 %{name: [Ash.CiString.new("g-10-keep")]}
               )

        # 4. Raw %Xitdb{} backfill_indexes/3
        {:ok, raw_db} = Xitdb.open(backend: :memory)
        on_exit(fn -> Xitdb.close(raw_db) end)

        org_rec = %Org{id: 1, name: "RawOrg", tier: :gold, score: 77}
        {:ok, raw_db} = Indexer.put_record(raw_db, Org, nil, org_rec)
        {:ok, raw_db} = Xitdb.transact_ops(raw_db, [{:rm, ".idx.q_orgs.idx_tier_score"}], [])
        assert [%{fields: [:tier, :score]}] = Indexer.missing_indexes(raw_db, Org)

        assert {:ok, raw_db,
                %{backfilled_indexes: ["idx_tier_score"], records_scanned: 1, skipped?: false}} =
                 Indexer.backfill_indexes(raw_db, Org)

        assert {:ok, raw_db, %{backfilled_indexes: [], records_scanned: 0, skipped?: true}} =
                 Indexer.backfill_indexes(raw_db, Org)

        assert Indexer.missing_indexes(raw_db, Org) == []

        # 5. Context-tenant backfill_indexes/3
        seed!(PrimaryStore, ContextTenantNote, [id: 1, code: "c1", body: "b1"], "t1")

        assert {:ok, %{backfilled_indexes: [], records_scanned: 0, skipped?: true}} =
                 Indexer.backfill_indexes(PrimaryStore, ContextTenantNote, tenant: "t1")
      end

      test "lossy float/uuid/datetime literals fall back safely, resolve_fast_count tries second covering index, and nested_in backfill works" do
        uuid1 = "550e8400-e29b-41d4-a716-446655440001"
        uuid2 = "550e8400-e29b-41d4-a716-446655440002"
        dt_sec = ~U[2026-01-01 00:00:00Z]

        seed!(PrimaryStore, ExactLiteralSample,
          id: uuid1,
          f: 1.0,
          dt: dt_sec,
          a: :x,
          b: :y
        )

        seed!(PrimaryStore, ExactLiteralSample,
          id: uuid2,
          f: 9_007_199_254_740_992.0,
          dt: ~U[2026-01-02 00:00:00Z],
          a: :x,
          b: :z
        )

        ref = make_ref()
        parent = self()

        :telemetry.attach(
          ref,
          [:xitdb, :ash, :aggregate_query, :stop],
          &__MODULE__.handle_scoped_telemetry/4,
          %{parent: parent, tag: :lit_agg}
        )

        on_exit(fn -> :telemetry.detach(ref) end)

        # 1a. Large integer (> 2^53) vs :float must not use fast count
        q_big_int = Ash.Query.filter(ExactLiteralSample, f == ^9_007_199_254_740_993)
        assert Ash.read!(q_big_int, domain: Domain) == []
        assert Ash.count!(q_big_int, domain: Domain) == 0
        assert_received {:lit_agg, %{resource: ExactLiteralSample, fast_count?: false}}

        # 1b. %Decimal{} vs :float must not use fast count or drop rows on :ordered_index
        dec = Decimal.new("1.0000000000000000001")
        q_dec_eq = Ash.Query.filter(ExactLiteralSample, f == ^dec)
        assert Ash.read!(q_dec_eq, domain: Domain) == []
        assert Ash.count!(q_dec_eq, domain: Domain) == 0
        assert_received {:lit_agg, %{resource: ExactLiteralSample, fast_count?: false}}

        q_dec_lt =
          ExactLiteralSample
          |> Ash.Query.filter(f < ^dec)
          |> Ash.Query.sort(f: :desc)
          |> Ash.Query.limit(2)

        assert [%{id: ^uuid1}] = Ash.read!(q_dec_lt, domain: Domain)

        # 1c. Uppercase UUID string vs lowercase stored UUID must not use fast count
        upper_uuid = String.upcase(uuid1)
        q_upper_uuid = Ash.Query.filter(ExactLiteralSample, id == ^upper_uuid)
        assert Ash.read!(q_upper_uuid, domain: Domain) == []
        assert Ash.count!(q_upper_uuid, domain: Domain) == 0
        assert_received {:lit_agg, %{resource: ExactLiteralSample, fast_count?: false}}

        # 1d. Sub-second DateTime vs :second-precision :utc_datetime must not use fast count
        subsec_dt = ~U[2026-01-01 00:00:00.500000Z]
        q_subsec = Ash.Query.filter(ExactLiteralSample, dt == ^subsec_dt)
        assert Ash.read!(q_subsec, domain: Domain) == []
        assert Ash.count!(q_subsec, domain: Domain) == 0
        assert_received {:lit_agg, %{resource: ExactLiteralSample, fast_count?: false}}

        # 2. resolve_fast_count falls through from missing idx_a_b to present idx_b_a
        {:ok, :dropped_ab} =
          PrimaryStore.mutate(fn {db, moment} ->
            {:ok, next_db, next_moment} =
              Xitdb.transact_ops_with_moment(
                db,
                [{:rm, ".idx.q_exact_literals.idx_a_b"}],
                base_moment: moment,
                doc: "drop first covering index"
              )

            {:ok, {next_db, next_moment}, :dropped_ab}
          end)

        assert Ash.count!(
                 Ash.Query.filter(ExactLiteralSample, a == :x and b == :y),
                 domain: Domain
               ) == 1

        assert_received {:lit_agg, %{resource: ExactLiteralSample, fast_count?: true}}

        # 3. nested_in resource missing-index detection and idempotent backfill_indexes/2
        parent_org = seed!(PrimaryStore, Org, id: 500, name: "ParentOrg", tier: :gold, score: 1)
        seed!(PrimaryStore, NestedIndexedChild, id: 501, org_id: parent_org.id, tag: :alpha)
        seed!(PrimaryStore, NestedIndexedChild, id: 502, org_id: parent_org.id, tag: :beta)

        {:ok, :dropped_nested_idx} =
          PrimaryStore.mutate(fn {db, moment} ->
            {:ok, next_db, next_moment} =
              Xitdb.transact_ops_with_moment(
                db,
                [{:rm, ".idx.q_nested_indexed_children.attr_tag"}],
                base_moment: moment,
                doc: "drop nested child index"
              )

            {:ok, {next_db, next_moment}, :dropped_nested_idx}
          end)

        assert [%{fields: [:tag]}] =
                 Indexer.missing_indexes(PrimaryStore.current_db(), NestedIndexedChild)

        assert {:ok, %{backfilled_indexes: ["attr_tag"], records_scanned: 2, skipped?: false}} =
                 Indexer.backfill_indexes(PrimaryStore, NestedIndexedChild)

        assert {:ok, %{backfilled_indexes: [], records_scanned: 0, skipped?: true}} =
                 Indexer.backfill_indexes(PrimaryStore, NestedIndexedChild)

        assert [%{id: 501}] =
                 NestedIndexedChild
                 |> Ash.Query.filter(tag == :alpha)
                 |> Ash.read!(domain: Domain)
      end

      property ":ordered_index matches full-scan runtime_sort across random datasets, ties, nils, directions, ranges, and offset/limit" do
        check all(
                rows <-
                  list_of(
                    {member_of([:gold, :silver]), one_of([constant(nil), integer(-5..5)])},
                    min_length: 1,
                    max_length: 20
                  ),
                direction <-
                  member_of([
                    :asc,
                    :desc,
                    :asc_nils_first,
                    :asc_nils_last,
                    :desc_nils_first,
                    :desc_nils_last
                  ]),
                offset <- integer(0..5),
                limit <- integer(1..6),
                min_bound <- member_of([nil, -3, 0, 2]),
                max_bound <- member_of([nil, -1, 2, 4]),
                max_runs: 30
              ) do
          {:ok, db} = Xitdb.open(backend: :memory)

          try do
            {db, all_orgs} =
              rows
              |> Enum.with_index(1)
              |> Enum.reduce({db, []}, fn {{tier, score}, idx}, {acc_db, acc_recs} ->
                rec = %Org{
                  id: idx,
                  name: "Org-#{String.pad_leading(Integer.to_string(idx), 2, "0")}",
                  tier: tier,
                  score: score
                }

                {:ok, next_db} = Indexer.put_record(acc_db, Org, nil, rec)
                {next_db, [rec | acc_recs]}
              end)

            score_opts =
              []
              |> then(&if(min_bound != nil, do: Keyword.put(&1, :gte, min_bound), else: &1))
              |> then(&if(max_bound != nil, do: Keyword.put(&1, :lte, max_bound), else: &1))

            filter_kw =
              if score_opts == [] do
                [tier: :gold]
              else
                [tier: :gold, score: score_opts]
              end

            sort = [{:score, direction}, {:name, :asc}]

            query = %Xitdb.Ash.Query{
              resource: Org,
              domain: Domain,
              filter: Ash.Filter.parse!(Org, filter_kw),
              sort: sort,
              offset: offset,
              limit: limit
            }

            {:ok, actual, stats} = Xitdb.Ash.Query.execute_with_stats(db, query, Org)

            if min_bound != nil and max_bound != nil and min_bound > max_bound do
              assert stats.narrowing_strategy == :empty
              assert actual == []
            else
              assert stats.narrowing_strategy == :ordered_index

              expected_ids =
                all_orgs
                |> Enum.filter(fn o ->
                  o.tier == :gold and
                    (min_bound == nil or (o.score != nil and o.score >= min_bound)) and
                    (max_bound == nil or (o.score != nil and o.score <= max_bound))
                end)
                |> Ash.Actions.Sort.runtime_sort(sort, domain: Domain, rekey?: false)
                |> Enum.drop(offset)
                |> Enum.take(limit)
                |> Enum.map(& &1.id)

              assert Enum.map(actual, & &1.id) == expected_ids
            end
          after
            Xitdb.close(db)
          end
        end
      end
    end

    @doc false
    def handle_scoped_telemetry(_event, _meas, meta, %{parent: parent, tag: tag}) do
      if self() == parent or parent in Process.get(:"$callers", []) do
        send(parent, {tag, meta})
      end
    end
  end
end
