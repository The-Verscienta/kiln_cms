defmodule KilnCMS.CMS.FormattedValuesRepairTest do
  @moduledoc """
  Values an earlier release left as typed when their field became formatted
  text are stored as a save would store them (#3944).
  """
  # async: false — the last test lowers the global log level for its capture.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentLink
  alias KilnCMS.CMS.FormattedValuesRepair
  alias KilnCMS.CMS.TextFormat
  alias KilnCMS.Firing.FireWorker
  alias KilnCMS.Firing.SweepPurgeWorker
  alias KilnCMS.Release

  @typed "<p>Hi<script>alert(1)</script></p>"

  setup do
    site = org("formatted-repair")
    %{site: site, opts: [authorize?: false, tenant: site.id], clean: TextFormat.sanitize(@typed)}
  end

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp slug, do: "fvr-#{System.unique_integer([:positive])}"

  # Plain, so that what it is given is stored as typed.
  defp field!(ctx, attrs) do
    base = %{label: "Field", field_type: :text, format: :plain}
    CMS.create_field_definition!(Map.merge(base, attrs), ctx.opts)
  end

  defp top!(ctx, attrs \\ %{}),
    do: field!(ctx, Map.merge(%{content_type: :post, name: uniq("body")}, attrs))

  defp post!(ctx, fields),
    do: CMS.create_post!(%{title: "Post", slug: slug(), custom_fields: fields}, ctx.opts)

  defp get(ctx, post), do: CMS.get_post!(post.id, ctx.opts)

  # What a release that did not convert did: the definition alone.
  defp flip!(field) do
    KilnCMS.Repo.query!("UPDATE field_definitions SET format = 'rich' WHERE id = $1", [
      Ecto.UUID.dump!(field.id)
    ])

    field
  end

  defp run(ctx, opts \\ []), do: FormattedValuesRepair.run([org_id: ctx.site.id] ++ opts)

  test "rewrites what a save would not have stored, and nothing else", ctx do
    body = top!(ctx)
    plain = top!(ctx)
    raw = post!(ctx, %{body.name => @typed, plain.name => @typed})
    fine = post!(ctx, %{body.name => "<p>Fine &mdash; as it is</p>"})
    empty = post!(ctx, %{body.name => "<p></p>"})
    json = post!(ctx, %{body.name => ~s(["<b>x</b>"])})
    flip!(body)

    before = for post <- [raw, fine, empty, json], do: get(ctx, post)
    assert %{repaired: 2, failed: 0, skipped: 0, fields: [found]} = run(ctx)
    assert %{type: "post", ids: ids} = found
    assert {found.org_id, found.field} == {ctx.site.id, body.name}
    assert Enum.sort(ids) == Enum.sort([raw.id, json.id])

    [raw_before | untouched] = before
    untouched = Enum.reject(untouched, &(&1.id == json.id))
    data = get(ctx, json).custom_fields[body.name]
    refute data =~ "<"
    assert Jason.decode!(data) == ["<b>x</b>"]
    raw_after = get(ctx, raw)
    assert raw_after.custom_fields == %{body.name => ctx.clean, plain.name => @typed}
    assert raw_after.lock_version == raw_before.lock_version + 1
    assert raw_after.updated_at == raw_before.updated_at

    for post <- untouched do
      now = get(ctx, post)
      assert {now.custom_fields, now.lock_version} == {post.custom_fields, post.lock_version}
    end

    # Run again, it finds nothing.
    assert %{repaired: 0, failed: 0, fields: []} = run(ctx)
    assert get(ctx, raw).lock_version == raw_after.lock_version
  end

  test "a field that was formatted all along", ctx do
    body = top!(ctx, %{format: :rich})
    malformed = ["a</><img src=x onerror=alert(1)>", "<p/onclick=alert(1)>x</p>"]

    posts =
      for text <- malformed do
        post = post!(ctx, %{body.name => "x"})
        store!(post, %{body.name => text})
        post
      end

    assert %{repaired: 2, failed: 0} = run(ctx)

    for {post, text} <- Enum.zip(posts, malformed),
        do: assert(get(ctx, post).custom_fields[body.name] == TextFormat.sanitize(text))

    assert %{repaired: 0, failed: 0} = run(ctx)
  end

  defp store!(post, fields) do
    KilnCMS.Repo.query!("UPDATE posts SET custom_fields = $1 WHERE id = $2", [
      fields,
      Ecto.UUID.dump!(post.id)
    ])
  end

  # Two pages of records; the field changes before the second is repaired.
  test "a page that is done stays done when a later one fails", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})

    %{rows: columns} =
      KilnCMS.Repo.query!("""
      SELECT quote_ident(column_name) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'posts' AND is_generated = 'NEVER'
      """)

    columns = Enum.map(columns, &hd/1)

    KilnCMS.Repo.query!(
      """
      INSERT INTO posts (#{Enum.join(columns, ", ")})
      SELECT #{Enum.map_join(columns, ", ", &"r.#{&1}")}
      FROM (SELECT (jsonb_populate_record(p, jsonb_build_object('id', gen_random_uuid(), 'slug', p.slug || n))).*
      FROM posts p, generate_series(1, 500) n WHERE p.id = $1) r
      """,
      [Ecto.UUID.dump!(post.id)]
    )

    flip!(body)
    pages = :counters.new(1, [])

    fail_second = fn _definition ->
      :counters.add(pages, 1, 1)
      if :counters.get(pages, 1) == 2, do: raise("stopped")
    end

    capture_log(fn ->
      assert %{repaired: 500, failed: 1, fields: [%{ids: ids}]} =
               run(ctx, before_repair: fail_second)

      assert length(ids) == 500
    end)

    assert %{repaired: 1, failed: 0} = run(ctx)
    assert %{repaired: 0, failed: 0} = run(ctx)
  end

  test "an entry that has left the type since it was read is not touched", ctx do
    [type, other] =
      for label <- ["Recipe", "Snippet"],
          do: CMS.create_type_definition!(%{name: uniq("type"), label: label}, ctx.opts)

    body = field!(ctx, %{type_definition_id: type.id, name: "body"})
    field!(ctx, %{type_definition_id: other.id, name: "body"})
    attrs = %{title: "Soup", slug: slug(), custom_fields: %{"body" => @typed}}
    entry = CMS.create_entry!(Map.put(attrs, :type_definition_id, type.id), ctx.opts)
    flip!(body)

    move = fn _definition ->
      KilnCMS.Repo.query!("UPDATE entries SET type_definition_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(other.id),
        Ecto.UUID.dump!(entry.id)
      ])
    end

    assert %{repaired: 0, failed: 0} = run(ctx, before_repair: move)
    assert CMS.get_entry!(entry.id, ctx.opts).custom_fields["body"] == @typed
  end

  test "its fires are announced, translations included, and the site purged once", ctx do
    cdn = Application.get_env(:kiln_cms, KilnCMS.CDN, [])
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.CDN, cdn) end)
    purge = Keyword.put(cdn, :purge_url, "https://purge.example.test/purge")

    body = top!(ctx)
    post = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)

    translation =
      %{title: "Entrada", slug: post.slug, locale: "es"}
      |> CMS.create_post!(ctx.opts)
      |> CMS.publish_post!(%{}, ctx.opts)

    other = ctx |> post!(%{}) |> CMS.publish_post!(%{}, ctx.opts)
    KilnCMS.DataCase.drain_oban()
    flip!(body)
    Application.put_env(:kiln_cms, KilnCMS.CDN, purge)

    assert %{repaired: 1, failed: 0} = run(ctx)

    for id <- [post.id, translation.id],
        do: assert_enqueued(worker: FireWorker, args: %{"id" => id, "announce" => "delivery"})

    refute_enqueued(worker: FireWorker, args: %{"id" => other.id})
    assert [_one] = all_enqueued(worker: SweepPurgeWorker, args: %{"org_id" => ctx.site.id})
  end

  test "a document with several fields to repair is announced once", ctx do
    fields = for _ <- 1..3, do: top!(ctx)
    values = Map.new(fields, &{&1.name, @typed})
    post = ctx |> post!(values) |> CMS.publish_post!(%{}, ctx.opts)
    KilnCMS.DataCase.drain_oban()
    Enum.each(fields, &flip!/1)

    assert %{repaired: 3, failed: 0} = run(ctx)
    assert [_one] = all_enqueued(worker: FireWorker, args: %{"id" => post.id})
  end

  test "a dry run counts and writes nothing", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    assert %{repaired: 1, dry_run?: true, fields: [%{ids: [id]}]} = run(ctx, dry_run: true)
    assert id == post.id
    assert get(ctx, post).custom_fields[body.name] == @typed
  end

  test "only the site asked for", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    assert %{repaired: 0} = FormattedValuesRepair.run(org_id: org("formatted-other").id)
    assert get(ctx, post).custom_fields[body.name] == @typed
  end

  test "every site, dynamic types and the trash", ctx do
    type =
      CMS.create_type_definition!(
        %{name: uniq("recipe"), label: "Recipe", plural_label: "Recipes"},
        ctx.opts
      )

    body = field!(ctx, %{type_definition_id: type.id, name: "body"})
    attrs = %{title: "Soup", slug: slug(), custom_fields: %{"body" => @typed}}
    entry = CMS.create_entry!(Map.put(attrs, :type_definition_id, type.id), ctx.opts)
    flip!(body)

    trashed = top!(ctx)
    post = post!(ctx, %{trashed.name => @typed})
    CMS.destroy_post!(post, ctx.opts)
    flip!(trashed)

    assert %{failed: 0} = FormattedValuesRepair.run()
    assert CMS.get_entry!(entry.id, ctx.opts).custom_fields["body"] == ctx.clean

    assert %{rows: [[%{} = stored]]} =
             KilnCMS.Repo.query!("SELECT custom_fields FROM posts WHERE id = $1", [
               Ecto.UUID.dump!(post.id)
             ])

    assert stored[trashed.name] == ctx.clean
  end

  test "an archived type, whose published documents fire again too", ctx do
    type =
      CMS.create_type_definition!(
        %{name: uniq("recipe"), label: "Recipe", plural_label: "Recipes"},
        ctx.opts
      )

    body = field!(ctx, %{type_definition_id: type.id, name: "body"})
    attrs = %{title: "Soup", slug: slug(), custom_fields: %{"body" => @typed}}

    entry =
      attrs
      |> Map.put(:type_definition_id, type.id)
      |> CMS.create_entry!(ctx.opts)
      |> CMS.publish_entry!(%{}, ctx.opts)

    KilnCMS.DataCase.drain_oban()
    flip!(body)
    CMS.destroy_type_definition!(type, ctx.opts)

    assert %{repaired: 1, failed: 0, fields: [%{type: name}]} = run(ctx)
    assert name == type.name
    assert CMS.get_entry!(entry.id, ctx.opts).custom_fields["body"] == ctx.clean
    assert_enqueued(worker: FireWorker, args: %{"id" => entry.id})
  end

  # Not the repair's own work: a version keeps what was typed, whenever it is
  # restored.
  test "a version restored is stored as a save would store it, held changes too", ctx do
    body = top!(ctx)
    draft = post!(ctx, %{body.name => @typed})
    live = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)
    held = %{"custom_fields" => %{body.name => @typed <> "held"}}
    {:ok, _} = CMS.save_post_working_copy(live, %{fields: held}, ctx.opts)
    flip!(body)

    for post <- [draft, live] do
      [version | _] = versions(ctx, post)

      assert {:ok, _} =
               CMS.restore_post_version(get(ctx, post), %{version_id: version.id}, ctx.opts)

      now = get(ctx, post)
      refute Jason.encode!([now.custom_fields, now.working_fields]) =~ "script"
      assert Jason.encode!([now.custom_fields, now.working_fields]) =~ "Hi"
    end
  end

  defp versions(ctx, post) do
    CMS.Post.Version
    |> Ash.read!(ctx.opts)
    |> Enum.filter(&(&1.version_source_id == post.id))
    |> Enum.sort_by(& &1.version_inserted_at, {:desc, DateTime})
  end

  test "text with a processing instruction in it", ctx do
    body = top!(ctx)

    posts =
      for text <- ["<?php echo 1 ?><p>x</p>", ~s(<?xml version="1.0"?><a>b</a>), "x <? y"],
          do: post!(ctx, %{body.name => text})

    raw = post!(ctx, %{body.name => @typed})
    flip!(body)

    assert %{failed: 0} = run(ctx)
    assert get(ctx, raw).custom_fields[body.name] == ctx.clean
    for post <- posts, do: refute(get(ctx, post).custom_fields[body.name] =~ "<?")
    assert %{repaired: 0, failed: 0} = run(ctx)
  end

  test "a fire already waiting does not stand in for the one a repair needs", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)
    flip!(body)
    waiting = length(all_enqueued(worker: FireWorker, args: %{"id" => post.id}))

    assert %{repaired: 1} = run(ctx)
    assert length(all_enqueued(worker: FireWorker, args: %{"id" => post.id})) > waiting
  end

  test "unpublished changes, with no conflict made", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => "one"}) |> CMS.publish_post!(%{}, ctx.opts)
    held = %{"custom_fields" => %{body.name => @typed}}
    {:ok, _} = CMS.save_post_working_copy(post, %{fields: held}, ctx.opts)
    flip!(body)

    assert %{repaired: 1, failed: 0} = run(ctx)
    now = get(ctx, post)
    assert now.custom_fields[body.name] == "one"
    assert now.working_fields["custom_fields"][body.name] == ctx.clean

    assert {:ok, published} = CMS.publish_post_changes(now, %{}, ctx.opts)
    assert published.custom_fields[body.name] == ctx.clean
  end

  test "group rows, items, settings, nested items and links with their edges", ctx do
    group = top!(ctx, %{field_type: :group, multiple: true})
    row = field!(ctx, %{group_of_id: group.id, name: "note"})

    flexible = top!(ctx, %{field_type: :flexible})
    card = field!(ctx, %{flex_of_id: flexible.id, name: "card", field_type: :group})
    text = field!(ctx, %{group_of_id: card.id, name: "note"})
    setting = field!(ctx, %{group_of_id: card.id, name: "hint", item_setting: true})
    inner = field!(ctx, %{group_of_id: card.id, name: "inner", field_type: :flexible})
    cell = field!(ctx, %{flex_of_id: inner.id, name: "cell", field_type: :group})
    nested = field!(ctx, %{group_of_id: cell.id, name: "note"})

    reference = top!(ctx, %{field_type: :reference, target_type: "page", multiple: true})
    link = field!(ctx, %{link_of_id: reference.id, name: "note"})
    target = CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)

    post =
      post!(ctx, %{
        group.name => [%{"note" => @typed}, %{"note" => "fine"}],
        flexible.name => [
          %{
            "_type" => "card",
            "note" => @typed,
            "_settings" => %{"hint" => @typed},
            "inner" => [%{"_type" => "cell", "note" => @typed}]
          }
        ],
        reference.name => [%{"id" => target.id, "link" => %{"note" => @typed}}]
      })

    Enum.each([row, text, setting, nested, link], &flip!/1)

    assert %{repaired: 5, failed: 0} = run(ctx)
    stored = get(ctx, post).custom_fields
    refute Jason.encode!(stored) =~ "script"
    clean = ctx.clean
    assert [%{"note" => ^clean}, %{"note" => "fine"}] = stored[group.name]

    assert [%{"note" => ^clean, "_settings" => %{"hint" => ^clean}, "inner" => [inner_item]}] =
             stored[flexible.name]

    assert inner_item["note"] == clean
    assert edge(ctx, post).metadata == %{"note" => clean}

    # An edge that fell behind its record is found on its own.
    KilnCMS.Repo.query!("UPDATE content_links SET metadata = $1 WHERE source_id = $2", [
      %{"note" => @typed},
      Ecto.UUID.dump!(post.id)
    ])

    assert %{repaired: 1, failed: 0} = run(ctx)
    assert edge(ctx, post).metadata == %{"note" => clean}
    assert %{repaired: 0, failed: 0} = run(ctx)
  end

  defp edge(ctx, post) do
    [edge] =
      ContentLink
      |> Ash.read!(authorize?: false, tenant: ctx.site.id)
      |> Enum.filter(&(&1.source_id == post.id))

    edge
  end

  test "published documents fire again, and only after a repair", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)
    KilnCMS.DataCase.drain_oban()
    flip!(body)

    run(ctx, dry_run: true)
    refute_enqueued(worker: FireWorker, args: %{"id" => post.id})

    assert %{repaired: 1} = run(ctx)
    assert_enqueued(worker: FireWorker, args: %{"id" => post.id})
    KilnCMS.DataCase.drain_oban()

    assert {:ok, artifact, _} =
             KilnCMS.Firing.PointInTime.read(
               ctx.site.id,
               CMS.Post,
               post.id,
               :json,
               DateTime.utc_now()
             )

    refute Jason.encode!(artifact) =~ "script"

    run(ctx)
    refute_enqueued(worker: FireWorker, args: %{"id" => post.id})
  end

  test "a field changed since it was read is left for the next attempt", ctx do
    body = top!(ctx)
    other = top!(ctx)
    post = post!(ctx, %{body.name => @typed, other.name => @typed})
    Enum.each([body, other], &flip!/1)

    rename = fn definition ->
      if definition.id == body.id,
        do: CMS.update_field_definition!(definition, %{name: uniq("moved")}, ctx.opts)
    end

    log =
      capture_log(fn ->
        assert %{repaired: 1, failed: 1} = run(ctx, before_repair: rename)
      end)

    assert log =~ body.id
    refute log =~ "alert"
    assert get(ctx, post).custom_fields[other.name] == ctx.clean
    assert %{repaired: 1, failed: 0} = run(ctx)
    refute Jason.encode!(get(ctx, post).custom_fields) =~ "script"
  end

  test "a value cleaned since it was read is not written again", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    save = fn _definition ->
      CMS.update_post!(get(ctx, post), %{custom_fields: %{body.name => "<p>New</p>"}}, ctx.opts)
    end

    assert %{repaired: 0, failed: 0, fields: []} = run(ctx, before_repair: save)
    assert get(ctx, post).custom_fields[body.name] == "<p>New</p>"
  end

  test "the job runs it, and is queued once", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    assert :ok = perform_job(FormattedValuesRepair, %{})
    assert get(ctx, post).custom_fields[body.name] == ctx.clean

    assert :ok = FormattedValuesRepair.enqueue()
    assert :ok = FormattedValuesRepair.enqueue()
    assert [job] = all_enqueued(worker: FormattedValuesRepair)

    # A finished run holds nothing back.
    KilnCMS.Repo.query!("UPDATE oban_jobs SET state = 'completed' WHERE id = $1", [job.id])
    assert :ok = FormattedValuesRepair.enqueue()
    assert [_next] = all_enqueued(worker: FormattedValuesRepair)
  end

  test "as a release runs it", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    output =
      capture_io(fn ->
        assert %{repaired: 1} =
                 Release.run_formatted_values_repair([org_id: ctx.site.id, dry_run: true], true)

        assert {:error, _} = Release.run_formatted_values_repair([], false)
        assert {:error, _} = Release.run_formatted_values_repair([org_id: "nope"], true)
      end)

    assert output =~ "Would rewrite #{body.name} on 1 post record(s)"
    assert output =~ post.id
    refute output =~ "alert"
    assert get(ctx, post).custom_fields[body.name] == @typed
  end

  test "each repaired field is logged, without its text", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    flip!(body)

    previous = Logger.level()
    Logger.configure(level: :info)

    log =
      try do
        capture_log([level: :info], fn -> run(ctx) end)
      after
        Logger.configure(level: previous)
      end

    assert log =~ "rewrote #{body.name} on 1 post record(s)"
    assert log =~ post.id
    refute log =~ "alert"
  end
end
