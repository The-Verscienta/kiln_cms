defmodule KilnCMS.CMS.CustomFieldRegistryTest do
  @moduledoc """
  The custom-field definitions behind `custom_filter` / `custom_sort` are
  cached per site and owner (#2357), and every field or type write busts them
  after it commits, so the next request resolves against what was written.
  """
  # async: false — turns on the type-registry cache, a VM-global switch, and
  # the keys it fills live in the shared Cachex instance.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.CustomFieldRegistry
  alias KilnCMS.CMS.FieldDefinition

  @accept "application/vnd.api+json"

  setup do
    Application.put_env(:kiln_cms, ContentTypes, cache_registry?: true)
    org_id = KilnCMS.Accounts.default_org_id()
    Cache.bust_type_registry(org_id)

    on_exit(fn ->
      Application.put_env(:kiln_cms, ContentTypes, cache_registry?: false)
      Cache.bust_type_registry(org_id)
    end)

    %{org_id: org_id, admin: admin()}
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "cfr-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp field_name(base), do: "#{base}#{System.unique_integer([:positive])}"

  defp field!(admin, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp published_post!(admin, fields) do
    %{
      title: "Registry",
      slug: "cfr-#{System.unique_integer([:positive])}",
      custom_fields: fields
    }
    |> CMS.create_post!(actor: admin)
    |> CMS.publish_post!(actor: admin)
  end

  # An anonymous JSON:API read: the caller the issue names.
  defp anonymous_get(path) do
    conn =
      build_conn()
      |> put_req_header("accept", @accept)
      |> get(path)

    {conn.status, conn.resp_body}
  end

  defp filter_ids(name, value) do
    {200, body} = anonymous_get("/api/json/posts?custom_filter[#{name}]=#{value}")
    body |> Jason.decode!() |> Map.fetch!("data") |> Enum.map(& &1["id"])
  end

  defp post_key(org_id), do: Cache.field_definitions_key(org_id, "type:post")

  describe "a compiled type's definitions" do
    test "a field added after a cached miss is filterable on the next request", ctx do
      name = field_name("cfr_new")

      assert {400, body} = anonymous_get("/api/json/posts?custom_filter[#{name}]=x")
      assert body =~ "unknown custom field"
      assert is_list(Cache.peek(post_key(ctx.org_id))), "the miss is cached for the site"

      field!(ctx.admin, %{name: name})
      post = published_post!(ctx.admin, %{name => "x"})

      assert filter_ids(name, "x") == [post.id]
    end

    test "a second read is served from the cache, until a write busts it", ctx do
      name = field_name("cfr_seeded")
      assert {400, _} = anonymous_get("/api/json/posts?custom_filter[#{name}]=x")

      # Seeded past the action, so nothing busts: the cached registry still
      # answers, which is what shows the read was cached at all.
      Ash.Seed.seed!(FieldDefinition, %{
        org_id: ctx.org_id,
        content_type: :post,
        name: name,
        label: "Seeded",
        field_type: :string
      })

      assert {400, _} = anonymous_get("/api/json/posts?custom_filter[#{name}]=x")

      Cache.bust_type_registry(ctx.org_id)
      assert {200, _} = anonymous_get("/api/json/posts?custom_filter[#{name}]=x")
    end

    test "a field made private stops answering anonymous filters on the next request", ctx do
      name = field_name("cfr_private")
      definition = field!(ctx.admin, %{name: name})
      post = published_post!(ctx.admin, %{name => "secret"})

      assert filter_ids(name, "secret") == [post.id]

      CMS.update_field_definition!(definition, %{private: true}, actor: ctx.admin)

      assert {400, body} = anonymous_get("/api/json/posts?custom_filter[#{name}]=secret")
      assert body =~ "unknown custom field"
    end

    test "a renamed field answers by its new name only", ctx do
      old = field_name("cfr_old")
      new = field_name("cfr_renamed")
      definition = field!(ctx.admin, %{name: old})
      assert filter_ids(old, "x") == []

      CMS.update_field_definition!(definition, %{name: new}, actor: ctx.admin)

      assert {400, _} = anonymous_get("/api/json/posts?custom_filter[#{old}]=x")
      assert filter_ids(new, "x") == []
    end

    test "a deleted field is unknown on the next request", ctx do
      name = field_name("cfr_gone")
      definition = field!(ctx.admin, %{name: name})
      assert filter_ids(name, "x") == []

      CMS.destroy_field_definition!(definition, actor: ctx.admin)

      assert {400, _} = anonymous_get("/api/json/posts?custom_filter[#{name}]=x")
    end

    test "with the registry cache off, every read goes to the database", ctx do
      Application.put_env(:kiln_cms, ContentTypes, cache_registry?: false)

      assert {400, _} =
               anonymous_get("/api/json/posts?custom_filter[#{field_name("cfr_off")}]=x")

      assert Cache.peek(post_key(ctx.org_id)) == nil
    end
  end

  describe "keys" do
    test "each site keeps its own definitions", ctx do
      other = KilnCMS.OrgFixtures.org("cfr")
      name = field_name("cfr_site")

      CMS.create_field_definition!(
        %{content_type: :post, label: "Other", name: name, field_type: :string},
        actor: ctx.admin,
        tenant: other.id
      )

      refute name in names(CustomFieldRegistry.for_type(:post, ctx.org_id))
      assert name in names(CustomFieldRegistry.for_type(:post, other.id))
      # Read again, now from the cache: still apart.
      refute name in names(CustomFieldRegistry.for_type(:post, ctx.org_id))
      assert name in names(CustomFieldRegistry.for_type(:post, other.id))
    end

    test "a tenant-less read is not cached", ctx do
      CustomFieldRegistry.for_type(:post, nil)
      assert Cache.peek(post_key(ctx.org_id)) == nil
    end

    test "a dynamic type's definitions are cached under its id", ctx do
      type = dynamic_type!(ctx.admin)
      name = field_name("cfr_dyn")

      CMS.create_field_definition!(
        %{type_definition_id: type.id, label: "Dyn", name: name, field_type: :string},
        actor: ctx.admin
      )

      assert name in names(CustomFieldRegistry.for_definition(type.id, ctx.org_id))
      assert is_list(Cache.peek(Cache.field_definitions_key(ctx.org_id, "definition:#{type.id}")))

      assert name in names(CustomFieldRegistry.for_type_name(type.name, ctx.org_id))
      assert name in names(CustomFieldRegistry.for_all_dynamic(ctx.org_id))
      assert is_list(Cache.peek(Cache.field_definitions_key(ctx.org_id, "all_dynamic")))
    end

    test "an id that is not one of the site's types reads uncached", ctx do
      id = Ash.UUID.generate()

      assert CustomFieldRegistry.for_definition(id, ctx.org_id) == []
      assert Cache.peek(Cache.field_definitions_key(ctx.org_id, "definition:#{id}")) == nil
      assert CustomFieldRegistry.for_type_name("cfr-no-such-type", ctx.org_id) == []
    end

    test "a type missing from this node's registry is still found by name", ctx do
      # The type registry is busted only on the node that took the write, so
      # another node can hold a registry that predates a new type. Stand in
      # for that node: keep the registry from before the type was created.
      stale = ContentTypes.dynamic_all(ctx.org_id)
      type = dynamic_type!(ctx.admin)
      name = "cfr_stale_#{System.unique_integer([:positive])}"

      CMS.create_field_definition!(
        %{type_definition_id: type.id, label: "Stale", name: name, field_type: :string},
        actor: ctx.admin
      )

      Cache.put(Cache.type_registry_key(ctx.org_id), stale, :timer.minutes(5))
      refute Enum.any?(ContentTypes.dynamic_all(ctx.org_id), &(&1.type == type.name))

      assert name in names(CustomFieldRegistry.for_type_name(type.name, ctx.org_id))
    end

    test "an archived type's id reads uncached", ctx do
      type = dynamic_type!(ctx.admin)
      CMS.destroy_type_definition!(type, actor: ctx.admin)

      CustomFieldRegistry.for_definition(type.id, ctx.org_id)
      assert Cache.peek(Cache.field_definitions_key(ctx.org_id, "definition:#{type.id}")) == nil
    end
  end

  defp dynamic_type!(admin) do
    n = System.unique_integer([:positive])
    CMS.create_type_definition!(%{name: "cfr_type_#{n}", label: "Cfr #{n}"}, actor: admin)
  end

  defp names(definitions), do: Enum.map(definitions, & &1.name)
end
