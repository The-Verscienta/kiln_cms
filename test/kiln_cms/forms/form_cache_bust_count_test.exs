defmodule KilnCMS.Forms.FormCacheBustCountTest do
  @moduledoc """
  A batch of form writes busts the site's delivery payloads once (#2503): a
  field reorder (`KilnCMS.Forms.FieldOrder`) and a form duplicate
  (`KilnCMS.Forms.Duplicate`) used to bust once per row, each bust a prefix
  walk of the site's payloads on every node.

  `async: false`: the busts are counted off the cluster-wide PubSub topic, and
  tests on the same site would add their own.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.CMS
  alias KilnCMS.FormFixtures
  alias KilnCMS.Forms.Duplicate
  alias KilnCMS.Forms.FieldOrder

  setup do
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())
    admin = FormFixtures.admin()
    form = FormFixtures.form!(%{}, actor: admin)

    for index <- 1..5 do
      CMS.create_form_field!(
        %{
          form_id: form.id,
          name: "f#{index}",
          label: "F#{index}",
          field_type: :string,
          position: index
        },
        actor: admin
      )
    end

    flush_busts()
    %{admin: admin, form: form, prefix: "published:payload:#{form.org_id}:"}
  end

  test "a reorder of every field busts once, after it commits", ctx do
    fields = CMS.form_fields_for!(ctx.form.id, authorize?: false)
    order = fields |> Enum.map(& &1.id) |> Enum.reverse()

    assert :ok = FieldOrder.reorder(fields, order, actor: ctx.admin)

    # Every field moved: six writes, one bust.
    assert busts(ctx.prefix) == 1
  end

  test "a refused reorder busts nothing", ctx do
    fields = CMS.form_fields_for!(ctx.form.id, authorize?: false)
    order = fields |> Enum.map(& &1.id) |> Enum.reverse()

    editor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "bc-#{System.unique_integer([:positive])}@example.com",
        hashed_password: "unused",
        role: :editor
      })

    # Field writes are admin-only: the first move is refused, nothing commits.
    assert {:error, _error} = FieldOrder.reorder(fields, order, actor: editor)
    assert busts(ctx.prefix) == 0
  end

  test "a field-by-field write still busts on its own", ctx do
    [field | _rest] = CMS.form_fields_for!(ctx.form.id, authorize?: false)
    CMS.update_form_field!(field, %{label: "Renamed"}, actor: ctx.admin)

    assert busts(ctx.prefix) == 1
  end

  test "a duplicate busts once, however many fields it copies", ctx do
    assert {:ok, %{copy: copy}} = Duplicate.run(ctx.form, actor: ctx.admin)
    assert length(CMS.form_fields_for!(copy.id, authorize?: false)) == 6

    assert busts(ctx.prefix) == 1
  end

  # The busts of this site's payloads the writes above sent. A broadcast is
  # asynchronous even to this process, so wait a little for stragglers.
  defp busts(prefix, count \\ 0) do
    receive do
      {:bust_prefix, ^prefix} -> busts(prefix, count + 1)
      {:bust_prefix, _other_site} -> busts(prefix, count)
      {:bust_all, _node} -> busts(prefix, count)
    after
      100 -> count
    end
  end

  defp flush_busts do
    receive do
      {:bust_all, _node} -> flush_busts()
      {:bust_prefix, _prefix} -> flush_busts()
    after
      50 -> :ok
    end
  end
end
