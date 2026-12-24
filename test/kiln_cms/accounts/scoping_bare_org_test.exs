defmodule KilnCMS.Accounts.ScopingBareOrgTest do
  @moduledoc """
  `Scoping` judges a bare org id, an `%Organization{}`, a query, changeset or
  action input and a plain `%{tenant: org}` map on the SAME org, in every
  function that takes one (#2599, #3174). A bare id used to resolve to the
  default site, so a member of another site was judged on the wrong one; now a
  shape that names no org raises.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Checks.ReadableContentType
  alias KilnCMS.CMS.PreviewToken

  @gated hd(CMS.Audiences.gated())

  defp user(role \\ :editor) do
    Ash.Seed.seed!(User, %{
      email: "bare-org-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp membership(user, org_id, attrs) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(
        %{user_id: user.id, organization_id: org_id, role: :editor, status: :active},
        Map.new(attrs)
      )
    )
  end

  setup do
    org_b = org("bare-b")
    default = Accounts.default_org_id()
    %{org_b: org_b, default: default}
  end

  describe "member narrow on org B, unrestricted on the default site" do
    setup %{org_b: org_b, default: default} do
      actor = user()
      membership(actor, default, editable_types: [], readable_types: [])
      membership(actor, org_b.id, editable_types: ["post"], readable_types: ["post"])
      %{actor: actor}
    end

    test "a bare id is judged on that org, as an Organization and a query are", ctx do
      query = Ash.Query.new(CMS.Page) |> Ash.Query.set_tenant(ctx.org_b.id)

      for subject <- [ctx.org_b.id, ctx.org_b, query, %{tenant: ctx.org_b.id}] do
        assert Scoping.permitted?(ctx.actor, subject, :editable_types, "post")
        refute Scoping.permitted?(ctx.actor, subject, :editable_types, "page")
        assert Scoping.explicitly_permits?(ctx.actor, subject, :editable_types, "post")
        refute Scoping.explicitly_permits?(ctx.actor, subject, :editable_types, "page")
      end
    end

    test "nil and a tenant-less subject are the default site", ctx do
      for subject <- [nil, %{}, Ash.Query.new(CMS.Page), %{tenant: nil}] do
        assert Scoping.permitted?(ctx.actor, subject, :editable_types, "page")
        refute Scoping.explicitly_permits?(ctx.actor, subject, :editable_types, "page")
      end
    end

    test "the default id names the default site", ctx do
      assert Scoping.permitted?(ctx.actor, ctx.default, :editable_types, "page")
    end
  end

  test "the inverse: narrow on the default site, open on B is judged on B", ctx do
    actor = user()
    membership(actor, ctx.default, editable_types: ["post"])
    membership(actor, ctx.org_b.id, editable_types: [])

    assert Scoping.permitted?(actor, ctx.org_b.id, :editable_types, "page")
    refute Scoping.explicitly_permits?(actor, ctx.org_b.id, :editable_types, "page")
    refute Scoping.permitted?(actor, ctx.default, :editable_types, "page")
  end

  test "an actor with no membership on the named org is denied by a bare id", ctx do
    foreign = user()
    membership(foreign, ctx.default, editable_types: [])

    refute Scoping.permitted?(foreign, ctx.org_b.id, :editable_types, "post")
    refute Scoping.explicitly_permits?(foreign, ctx.org_b.id, :editable_types, "post")
  end

  test "a pending registration grants nothing, by bare id", ctx do
    pending = user()
    membership(pending, ctx.org_b.id, status: :pending, editable_types: ["post"])

    refute Scoping.permitted?(pending, ctx.org_b.id, :editable_types, "post")
    refute Scoping.explicitly_permits?(pending, ctx.org_b.id, :editable_types, "post")
  end

  # Every public function that resolves an org from a subject (#3174), asked on
  # one: the answers differ between the two sites below, so a wrong org shows.
  @resolvers [
    subject_org_id: &__MODULE__.subject_org_id/2,
    effective_tier: &Scoping.effective_tier/2,
    tier_source: &__MODULE__.tier_source/2,
    tier_changes: &Scoping.tier_changes/2,
    tier_source_for_membership: &__MODULE__.tier_source_for_membership/2,
    tier_changes_for_membership: &__MODULE__.tier_changes_for_membership/2,
    membership_tier: &Scoping.membership_tier/2,
    standing_membership_tier: &Scoping.standing_membership_tier/2,
    field_grant: &__MODULE__.field_grant/2,
    field_grant_unknown_type: &__MODULE__.field_grant_unknown/2,
    field_read_grant: &__MODULE__.field_read_grant/2,
    field_read_restricted?: &Scoping.field_read_restricted?/2,
    editorial_read_groups: &Scoping.editorial_read_groups/2,
    editorial_read_for_affiliation: &__MODULE__.editorial_read_for_affiliation/2,
    audiences: &Scoping.audiences/2,
    permitted?: &__MODULE__.permitted?/2,
    explicitly_permits?: &__MODULE__.explicitly_permits?/2
  ]

  def subject_org_id(_actor, subject), do: Scoping.subject_org_id(subject)

  # The tier and its source; the record is the row it was read from.
  def tier_source(actor, subject), do: actor |> Scoping.tier_source(subject) |> named()

  # Asked of an account with no row anywhere: its tier is the default site's
  # alone, which makes the answer turn on the org. Without the temporary admin
  # role, which would answer for every site before the org is read.
  def tier_source_for_membership(actor, subject),
    do:
      %{legacy(actor) | granted_role: nil}
      |> Scoping.tier_source_for_membership(subject, nil)
      |> named()

  def tier_changes_for_membership(actor, subject),
    do: actor |> legacy() |> Scoping.tier_changes_for_membership(subject, nil)

  def editorial_read_for_affiliation(actor, subject),
    do: Scoping.editorial_read_for_affiliation(actor, subject, :unaffiliated)

  def field_grant(actor, subject), do: Scoping.field_grant(actor, subject, "post")
  def field_grant_unknown(actor, subject), do: Scoping.field_grant(actor, subject, :unknown)
  def field_read_grant(actor, subject), do: Scoping.field_read_grant(actor, subject, "post")

  def permitted?(actor, subject),
    do: Scoping.permitted?(actor, subject, :editable_types, "page")

  def explicitly_permits?(actor, subject),
    do: Scoping.explicitly_permits?(actor, subject, :editable_types, "post")

  defp named({tier, source, _record}), do: {tier, source}

  defp legacy(actor),
    do: %{
      actor
      | id: "00000000-0000-4000-8000-000000003174",
        granted_role: :admin,
        granted_role_expires_at: ~U[2999-01-01 00:00:00.000000Z]
    }

  describe "every resolver takes one org from a subject (#3174)" do
    setup %{org_b: org_b, default: default} do
      actor = user()
      membership(actor, default, role: :viewer)

      membership(actor, org_b.id,
        editable_types: ["post"],
        readable_types: ["post"],
        audiences: [@gated],
        granted_role: :admin,
        granted_role_expires_at: ~U[2999-01-01 00:00:00.000000Z],
        field_grants: %{"post" => ["title"]},
        field_read_grants: %{"post" => ["title"]}
      )

      %{actor: actor}
    end

    test "each shape that names org B gets org B's answer", ctx do
      for {name, resolve} <- @resolvers do
        expected = resolve.(ctx.actor, ctx.org_b.id)

        for {shape, subject} <- naming(ctx.org_b) do
          assert {name, shape, resolve.(ctx.actor, subject)} == {name, shape, expected}
        end
      end
    end

    test "each tenant-less shape gets the default site's answer", ctx do
      for {name, resolve} <- @resolvers do
        expected = resolve.(ctx.actor, ctx.default)

        for {shape, subject} <- tenantless() do
          assert {name, shape, resolve.(ctx.actor, subject)} == {name, shape, expected}
        end
      end
    end

    test "the two sites really do answer differently", ctx do
      # Without this the two tests above would pass on a resolver that always
      # answered for one site.
      same =
        for {name, resolve} <- @resolvers,
            resolve.(ctx.actor, ctx.org_b.id) == resolve.(ctx.actor, ctx.default),
            do: name

      assert same == []
    end

    test "every other shape raises, and the message holds no value", ctx do
      for {name, resolve} <- @resolvers, {shape, subject} <- unresolvable(ctx) do
        error =
          assert_raise ArgumentError, ~r/cannot resolve an org/, fn ->
            flunk("#{name} answered #{inspect(resolve.(ctx.actor, subject))} for #{shape}")
          end

        refute error.message =~ to_string(ctx.actor.email)
        refute error.message =~ ctx.org_b.id
        refute error.message =~ "42"
      end
    end

    test "the message names the kind of value", ctx do
      assert_raise ArgumentError, ~r/from a KilnCMS\.Accounts\.User struct/, fn ->
        Scoping.subject_org_id(ctx.actor)
      end

      assert_raise ArgumentError, ~r/from a map whose tenant is a number/, fn ->
        Scoping.subject_org_id(%{tenant: 42})
      end

      assert_raise ArgumentError, ~r/from an %Organization\{\} with no id/, fn ->
        Scoping.subject_org_id(%Organization{id: nil})
      end
    end

    test "an actor the org cannot change the answer for never reaches it", ctx do
      # A standing platform admin, an erased account and nobody at all are
      # answered before the org is read, so a bad shape does not raise.
      admin = %{ctx.actor | role: :admin}
      erased = %{ctx.actor | anonymized_at: DateTime.utc_now()}

      assert Scoping.effective_tier(admin, 42) == :admin
      assert Scoping.effective_tier(erased, 42) == :none
      assert Scoping.effective_tier(nil, 42) == :none
      assert Scoping.audiences(erased, 42) == []
      assert Scoping.audiences(nil, 42) == []
      assert Scoping.field_grant(ctx.actor, 42, nil) == nil
    end
  end

  defp naming(%Organization{id: id} = org) do
    [
      organization: org,
      query: CMS.Page |> Ash.Query.new() |> Ash.Query.set_tenant(id),
      query_with_struct_tenant: CMS.Page |> Ash.Query.new() |> Ash.Query.set_tenant(org),
      changeset: CMS.Page |> Ash.Changeset.new() |> Ash.Changeset.set_tenant(id),
      action_input: CMS.Page |> Ash.ActionInput.new() |> Ash.ActionInput.set_tenant(id),
      map: %{tenant: id},
      map_with_struct: %{tenant: org},
      map_with_plain_map: %{tenant: %{id: id}},
      to_tenant_wins: %{to_tenant: id, tenant: Accounts.default_org_id()}
    ]
  end

  defp tenantless do
    [
      nil: nil,
      empty_map: %{},
      nil_tenant: %{to_tenant: nil, tenant: nil},
      query: Ash.Query.new(CMS.Page),
      changeset: Ash.Changeset.new(CMS.Page),
      action_input: Ash.ActionInput.new(CMS.Page)
    ]
  end

  defp unresolvable(ctx) do
    [
      number: 42,
      atom: :org,
      list: [ctx.org_b.id],
      tuple: {:tenant, ctx.org_b.id},
      user: ctx.actor,
      page: %CMS.Page{id: ctx.org_b.id, org_id: ctx.org_b.id},
      socket: %Phoenix.LiveView.Socket{},
      organization_without_id: %Organization{id: nil},
      not_loaded: %Ash.NotLoaded{},
      not_loaded_tenant: %{tenant: %Ash.NotLoaded{}},
      number_tenant: %{tenant: 42},
      # An unusable `to_tenant` is not passed over for the `tenant` beside it.
      number_to_tenant: %{to_tenant: 42, tenant: ctx.org_b.id},
      false_tenant: %{tenant: false},
      user_tenant: %{tenant: ctx.actor},
      organization_tenant_without_id: %{tenant: %Organization{id: nil}}
    ]
  end

  describe "the audience checks" do
    setup %{org_b: org_b, default: default} do
      reader = user(:viewer)
      membership(reader, default, role: :viewer)
      membership(reader, org_b.id, role: :viewer, audiences: [@gated])
      %{reader: reader}
    end

    for check <- [CMS.Checks.InAudience, CMS.Checks.MediaInAudience] do
      test "#{inspect(check)} filters on the subject's org, and raises on none", ctx do
        filter = &unquote(check).filter(ctx.reader, &1, [])

        assert filter.(%{subject: %{tenant: ctx.org_b.id}}) != false
        assert filter.(%{subject: %{tenant: ctx.default}}) == false
        assert filter.(%{subject: nil}) == false
        assert filter.(%{}) == false

        for bad <- [42, ctx.reader, %{tenant: 42}] do
          assert_raise ArgumentError, ~r/cannot resolve an org/, fn ->
            filter.(%{subject: bad})
          end
        end
      end
    end
  end

  # Meaningful on the fail-closed build only: there a page of org B can be read
  # with a tenant and with nothing else.
  @tag :strict_tenancy
  test "strict tenancy: one policy check judges the tier, the scope and the audience on one org",
       ctx do
    one_org_policy(ctx)
  end

  test "one policy check judges the tier, the scope and the audience on one org", ctx do
    one_org_policy(ctx)
  end

  defp one_org_policy(ctx) do
    page =
      Ash.Seed.seed!(CMS.Page, %{
        title: "Gated",
        slug: "sg-#{System.unique_integer([:positive])}",
        locale: "en",
        state: :published,
        audience: @gated,
        org_id: ctx.org_b.id
      })

    read = &CMS.get_page(page.id, actor: &1, tenant: ctx.org_b.id)

    reader = user(:viewer)
    membership(reader, ctx.org_b.id, role: :viewer, audiences: [@gated])
    assert {:ok, %{id: id}} = read.(reader)
    assert id == page.id

    # The same audience held on the default site only: refused on org B.
    foreign = user(:viewer)
    membership(foreign, ctx.default, role: :viewer, audiences: [@gated])
    assert {:error, _not_found} = read.(foreign)

    # A site-B editor scoped to posts mints no preview of a page there, though
    # unrestricted on the default site; one with no page restriction does.
    scoped = user()
    membership(scoped, ctx.default, readable_types: [])
    membership(scoped, ctx.org_b.id, readable_types: ["post"], audiences: [@gated])

    open = user()
    membership(open, ctx.default, readable_types: ["post"])
    membership(open, ctx.org_b.id, readable_types: [])

    mint = &PreviewToken.mint("page", page.id, actor: &1, tenant: ctx.org_b.id)
    assert mint.(scoped) == {:error, :forbidden}
    assert {:ok, %{type: "page"}} = mint.(open)
  end

  describe "ReadableContentType with a plain-map subject (the preview token's shape)" do
    setup %{org_b: org_b, default: default} do
      actor = user()
      membership(actor, default, readable_types: [])
      membership(actor, org_b.id, readable_types: ["post"])
      %{actor: actor}
    end

    test "%{tenant: org_b} is judged on org B", %{actor: actor, org_b: org_b} do
      subject = %{tenant: org_b.id}

      assert ReadableContentType.match?(actor, %{resource: CMS.Post, subject: subject}, [])
      refute ReadableContentType.match?(actor, %{resource: CMS.Page, subject: subject}, [])
    end

    test "a tenant-less plain map is the default site", %{actor: actor} do
      assert ReadableContentType.match?(actor, %{resource: CMS.Page, subject: %{}}, [])
    end
  end

  describe "EditableReleaseContent carries the changeset tenant (strict-tenancy leg)" do
    test "an org B editor scoped to posts may add a post but not a page to an org B release",
         ctx do
      admin =
        Ash.Seed.seed!(User, %{
          email: "bare-admin-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      actor = user()
      membership(actor, ctx.default, editable_types: [])
      membership(actor, ctx.org_b.id, editable_types: ["post"])

      release =
        CMS.create_release!(%{name: "Bare #{System.unique_integer([:positive])}"},
          actor: admin,
          tenant: ctx.org_b.id
        )

      page =
        Ash.Seed.seed!(CMS.Page, %{
          title: "P",
          slug: "bp-#{System.unique_integer([:positive])}",
          locale: "en",
          org_id: ctx.org_b.id
        })

      post =
        Ash.Seed.seed!(CMS.Post, %{
          title: "Q",
          slug: "bq-#{System.unique_integer([:positive])}",
          locale: "en",
          org_id: ctx.org_b.id
        })

      assert {:error, error} =
               CMS.add_release_item(
                 %{release_id: release.id, content_type: "page", content_id: page.id},
                 actor: actor,
                 tenant: ctx.org_b.id
               )

      assert Exception.message(error) =~ "outside your content-type scope"

      assert {:ok, _} =
               CMS.add_release_item(
                 %{release_id: release.id, content_type: "post", content_id: post.id},
                 actor: actor,
                 tenant: ctx.org_b.id
               )
    end
  end
end
