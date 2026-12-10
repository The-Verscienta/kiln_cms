defmodule KilnCMS.Collab.CrdtLifecycleTest do
  @moduledoc """
  Trash, purge and restore close the collaborative room (#3581).

  A room used to ignore all three: it kept accepting a gone editor's typing,
  checkpointed it to `collab_doc_states`, and once the document was restored
  wrote it into the restored draft when the last client left. Now the room is
  discarded on any of the three, its stored state goes with it, and a room
  opened after a restore starts from the record.
  """
  # async: false — flips the global `KilnCMS.Collab.Crdt` config; sync tests
  # also run the SQL sandbox in shared mode, so the DocServer can query freely.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Blocks.PortableText
  alias KilnCMS.CMS
  alias KilnCMS.Collab.Crdt
  alias KilnCMS.Collab.Crdt.Materializer
  alias KilnCMS.Repo

  setup do
    Application.put_env(:kiln_cms, KilnCMS.Collab.Crdt, persist?: true, materialize?: true)

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Collab.Crdt, persist?: false, materialize?: false)
    end)

    actor = admin()
    page = draft_page!(actor)

    %{
      actor: actor,
      page: page,
      key: "collab:page:#{page.id}",
      fragment: "block-#{rich_block(page).id}"
    }
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "lc-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp draft_page!(actor) do
    CMS.create_page!(
      %{
        title: "Lifecycle room",
        slug: "lc-#{System.unique_integer([:positive])}",
        blocks: [%{"_type" => "rich_text", "body" => pt("stored")}]
      },
      actor: actor
    )
  end

  defp pt(text) do
    [
      %{
        "_type" => "block",
        "_key" => "b0",
        "style" => "normal",
        "children" => [%{"_type" => "span", "text" => text, "marks" => []}],
        "markDefs" => []
      }
    ]
  end

  defp rich_block(page), do: Enum.find(page.blocks, &(&1.type == :rich_text)).value

  defp page_prose(page, actor),
    do: PortableText.to_plain_text(rich_block(CMS.get_page!(page.id, actor: actor)).body)

  defp trashed(page) do
    [trashed] = CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: page.id]])
    trashed
  end

  defp paragraph_update(base_state, fragment_name, text) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, base_state)

    doc
    |> Yex.Doc.get_xml_fragment(fragment_name)
    |> Yex.XmlFragment.push(Yex.XmlElementPrelim.new("paragraph", [Yex.XmlTextPrelim.from(text)]))

    {:ok, update} = Yex.encode_state_as_update(doc)
    update
  end

  # A disposable client: attaches, reports what the server sends it, and
  # leaves on request.
  defp attach_client(server) do
    parent = self()

    pid =
      spawn(fn ->
        {_state, _n} = Crdt.attach(server)
        send(parent, {:attached, self()})
        relay(parent)
      end)

    assert_receive {:attached, ^pid}, 5_000
    pid
  end

  defp relay(parent) do
    receive do
      :leave ->
        :ok

      message ->
        send(parent, {:client_got, self(), message})
        relay(parent)
    end
  end

  defp stored_row(key) do
    case Repo.query!("SELECT state FROM collab_doc_states WHERE doc_key = $1", [key]) do
      %{rows: [[stored]]} -> stored
      %{rows: []} -> nil
    end
  end

  defp registered(key), do: Registry.lookup(KilnCMS.Collab.Crdt.Registry, key)

  defp fragment_text(state, fragment) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, state)

    case Materializer.fragment_body(doc, fragment) do
      nil -> ""
      body -> PortableText.to_plain_text(body)
    end
  end

  test "trash, type in the room, restore, last client leaves: the restored blocks are unchanged",
       %{actor: actor, page: page, key: key, fragment: fragment} do
    {:ok, server} = Crdt.ensure_server(key, page.org_id)
    ref = Process.monitor(server)
    client = attach_client(server)

    # Typed and checkpointed before the trash: the row exists.
    :ok =
      Crdt.apply_update(server, paragraph_update(Crdt.state_update(server), fragment, "early"))

    send(server, :checkpoint)
    _sync = Crdt.state_update(server)
    assert stored_row(key)

    CMS.destroy_page!(page, actor: actor)

    # The client is told, the room left the registry and its state is gone.
    assert_receive {:client_got, ^client, {:collab_room_closed, ^key}}, 2_000
    assert registered(key) == []
    assert stored_row(key) == nil

    # Typing after the trash is refused, not merged.
    assert {:error, :closed} =
             Crdt.apply_update(server, paragraph_update(<<0, 0>>, fragment, "after the trash"))

    CMS.restore_page!(trashed(page), actor: actor)

    # The last client leaves: the discarded room stops without a write-back.
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 2_000

    assert page_prose(page, actor) == "stored"
    assert stored_row(key) == nil
  end

  test "a room opened after a restore starts from the record, not the trashed room's state",
       %{actor: actor, page: page, key: key, fragment: fragment} do
    {:ok, old} = Crdt.ensure_server(key, page.org_id)
    ref = Process.monitor(old)
    client = attach_client(old)
    :ok = Crdt.apply_update(old, paragraph_update(Crdt.state_update(old), fragment, "stale"))

    CMS.destroy_page!(page, actor: actor)
    assert_receive {:client_got, ^client, {:collab_room_closed, ^key}}, 2_000
    CMS.restore_page!(trashed(page), actor: actor)

    # "Reload latest": the editor rejoins while the old room still lingers.
    {:ok, fresh} = Crdt.ensure_server(key, page.org_id)
    refute fresh == old
    assert fragment_text(Crdt.state_update(fresh), fragment) == ""

    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^old, :normal}, 2_000
    :ok = GenServer.stop(fresh)
  end

  test "a room with no client stops at once on a trash", %{actor: actor, page: page, key: key} do
    {:ok, server} = Crdt.ensure_server(key, page.org_id)
    ref = Process.monitor(server)

    CMS.destroy_page!(page, actor: actor)

    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 2_000
  end

  test "a purge discards the room as a trash does", %{actor: actor, page: page, key: key} do
    CMS.destroy_page!(page, actor: actor)

    {:ok, server} = Crdt.ensure_server(key, page.org_id)
    ref = Process.monitor(server)
    client = attach_client(server)

    CMS.purge_page!(trashed(page), actor: actor)

    assert_receive {:client_got, ^client, {:collab_room_closed, ^key}}, 2_000
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 2_000
  end

  test "a stored state with no room open is deleted on trash",
       %{actor: actor, page: page, key: key, fragment: fragment} do
    Repo.query!(
      "INSERT INTO collab_doc_states (doc_key, state, updated_at) VALUES ($1, $2, now())",
      [key, paragraph_update(<<0, 0>>, fragment, "left behind")]
    )

    CMS.destroy_page!(page, actor: actor)

    assert stored_row(key) == nil
  end

  test "a lifecycle event for another document leaves the room alone",
       %{actor: actor, page: page, key: key, fragment: fragment} do
    {:ok, server} = Crdt.ensure_server(key, page.org_id)
    client = attach_client(server)

    CMS.destroy_page!(draft_page!(actor), actor: actor)

    refute_receive {:client_got, ^client, _message}, 200
    assert [{^server, _}] = registered(key)

    assert :ok =
             Crdt.apply_update(server, paragraph_update(Crdt.state_update(server), fragment, "x"))

    send(client, :leave)
    :ok = GenServer.stop(server)
  end
end
