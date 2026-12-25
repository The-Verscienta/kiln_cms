defmodule KilnCMS.History.UnregisteredContentTypeTest do
  @moduledoc """
  A compiled content type whose domain is not in `:content_domains` is in no
  registry, so `KilnCMS.History.DocumentEvent` would refuse an event that
  names it. `KilnCMS.CMS.Changes.RecordBlockEvents` records nothing for such a
  type instead, and its saves go through.
  """
  # async: false — swaps the application-wide `:content_domains`.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RecordBlockEvents
  alias KilnCMS.History

  setup do
    domains = Application.fetch_env!(:kiln_cms, :content_domains)
    Application.put_env(:kiln_cms, :content_domains, [])
    on_exit(fn -> Application.put_env(:kiln_cms, :content_domains, domains) end)
  end

  test "its saves go through, and record nothing" do
    assert RecordBlockEvents.document_type(CMS.Page) == nil
    # The entry tier is in no registry of compiled types to begin with.
    assert RecordBlockEvents.document_type(CMS.Entry) == :entry

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "unregistered-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    heading = %{"_type" => "heading", "text" => "One", "level" => 2}

    page =
      CMS.create_page!(
        %{
          title: "Unregistered",
          slug: "unregistered-#{System.unique_integer([:positive])}",
          blocks: [heading]
        },
        actor: admin
      )

    page = CMS.update_page!(page, %{blocks: [Map.put(heading, "text", "Two")]}, actor: admin)

    assert [] ==
             History.events_for!(:page, page.id, actor: History.system(), tenant: page.org_id)
  end

  test "a purge still deletes the events it recorded while it was registered" do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "unregistered-purge-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    page =
      CMS.create_page!(
        %{title: "Was logged", slug: "was-logged-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    # What a save left behind before the type's domain was deregistered.
    Ash.Seed.seed!(KilnCMS.History.DocumentEvent, %{
      org_id: page.org_id,
      document_type: :page,
      document_id: page.id,
      seq: 1,
      kind: :snapshot,
      payload: %{"blocks" => []}
    })

    events = fn ->
      History.events_for!(:page, page.id, actor: History.system(), tenant: page.org_id)
    end

    assert [_snapshot] = events.()

    CMS.destroy_page!(page, actor: admin)

    [trashed] =
      CMS.list_trashed_pages!(
        authorize?: false,
        tenant: page.org_id,
        query: [filter: [id: page.id]]
      )

    CMS.purge_page!(trashed, actor: admin)

    assert [] == events.()
  end
end
