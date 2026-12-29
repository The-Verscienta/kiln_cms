defmodule KilnCMS.Forms.DuplicateTest do
  @moduledoc """
  `KilnCMS.Forms.Duplicate` (#2717): a form's copy — settings, fields, renamed
  autoresponder tokens and the autoresponder switch — commits in one
  transaction. A field that can't be copied leaves nothing behind, and a
  template the copy can't switch on is an outcome, not a failure.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormField
  alias KilnCMS.Forms.Duplicate

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fd-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp form!(admin, attrs \\ %{}) do
    CMS.create_form!(
      Map.merge(%{name: "Contact", slug: "fd-#{System.unique_integer([:positive])}"}, attrs),
      actor: admin
    )
  end

  defp field!(form, admin, name, position, type \\ :string) do
    CMS.create_form_field!(
      %{form_id: form.id, name: name, label: name, field_type: type, position: position},
      actor: admin
    )
  end

  # Rows from before a rule refused them, written underneath the actions.
  defp legacy_field!(form, attrs) do
    Ash.Seed.seed!(
      FormField,
      Map.merge(%{form_id: form.id, label: "Legacy", field_type: :string}, attrs)
    )
  end

  # Ash's warning for an `after_transaction` hook run inside a transaction the
  # action didn't open. Only the form resources': `capture_log/1` also hears
  # other async tests.
  defp nested_hook_warning,
    do: ~r/`after_transaction` hooks on `KilnCMS\.CMS\.Form(Field)?\.\w+` are being executed/

  defp copies(form),
    do: CMS.list_forms!(authorize?: false, query: [filter: [slug: "#{form.slug}-copy"]])

  defp field_names(form),
    do: form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name)

  # Every org's rows: no read action lists fields across forms.
  defp field_count, do: KilnCMS.Repo.aggregate("form_fields", :count)

  test "copies settings and fields into an inactive form" do
    admin = user(:admin)

    form =
      form!(admin, %{
        active: true,
        success_message: "Merci!",
        embed_origins: ["https://acme.test"]
      })

    field!(form, admin, "email", 0)
    field!(form, admin, "message", 1)

    log =
      capture_log(fn ->
        assert {:ok, %{copy: copy, renames: [], autoresponder: :off_by_default}} =
                 Duplicate.run(form, actor: admin)

        send(self(), {:copy, copy})
      end)

    assert_received {:copy, copy}
    assert copy.slug == "#{form.slug}-copy"
    assert copy.name == "Contact (copy)"
    refute copy.active
    assert copy.success_message == "Merci!"
    assert copy.embed_origins == ["https://acme.test"]
    assert field_names(copy) == ["email", "message"]
    refute log =~ nested_hook_warning()
  end

  describe "a redirect (#2264)" do
    defp allow!(origins, admin),
      do: CMS.save_site_form_redirects!(%{redirect_origins: origins}, actor: admin)

    defp reason(result) do
      assert {:error, %{errors: [%{field: :redirect_url} = error]}} = result
      error.vars[:reason]
    end

    test "is copied, checked again as it is" do
      admin = user(:admin)
      allow!(["https://partner.example"], admin)

      for url <- ["/thanks?x=1", "https://partner.example/x", nil] do
        form = form!(admin, %{redirect_url: url})
        assert {:ok, %{copy: %{redirect_url: ^url}}} = Duplicate.run(form, actor: admin)
      end
    end

    test "on a removed site copies nothing, and keeps the original's" do
      admin = user(:admin)
      allow!(["https://partner.example"], admin)
      form = form!(admin, %{redirect_url: "https://partner.example/x"})
      field!(form, admin, "email", 0)
      allow!(["https://other.example"], admin)
      before = field_count()

      capture_log(fn ->
        assert :origin_not_allowed == reason(Duplicate.run(form, actor: admin))
      end)

      assert copies(form) == []
      assert field_count() == before
      assert CMS.get_form!(form.id, actor: admin).redirect_url == "https://partner.example/x"
      # And nothing was added to the list.
      assert [%{redirect_origins: ["https://other.example"]}] =
               CMS.list_site_form_redirects!(actor: admin)
    end

    test "that needs a list nobody can read copies nothing; a path doesn't need it" do
      admin = user(:admin)
      allow!(["https://partner.example"], admin)
      away = form!(admin, %{redirect_url: "https://partner.example/x"})
      local = form!(admin, %{redirect_url: "/thanks"})

      capture_log(fn ->
        KilnCMS.Forms.with_actor(nil, fn ->
          assert :origins_unavailable == reason(Duplicate.run(away, actor: admin))
          assert {:ok, %{copy: %{redirect_url: "/thanks"}}} = Duplicate.run(local, actor: admin)
        end)
      end)

      assert copies(away) == []
    end

    test "to what would be the copy's own address copies nothing" do
      admin = user(:admin)
      slug = "fd-self-#{System.unique_integer([:positive])}"
      form = form!(admin, %{slug: slug, redirect_url: "/forms/#{slug}-copy"})

      capture_log(fn -> assert :own_form == reason(Duplicate.run(form, actor: admin)) end)
      assert copies(form) == []
    end

    test "is copied only for someone who may create forms" do
      admin = user(:admin)
      allow!(["https://partner.example"], admin)
      form = form!(admin, %{redirect_url: "https://partner.example/x"})

      for role <- [:editor, :viewer] do
        assert {:error, %Ash.Error.Forbidden{}} = Duplicate.run(form, actor: user(role))
      end

      assert copies(form) == []
    end
  end

  test "a field that fails halfway leaves no copy and no field behind" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0)
    # A dropdown without options: the create action refuses it now.
    legacy_field!(form, %{name: "topic", field_type: :select, options: [], position: 1})
    field!(form, admin, "name", 2)
    before = field_count()

    capture_log(fn ->
      assert {:error, {:field, "topic", %Ash.Error.Invalid{}}} =
               Duplicate.run(form, actor: admin)
    end)

    assert copies(form) == []
    # `email` was created before `topic` was refused: rolled back with the copy.
    assert field_count() == before
  end

  test "a field named like the honeypot is renamed, and the copy's tokens follow" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0, :email)
    legacy_field!(form, %{name: "website", position: 1, field_type: :boolean})

    form =
      CMS.update_form!(
        form,
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Hi [field:website]",
          autoresponder_body: "Sent to [field:email]."
        },
        actor: admin
      )

    assert {:ok, %{copy: copy, renames: [{"website", "website_2"}], autoresponder: :copied}} =
             Duplicate.run(form, actor: admin)

    assert copy.autoresponder_enabled
    assert copy.autoresponder_subject == "Hi [field:website_2]"
    assert field_names(copy) == ["email", "website_2"]
  end

  test "a template naming a field the copy lacks leaves its autoresponder off, and the rest commits" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0, :email)
    gone = field!(form, admin, "gone", 1, :boolean)

    form =
      CMS.update_form!(
        form,
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "About [field:gone]",
          autoresponder_body: "Sent to [field:email]."
        },
        actor: admin
      )

    # The field the template names is deleted underneath the actions: the
    # destroy action refuses that while the template still uses it (#2343),
    # but a stale token from before that rule is still out there.
    Ash.Seed.update!(gone, %{form_id: form!(admin).id})

    log =
      capture_log(fn ->
        assert {:ok, %{autoresponder: {:off, ["field:gone"]}}} =
                 Duplicate.run(form, actor: admin)
      end)

    refute log =~ nested_hook_warning()

    [copy] = copies(form)
    refute copy.autoresponder_enabled
    assert copy.autoresponder_subject == "About [field:gone]"
    assert field_names(copy) == ["email"]
  end

  test "a template naming a field the email never repeats leaves the copy's autoresponder off" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0, :email)
    field!(form, admin, "message", 1)

    # Saved by a release that still accepted the token.
    form =
      Ash.Seed.update!(form, %{
        autoresponder_enabled: true,
        autoresponder_subject: "About [field:message]",
        autoresponder_body: "Sent to [field:email]."
      })

    assert {:ok, %{copy: copy, autoresponder: {:withheld, ["field:message"]}}} =
             Duplicate.run(form, actor: admin)

    refute copy.autoresponder_enabled
    assert copy.autoresponder_subject == "About [field:message]"
    assert field_names(copy) == ["email", "message"]
  end

  test "a blank template leaves the copy's autoresponder off, with no tokens to name" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0)

    # Switched on with a blank body underneath the actions, which refuse that.
    form =
      Ash.Seed.update!(form, %{
        autoresponder_enabled: true,
        autoresponder_subject: "Thanks",
        autoresponder_body: nil
      })

    assert {:ok, %{copy: copy, autoresponder: {:off, []}}} = Duplicate.run(form, actor: admin)
    refute copy.autoresponder_enabled
    assert field_names(copy) == ["email"]
  end

  test "an editor is refused and no copy is made" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0)
    before = field_count()

    assert {:error, %Ash.Error.Forbidden{}} = Duplicate.run(form, actor: user(:editor))
    assert copies(form) == []
    assert field_count() == before
  end

  describe "conditions (#2262)" do
    test "each field's condition is copied" do
      admin = user(:admin)
      form = form!(admin)
      field!(form, admin, "topic", 0)
      details = field!(form, admin, "details", 1)

      rule = %{"field" => "topic", "op" => "eq", "value" => "Other"}
      CMS.update_form_field!(details, %{condition: %{action: :hide, rule: rule}}, actor: admin)

      assert {:ok, %{copy: copy}} = Duplicate.run(form, actor: admin)

      copied =
        copy.id |> CMS.form_fields_for!(authorize?: false) |> Enum.find(&(&1.name == "details"))

      assert copied.condition.action == :hide
      assert copied.condition.rule == rule
    end

    test "a reserved-name rename is carried into the rules that name it, even at a tied position" do
      admin = user(:admin)
      form = form!(admin)
      # Both at position 0, ordered by name: `website` before `website_1`,
      # which names it. The copy's `website_2` sorts after `website_1`, so
      # the copy is numbered in the original's order instead.
      legacy_field!(form, %{name: "website", position: 0})

      legacy_field!(form, %{
        name: "website_1",
        position: 0,
        condition: %{action: :show, rule: %{"field" => "website", "op" => "not_empty"}}
      })

      assert {:ok, %{copy: copy, renames: [{"website", "website_2"}]}} =
               Duplicate.run(form, actor: admin)

      assert field_names(copy) == ["website_2", "website_1"]

      dependent =
        copy.id |> CMS.form_fields_for!(authorize?: false) |> Enum.find(&(&1.name == "website_1"))

      assert dependent.condition.rule == %{"field" => "website_2", "op" => "not_empty"}
    end

    test "a condition naming a field the copy leaves out is not copied, and the rest commits" do
      admin = user(:admin)
      form = form!(admin)
      field!(form, admin, "email", 0)
      newer = field!(form, admin, "signature", 1)
      details = field!(form, admin, "details", 2)

      rule = %{"field" => "signature", "op" => "not_empty"}
      CMS.update_form_field!(details, %{condition: %{action: :show, rule: rule}}, actor: admin)
      # A newer release's type: the copy can't carry the field the rule names.
      KilnCMS.NewerReleaseRows.form_field_type!(newer.id)

      assert {:ok, %{copy: copy}} = Duplicate.run(form, actor: admin)
      assert field_names(copy) == ["email", "details"]

      copied =
        copy.id |> CMS.form_fields_for!(authorize?: false) |> Enum.find(&(&1.name == "details"))

      assert copied.condition == nil
    end
  end

  # #2718: a default an older release saved that pre-selects nothing would be
  # refused by the copy's create, so the copy goes without it and says so.
  test "a field's default that matches no option is dropped from the copy, and returned" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0)

    legacy_field!(form, %{
      name: "colour",
      field_type: :select,
      options: ["red", "blue"],
      default_value: "Red",
      position: 1
    })

    CMS.create_form_field!(
      %{
        form_id: form.id,
        name: "size",
        label: "Size",
        field_type: :radio,
        options: ["S", "M"],
        default_value: "M",
        position: 2
      },
      actor: admin
    )

    assert {:ok, %{copy: copy, renames: [], dropped_defaults: [{"colour", "Red"}]}} =
             Duplicate.run(form, actor: admin)

    by_name = copy.id |> CMS.form_fields_for!(authorize?: false) |> Map.new(&{&1.name, &1})
    assert by_name["colour"].default_value == nil
    assert by_name["colour"].options == ["red", "blue"]
    assert by_name["size"].default_value == "M"

    # The original keeps its default.
    assert %{default_value: "Red"} =
             form.id
             |> CMS.form_fields_for!(authorize?: false)
             |> Enum.find(&(&1.name == "colour"))
  end

  test "a form whose defaults all match drops none" do
    admin = user(:admin)
    form = form!(admin)
    field!(form, admin, "email", 0)
    assert {:ok, %{dropped_defaults: []}} = Duplicate.run(form, actor: admin)
  end
end
