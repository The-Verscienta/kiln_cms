defmodule KilnCMS.CMS.EditorialReadScopeCachedTest do
  @moduledoc """
  The editorial read scope with the type-registry cache on, as in production.
  An "entry" scope resolves through the registry's live and archived names,
  and a comment's create asks for them inside its transaction. From an empty
  cache that miss is served on the transaction's own connection
  (`KilnCMS.Cache.fetch/3`), and the names are cached once read outside one
  and dropped with the registry when a type is archived.
  """
  # async: false — turns on the type-registry cache, a VM-global switch, and
  # the keys it fills live in the shared Cachex instance.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  setup do
    Application.put_env(:kiln_cms, ContentTypes, cache_registry?: true)
    org_id = KilnCMS.Accounts.default_org_id()
    Cache.bust_type_registry(org_id)

    on_exit(fn ->
      Application.put_env(:kiln_cms, ContentTypes, cache_registry?: false)
      Cache.bust_type_registry(org_id)
    end)

    %{org_id: org_id}
  end

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "scope-cached-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp definition!(admin, prefix) do
    CMS.create_type_definition!(
      %{name: "#{prefix}#{System.unique_integer([:positive])}", label: prefix},
      actor: admin
    )
  end

  # The test process holds its sandbox connection, so a miss here would be
  # served uncached; a request process does not, and stores what it reads.
  defp group_outside_a_connection(name, org_id) do
    fn -> ContentTypes.scope_group_for_stored_name(name, org_id) end
    |> Task.async()
    |> Task.await()
  end

  test "an entry-scoped editor comments on and assigns a dynamic type from an empty cache",
       %{org_id: org_id} do
    admin = user(:admin)
    live = definition!(admin, "cachedlive")
    archived = definition!(admin, "cachedgone")
    CMS.destroy_type_definition!(archived, actor: admin)
    entry_editor = user(:editor, %{readable_types: ["entry"]})

    for definition <- [live, archived] do
      Cache.bust_type_registry(org_id)
      content_id = Ecto.UUID.generate()

      assert {:ok, _comment} =
               CMS.add_comment(
                 %{
                   content_type: definition.name,
                   content_id: content_id,
                   block_id: Ecto.UUID.generate(),
                   body: "From an empty cache"
                 },
                 actor: entry_editor
               )

      Cache.bust_type_registry(org_id)

      assert {:ok, _task} =
               CMS.assign_task(
                 %{
                   content_type: definition.name,
                   content_id: content_id,
                   assignee_id: entry_editor.id
                 },
                 actor: entry_editor
               )

      assert [_] = CMS.list_comments_for!(definition.name, content_id, actor: entry_editor)
      assert [_] = CMS.list_tasks_for!(definition.name, content_id, actor: entry_editor)
    end

    KilnCMS.DataCase.drain_oban()
  end

  test "archiving a type moves its name into the cached archived names", %{org_id: org_id} do
    admin = user(:admin)
    definition = definition!(admin, "cachedmove")

    # A name the live registry does not know is what asks for the archived
    # names, and fills their key.
    assert group_outside_a_connection("gone_type", org_id) == nil
    assert Cache.peek(Cache.archived_type_names_key(org_id)) == []
    assert group_outside_a_connection(definition.name, org_id) == "entry"

    CMS.destroy_type_definition!(definition, actor: admin)

    assert group_outside_a_connection(definition.name, org_id) == "entry"
    assert definition.name in Cache.peek(Cache.archived_type_names_key(org_id))
  end

  test "a type keeps its grant key when it is archived and when it is restored", %{
    org_id: org_id
  } do
    admin = user(:admin)
    definition = definition!(admin, "cachedgrant")
    types = Cache.archived_types_key(org_id)

    key = fn ->
      Task.await(Task.async(fn -> ContentTypes.grant_key(definition.id, org_id) end))
    end

    # A live type is answered from the registry alone.
    assert key.() == definition.name
    assert Cache.peek(types) == nil

    CMS.destroy_type_definition!(definition, actor: admin)
    assert key.() == definition.name
    assert Cache.peek(types) == %{definition.id => definition.name}

    [archived] = CMS.list_archived_type_definitions!(actor: admin)
    CMS.restore_type_definition!(archived, actor: admin)
    assert Cache.peek(types) == nil
    assert key.() == definition.name
  end
end
