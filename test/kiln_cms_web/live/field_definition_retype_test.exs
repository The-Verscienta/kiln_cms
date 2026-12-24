defmodule KilnCMSWeb.FieldDefinitionRetypeTest do
  @moduledoc """
  Changing a field's type on the fields admin (#3881): the save runs in a task,
  one that would lose values shows the server's numbers and asks, and only
  those numbers are sent back.
  """
  use KilnCMSWeb.ConnCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.FixturePlugin.FieldTypes.Exploding

  @password "password123456"

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp slug, do: "fdr-#{System.unique_integer([:positive])}"

  defp authed_user(role) do
    email = "#{uniq("fdr")}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user, session \\ %{}) do
    conn
    |> Phoenix.ConnTest.init_test_session(session)
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp field!(ctx, attrs) do
    base = %{label: "Size", field_type: :string}
    CMS.create_field_definition!(Map.merge(base, attrs), actor: ctx.admin)
  end

  defp post!(ctx, fields) do
    CMS.create_post!(%{title: "Post", slug: slug(), custom_fields: fields}, actor: ctx.admin)
  end

  defp stored(post),
    do: CMS.get_post!(post.id, authorize?: false).custom_fields

  defp type_of(field), do: CMS.get_field_definition!(field.id, authorize?: false).field_type

  defp open(ctx, field, session \\ %{}) do
    {:ok, lv, _html} = ctx.conn |> log_in(ctx.admin, session) |> live(~p"/editor/fields")
    lv |> element("#field-#{field.id}-edit") |> render_click()
    lv
  end

  defp submit(lv, field, params) do
    lv |> form("#edit-field-#{field.id}", field_definition: params) |> render_change()
    lv |> form("#edit-field-#{field.id}", field_definition: params) |> render_submit()
  end

  defp save(lv, field, params) do
    submit(lv, field, params)
    render_async(lv, 2_000)
  end

  defp confirm(lv, field) do
    lv |> element("#retype-#{field.id}-confirm") |> render_click()
    render_async(lv, 2_000)
  end

  defp text(lv, selector), do: lv |> element(selector) |> render() |> words()

  defp words(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  # Holds the conversion at its first value until the test lets it go.
  defp hold_casts do
    test = self()

    Process.put(Exploding.cast_key(), fn value ->
      send(test, {:casting, self()})

      receive do
        :go -> {:ok, value}
      end
    end)
  end

  setup do
    admin = authed_user(:admin)
    ctx = %{admin: admin}
    Map.put(ctx, :field, field!(ctx, %{content_type: :post, name: uniq("size")}))
  end

  describe "saving a type change" do
    test "that loses nothing converts and saves without asking", ctx do
      post = post!(ctx, %{ctx.field.name => "5"})
      lv = open(ctx, ctx.field)

      submit(lv, ctx.field, %{field_type: "integer"})
      html = render_async(lv, 2_000)

      assert html =~ "Saved."
      refute has_element?(lv, "#retype-#{ctx.field.id}")
      refute has_element?(lv, "#edit-field-#{ctx.field.id}")
      assert stored(post) == %{ctx.field.name => 5}
    end

    test "that loses values asks with the numbers, and changes nothing yet", ctx do
      posts = for value <- ["five", "007", "5"], do: post!(ctx, %{ctx.field.name => value})
      CMS.destroy_post!(hd(posts), actor: ctx.admin)
      lv = open(ctx, ctx.field)
      save(lv, ctx.field, %{field_type: "integer"})
      dialog = "#retype-#{ctx.field.id}"

      assert has_element?(lv, "#{dialog}[role=alertdialog][aria-labelledby]")
      assert text(lv, "#{dialog}-removed") == "1 value can't be converted and will be removed."
      assert text(lv, "#{dialog}-rewritten") =~ "1 value will be changed for good"
      assert text(lv, "#{dialog}-documents") =~ "2 documents are affected."
      assert text(lv, "#{dialog}-trashed") == "1 of them is in the trash."
      assert has_element?(lv, "#{dialog}-examples td:first-child", "007")
      assert has_element?(lv, "#{dialog}-examples td:last-child", ~r/^\s*7\s*$/)
      assert text(lv, dialog) =~ "leaves a removed value out, and says so"
      assert text(lv, dialog) =~ "may wait or fail. It can be saved again afterwards."
      refute has_element?(lv, "#{dialog}-changed")
      refute has_element?(lv, "#{dialog}-convert")

      # The form is still open, with the type that was picked.
      assert has_element?(
               lv,
               "#edit-field-#{ctx.field.id} option[value=integer][selected]"
             )

      assert type_of(ctx.field) == :string
      assert Enum.map(tl(posts), &(&1 |> stored() |> Map.values())) == [["007"], ["5"]]

      assert confirm(lv, ctx.field) =~ "Saved."
      refute has_element?(lv, dialog)
      assert type_of(ctx.field) == :integer
      assert Enum.map(tl(posts), &(&1 |> stored() |> Map.values())) == [[7], [5]]
    end

    test "an example is shown as text, and is in no log", ctx do
      rich = field!(ctx, %{content_type: :post, name: uniq("body"), field_type: :text})
      post!(ctx, %{rich.name => "<p>sentinel <strong>words</strong></p>"})
      lv = open(ctx, rich)

      log = capture_log(fn -> save(lv, rich, %{field_type: "string"}) end)

      assert has_element?(lv, "#retype-#{rich.id}-examples")
      refute has_element?(lv, "#retype-#{rich.id}-examples strong")
      assert lv |> element("#retype-#{rich.id}-examples") |> render() =~ "&lt;strong&gt;"
      refute log =~ "sentinel"
      # The form knows the refusal, and does not log it as one it can't show. The
      # log is every test's, so it is asked for this field alone.
      refute log =~ rich.name

      # Nor in what a crash of the page would print of its state.
      refute inspect(:sys.get_state(lv.pid).socket.assigns.retype, limit: :infinity) =~ "sentinel"
    end

    test "text into a list names the task that reads JSON", ctx do
      post = post!(ctx, %{ctx.field.name => ~s(["a", "b"])})
      lv = open(ctx, ctx.field)
      save(lv, ctx.field, %{field_type: "string", multiple: "true"})
      # The same type is no retype, and converts nothing.
      assert type_of(ctx.field) == :string

      field = field!(ctx, %{content_type: :post, name: uniq("tags")})
      post!(ctx, %{field.name => ~s(["a", "b"])})
      lv = open(ctx, field)

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{field_type: "url"})
      |> render_change()

      save(lv, field, %{field_type: "url", multiple: "true"})

      assert text(lv, "#retype-#{field.id}-convert") =~ "mix kiln.fields.convert"
      assert stored(post) != %{}
    end

    test "an error in the form shows there, with nothing asked", ctx do
      post!(ctx, %{ctx.field.name => "five"})
      lv = open(ctx, ctx.field)
      submit(lv, ctx.field, %{field_type: "integer", label: ""})

      refute has_element?(lv, "#retype-#{ctx.field.id}-running")
      refute has_element?(lv, "#retype-#{ctx.field.id}")
      assert lv |> element("#edit-field-#{ctx.field.id}") |> render() =~ "is required"
    end
  end

  describe "the question" do
    setup ctx do
      posts = for value <- ["one", "two"], do: post!(ctx, %{ctx.field.name => value})
      lv = open(ctx, ctx.field)
      save(lv, ctx.field, %{field_type: "integer"})
      assert text(lv, "#retype-#{ctx.field.id}-removed") =~ "2 values"
      %{lv: lv, posts: posts, dialog: "#retype-#{ctx.field.id}"}
    end

    test "a count that moved is shown and asked again", ctx do
      more = post!(ctx, %{ctx.field.name => "three"})
      confirm(ctx.lv, ctx.field)

      assert text(ctx.lv, "#{ctx.dialog}-removed") =~ "3 values"
      assert has_element?(ctx.lv, "#{ctx.dialog}-changed[role=alert]")
      assert type_of(ctx.field) == :string
      assert stored(more) == %{ctx.field.name => "three"}

      assert confirm(ctx.lv, ctx.field) =~ "Saved."
      assert type_of(ctx.field) == :integer
    end

    test "cancel drops it, and a late confirm does nothing", ctx do
      ctx.lv |> element("#{ctx.dialog}-cancel") |> render_click()
      refute has_element?(ctx.lv, ctx.dialog)
      assert has_element?(ctx.lv, "#edit-field-#{ctx.field.id}")

      render_click(ctx.lv, "retype_confirm", %{})
      render_async(ctx.lv, 2_000)
      assert type_of(ctx.field) == :string
    end

    test "a change to the form, or leaving it, drops it", ctx do
      form = form(ctx.lv, "#edit-field-#{ctx.field.id}", field_definition: %{label: "Other"})
      render_change(form)
      refute has_element?(ctx.lv, ctx.dialog)

      save(ctx.lv, ctx.field, %{field_type: "integer"})
      assert has_element?(ctx.lv, ctx.dialog)
      render_click(ctx.lv, "cancel_edit", %{})
      refute has_element?(ctx.lv, ctx.dialog)

      ctx.lv |> element("#field-#{ctx.field.id}-edit") |> render_click()
      refute has_element?(ctx.lv, ctx.dialog)
      save(ctx.lv, ctx.field, %{field_type: "integer"})

      other = field!(ctx, %{content_type: :post, name: uniq("other")})
      render_click(ctx.lv, "edit", %{"id" => other.id})
      refute has_element?(ctx.lv, ctx.dialog)

      render_click(ctx.lv, "retype_confirm", %{})
      render_async(ctx.lv, 2_000)
      assert type_of(ctx.field) == :string
    end

    test "typing a new field meanwhile leaves it", ctx do
      ctx.lv |> form("#new-field-form", field_definition: %{label: "New"}) |> render_change()
      assert has_element?(ctx.lv, ctx.dialog)
    end

    test "limits sent with the confirm are not taken", ctx do
      post!(ctx, %{ctx.field.name => "three"})

      render_click(ctx.lv, "retype_confirm", %{
        "remove_at_most" => "1000",
        "rewrite_at_most" => "1000"
      })

      render_async(ctx.lv, 2_000)
      assert has_element?(ctx.lv, "#{ctx.dialog}-changed")
      assert type_of(ctx.field) == :string
    end

    test "a field changed by someone else meanwhile is not saved over", ctx do
      CMS.update_field_definition!(
        ctx.field,
        %{field_type: :date, remove_at_most: 2},
        actor: ctx.admin
      )

      assert confirm(ctx.lv, ctx.field) =~ "Someone else changed this field"
      refute has_element?(ctx.lv, ctx.dialog)
      refute has_element?(ctx.lv, "#edit-field-#{ctx.field.id}")
      assert type_of(ctx.field) == :date
    end

    test "nor is one deleted meanwhile", ctx do
      CMS.destroy_field_definition!(ctx.field, actor: ctx.admin)
      assert confirm(ctx.lv, ctx.field) =~ "Someone else changed this field"
      refute has_element?(ctx.lv, "#field-#{ctx.field.id}")
    end
  end

  describe "limits a client sends with a save" do
    @forged %{"remove_at_most" => "1000", "rewrite_at_most" => "1000"}

    test "are dropped for a field", ctx do
      post = post!(ctx, %{ctx.field.name => "five"})
      lv = open(ctx, ctx.field)
      params = Map.merge(@forged, %{"field_type" => "integer", "label" => "Size"})
      params = Map.put(params, "name", ctx.field.name)

      render_change(lv, "validate_edit", %{"field_definition" => params})
      render_submit(lv, "save_edit", %{"field_definition" => params})
      render_async(lv, 2_000)

      assert has_element?(lv, "#retype-#{ctx.field.id}-removed")
      assert type_of(ctx.field) == :string
      assert stored(post) == %{ctx.field.name => "five"}
    end

    test "are dropped for a nested field", ctx do
      box = field!(ctx, %{content_type: :post, name: uniq("box"), field_type: :group})
      size = field!(ctx, %{group_of_id: box.id, name: "size"})
      post = post!(ctx, %{box.name => %{"size" => "five"}})
      {:ok, lv, _html} = ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/fields")
      lv |> element("#link-field-#{size.id}-edit") |> render_click()

      params = Map.merge(@forged, %{"field_type" => "integer", "label" => "S", "name" => "size"})
      render_change(lv, "link_validate", %{"link_field" => params})
      render_submit(lv, "link_save", %{"link_field" => params})
      render_async(lv, 2_000)

      assert has_element?(lv, "#retype-#{size.id}-removed")
      assert type_of(size) == :string
      assert stored(post) == %{box.name => %{"size" => "five"}}
    end
  end

  describe "a nested field" do
    # A field, the stored value around `value`, and how to read it back.
    defp nested(ctx, :link) do
      refs =
        field!(ctx, %{
          content_type: :post,
          name: uniq("refs"),
          field_type: :reference,
          target_type: "page",
          multiple: true
        })

      page = CMS.create_page!(%{title: "Target", slug: slug()}, actor: ctx.admin)
      wrap = &%{refs.name => [%{"id" => page.id, "link" => %{"size" => &1, "note" => "n"}}]}
      field!(ctx, %{link_of_id: refs.id, name: "note"})

      {field!(ctx, %{link_of_id: refs.id, name: "size"}), wrap,
       &(&1 |> Map.fetch!(refs.name) |> hd() |> get_in(["link", "size"]))}
    end

    defp nested(ctx, :group) do
      box = field!(ctx, %{content_type: :post, name: uniq("box"), field_type: :group})

      {field!(ctx, %{group_of_id: box.id, name: "size"}), &%{box.name => %{"size" => &1}},
       &get_in(&1, [box.name, "size"])}
    end

    defp nested(ctx, kind) when kind in [:item, :setting] do
      sections = field!(ctx, %{content_type: :post, name: uniq("sec"), field_type: :flexible})
      hero = field!(ctx, %{flex_of_id: sections.id, name: "hero", field_type: :group})
      setting? = kind == :setting
      # An item that holds settings alone is not kept by a save.
      field!(ctx, %{group_of_id: hero.id, name: "text"})
      size = field!(ctx, %{group_of_id: hero.id, name: "size", item_setting: setting?})
      held = &if(setting?, do: %{"_settings" => %{"size" => &1}}, else: %{"size" => &1})
      path = if setting?, do: ["_settings", "size"], else: ["size"]

      {size, &%{sections.name => [Map.merge(held.(&1), %{"_type" => "hero", "text" => "t"})]},
       &(&1 |> Map.fetch!(sections.name) |> hd() |> get_in(path))}
    end

    for kind <- [:link, :group, :item, :setting] do
      test "(#{kind}) asks and converts the same way", ctx do
        {field, wrap, read} = nested(ctx, unquote(kind))
        [bad, good] = for value <- ["five", "007"], do: post!(ctx, wrap.(value))
        {:ok, lv, _html} = ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/fields")
        lv |> element("#link-field-#{field.id}-edit") |> render_click()

        lv
        |> form("#link-field-form-#{field.id}", link_field: %{field_type: "integer"})
        |> render_submit()

        render_async(lv, 2_000)
        dialog = "#retype-#{field.id}"
        assert text(lv, "#{dialog}-removed") =~ "1 value"
        assert text(lv, "#{dialog}-rewritten") =~ "1 value"
        assert type_of(field) == :string
        assert read.(stored(bad)) == "five"

        # Switching to another nested field drops it.
        lv |> element("#link-field-form-#{field.id} button", "Cancel") |> render_click()
        refute has_element?(lv, dialog)
        lv |> element("#link-field-#{field.id}-edit") |> render_click()

        lv
        |> form("#link-field-form-#{field.id}", link_field: %{field_type: "integer"})
        |> render_submit()

        render_async(lv, 2_000)
        assert confirm(lv, field) =~ "Saved."
        assert type_of(field) == :integer
        assert read.(stored(good)) == 7
      end
    end
  end

  describe "while it runs" do
    setup ctx do
      posts = [post!(ctx, %{ctx.field.name => "one"})]
      hold_casts()
      lv = open(ctx, ctx.field)
      submit(lv, ctx.field, %{field_type: "exploding"})
      assert_receive {:casting, task}, 2_000
      %{lv: lv, task: task, posts: posts}
    end

    test "the page says so, takes no second save, and holds other changes off", ctx do
      %{lv: lv, field: field} = ctx
      running = "#retype-#{field.id}-running"
      assert has_element?(lv, "#{running}[role=status]", "Changing the type of Size")
      assert has_element?(lv, "#edit-field-#{field.id}[inert]")

      params = %{"field_type" => "integer", "label" => "Other", "name" => field.name}
      render_submit(lv, "save_edit", %{"field_definition" => params})
      render_change(lv, "validate_edit", %{"field_definition" => params})
      render_click(lv, "retype_confirm", %{})
      assert has_element?(lv, running)

      # A write would wait for the conversion's locks.
      assert render_click(lv, "delete", %{"id" => field.id}) =~ "Wait until that is done"
      assert render_click(lv, "cancel_edit", %{}) =~ "Wait until that is done"
      assert has_element?(lv, running)

      send(ctx.task, :go)
      assert render_async(lv, 2_000) =~ "Saved."
      refute_received {:casting, _second}
      saved = CMS.get_field_definition!(field.id, authorize?: false)
      assert {saved.field_type, saved.label} == {:exploding, "Size"}
    end
  end

  test "leaving the page does not stop it, nor what follows it", ctx do
    post = ctx |> post!(%{ctx.field.name => "one"}) |> CMS.publish_post!(%{}, actor: ctx.admin)
    KilnCMS.DataCase.drain_oban()
    refute_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => post.id})
    lv = open(ctx, ctx.field)
    hold_casts()
    submit(lv, ctx.field, %{field_type: "exploding"})
    assert_receive {:casting, task}, 2_000
    assert has_element?(lv, "#retype-#{ctx.field.id}-running", "You can leave this page")

    # As when the browser goes away.
    Process.flag(:trap_exit, true)
    GenServer.stop(lv.pid, {:shutdown, :closed})
    done = Process.monitor(task)
    send(task, :go)
    assert_receive {:DOWN, ^done, _, _, :normal}, 5_000

    assert type_of(ctx.field) == :exploding
    assert_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => post.id})
  end

  test "a refusal comes back in the page's language", ctx do
    field =
      field!(ctx, %{content_type: :post, name: uniq("code"), validation: %{"unique" => true}})

    for value <- ["5", "05"], do: post!(ctx, %{field.name => value})
    lv = open(ctx, field, %{"locale" => "fr"})
    save(lv, field, %{field_type: "integer"})

    assert confirm(lv, field) =~ "le champ contient des valeurs uniques"
    assert type_of(field) == :string
  end

  # Called by hand: killing a task that is converting takes the test's database
  # connection with it, and the page's next read.
  test "a task that stops is reported, with the list read again", ctx do
    post!(ctx, %{ctx.field.name => "five"})
    lv = open(ctx, ctx.field)
    save(lv, ctx.field, %{field_type: "integer"})
    %{socket: socket} = :sys.get_state(lv.pid)
    CMS.update_field_definition!(ctx.field, %{label: "Newer"}, actor: ctx.admin)

    for stopped <- [{:exit, :killed}, {:ok, :stopped}] do
      assert {:noreply, %{assigns: assigns}} =
               KilnCMSWeb.FieldDefinitionLive.handle_async(:retype, stopped, socket)

      assert assigns.retype == nil
      assert assigns.flash["error"] =~ "The change stopped before it finished."
      assert Enum.any?(assigns.definitions, &(&1.id == ctx.field.id and &1.label == "Newer"))
    end
  end

  test "values that can't be checked change nothing, and there is no way past it", ctx do
    post = post!(ctx, %{ctx.field.name => "sentinel"})
    Process.put(Exploding.cast_key(), fn value -> raise ArgumentError, "bad #{value}" end)
    lv = open(ctx, ctx.field)

    log =
      capture_log(fn ->
        send(self(), {:html, save(lv, ctx.field, %{field_type: "exploding"})})
      end)

    assert_received {:html, html}
    assert html =~ "The stored values could not be checked, so nothing was changed."
    refute html =~ "sentinel"
    refute log =~ "sentinel"
    refute has_element?(lv, "#retype-#{ctx.field.id}")
    refute has_element?(lv, "#retype-#{ctx.field.id}-running")
    assert has_element?(lv, "#edit-field-#{ctx.field.id}:not([inert])")
    assert type_of(ctx.field) == :string
    assert stored(post) == %{ctx.field.name => "sentinel"}
  end

  describe "who may" do
    test "an editor and a viewer never reach the page", ctx do
      for role <- [:editor, :viewer] do
        assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
                 ctx.conn |> log_in(authed_user(role)) |> live(~p"/editor/fields")
      end
    end

    test "an admin who has lost the role since is refused by the save itself", ctx do
      member = authed_user(:viewer)

      membership =
        Ash.Seed.seed!(OrgMembership, %{
          organization_id: Accounts.default_org_id(),
          user_id: member.id,
          role: :admin
        })

      post = post!(ctx, %{ctx.field.name => "5"})
      lv = open(%{ctx | admin: member}, ctx.field)
      # The page is told of nothing: only the row changes.
      Ash.Seed.update!(membership, %{role: :editor})

      assert save(lv, ctx.field, %{field_type: "integer"}) =~
               "You can&#39;t change custom fields."

      assert type_of(ctx.field) == :string
      assert stored(post) == %{ctx.field.name => "5"}
    end

    test "another site's admin finds no such field to change", ctx do
      org = KilnCMS.OrgFixtures.org("fdr")
      neighbour = authed_user(:viewer)

      Ash.Seed.seed!(OrgMembership, %{
        organization_id: org.id,
        user_id: neighbour.id,
        role: :admin
      })

      # Theirs is another site; on this one they are nobody.
      assert {:error, {:redirect, _elsewhere}} =
               ctx.conn |> log_in(neighbour) |> live(~p"/editor/fields")

      assert {:error, _forbidden} =
               CMS.update_field_definition(ctx.field, %{field_type: :integer},
                 actor: neighbour,
                 tenant: ctx.field.org_id
               )
    end
  end
end
