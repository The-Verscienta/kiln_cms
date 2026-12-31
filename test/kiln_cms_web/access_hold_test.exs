defmodule KilnCMSWeb.AccessHoldTest.Card do
  @moduledoc "Reads the person's access whenever it is drawn anew, asked or clicked."
  use KilnCMSWeb, :live_component

  @impl true
  def update(%{asked: note}, socket), do: {:ok, note(socket, {:asked, read!(note)})}
  def update(%{picked: note}, socket), do: {:ok, note(socket, {:picked, read!(note)})}

  def update(assigns, socket) do
    read!(:drawn)
    {:ok, socket |> assign(assigns) |> assign_new(:notes, fn -> [] end)}
  end

  @impl true
  def handle_event("click", _params, socket), do: {:noreply, note(socket, read!(:clicked))}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} phx-click="click" phx-target={@myself}>{@text} {inspect(@notes)}</div>
    """
  end

  defp note(socket, note), do: update(socket, :notes, &[note | &1])

  defp read!(result) do
    case Process.get(:reads) do
      nil -> result
      error -> raise error
    end
  end
end

defmodule KilnCMSWeb.AccessHoldTest.Page do
  @moduledoc "A page with a component that may not be able to read the person's access."
  use KilnCMSWeb, :live_view

  alias KilnCMSWeb.AccessHoldTest.Card

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     socket
     |> assign(session["assigns"])
     |> assign(text: "one", card?: false)
     |> KilnCMSWeb.AccessHold.attach(nil)
     |> KilnCMSWeb.PageHold.attach()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component :if={@card?} module={Card} id="card" text={@text} />
    """
  end

  @impl true
  def handle_info({:assign, assigns}, socket), do: {:noreply, assign(socket, assigns)}

  def handle_info(:raise, _socket), do: raise(Process.get(:reads))

  def handle_info({:ask, assigns}, socket) do
    send_update(Card, [id: "card"] ++ assigns)
    {:noreply, socket}
  end
end

defmodule KilnCMSWeb.AccessHoldTest do
  @moduledoc """
  What an open page does while the person's memberships can't be read, and once they
  can (`KilnCMSWeb.AccessHold`). What the browser does is
  `e2e/tests/access_unreadable.spec.js`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.SecondFactorFixtures
  import KilnCMS.Test.FailingReads
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Repo
  alias KilnCMSWeb.PageHold

  @moduletag :capture_log

  setup %{conn: conn} do
    site = org("access-hold")
    # Not a platform admin, whose access asks for no membership.
    editor = editor(site)
    id = Ash.UUID.generate()

    page =
      CMS.create_page!(
        %{
          title: "Before",
          slug: "access-#{site.slug}",
          blocks: [%{"_type" => "heading", "text" => "Before", "id" => id}]
        },
        actor: editor,
        tenant: site.id
      )

    %{site: site, editor: editor, page: page, id: id, conn: signed_in(conn, editor, site)}
  end

  # --- helpers -----------------------------------------------------------------

  defp socket(view), do: :sys.get_state(view.pid).socket

  defp held?(view), do: PageHold.held?(socket(view), :access)

  defp unreadable(fun, opts \\ []), do: error_reads(:org_membership, fun, opts)

  # Only the reads after a write of the page is committed.
  defp unreadable_after_commit(ctx, fun) do
    version = saved(ctx).lock_version
    committed? = fn -> not Repo.in_transaction?() and version(ctx) > version end
    unreadable(fun, if: committed?)
  end

  # Only the reads made while the function `name` runs, of which there must be one.
  defp unreadable_in(name, fun) do
    hits = :counters.new(1, [])

    in_stack? = fn ->
      hit? = in_function?(name)
      if hit?, do: :counters.add(hits, 1, 1)
      hit?
    end

    result = unreadable(fun, if: in_stack?)
    assert :counters.get(hits, 1) > 0, "no membership was read in #{name}"
    result
  end

  # Matched as a frame: a backtrace prints values too.
  defp in_function?(name) do
    {:backtrace, trace} = Process.info(self(), :backtrace)
    trace =~ ~r/:'?#{Regex.escape(name)}'?\/\d/
  end

  defp version(ctx) do
    %{rows: [[version]]} =
      Repo.query!("SELECT lock_version FROM pages WHERE id = $1", [Ecto.UUID.dump!(ctx.page.id)])

    version
  end

  defp saved(ctx), do: CMS.get_page!(ctx.page.id, authorize?: false, tenant: ctx.site.id)

  defp heading(ctx), do: hd(saved(ctx).blocks).value.text

  defp look_again(view) do
    send(view.pid, :kiln_access_check)
    render(view)
    view
  end

  defp stop_autosave(view) do
    if timer = socket(view).assigns.autosave_timer, do: Process.cancel_timer(timer)
    view
  end

  defp autosave(view) do
    stop_autosave(view)
    send(view.pid, :autosave)
    render(view)
  end

  defp peer_saves!(ctx, attrs),
    do: CMS.update_page!(saved(ctx), attrs, authorize?: false, tenant: ctx.site.id)

  defp membership(ctx),
    do: Accounts.get_org_membership!(ctx.editor.id, ctx.site.id, authorize?: false)

  defp editor!(ctx) do
    {:ok, view, _html} = live(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
    view
  end

  defp type_title(view, title),
    do:
      view
      |> form("#page-editor", form: %{title: title})
      |> render_change(%{"_target" => ["form", "title"]})

  defp send_again(view, ctx, title) do
    [stamp] =
      Regex.run(~r/name="_form_version" value="([^"]*)"/, render(view), capture: :all_but_first)

    render_hook(view, "recover_form", %{
      "_form_version" => stamp,
      "_form_unsaved" => Jason.encode!(%{"names" => ["form[title]"], "texts" => %{}}),
      "form" => %{"title" => title, "slug" => ctx.page.slug}
    })
  end

  defp flash(view), do: socket(view).assigns.flash

  # --- the content editor --------------------------------------------------------

  describe "the content editor" do
    test "typing is held, asked for again and saved", ctx do
      view = editor!(ctx)

      unreadable(fn ->
        type_title(view, "Typed")
        assert_reply(view, %{taken: false})
        assert_push_event(view, "kiln:undecided", %{send_again: false})

        # Still not.
        look_again(view)
        refute_push_event(view, "kiln:undecided", %{send_again: true}, 50)
      end)

      assert held?(view)
      look_again(view)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      send_again(view, ctx, "Typed")
      assert_push_event(view, "kiln:decided", %{})
      refute held?(view)
      assert socket(view).assigns.save_state == :pending

      autosave(view)
      assert saved(ctx).title == "Typed"
      # Typing is not a click.
      assert flash(view) == %{}
    end

    test "an autosave that could not start runs once it can", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")

      unreadable(fn -> autosave(view) end)
      assert held?(view)
      assert saved(ctx).title == "Before"

      look_again(view)
      assert_push_event(view, "kiln:decided", %{})
      render(view)
      assert saved(ctx).title == "Typed"
      assert socket(view).assigns.save_state == :saved
      stop_autosave(view)
    end

    test "an autosave stored before the raise is taken for the page's own", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")

      unreadable_after_commit(ctx, fn -> autosave(view) end)
      assert held?(view)
      %{title: "Typed", lock_version: version} = saved(ctx)
      from = version - 1
      assert_push_event(view, "kiln:stored", %{from: ^from, to: ^version})

      look_again(view)
      refute held?(view)
      assert %{save_state: :saved, conflict: false, record: record} = socket(view).assigns
      assert record.lock_version == version
      # Written once.
      assert saved(ctx).lock_version == version

      type_title(view, "Typed on")
      autosave(view)
      assert saved(ctx).title == "Typed on"
    end

    test "text typed after a stored autosave is saved over it", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")

      unreadable_after_commit(ctx, fn ->
        autosave(view)
        type_title(view, "Typed on")
        assert_reply(view, %{taken: false})
      end)

      look_again(view)
      send_again(view, ctx, "Typed on")
      autosave(view)
      refute socket(view).assigns.conflict
      assert saved(ctx).title == "Typed on"
    end

    test "a peer's save over the stored one is not written over", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")
      unreadable_after_commit(ctx, fn -> autosave(view) end)
      peer_saves!(ctx, %{title: "Peer's"})

      look_again(view)
      autosave(view)
      assert saved(ctx).title == "Peer's"
      assert socket(view).assigns.conflict
      assert has_element?(view, "#page-editor input[name='form[title]'][value='Typed']")
    end

    test "Save is not repeated, and the text saves by itself", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")
      stop_autosave(view)

      unreadable(fn ->
        view |> form("#page-editor", form: %{title: "Typed"}) |> render_submit()
      end)

      assert held?(view)
      assert saved(ctx).title == "Before"

      look_again(view)
      send_again(view, ctx, "Typed")
      assert %{"error" => message} = flash(view)
      assert message =~ "may not have gone through"
      autosave(view)
      assert saved(ctx).title == "Typed"
    end

    test "a Save stored before the raise is told as saved", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")
      stop_autosave(view)

      unreadable_after_commit(ctx, fn ->
        view |> form("#page-editor", form: %{title: "Typed"}) |> render_submit()
      end)

      %{lock_version: version} = saved(ctx)
      look_again(view)
      send_again(view, ctx, "Typed")
      assert %{"info" => "Saved."} = flash(view)
      refute flash(view)["error"]
      assert %{save_state: :saved, conflict: false} = socket(view).assigns
      assert saved(ctx).lock_version == version
    end

    test "a workflow step is not repeated", ctx do
      view = editor!(ctx)
      unreadable(fn -> render_hook(view, "workflow", %{"action" => "submit"}) end)
      assert held?(view)

      look_again(view)
      send_again(view, ctx, "Before")
      refute held?(view)
      assert saved(ctx).state == :draft
      assert flash(view)["error"] =~ "may not have gone through"
    end

    test "the last step of a Save that waited for related records is not repeated" do
      saved = fn ref ->
        {KilnCMSWeb.ContentEditor.ReferenceInline, {:cascade, ref, "key", :ok, "Related"}}
      end

      ref = make_ref()
      socket = %Phoenix.LiveView.Socket{}
      socket = Phoenix.Component.assign(socket, record: %{}, cascade: %{ref: ref, step: 2})

      assert {:cascade_timeout, ^ref, 2} =
               KilnCMSWeb.ContentEditorLive.instead_of(saved.(ref), socket)

      other = saved.(make_ref())
      assert KilnCMSWeb.ContentEditorLive.instead_of(other, socket) == other
    end

    test "a membership withdrawn meanwhile ends in access denied, with nothing written", ctx do
      view = editor!(ctx)
      type_title(view, "Typed")
      unreadable(fn -> autosave(view) end)
      Ash.Seed.update!(membership(ctx), %{role: :viewer})

      send(view.pid, :kiln_access_check)
      {to, _flash} = assert_redirect(view)
      assert to =~ "/access-denied"
      assert saved(ctx).title == "Before"
    end

    test "a field made private to the person meanwhile is gone from the page", ctx do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "secret",
          label: "Secret",
          field_type: :string,
          private: true
        },
        authorize?: false,
        tenant: ctx.site.id
      )

      peer_saves!(ctx, %{custom_fields: %{"secret" => "Not for all"}})
      view = editor!(ctx)
      assert render(view) =~ "Not for all"
      type_title(view, "Typed")
      unreadable(fn -> autosave(view) end)

      Ash.Seed.update!(membership(ctx), %{field_read_grants: %{"page" => []}})
      look_again(view)
      refute render(view) =~ "Not for all"
      autosave(view)
      assert %{title: "Typed", custom_fields: %{"secret" => "Not for all"}} = saved(ctx)
    end

    test "a co-editor's save is taken in once it can be", ctx do
      view = editor!(ctx)
      peer_saves!(ctx, %{title: "Peer's"})

      topic = KilnCMSWeb.Presence.topic(:page, ctx.page.id)

      unreadable(fn ->
        send(view.pid, {:record_saved, {self(), "another"}})
        render(view)
      end)

      assert is_binary(topic)
      look_again(view)
      assert has_element?(view, "input[name='form[title]'][value=\"Peer's\"]")
    end
  end

  describe "a new document" do
    defp pages(ctx),
      do:
        Repo.query!("SELECT title FROM pages WHERE org_id = $1", [Ecto.UUID.dump!(ctx.site.id)]).rows

    defp new!(ctx) do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor/content/page/new")
      view
    end

    defp commit_title(view, title),
      do: render_change(view, "validate", %{"form" => %{"title" => title}})

    test "is made with the title once it can be", ctx do
      view = new!(ctx)
      unreadable(fn -> commit_title(view, "New one") end)
      assert held?(view)
      assert length(pages(ctx)) == 1

      look_again(view)
      autosave(view)
      assert ["New one"] in pages(ctx)
      assert length(pages(ctx)) == 2
    end

    test "made before the raise is not made again", ctx do
      view = new!(ctx)

      unreadable(fn -> commit_title(view, "New one") end,
        if: fn -> not Repo.in_transaction?() and length(pages(ctx)) == 2 end
      )

      assert held?(view)
      look_again(view)
      autosave(view)
      assert ["New one"] in pages(ctx)
      assert length(pages(ctx)) == 2
    end

    test "goes on from its row when too many messages came to keep", ctx do
      view = new!(ctx)

      unreadable(fn -> commit_title(view, "New one") end,
        if: fn -> not Repo.in_transaction?() and length(pages(ctx)) == 2 end
      )

      for n <- 1..600, do: send(view.pid, {:nothing, n})
      look_again(view)
      autosave(view)
      assert %{title: "New one"} = socket(view).assigns.record
      assert length(pages(ctx)) == 2
    end
  end

  # --- a role that ends meanwhile ------------------------------------------------

  describe "a role that ends during a hold" do
    # An editor who is an admin for a while.
    setup ctx do
      membership = membership(ctx)
      ends_at = DateTime.add(DateTime.utc_now(), 1, :hour)
      grant!(membership, ends_at)
      view = editor!(ctx)
      %{view: view, membership: membership}
    end

    defp grant!(membership, ends_at),
      do: Ash.Seed.update!(membership, %{granted_role: :admin, granted_role_expires_at: ends_at})

    # Ends the role now, for the database and for the page's clock.
    defp end_role(ctx) do
      grant!(ctx.membership, pass_end(ctx.view))
      send(ctx.view.pid, :kiln_role_expiry)
      render(ctx.view)
    end

    # For the page's clock only.
    defp pass_end(view) do
      past = DateTime.add(DateTime.utc_now(), -1, :second)

      :sys.replace_state(view.pid, fn state ->
        Process.put({KilnCMSWeb.RoleExpiry, :ends_at}, past)
        ends = for {_at, step} <- state.socket.private.kiln_role_expiry.ends, do: {past, step}
        put_in(state.socket.private.kiln_role_expiry.ends, ends)
      end)

      past
    end

    defp judged?(view),
      do: Ash.Resource.get_metadata(socket(view).assigns.current_user, :role_ended) != nil

    defp again(view) do
      send(view.pid, :kiln_role_expiry_again)
      render(view)
    end

    test "waits for what was typed", %{view: view} = ctx do
      unreadable(fn -> type_title(view, "Typed") end)
      # The memberships can be read again, and nobody has looked yet.
      end_role(ctx)
      refute judged?(view)
      again(view)
      refute judged?(view)
      assert held?(view)

      look_again(view)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      refute judged?(view)
      send_again(view, ctx, "Typed")
      assert_push_event(view, "kiln:decided", %{})
      assert judged?(view)
      refute PageHold.held?(socket(view))

      autosave(view)
      assert saved(ctx).title == "Typed"
    end

    test "waits for it when it ends before the browser has answered", %{view: view} = ctx do
      unreadable(fn -> type_title(view, "Typed") end)
      look_again(view)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      end_role(ctx)
      again(view)
      refute judged?(view)

      send_again(view, ctx, "Typed")
      assert judged?(view)
      autosave(view)
      assert saved(ctx).title == "Typed"
    end

    test "is judged by itself when nothing was typed", %{view: view} = ctx do
      type_title(view, "Typed")
      unreadable(fn -> autosave(view) end)
      end_role(ctx)
      look_again(view)
      again(view)
      assert judged?(view)
      refute PageHold.held?(socket(view))
      render(view)
      assert saved(ctx).title == "Typed"
    end

    test "is judged before the page's own stored write is taken in", %{view: view} = ctx do
      type_title(view, "Typed")

      unreadable_after_commit(ctx, fn ->
        autosave(view)
        type_title(view, "Typed on")
      end)

      end_role(ctx)
      look_again(view)
      send_again(view, ctx, "Typed on")
      assert judged?(view)
      autosave(view)
      refute socket(view).assigns.conflict
      assert saved(ctx).title == "Typed on"
    end

    test "is judged once with the access", %{view: view} = ctx do
      unreadable(fn -> type_title(view, "Typed") end)
      end_role(ctx)
      look_again(view)

      # The role's own look finds nothing left to ask.
      error_reads(:org_membership, fn -> send_again(view, ctx, "Typed") end,
        if: fn -> in_function?("judge_again") end
      )

      assert judged?(view)
      refute PageHold.held?(socket(view))
      autosave(view)
      assert saved(ctx).title == "Typed"
    end

    test "writes nothing when the role that is left may not", %{view: view} = ctx do
      unreadable(fn -> type_title(view, "Typed") end)
      Ash.Seed.update!(ctx.membership, %{editable_types: ["post"]})
      end_role(ctx)
      send(view.pid, :kiln_access_check)
      {to, _flash} = assert_redirect(view)
      assert to =~ "/access-denied"
      assert saved(ctx).title == "Before"
    end

    test "leaves a new document on the row made before the hold", ctx do
      view = new!(ctx)
      made? = fn -> not Repo.in_transaction?() and length(pages(ctx)) == 2 end
      unreadable(fn -> commit_title(view, "New one") end, if: made?)
      commit_title(view, "New one")
      end_role(%{ctx | view: view})
      look_again(view)
      again(view)
      autosave(view)
      assert %{title: "New one"} = socket(view).assigns.record
      assert length(pages(ctx)) == 2
    end
  end

  # The page was given back ahead of the word that a component's event was dropped.
  test "what a component was not given is asked for though the page was given back", ctx do
    view = editor!(ctx)
    # Nothing but the hold: the page itself dropped nothing.
    :sys.replace_state(view.pid, fn state ->
      send(self(), {:kiln_access_hold, :component, :update})
      state
    end)

    render(view)
    assert held?(view)
    refute PageHold.missed?(socket(view))

    :sys.replace_state(view.pid, fn state ->
      send(self(), :kiln_access_check)
      false = KilnCMSWeb.AccessHold.component_event?()
      state
    end)

    assert_push_event(view, "kiln:decided", %{})
    render(view)
    assert PageHold.missed?(socket(view))
    look_again(view)
    assert_push_event(view, "kiln:undecided", %{send_again: true})
    send_again(view, ctx, "Typed")
    refute PageHold.held?(socket(view))
    typing_saved(view, ctx)
  end

  # --- a role that changed --------------------------------------------------------

  describe "a role that changed since the page was opened" do
    defp grant!(ctx, role, seconds) do
      ends_at = DateTime.add(DateTime.utc_now(), seconds, :second)

      Ash.Seed.update!(membership(ctx), %{granted_role: role, granted_role_expires_at: ends_at}).granted_role_expires_at
    end

    defp ends(view), do: socket(view).private.kiln_role_expiry.ends

    # Held while a title is typed, given back once `change` was made.
    defp changed_meanwhile(view, ctx, change) do
      unreadable(fn -> type_title(view, "Typed") end)
      changed = change.()
      look_again(view)
      send_again(view, ctx, "Typed")
      refute PageHold.held?(socket(view))
      changed
    end

    defp typing_saved(view, ctx) do
      autosave(view)
      assert saved(ctx).title == "Typed"
    end

    # The page's timer stands for the end it noted. Then the end is brought forward,
    # so nothing here has to be done before it comes.
    defp assert_ends_by_itself(view, ctx) do
      assert [{ends_at, :judge_again}] = ends(view)
      timer = socket(view).private.kiln_role_expiry.timer
      left = Process.read_timer(timer)
      assert_in_delta left, DateTime.diff(ends_at, DateTime.utc_now(), :millisecond), 60_000

      count_decisions(view)
      end_role(%{membership: membership(ctx), view: view})
      assert_receive {:trace, _pid, :call, {_module, :page_decision, _args}}, 5_000
      render(view)
      assert ends(view) == []
    end

    # How often the page has been asked what the person may still do.
    defp count_decisions(view) do
      :erlang.trace_pattern({KilnCMSWeb.RoleExpiry, :page_decision, 1}, true, [:local])
      :erlang.trace(view.pid, true, [:call])
    end

    test "granted meanwhile, it is timed", ctx do
      view = editor!(ctx)
      assert ends(view) == []
      ends_at = changed_meanwhile(view, ctx, fn -> grant!(ctx, :admin, 1800) end)
      assert ends(view) == [{ends_at, :judge_again}]

      assert_ends_by_itself(view, ctx)
      typing_saved(view, ctx)
    end

    test "shortened, it ends at the new time", ctx do
      grant!(ctx, :admin, 3600)
      view = editor!(ctx)
      ends_at = changed_meanwhile(view, ctx, fn -> grant!(ctx, :admin, 1800) end)
      assert ends(view) == [{ends_at, :judge_again}]

      assert_ends_by_itself(view, ctx)
      typing_saved(view, ctx)
    end

    test "extended, it ends at the new time and not before", ctx do
      grant!(ctx, :admin, 3600)
      view = editor!(ctx)
      ends_at = changed_meanwhile(view, ctx, fn -> grant!(ctx, :admin, 7200) end)
      assert ends(view) == [{ends_at, :judge_again}]
      typing_saved(view, ctx)
    end

    test "taken away, nothing is ahead any more", ctx do
      grant!(ctx, :admin, 3600)
      view = editor!(ctx)

      changed_meanwhile(view, ctx, fn ->
        Ash.Seed.update!(membership(ctx), %{granted_role: nil, granted_role_expires_at: nil})
      end)

      assert ends(view) == []
      typing_saved(view, ctx)
    end

    test "taken away from someone the route needs it of, the page is left", ctx do
      Ash.Seed.update!(membership(ctx), %{role: :viewer})
      grant!(ctx, :editor, 3600)
      view = editor!(ctx)
      unreadable(fn -> type_title(view, "Typed") end)
      Ash.Seed.update!(membership(ctx), %{granted_role: nil, granted_role_expires_at: nil})
      send(view.pid, :kiln_access_check)
      {to, _flash} = assert_redirect(view)
      assert to =~ "/access-denied"
    end

    test "one the route needs, extended since, does not end the page at the old time", ctx do
      Ash.Seed.update!(membership(ctx), %{role: :viewer})
      grant!(ctx, :editor, 3600)
      view = editor!(ctx)
      unreadable(fn -> type_title(view, "Typed") end)
      ends_at = grant!(ctx, :editor, 7200)
      pass_end(view)
      send(view.pid, :kiln_role_expiry)
      render(view)
      again(view)

      look_again(view)
      send_again(view, ctx, "Typed")
      again(view)
      refute PageHold.held?(socket(view))
      assert ends(view) == [{ends_at, {:leave, :editor}}]
      typing_saved(view, ctx)

      # And without a hold.
      ends_at = grant!(ctx, :editor, 9000)
      pass_end(view)
      send(view.pid, :kiln_role_expiry)
      render(view)
      assert ends(view) == [{ends_at, {:leave, :editor}}]

      # Not known to be extended, it ends.
      pass_end(view)
      unreadable(fn -> send(view.pid, :kiln_role_expiry) && assert_redirect(view, 5_000) end)
    end

    # The end has to be noted before the page is asked and come before it has answered,
    # and only a real one does both. On a machine too slow for that the page finds the
    # role ended at once, which is another test's matter: then again, with more time.
    test "ending while the page is being judged, it is judged once more", ctx do
      view = editor!(ctx)
      count_decisions(view)

      assert Enum.any?([1, 5, 25], &ends_while_judged?(view, ctx, &1)),
             "the role never ended while the page was being judged"

      assert_receive {:trace, _pid, :call, {_module, :page_decision, _args}}, 5_000
      assert_receive {:trace, _pid, :call, {_module, :page_decision, _args}}, 5_000
      render(view)
      assert ends(view) == []
      typing_saved(view, ctx)
    end

    # Whether the role, cut to `seconds` as the browser answers, was still there
    # when the page was asked. The page's answer takes until it has ended.
    defp ends_while_judged?(view, ctx, seconds) do
      unreadable(fn -> type_title(view, "Typed") end)
      grant!(ctx, :admin, 1800)
      look_again(view)
      # Judged to go on, and asked to send again.
      assert_receive {:trace, _pid, :call, {_module, :page_decision, _args}}, 5_000
      flush_decisions()

      membership = membership(ctx)
      test = self()

      # Runs in the page's process, before each read of a membership.
      grant_and_outlast = fn ->
        ends_at = Process.get(:granted_until) || grant_now(membership, seconds)

        if in_function?("role_ended"), do: outlast(ends_at, test)
        false
      end

      unreadable(fn -> send_again(view, ctx, "Typed") end, if: grant_and_outlast)
      :sys.replace_state(view.pid, fn state -> Process.delete(:granted_until) && state end)
      assert_receive {:asked, in_time?}, 5_000
      flush_asked()
      in_time?
    end

    defp grant_now(membership, seconds) do
      ends_at = DateTime.add(DateTime.utc_now(), seconds, :second)
      grant!(membership, ends_at)
      Process.put(:granted_until, ends_at)
      ends_at
    end

    defp outlast(ends_at, test) do
      left = DateTime.diff(ends_at, DateTime.utc_now(), :millisecond)
      send(test, {:asked, left > 0})
      if left >= 0, do: Process.sleep(left + 20)
    end

    defp flush_asked do
      receive do
        {:asked, _in_time?} -> flush_asked()
      after
        0 -> :ok
      end
    end

    defp flush_decisions do
      receive do
        {:trace, _pid, :call, _call} -> flush_decisions()
      after
        0 -> :ok
      end
    end

    test "a new document goes on from its row with the end timed", ctx do
      view = new!(ctx)
      made? = fn -> not Repo.in_transaction?() and length(pages(ctx)) == 2 end
      unreadable(fn -> commit_title(view, "New one") end, if: made?)
      assert held?(view)
      ends_at = grant!(ctx, :admin, 3600)
      look_again(view)
      # Its row is all the page needs: nothing asks its browser first.
      refute PageHold.held?(socket(view))
      assert ends(view) == [{ends_at, :judge_again}]
      assert judged?(view)
      assert length(pages(ctx)) == 2
    end
  end

  # --- refusals that are none ----------------------------------------------------

  describe "nothing is said to be refused, or not there," do
    defp click(view, function, event, params) do
      unreadable_in(function, fn -> render_hook(view, event, params) end)
      assert held?(view)
      refute flash(view)["error"]
      look_again(view)
    end

    test "in the content editor", ctx do
      CMS.update_page!(ctx.page, %{title: "Second"}, actor: ctx.editor, tenant: ctx.site.id)
      view = editor!(ctx)
      [first, second | _] = Enum.map(socket(view).assigns.versions, & &1.id)

      for {function, event, params} <- [
            {"create_translation_with_notes!", "create_translation", %{"locale" => "fr"}},
            {"duplicate", "duplicate", %{}},
            {"build_restore_preview", "restore", %{"version_id" => second}}
          ] do
        click(view, function, event, params)
        send_again(view, ctx, "Second")
        assert flash(view)["error"] =~ "may not have gone through"
        :sys.replace_state(view.pid, &put_in(&1.socket.assigns.flash, %{}))
      end

      render_hook(view, "toggle_compare", %{"version_id" => first})
      render_hook(view, "toggle_compare", %{"version_id" => second})
      click(view, "build_compare", "open_compare", %{})

      assert length(Repo.query!("SELECT id FROM pages WHERE org_id = $1", [org_bin(ctx)]).rows) ==
               1
    end

    defp org_bin(ctx), do: Ecto.UUID.dump!(ctx.site.id)

    test "for a translation that was stored", ctx do
      locales = fn ->
        Repo.query!("SELECT locale FROM pages WHERE org_id = $1", [org_bin(ctx)]).rows
      end

      stored? = fn -> not Repo.in_transaction?() and ["fr"] in locales.() end

      for path <- [~p"/editor/content/page/#{ctx.page.id}", ~p"/editor/translations"] do
        Repo.query!("DELETE FROM pages WHERE org_id = $1 AND locale = 'fr'", [org_bin(ctx)])
        {:ok, view, _html} = live(ctx.conn, path)
        params = %{"kind" => "page", "id" => ctx.page.id, "locale" => "fr"}
        unreadable(fn -> render_hook(view, "create_translation", params) end, if: stored?)
        assert ["fr"] in locales.()
        assert held?(view)
        refute flash(view)["error"]

        look_again(view)
        if path =~ "content", do: send_again(view, ctx, "Before")
        assert flash(view)["error"] =~ "may not have gone through"
      end
    end

    test "of a release's documents", ctx do
      admin = seed_user() |> member!(ctx.site, :admin)
      opts = [actor: admin, tenant: ctx.site.id]
      release = CMS.create_release!(%{name: "Launch"}, opts)
      page = %{content_type: "page", content_id: ctx.page.id, action: :publish}
      CMS.add_release_item!(Map.put(page, :release_id, release.id), opts)

      {:ok, view, _html} =
        live(signed_in(build_conn(), admin, ctx.site), ~p"/editor/releases/#{release.id}")

      for function <- ["titles_for_type", "records_for_type"] do
        unreadable_in(function, fn ->
          send(view.pid, {:release_finished, release.id})
          render(view)
        end)

        assert held?(view)
        look_again(view)
        refute held?(view)
        assert render(view) =~ "Before"
      end
    end

    test "of where a media item is used", ctx do
      opts = [actor: ctx.editor, tenant: ctx.site.id]
      item = CMS.create_media_item!(%{filename: "used.jpg"}, opts)
      {:ok, view, _html} = live(ctx.conn, ~p"/media")

      for {function, path} <- [
            {"usage_counts", ~p"/media?q=used"},
            {"usages", ~p"/media?id=#{item.id}"}
          ] do
        unreadable_in(function, fn -> render_patch(view, path) end)
        assert held?(view)
        look_again(view)
        refute held?(view)
        render(view)
      end
    end

    test "of a preview's comments", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor/preview/page/#{ctx.page.id}")

      unreadable_in("comment_counts", fn ->
        send(view.pid, {:preview_comments_changed, "any"})
        render(view)
      end)

      assert held?(view)
      look_again(view)
      refute held?(view)
    end

    test "of a redirect import", ctx do
      admin = seed_user() |> member!(ctx.site, :admin)
      conn = signed_in(build_conn(), admin, ctx.site)
      {:ok, view, _html} = live(conn, ~p"/editor/redirects")
      rows = [KilnCMSWeb.RedirectCSV.header(), ["/old", "en", "page", ctx.page.slug]]

      view
      |> file_input("#redirect-import-form", :redirects_csv, [
        %{
          name: "redirects.csv",
          content: Enum.map_join(rows, &KilnCMSWeb.CSV.line/1),
          type: "text/csv"
        }
      ])
      |> render_upload("redirects.csv")

      unreadable_in("guarded", fn -> view |> form("#redirect-import-form") |> render_submit() end)
      assert held?(view)
      refute render(view) =~ "Nothing was written"
      look_again(view)
      assert flash(view)["error"] =~ "may not have gone through"
    end

    test "when a page of these is opened", ctx do
      admin = seed_user() |> member!(ctx.site, :admin)
      conn = signed_in(build_conn(), admin, ctx.site)

      # A first render has nothing to hold: it is no page at all, not a wrong one.
      for {function, path} <- [
            {"funnel_options", ~p"/editor/experiments"},
            {"locale_variants", ~p"/editor/preview/page/#{ctx.page.id}"},
            {"uploader_options", ~p"/media"}
          ] do
        error = unreadable_in(function, fn -> catch_error(live(conn, path)) end)
        assert Accounts.Scoping.lookup_error?(error), inspect(error)
      end
    end

    defp raised(fun) do
      fun.()
    rescue
      error -> error
    end

    test "by a save that names other records", ctx do
      opts = [actor: ctx.editor, tenant: ctx.site.id]
      admin = seed_user() |> member!(ctx.site, :admin)
      other = CMS.create_page!(%{title: "Other", slug: "other"}, opts)

      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "near",
          label: "Near",
          field_type: :reference,
          target_type: "page",
          multiple: true
        },
        actor: admin,
        tenant: ctx.site.id
      )

      fragment = %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => other.id}}

      for {function, attrs} <- [
            {"target_visible?", %{blocks: [fragment]}},
            {"read_references", %{custom_fields: %{"near" => [other.id]}}}
          ] do
        error =
          unreadable_in(function, fn ->
            raised(fn -> CMS.update_page!(ctx.page, attrs, opts) end)
          end)

        assert Accounts.Scoping.lookup_error?(error), "#{function}: #{inspect(error)}"
      end
    end

    test "by an import of translations", ctx do
      opts = [actor: ctx.editor, tenant: ctx.site.id]
      {:ok, %{xliff: xml}} = CMS.Xliff.export(:page, ctx.page, "fr", opts)
      xml = Regex.replace(~r{<source([^>]*)>(.*?)</source>}s, xml, "\\0<target>\\2 fr</target>")

      for function <- ["fetch_variant", "create_target"] do
        error = unreadable_in(function, fn -> catch_error(CMS.Xliff.import(xml, opts)) end)
        assert Accounts.Scoping.lookup_error?(error), inspect(error)
      end
    end

    test "by an import that stored its first document, and importing it again is safe", ctx do
      opts = [actor: ctx.editor, tenant: ctx.site.id]

      second =
        CMS.create_page!(%{title: "Second", slug: "second-#{ctx.site.slug}"}, opts)

      {:ok, %{xliff: xml}} =
        CMS.Xliff.export_many([{:page, ctx.page}, {:page, second}], "fr", opts)

      xml = Regex.replace(~r{<source([^>]*)>(.*?)</source>}s, xml, "\\0<target>\\2 fr</target>")

      french = fn ->
        Repo.query!(
          "SELECT id, title, lock_version FROM pages WHERE org_id = $1 AND locale = 'fr' ORDER BY title",
          [Ecto.UUID.dump!(ctx.site.id)]
        ).rows
      end

      first_stored? = fn ->
        not Repo.in_transaction?() and match?([[_, "Before fr", _]], french.())
      end

      error = unreadable(fn -> catch_error(CMS.Xliff.import(xml, opts)) end, if: first_stored?)
      assert Accounts.Scoping.lookup_error?(error), inspect(error)
      assert [first] = french.()

      assert {:ok, [again, new]} = CMS.Xliff.import(xml, opts)
      assert %{error: nil, created?: false, applied: []} = again
      assert %{error: nil, created?: true} = new
      # Nothing was written to the one that was there.
      assert [^first, [_id, "Second fr", _version]] = french.()
    end

    test "by what the pages ask", ctx do
      ask = fn -> catch_error(CMS.HealthSummary.for_org(ctx.site.id, ctx.editor)) end

      for function <- ["unhealthy_rows", "cadenced?"] do
        assert Accounts.Scoping.lookup_error?(unreadable_in(function, ask))
      end

      opts = [actor: ctx.editor, tenant: ctx.site.id]
      reverse = %{source_type: "page"}
      preview = KilnCMSWeb.AutomationLive.Preview

      asked = [
        fn -> CMS.ReverseFields.editable?(ctx.page, reverse, ctx.editor, opts) end,
        fn -> preview.load("page:#{ctx.page.id}", ctx.editor, ctx.site) end,
        fn -> CMS.Duplication.duplicate!(:page, ctx.page, opts) end
      ]

      for ask <- asked do
        error = unreadable(fn -> catch_error(ask.()) end)
        assert Accounts.Scoping.lookup_error?(error)
      end
    end
  end

  # --- pages edited in place -----------------------------------------------------

  describe "the page edited in place" do
    setup ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor/site/page/#{ctx.page.slug}")
      %{view: view}
    end

    defp edit(view, id, value),
      do: render_hook(view, "update_block", %{"id" => id, "value" => value})

    defp resend(view, id, value) do
      blocks = [%{"id" => id, "value" => value, "version" => "1"}]
      render_hook(view, "resend_blocks", %{"blocks" => blocks})
    end

    test "an autosave that could not start runs once it can", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")
      unreadable(fn -> autosave(view) end)
      assert held?(view)
      assert heading(ctx) == "Before"

      look_again(view)
      render(view)
      assert heading(ctx) == "Typed"
      assert socket(view).assigns.save_state == :saved
    end

    test "a stored autosave is the page's own, with newer text on top", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")

      unreadable_after_commit(ctx, fn ->
        autosave(view)
        edit(view, ctx.id, "Typed on")
        assert_reply(view, %{taken: false})
      end)

      assert heading(ctx) == "Typed"
      look_again(view)
      resend(view, ctx.id, "Typed on")
      assert_reply(view, %{taken: [_id]})
      autosave(view)
      refute socket(view).assigns.conflict
      assert heading(ctx) == "Typed on"
    end

    test "a peer's save over the stored one is a conflict", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")
      unreadable_after_commit(ctx, fn -> autosave(view) end)
      peer_saves!(ctx, %{blocks: [%{"_type" => "heading", "text" => "Peer's", "id" => ctx.id}]})

      look_again(view)
      assert socket(view).assigns.conflict
      autosave(view)
      assert heading(ctx) == "Peer's"
    end

    test "Save is told apart by whether it was stored", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")
      stop_autosave(view)
      unreadable(fn -> render_hook(view, "save", %{}) end)
      assert heading(ctx) == "Before"
      look_again(view)
      resend(view, ctx.id, "Typed")
      assert flash(view)["error"] =~ "may not have gone through"
      # A draft saves by itself, which Save had called off.
      assert socket(view).assigns.save_state == :saving

      stop_autosave(view)
      unreadable_after_commit(ctx, fn -> render_hook(view, "save", %{}) end)
      assert heading(ctx) == "Typed"
      look_again(view)
      render_hook(view, "resend_blocks", %{"blocks" => []})
      assert flash(view) == %{"info" => "Saved."}
      assert socket(view).assigns.save_state == :saved
    end
  end

  describe "the pane beside a preview" do
    setup ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor/presentation/page/#{ctx.page.slug}")
      render_hook(view, "edit_field", %{"block" => ctx.id})
      %{view: view}
    end

    test "keeps text whose Save could not start", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")
      unreadable(fn -> render_hook(view, "save", %{}) end)
      assert held?(view)
      look_again(view)
      resend(view, ctx.id, "Typed")
      assert heading(ctx) == "Before"
      assert socket(view).assigns.save_state == :unsaved
      assert flash(view)["error"] =~ "may not have gone through"

      render_hook(view, "save", %{})
      assert heading(ctx) == "Typed"
    end

    test "keeps text typed after a stored Save", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")

      unreadable_after_commit(ctx, fn ->
        render_hook(view, "save", %{})
        edit(view, ctx.id, "Typed on")
      end)

      version = saved(ctx).lock_version
      look_again(view)
      resend(view, ctx.id, "Typed on")
      assert %{save_state: :unsaved, conflict: false} = socket(view).assigns
      assert has_element?(view, "#presentation-bar[data-version='#{version}']")

      render_hook(view, "save", %{})
      assert heading(ctx) == "Typed on"
    end

    test "a peer's save over the stored one is a conflict", %{view: view} = ctx do
      edit(view, ctx.id, "Typed")
      unreadable_after_commit(ctx, fn -> render_hook(view, "save", %{}) end)
      peer_saves!(ctx, %{title: "Peer's"})
      look_again(view)
      resend(view, ctx.id, "Typed")
      assert socket(view).assigns.conflict
      assert saved(ctx).title == "Peer's"
    end
  end

  # --- any page ------------------------------------------------------------------

  describe "a component" do
    setup ctx do
      session = %{"assigns" => %{current_user: ctx.editor, current_org: ctx.site}}
      {:ok, view, _html} = live_isolated(ctx.conn, __MODULE__.Page, session: session)
      %{view: view}
    end

    # What the component's reads end in, `nil` for an answer.
    defp reads(view, error) do
      :sys.replace_state(view.pid, fn state ->
        Process.put(:reads, error)
        state
      end)

      view
    end

    defp lookup_error, do: Accounts.Scoping.LookupError.exception(user_id: "u", org_id: "o")

    defp tell(view, message) do
      send(view.pid, message)
      # The component's own message to the page, and what follows.
      for _ <- 1..3, do: render(view)
      render(view)
    end

    test "that could not be drawn is, with what it was given last", %{view: view} do
      reads(view, lookup_error())
      tell(view, {:assign, card?: true})
      assert has_element?(view, "#card[hidden]")
      assert held?(view)

      reads(view, nil)
      tell(view, :kiln_access_check)
      assert has_element?(view, "#card:not([hidden])", "one []")

      # Drawn, it stays as it was meanwhile.
      reads(view, lookup_error())
      tell(view, {:assign, text: "two"})
      assert has_element?(view, "#card", "one []")
      reads(view, nil)
      tell(view, :kiln_access_check)
      assert has_element?(view, "#card", "two []")
    end

    test "is asked again, but no click is repeated", %{view: view} do
      tell(view, {:assign, card?: true})
      reads(view, lookup_error())
      tell(view, {:ask, asked: 1})
      reads(view, nil)
      tell(view, :kiln_access_check)
      assert has_element?(view, "#card", "[asked: 1]")
      assert flash(view) == %{}

      reads(view, lookup_error())
      tell(view, {:ask, picked: 2})
      reads(view, nil)
      tell(view, :kiln_access_check)
      assert has_element?(view, "#card", "[asked: 1]")
      assert flash(view)["error"] =~ "may not have gone through"

      reads(view, lookup_error())
      view |> element("#card") |> render_click()
      # In the answer to the click, ahead of the page's own word.
      assert_push_event(view, "kiln:dropped", %{})
      render(view)
      assert held?(view)
      reads(view, nil)
      # Nor is one taken in meanwhile.
      view |> element("#card") |> render_click()
      tell(view, :kiln_access_check)
      assert has_element?(view, "#card", "[asked: 1]")
    end

    test "or a page that fails another way is not held back", ctx do
      Process.flag(:trap_exit, true)

      for message <- [{:assign, card?: true}, :raise] do
        session = %{"assigns" => %{current_user: ctx.editor, current_org: ctx.site}}
        {:ok, view, _html} = live_isolated(ctx.conn, __MODULE__.Page, session: session)
        ref = Process.monitor(view.pid)
        reads(view, RuntimeError.exception("another"))
        send(view.pid, message)
        assert_receive {:DOWN, ^ref, _, _, {%RuntimeError{}, _}}, 5_000
      end
    end
  end

  describe "any page" do
    test "is given back as it was, and told of a click", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor")
      pid = view.pid

      unreadable(fn ->
        render_patch(view, ~p"/editor?type=page&q=Before")
      end)

      assert held?(view)
      look_again(view)
      refute held?(view)
      assert view.pid == pid
      assert_patch(view)
      assert render(view) =~ "Before"
    end

    test "mounts afresh when the membership is another one", ctx do
      Process.flag(:trap_exit, true)
      {:ok, view, _html} = live(ctx.conn, ~p"/editor")
      ref = Process.monitor(view.pid)
      unreadable(fn -> render_patch(view, ~p"/editor?type=page") end)
      Ash.Seed.update!(membership(ctx), %{editable_types: ["post"]})
      send(view.pid, :kiln_access_check)
      assert_receive {:DOWN, ^ref, _, _, {:shutdown, :access_changed}}
    end

    test "still ends at a second factor's deadline", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor")
      unreadable(fn -> render_patch(view, ~p"/editor?type=page") end)
      assert held?(view)

      since = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)
      policy_row!(ctx.site, :editors, since: since, grace_days: 14)
      policy = Accounts.TwoFactorRequirement.policy(ctx.site.id)
      send(view.pid, {:second_factor_policy_changed, policy})
      {to, _flash} = assert_redirect(view)
      assert to =~ "/account/two-factor"
    end
  end
end
