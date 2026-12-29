defmodule KilnCMSWeb.UnknownAudienceRowsTest do
  @moduledoc """
  A media file, a membership tier and a newsletter segment whose stored
  `audience` this release doesn't know: one taken out of
  `config :kiln_cms, :audiences` while the row still held it.

  Each loads, and so do the pages that list it. The file is never public, the
  tier grants nothing and isn't sold, and the segment is sent nothing gated.
  Content, accounts and memberships are covered by
  `KilnCMS.CMS.UnknownStateAndAudienceTest` and
  `KilnCMS.Accounts.UnknownAuthorityValuesTest`.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.Media
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Newsletter
  alias KilnCMS.Repo
  alias KilnCMS.Storage
  alias KilnCMS.Test.ShadowTable
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log
  @password "password123456"
  @gated hd(Audiences.gated())

  setup %{conn: conn} do
    admin = signed_in!(:admin)
    %{admin: admin, org_id: Accounts.default_org_id(), console: log_in(conn, admin)}
  end

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()
  defp unknown_atom, do: %UnknownAtom{value: unknown()}

  defp signed_in!(role) do
    email = "uar-#{role}-#{uniq()}@example.com"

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

  # A reader whose membership of the site stores `audiences`.
  defp reader!(audiences) do
    user = signed_in!(:viewer)

    membership =
      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: Accounts.default_org_id(),
        role: :viewer
      })

    NewerReleaseRows.audiences!("org_memberships", membership.id, audiences)
    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  describe "a media file" do
    setup ctx do
      base = Path.join(System.tmp_dir!(), "kiln_uar_#{uniq()}")
      roots = %{root: Path.join(base, "public"), private_root: Path.join(base, "private")}
      Enum.each(Map.values(roots), &File.mkdir_p!/1)

      previous = Application.get_env(:kiln_cms, Storage.Local)

      Application.put_env(
        :kiln_cms,
        Storage.Local,
        [base_url: "/uploads"] ++ Map.to_list(roots)
      )

      on_exit(fn ->
        File.rm_rf!(base)

        if previous,
          do: Application.put_env(:kiln_cms, Storage.Local, previous),
          else: Application.delete_env(:kiln_cms, Storage.Local)
      end)

      # Restricted while its audience was still configured, so its bytes are in
      # private storage.
      file = CMS.update_media_item!(file!(ctx.admin), %{audience: @gated}, actor: ctx.admin)
      NewerReleaseRows.audience!("media_items", file.id)
      Map.merge(roots, %{doc: file})
    end

    defp file!(admin) do
      key = Storage.generate_key("brochure.pdf")
      source = Path.join(System.tmp_dir!(), "uar_src_#{uniq()}")
      File.write!(source, "%PDF-1.7\nheld bytes")
      {:ok, ^key} = Storage.store(key, source)
      File.rm!(source)

      CMS.create_media_item!(
        %{
          filename: "brochure-#{uniq()}.pdf",
          content_type: "application/pdf",
          storage_key: key,
          url: Storage.url(key)
        },
        actor: admin
      )
    end

    defp reload(file), do: CMS.get_media_item!(file.id, authorize?: false)
    defp listed(actor), do: Enum.map(CMS.list_media_items!(actor: actor), & &1.id)

    test "loads, alone and in a list beside others", ctx do
      assert reload(ctx.doc).audience == unknown_atom()

      other = file!(ctx.admin)
      ids = listed(ctx.admin)
      assert ctx.doc.id in ids and other.id in ids
    end

    test "the media library lists it as restricted, with the stored text", ctx do
      {:ok, _view, html} = live(ctx.console, ~p"/media")
      assert html =~ ctx.doc.filename
      assert html =~ "Gated to the #{unknown()} audience"
    end

    test "is staff's alone: no visitor or reader, whatever audience they hold", ctx do
      assert Media.private_original?(reload(ctx.doc))

      readers = Enum.map([[], [to_string(@gated)], [unknown()]], &reader!/1)

      for actor <- [nil | readers] do
        refute ctx.doc.id in listed(actor)
        conn = if actor, do: log_in(build_conn(), actor), else: build_conn()

        for path <- ["download", "stream"] do
          assert get(conn, "/media/#{ctx.doc.id}/#{path}").status == 404
        end
      end

      staff = get(ctx.console, "/media/#{ctx.doc.id}/download")
      assert staff.status == 200
      assert staff.resp_body =~ "held bytes"
    end

    test "JSON:API answers the stored text to staff, and nothing to a visitor", ctx do
      key =
        ctx.admin.id
        |> Accounts.mint_api_key!("uar", DateTime.add(DateTime.utc_now(), 1, :day), %{},
          actor: ctx.admin
        )
        |> Ash.Resource.get_metadata(:plaintext_api_key)

      ask = fn conn, query ->
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/json/media-items#{query}")
        |> response(200)
        |> Jason.decode!()
        |> Map.fetch!("data")
      end

      staff = put_req_header(build_conn(), "authorization", "Bearer #{key}")

      for query <- ["", "?filter[audience]=#{unknown()}"] do
        assert %{"attributes" => %{"audience" => audience}} =
                 staff |> ask.(query) |> Enum.find(&(&1["id"] == ctx.doc.id))

        assert audience == unknown()
        refute Enum.any?(ask.(build_conn(), query), &(&1["id"] == ctx.doc.id))
      end
    end

    test "an edit of something else keeps the audience and the private copy", ctx do
      CMS.update_media_item!(reload(ctx.doc), %{alt: "Edited"}, actor: ctx.admin)

      row = NewerReleaseRows.stored_row("media_items", ctx.doc.id)
      assert row["alt"] == "Edited"
      assert row["audience"] == unknown()
      assert File.exists?(Path.join(ctx.private_root, ctx.doc.storage_key))
      assert File.ls!(ctx.root) |> Enum.reject(&String.starts_with?(&1, ".")) == []
    end

    test "input naming it is refused; a configured audience replaces it in place", ctx do
      assert {:error, _} =
               CMS.update_media_item(reload(ctx.doc), %{audience: unknown()}, actor: ctx.admin)

      moved = CMS.update_media_item!(reload(ctx.doc), %{audience: @gated}, actor: ctx.admin)
      assert moved.audience == @gated
      assert moved.storage_key == ctx.doc.storage_key
      assert File.exists?(Path.join(ctx.private_root, moved.storage_key))
    end

    test "making it public moves the bytes, as from any restricted audience", ctx do
      public = CMS.update_media_item!(reload(ctx.doc), %{audience: :public}, actor: ctx.admin)

      assert File.exists?(Path.join(ctx.root, public.storage_key))
      refute File.exists?(Path.join(ctx.private_root, ctx.doc.storage_key))
      assert get(build_conn(), "/media/#{ctx.doc.id}/download").status == 200
    end

    test "a video's late processing result lists no public files on it", ctx do
      processed =
        CMS.record_media_processing!(
          reload(ctx.doc),
          %{variants: %{"poster" => "/uploads/still.jpg"}},
          actor: Media.system()
        )

      assert processed.variants == %{}
    end
  end

  describe "a membership tier" do
    setup ctx do
      previous = Application.get_env(:kiln_cms, KilnCMS.Billing, [])

      Application.put_env(
        :kiln_cms,
        KilnCMS.Billing,
        Keyword.put(previous, :provider, KilnCMS.StubBillingProvider)
      )

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Billing, previous)
        Application.delete_env(:kiln_cms, :stub_billing_provider)
      end)

      settings = Billing.ensure_settings!()

      for {key, value} <- [secret_key: "sk_test_abc", webhook_secret: "whsec_abc"],
          do: {:ok, _} = Billing.store_billing_secret(settings, key, value, authorize?: false)

      held = tier!("Held", ctx.org_id)
      sold = tier!("Sold", ctx.org_id)

      # The table's CHECK lists the configured audiences. An installation that
      # removed one and hasn't run the migration still has the wider list.
      ShadowTable.shadow!("billing_membership_tiers")

      Repo.query!(
        "ALTER TABLE pg_temp.billing_membership_tiers " <>
          "DROP CONSTRAINT billing_membership_tiers_audience_must_be_gated"
      )

      NewerReleaseRows.audience!("billing_membership_tiers", held.id)
      %{held: held, sold: sold}
    end

    defp tier!(name, org_id) do
      Billing.create_tier!(
        %{
          name: "#{name} #{uniq()}",
          slug: "uar-#{uniq()}",
          audience: @gated,
          provider_price_id: "price_#{uniq()}"
        },
        authorize?: false,
        tenant: org_id
      )
    end

    defp tier(id, org_id), do: Billing.get_tier!(id, authorize?: false, tenant: org_id)

    defp member!(tier, org_id) do
      user = signed_in!(:viewer)

      membership =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: org_id,
          user_id: user.id,
          tier_id: tier.id,
          status: :incomplete
        })

      {user, membership}
    end

    defp activate!(membership, org_id) do
      Billing.apply_provider_state!(membership, %{status: :active},
        actor: Billing.system(),
        tenant: org_id
      )
    end

    defp held_audiences(user, org_id) do
      user = Accounts.get_user!(user.id, authorize?: false)
      Accounts.Scoping.audiences(user, org_id)
    end

    test "loads, and the billing page lists it with a warning", ctx do
      assert tier(ctx.held.id, ctx.org_id).audience == unknown_atom()

      {:ok, view, html} = live(ctx.console, ~p"/editor/billing")
      assert html =~ ctx.held.name
      assert html =~ ctx.sold.name
      assert html =~ unknown()
      assert html =~ "Some tiers grant an audience that is no longer configured."

      assert view
             |> element(~s(button[phx-click="edit_tier"][phx-value-id="#{ctx.held.id}"]))
             |> render_click() =~ unknown()

      view |> form("#tier-form", tier: %{name: "Renamed", active: "false"}) |> render_submit()
      assert %{name: "Renamed", active: false, audience: audience} = tier(ctx.held.id, ctx.org_id)
      assert audience == unknown_atom()
    end

    test "a rename reaches its newsletter segment", ctx do
      ctx.held.id
      |> tier(ctx.org_id)
      |> Billing.update_tier!(%{name: "Renamed", description: "New copy"},
        actor: ctx.admin,
        tenant: ctx.org_id
      )

      assert %{name: "Renamed", description: "New copy"} = segment_of(ctx.held, ctx)
    end

    test "is not on the join page, and can't be bought", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/membership")
      assert html =~ ctx.sold.name
      refute html =~ ctx.held.name

      KilnCMS.StubBillingProvider.spy_on(:checkout_session, self())
      buyer = signed_in!(:viewer)
      conn = post(log_in(ctx.conn, buyer), ~p"/billing/checkout", %{"tier" => ctx.held.slug})

      assert redirected_to(conn) == ~p"/membership"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "isn't available"
      refute_received {:stub_billing, :checkout_session, _}
      assert Billing.memberships_for_user!(buyer.id, authorize?: false, tenant: ctx.org_id) == []
    end

    test "grants nothing, and doesn't stop another tier from granting", ctx do
      {holder, membership} = member!(ctx.held, ctx.org_id)
      assert activate!(membership, ctx.org_id).status == :active
      assert held_audiences(holder, ctx.org_id) == []

      {payer, membership} = member!(ctx.sold, ctx.org_id)
      activate!(membership, ctx.org_id)
      assert held_audiences(payer, ctx.org_id) == [@gated]
    end

    # Otherwise putting the audience back in the list would reopen its content
    # to somebody who stopped paying while it was out.
    test "a membership that ends takes the stored audience with it", ctx do
      {leaver, leaving} = member!(ctx.held, ctx.org_id)
      {stayer, staying} = member!(ctx.held, ctx.org_id)

      for {user, membership} <- [{leaver, leaving}, {stayer, staying}] do
        activate!(membership, ctx.org_id)

        site =
          Ash.Seed.seed!(Accounts.OrgMembership, %{
            user_id: user.id,
            organization_id: ctx.org_id,
            role: :viewer
          })

        # As stored while the audience was configured.
        NewerReleaseRows.audiences!("users", user.id)
        NewerReleaseRows.audiences!("org_memberships", site.id)
      end

      # A renewal, and a cancellation.
      for {membership, status} <- [{staying, :past_due}, {leaving, :canceled}] do
        Billing.get_membership!(membership.id, authorize?: false, tenant: ctx.org_id)
        |> Billing.apply_provider_state!(%{status: status},
          actor: Billing.system(),
          tenant: ctx.org_id
        )
      end

      assert stored_audiences(leaver) == {[], [[]]}
      assert stored_audiences(stayer) == {[unknown()], [[unknown()]]}
    end

    # `{on the account, on each of its site memberships}`, past every Ash type.
    defp stored_audiences(user) do
      id = Ecto.UUID.dump!(user.id)

      %{rows: [[account]]} = Repo.query!("SELECT audiences FROM users WHERE id = $1", [id])

      %{rows: sites} =
        Repo.query!("SELECT audiences FROM org_memberships WHERE user_id = $1", [id])

      {account, Enum.map(sites, &hd/1)}
    end

    test "a member's account page still shows the membership", ctx do
      {holder, membership} = member!(ctx.held, ctx.org_id)
      activate!(membership, ctx.org_id)

      {:ok, _view, html} = live(log_in(ctx.conn, holder), ~p"/account")
      assert html =~ ctx.held.name
    end

    defp segment_of(tier, ctx) do
      [authorize?: false, tenant: ctx.org_id]
      |> Newsletter.list_segments!()
      |> Enum.find(&(&1.tier_id == tier.id))
    end
  end

  describe "a newsletter segment" do
    setup ctx do
      opts = [authorize?: false, tenant: ctx.org_id]
      tier = tier!("Backed", ctx.org_id)

      by_hand =
        Newsletter.create_segment!(
          %{name: "By hand #{uniq()}", slug: "uar-#{uniq()}", audience: @gated},
          opts
        )

      backed = Enum.find(Newsletter.list_segments!(opts), &(&1.tier_id == tier.id))

      # Somebody to send to, so an empty list can't be what refuses a campaign.
      subscriber =
        %{email: "uar-sub-#{uniq()}@example.com"}
        |> Newsletter.subscribe!(opts)
        |> Newsletter.confirm_subscriber!(opts)

      for segment <- [backed, by_hand] do
        Newsletter.add_to_segment!(%{segment_id: segment.id, subscriber_id: subscriber.id}, opts)
        NewerReleaseRows.audience!("newsletter_segments", segment.id)
      end

      %{backed: backed, by_hand: by_hand}
    end

    defp post!(admin, attrs) do
      post =
        %{title: "Issue #{uniq()}", slug: "uar-#{uniq()}"}
        |> Map.merge(attrs)
        |> CMS.create_post!(actor: admin)
        |> CMS.publish_post!(%{}, actor: admin)

      KilnCMS.DataCase.drain_oban()
      CMS.get_post!(post.id, authorize?: false)
    end

    defp send_to(post, segment, admin),
      do: Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: admin)

    test "loads, and the newsletter page lists it and still offers posts", ctx do
      assert Newsletter.get_segment!(ctx.backed.id, authorize?: false, tenant: ctx.org_id).audience ==
               unknown_atom()

      public = post!(ctx.admin, %{})
      gated = post!(ctx.admin, %{audience: @gated})

      {:ok, view, html} = live(ctx.console, ~p"/editor/newsletter")
      assert html =~ ctx.backed.name
      assert html =~ ctx.by_hand.name

      # The picker, not the page: the notification bell names both posts.
      offered = fn post ->
        has_element?(view, ~s(#newsletter-send-form option[value="#{post.id}"]))
      end

      assert offered.(public)
      # The site's only tier-backed segment no longer matches any audience.
      refute offered.(gated)
    end

    test "is sent nothing restricted, not even a post holding the same text", ctx do
      gated = post!(ctx.admin, %{audience: @gated})
      same = post!(ctx.admin, %{audience: @gated})
      NewerReleaseRows.triggered_column!("posts", same.id, "audience")
      same = CMS.get_post!(same.id, authorize?: false)
      assert same.audience == unknown_atom()

      for post <- [gated, same], segment <- [ctx.backed, ctx.by_hand] do
        assert send_to(post, segment, ctx.admin) == {:error, :gated}
      end
    end

    test "still receives a public post", ctx do
      public = post!(ctx.admin, %{})
      assert {:ok, _campaign} = send_to(public, ctx.backed, ctx.admin)
    end

    test "one made by hand can still be renamed and deleted", ctx do
      opts = [actor: ctx.admin, tenant: ctx.org_id]
      segment = Newsletter.get_segment!(ctx.by_hand.id, opts)

      assert %{name: "Renamed", audience: audience} =
               Newsletter.update_segment!(segment, %{name: "Renamed"}, opts)

      assert audience == unknown_atom()
      assert :ok = Newsletter.destroy_segment(segment, opts)
    end
  end

  test "the entitlement trail shows an audience removed since", ctx do
    tier = tier!("Trail", ctx.org_id)
    {_user, membership} = member!(tier, ctx.org_id)
    activate!(membership, ctx.org_id)

    [event] =
      Billing.membership_events!(membership.id,
        actor: Billing.system(),
        tenant: ctx.org_id
      )

    assert event.audiences_added == [@gated]
    NewerReleaseRows.membership_event_audiences!(event.id, [unknown()], [to_string(@gated)])

    assert [%{added: [added], removed: [@gated]}] =
             KilnCMS.Governance.entitlement_index(ctx.org_id)

    assert added == unknown_atom()
  end
end
