defmodule KilnCMS.WebhookWithdrawalPayloadTest do
  @moduledoc """
  What a consumer is told when a live document leaves delivery: the document as
  it was live, at the address it was live at. The edits that were still held in
  its working copy (docs/working-copy.md) become the draft's text, and stay out
  of the payload and out of the delivery ledger.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentSerializer

  # In every held value, so one search of the encoded payload covers them all.
  @held "heldback"

  setup do
    test_pid = self()

    Req.Test.stub(KilnCMS.Webhooks, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:delivered, Jason.decode!(body)})
      Req.Test.json(conn, %{ok: true})
    end)

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "wwp-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp slug(prefix \\ "wwp"), do: "#{prefix}-#{System.unique_integer([:positive])}"
  defp heading(text), do: %{"_type" => "heading", "text" => text}

  # The scheduled twins take only the row their trigger picks: an end date that
  # has passed, with the matching expiry action.
  defp expiring([]), do: %{}

  defp expiring([action]),
    do: %{expiry_action: action, unpublish_at: DateTime.add(DateTime.utc_now(), -1, :day)}

  defp endpoint(admin, attrs \\ %{}) do
    CMS.create_webhook_endpoint!(Map.merge(%{url: "https://example.test/hook"}, attrs),
      actor: admin
    )
  end

  defp live_attrs(extra) do
    Map.merge(
      %{
        title: "Live title",
        slug: slug("live"),
        blocks: [heading("Live body")],
        seo_title: "Live SEO title",
        seo_description: "Live SEO description"
      },
      extra
    )
  end

  defp held(fields \\ %{}) do
    %{
      title: "#{@held} title",
      block_tree: [heading("#{@held} body"), heading("#{@held} more")],
      fields:
        Map.merge(
          %{
            "slug" => slug(@held),
            "locale" => "fr",
            "seo_title" => "#{@held} SEO title",
            "seo_description" => "#{@held} SEO description",
            "canonical_url" => "https://example.com/#{@held}",
            "noindex" => true
          },
          fields
        )
    }
  end

  defp live_post(admin, extra \\ %{}) do
    live_attrs(extra)
    |> CMS.create_post!(actor: admin)
    |> CMS.publish_post!(%{}, actor: admin)
  end

  # The ledger's rows of `record` for `verb`, and what reached the endpoint.
  defp sent(record, verb) do
    KilnCMS.DataCase.drain_oban()

    stored =
      [authorize?: false, tenant: record.org_id]
      |> CMS.list_webhook_deliveries!()
      |> Enum.filter(
        &(&1.payload["id"] == record.id and String.ends_with?(&1.event, "." <> verb))
      )

    {Enum.map(stored, & &1.payload), received(record.id, verb)}
  end

  defp received(id, verb, acc \\ []) do
    receive do
      {:delivered, %{"event" => event, "data" => %{"id" => ^id} = data}} ->
        if String.ends_with?(event, "." <> verb),
          do: received(id, verb, [data | acc]),
          else: received(id, verb, acc)
    after
      0 -> acc
    end
  end

  defp assert_nothing_held(payload), do: refute(Jason.encode!(payload) =~ @held)

  defp assert_as_live(payload, live) do
    assert_nothing_held(payload)

    assert %{
             "title" => "Live title",
             "seo_title" => "Live SEO title",
             "effective_seo_title" => "Live SEO title",
             "effective_seo_description" => "Live SEO description",
             "canonical_url" => nil,
             "noindex" => false,
             "locale" => "en"
           } = payload

    assert payload["slug"] == live.slug
    # The held tree has two.
    assert [%{"type" => "heading"}] = payload["blocks"]
  end

  describe "a live document with held edits" do
    for {action, state, expiry} <- [
          {:unpublish_post!, "draft", []},
          {:archive_post!, "archived", []},
          {:unpublish_scheduled_post!, "draft", [:unpublish]},
          {:archive_scheduled_post!, "archived", [:archive]}
        ] do
      test "#{action} announces it as it was live", %{admin: admin} do
        endpoint(admin)

        live = live_post(admin, expiring(unquote(expiry)))
        saved = CMS.save_post_working_copy!(live, held(), actor: admin)

        gone = apply(CMS, unquote(action), [saved, %{}, [authorize?: false]])

        # The draft itself carries the held text, as before.
        assert gone.title == "#{@held} title"

        assert {[stored], [body]} = sent(live, "unpublished")

        for payload <- [stored, body] do
          assert_as_live(payload, live)
          assert payload["state"] == unquote(state)
          assert payload["updated_at"] == DateTime.to_iso8601(gone.updated_at)
        end

        # The tombstone beside it names the same address.
        for payload <- live |> sent("archived") |> elem(0) do
          assert_nothing_held(payload)
          assert %{"locale" => "en", "state" => "archived"} = payload
          assert payload["slug"] == live.slug
        end
      end
    end

    test "is announced from the row, not from the caller's older copy", %{admin: admin} do
      endpoint(admin)
      stale = live_post(admin, %{title: "First title", slug: slug("first")})

      live =
        CMS.update_post!(stale, %{title: "Live title", slug: slug("live")}, actor: admin)

      CMS.save_post_working_copy!(live, held(), actor: admin)
      CMS.unpublish_post!(stale, %{}, actor: admin)

      assert {[payload], _} = sent(live, "unpublished")
      assert_as_live(payload, live)
    end

    test "an endpoint that takes drafts gets the live content too", %{admin: admin} do
      endpoint(admin, %{events: ~w(post.created post.in_review post.unpublished)})
      live = live_post(admin)
      saved = CMS.save_post_working_copy!(live, held(), actor: admin)
      draft = CMS.unpublish_post!(saved, %{}, actor: admin)

      assert {[payload], _} = sent(live, "unpublished")
      assert_as_live(payload, live)

      # The draft's text goes out on the event that carries drafts.
      CMS.submit_post_for_review!(draft, %{}, actor: admin)
      assert {[%{"title" => "#{@held} title"}], _} = sent(live, "in_review")
    end

    test "a type's SEO patterns expand over the live values", %{admin: admin} do
      name = "wwp#{System.unique_integer([:positive])}"

      type =
        CMS.create_type_definition!(
          %{
            name: name,
            label: "Recipe",
            seo_title_pattern: "[title] [field:serves] [category]"
          },
          actor: admin
        )

      CMS.create_field_definition!(
        %{type_definition_id: type.id, name: "serves", label: "Serves", field_type: :string},
        actor: admin
      )

      live_category = CMS.create_category!(%{name: "Livecat", slug: slug()}, actor: admin)
      held_category = CMS.create_category!(%{name: @held, slug: slug()}, actor: admin)

      endpoint(admin, %{events: ["#{name}.unpublished"]})

      live =
        CMS.create_entry!(
          %{
            type_definition_id: type.id,
            title: "Live title",
            slug: slug("live"),
            category_id: live_category.id,
            custom_fields: %{"serves" => "Livefield"}
          },
          actor: admin
        )
        |> CMS.publish_entry!(%{}, actor: admin)

      saved =
        CMS.save_entry_working_copy!(
          live,
          %{
            title: "#{@held} title",
            fields: %{
              "custom_fields" => %{"serves" => "#{@held} field"},
              "category_id" => held_category.id
            }
          },
          actor: admin
        )

      CMS.unpublish_entry!(saved, %{}, actor: admin)

      assert {[payload], _} = sent(live, "unpublished")
      assert_nothing_held(payload)
      assert payload["title"] == "Live title"
      assert payload["slug"] == live.slug
      assert payload["effective_seo_title"] == "Live title Livefield Livecat"
    end
  end

  test "the gates are those of the content it carries", %{admin: admin} do
    endpoint(admin)
    live = live_post(admin, %{audience: :member, access_password: "shared secret"})

    # The draft is opened up, and rewritten, before the event is built.
    open_up = fn _changeset, {:ok, draft} = result ->
      CMS.update_post!(
        CMS.get_post!(draft.id, authorize?: false),
        %{title: "#{@held} title", audience: :public, remove_access_password: true},
        actor: admin
      )

      result
    end

    live
    |> Ash.Changeset.new()
    |> Ash.Changeset.after_transaction(open_up, prepend?: true)
    |> CMS.unpublish_post!(%{}, actor: admin)

    assert {[payload], _} = sent(live, "unpublished")
    assert_nothing_held(payload)
    assert %{"title" => "Live title", "audience" => "member", "locked" => true} = payload
  end

  test "archiving from a draft copy of a row that went live withdraws it", %{admin: admin} do
    endpoint(admin)
    draft = live_attrs(%{}) |> CMS.create_post!(actor: admin)
    CMS.publish_post!(draft, %{}, actor: admin)
    assert CMS.get_post!(draft.id, authorize?: false).published_version_id

    CMS.archive_post!(draft, %{}, actor: admin)

    assert %{state: :archived, published_version_id: nil} =
             CMS.get_post!(draft.id, authorize?: false)

    assert {[payload], _} = sent(draft, "unpublished")
    assert_as_live(payload, draft)
  end

  test "archiving from a copy that was live, once the row is a draft, sends no text", %{
    admin: admin
  } do
    live = live_post(admin)
    draft = CMS.unpublish_post!(live, %{}, actor: admin)
    CMS.update_post!(draft, %{title: "#{@held} title"}, actor: admin)

    endpoint(admin)
    CMS.archive_post!(live, %{}, actor: admin)

    assert {[], []} = sent(live, "unpublished")
    assert {[tombstone], _} = sent(live, "archived")
    refute Map.has_key?(tombstone, "title")
  end

  test "a document with nothing held is announced as the row reads", %{admin: admin} do
    endpoint(admin)
    live = live_post(admin, %{excerpt: "Live excerpt", seo_title: nil, audience: :member})
    draft = CMS.unpublish_post!(live, %{}, actor: admin)

    row =
      CMS.get_post!(draft.id,
        authorize?: false,
        load: [:effective_seo_title, :effective_seo_description]
      )

    expected =
      row
      |> ContentSerializer.to_map()
      |> Map.put(:affected, [])
      |> Jason.encode!()
      |> Jason.decode!()

    assert {[payload], [body]} = sent(live, "unpublished")
    assert payload == expected
    assert body == expected
  end
end
