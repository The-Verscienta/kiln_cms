defmodule KilnCMS.Accounts.SignOutEveryoneTest do
  @moduledoc """
  "Sign out everyone on every site" (#2491), `InstanceSessions.sign_out_everyone`.

  Refusals first: every actor who is not a platform admin by effective role,
  an API-key actor, a wrong phrase and a kept session that is not the
  caller's revoke nothing and record nothing. Then the scope: every unexpired
  session, app token, remember-me cookie and two-factor hold on every site
  and on none, never an API key; the caller's own browser kept when asked;
  the instance event; the rollback when it cannot be recorded; one eviction
  per session.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.InstanceSessions
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.Sessions
  alias KilnCMS.Accounts.SignOutEveryone
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp user(role \\ :editor, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "soe-#{role}-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org, role) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end

  defp token!(user, attrs \\ %{}) do
    Ash.Seed.seed!(
      Token,
      Map.merge(
        %{
          jti: "jti-#{uniq()}",
          subject: "user?id=#{user.id}",
          purpose: "user",
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        },
        attrs
      )
    )
  end

  defp row(jti), do: Repo.one!(Ecto.Query.from(t in Token, where: t.jti == ^jti))
  defp live?(jti), do: row(jti).purpose != "revocation"

  defp sign_out_everyone(actor, opts \\ []) do
    Accounts.sign_out_everyone_on_every_site(
      %{
        confirmation: Keyword.get(opts, :confirmation, SignOutEveryone.phrase()),
        except_session_jti: Keyword.get(opts, :except)
      },
      actor: actor,
      context: Keyword.get(opts, :context, %{})
    )
  end

  defp platform_notices,
    do: Enum.filter(SecurityAlerts.dispatches(), &(&1["channel"] == "platform_notice"))

  # No platform notice, and nothing in the setup site's log.
  defp nothing_told?(ctx), do: platform_notices() == [] and by_platform(ctx.site) == []

  defp list_site_events(site, actor) do
    Security.list_events(actor: actor, tenant: site.id, page: [limit: 100])
  end

  # authorize?: false — reading a site's log back in a test.
  defp site_events(site) do
    Security.list_events!(authorize?: false, tenant: site.id, page: [limit: 100]).results
  end

  defp by_platform(site, actor) do
    {:ok, page} = list_site_events(site, actor)
    Enum.filter(page.results, &(&1.type == :all_sessions_revoked_by_platform))
  end

  defp by_platform(site),
    do: site |> site_events() |> Enum.filter(&(&1.type == :all_sessions_revoked_by_platform))

  # Each site's entries' metadata counts, in the order the sites are given.
  defp counts(sites) do
    for site <- sites do
      for entry <- by_platform(site) do
        assert entry.metadata == %{"count" => entry.metadata["count"]}
        entry.metadata["count"]
      end
    end
  end

  defp events do
    Security.list_instance_events!(actor: user(:admin), page: [limit: 50])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :all_sessions_revoked_everywhere))
  end

  setup do
    site = org("soe")
    platform = user(:admin)
    victim = user()
    victim_session = token!(victim, %{org_id: site.id})
    %{site: site, platform: platform, victim: victim, victim_session: victim_session}
  end

  describe "refused" do
    test "a site's admin, an editor, a viewer and a signed-out caller", ctx do
      site_admin = member!(user(:viewer), ctx.site, :admin)
      editor = member!(user(:viewer), ctx.site, :editor)
      viewer = member!(user(:viewer), ctx.site, :viewer)
      standing_editor = user(:editor)

      for actor <- [site_admin, editor, viewer, standing_editor, nil] do
        assert {:error, %Ash.Error.Forbidden{}} = sign_out_everyone(actor)
      end

      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end

    test "a system actor", ctx do
      for subsystem <- [:accounts, :security, :operator] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 sign_out_everyone(KilnCMS.SystemActor.new(subsystem))
      end

      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end

    test "a platform admin whose temporary grant has just expired", ctx do
      lapsed =
        user(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
        })

      assert {:error, %Ash.Error.Forbidden{}} = sign_out_everyone(lapsed)
      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end

    test "a platform admin signed in with an API key", ctx do
      expires = DateTime.add(DateTime.utc_now(), 86_400, :second)
      key = Accounts.mint_api_key!(ctx.platform.id, "ci", expires, authorize?: false)
      key_actor = Ash.Resource.set_metadata(ctx.platform, %{using_api_key?: true, api_key: key})

      assert {:error, %Ash.Error.Forbidden{}} = sign_out_everyone(key_actor)
      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end

    test "a refused caller is refused whatever phrase they type", ctx do
      site_admin = member!(user(:viewer), ctx.site, :admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               sign_out_everyone(site_admin, confirmation: "not the phrase")

      assert live?(ctx.victim_session.jti)
      assert nothing_told?(ctx)
    end

    test "the token write itself, by a platform admin or anyone", ctx do
      for actor <- [ctx.platform, nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.revoke_all_sessions(Token, %{keep: []},
                   actor: actor,
                   bulk_options: [strategy: :atomic, return_errors?: true]
                 )
      end

      assert live?(ctx.victim_session.jti)
    end

    test "a wrong, empty or missing phrase", ctx do
      for typed <- ["wrong.example.com", "", "   ", nil, SignOutEveryone.phrase() <> "x"] do
        assert {:error, %Ash.Error.Invalid{}} =
                 sign_out_everyone(ctx.platform, confirmation: typed)
      end

      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end

    test "keeping a session that is not the caller's own", ctx do
      remember = token!(ctx.platform, %{purpose: "remember_me"})

      for jti <- [ctx.victim_session.jti, remember.jti, "no-such-jti"] do
        assert {:error, %Ash.Error.Invalid{}} = sign_out_everyone(ctx.platform, except: jti)
      end

      assert live?(ctx.victim_session.jti)
      assert live?(remember.jti)
      assert events() == []
      assert nothing_told?(ctx)
    end
  end

  describe "a platform admin" do
    test "the phrase is the instance's host, any case, spaces around it ignored", ctx do
      assert SignOutEveryone.phrase() == String.downcase(KilnCMSWeb.Endpoint.host())

      typed = "  " <> String.upcase(SignOutEveryone.phrase()) <> " "
      assert {:ok, 1} = sign_out_everyone(ctx.platform, confirmation: typed)
      refute live?(ctx.victim_session.jti)
    end

    test "signs out every session, cookie, hold and app token on every site and none", ctx do
      other = org("soe-b")
      both = user()
      here = token!(both, %{org_id: ctx.site.id})
      there = token!(both, %{org_id: other.id})
      # Signed in before sessions recorded a site.
      unbound = token!(user(), %{created_at: DateTime.add(DateTime.utc_now(), -86_400)})
      cookie = token!(ctx.victim, %{purpose: "remember_me", org_id: ctx.site.id})
      held = token!(ctx.victim, %{purpose: "pending_second_factor"})
      # A headless sign-in (`POST /api/auth/sign_in`): a stored "user" row
      # bound to no site, minted by the real strategy.
      headless = headless_sign_in!(user())

      # Exactly the "user" rows: the victim's, both of `both`'s, the unbound
      # one and the headless one. Not the cookie or the hold.
      assert {:ok, 5} = sign_out_everyone(ctx.platform)

      for jti <- [ctx.victim_session.jti, here.jti, there.jti, unbound.jti, headless, cookie.jti] do
        assert %{purpose: "revocation", revoked_reason: "instance_sign_out_all"} = row(jti)
      end

      refute live?(held.jti)
    end

    test "leaves expired rows, other purposes and API keys alone", ctx do
      expired =
        token!(ctx.victim, %{expires_at: DateTime.add(DateTime.utc_now(), -60, :second)})

      reset = token!(ctx.victim, %{purpose: "password_reset"})
      expires = DateTime.add(DateTime.utc_now(), 86_400, :second)
      key = Accounts.mint_api_key!(ctx.victim.id, "ci", expires, authorize?: false)
      plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

      assert {:ok, 1} = sign_out_everyone(ctx.platform)

      assert row(expired.jti).purpose == "user"
      assert row(reset.jti).purpose == "password_reset"
      assert {:ok, %{revoked_at: nil}} = Accounts.get_api_key(key.id, authorize?: false)

      # And it still signs in.
      strategy = AshAuthentication.Info.strategy!(Accounts.User, :api_key)

      assert {:ok, %Accounts.User{id: id}} =
               AshAuthentication.Strategy.action(
                 strategy,
                 :sign_in,
                 %{"api_key" => plaintext},
                 []
               )

      assert id == ctx.victim.id
    end

    test "a temporary platform admin may run it", ctx do
      temporary =
        user(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      assert {:ok, 1} = sign_out_everyone(temporary)
      refute live?(ctx.victim_session.jti)
    end

    test "keeps exactly this browser and its remember-me cookie, when asked", ctx do
      cookie = token!(ctx.platform, %{purpose: "remember_me", org_id: ctx.site.id})
      mine = token!(ctx.platform, %{org_id: ctx.site.id, remember_me_jti: cookie.jti})
      other_cookie = token!(ctx.platform, %{purpose: "remember_me", org_id: ctx.site.id})
      my_other = token!(ctx.platform, %{org_id: org("soe-mine").id})

      assert {:ok, 2} = sign_out_everyone(ctx.platform, except: mine.jti)

      assert live?(mine.jti)
      assert live?(cookie.jti)
      refute live?(other_cookie.jti)
      refute live?(my_other.jti)
      refute live?(ctx.victim_session.jti)
    end

    @tag :console_host_declared
    test "is logged in the instance log, with the count and whether the caller stayed", ctx do
      mine = token!(ctx.platform)
      assert {:ok, 1} = sign_out_everyone(ctx.platform, except: mine.jti)

      assert [event] = events()
      assert event.actor_id == ctx.platform.id
      assert event.target_type == "instance"
      assert event.target_id == nil
      assert event.metadata == %{"count" => "1", "except_self" => "true"}

      # The site's own "Sign out everyone" event is not written for it: the
      # site's log gets an entry of its own type (below).
      refute Enum.any?(site_events(ctx.site), &(&1.type == :all_sessions_revoked))
    end

    test "rolls everything back when the event cannot be written", ctx do
      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        SessionEviction.session_topic(ctx.victim_session.jti)
      )

      # The `:security` system actor taken away: the instance event's create
      # is refused, so `Recorder.record/2` returns an error.
      assert {:error, _} = Security.with_actor(nil, fn -> sign_out_everyone(ctx.platform) end)

      assert live?(ctx.victim_session.jti)
      assert events() == []
      assert nothing_told?(ctx)
      refute_receive {:session_revoked, _}
    end

    test "rolls everything back when the event is skipped", ctx do
      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        SessionEviction.session_topic(ctx.victim_session.jti)
      )

      # An acting account already anonymized: `Recorder.record/2` writes no
      # event for it and returns `:skipped`.
      erased = %{ctx.platform | anonymized_at: DateTime.utc_now()}

      assert {:error, _} = sign_out_everyone(erased)

      assert live?(ctx.victim_session.jti)
      assert events() == []
      # The notice is written after the event, so a skipped event leaves none.
      assert nothing_told?(ctx)
      refute_receive {:session_revoked, _}
    end

    test "closes each session's pages and sockets by its own topic, never the per-user one",
         ctx do
      second = token!(ctx.victim, %{org_id: org("soe-c").id})
      jtis = [ctx.victim_session.jti, second.jti]

      for jti <- jtis do
        Phoenix.PubSub.subscribe(KilnCMS.PubSub, SessionEviction.session_topic(jti))
        KilnCMSWeb.Endpoint.subscribe(SessionEviction.session_socket_topic(jti))
      end

      KilnCMSWeb.Endpoint.subscribe(SessionEviction.topic(ctx.victim.id))

      assert {:ok, 2} = sign_out_everyone(ctx.platform)

      for jti <- jtis do
        topic = SessionEviction.session_socket_topic(jti)
        assert_receive {:session_revoked, ^jti}
        assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
      end

      user_topic = SessionEviction.topic(ctx.victim.id)
      refute_receive %Phoenix.Socket.Broadcast{topic: ^user_topic}
    end
  end

  describe "the platform notice (#3487)" do
    test "is written with the sign-out, naming who ran it and how many", ctx do
      mine = token!(ctx.platform, %{org_id: ctx.site.id})
      assert {:ok, 1} = sign_out_everyone(ctx.platform, except: mine.jti)

      assert [notice] = platform_notices()
      assert notice["kind"] == "alerts_silenced"
      assert notice["org_id"] == Accounts.default_org_id()
      assert notice["scope"] == "platform_notice:" <> notice["id"]

      assert notice["notice"] == %{
               "change" => "all_sessions_revoked_everywhere",
               "actor_id" => ctx.platform.id,
               "count" => 1
             }

      # Never picked up by a summary trigger, this release's or v1.13.0's (#3496).
      assert %DateTime{} = notice["summary_sent_at"] |> DateTime.from_naive!("Etc/UTC")
      assert notice["alert_sent_at"] == nil
    end

    test "is written when nobody else was signed in", ctx do
      Repo.delete!(ctx.victim_session)

      assert {:ok, 0} = sign_out_everyone(ctx.platform)
      assert [%{"notice" => %{"count" => 0}}] = platform_notices()
    end

    test "is the only dispatch the sign-out writes", ctx do
      assert {:ok, 1} = sign_out_everyone(ctx.platform)
      assert [%{"channel" => "platform_notice"}] = SecurityAlerts.dispatches()
    end
  end

  describe "each site's own log (#3487)" do
    # The instance log reads nothing while the console shares an origin
    # (GHSA-gv49-8r5g-25rp), so this group declares a console host.
    @describetag :console_host_declared

    test "gets one entry per site reached, with that site's count and nothing else", ctx do
      b = org("soe-site-b")
      cookie_only = org("soe-site-c")
      untouched = org("soe-site-d")

      token!(ctx.victim, %{org_id: ctx.site.id})
      token!(user(), %{org_id: b.id})
      # Not sessions: counted nowhere, but the cookie's site was still reached.
      token!(ctx.victim, %{purpose: "remember_me", org_id: ctx.site.id})
      token!(user(), %{purpose: "remember_me", org_id: cookie_only.id})
      # Bound to no site: in the instance count only.
      token!(user())
      headless_sign_in!(user())

      # 2 on the setup site, 1 on b, 2 on none.
      assert {:ok, 5} =
               sign_out_everyone(ctx.platform,
                 context: %{
                   Recorder.context_key() => %{ip: "203.0.113.9", user_agent: "Incident/1.0"}
                 }
               )

      assert [instance] = events()
      assert instance.metadata["count"] == "5"
      assert instance.ip == "203.0.113.9"

      assert counts([ctx.site, b, cookie_only, untouched]) == [["2"], ["1"], ["0"], []]

      for site <- [ctx.site, b, cookie_only] do
        assert [entry] = by_platform(site)
        assert entry.actor_id == nil
        assert entry.actor_label == nil
        assert entry.ip == nil
        assert entry.user_agent == nil
        assert entry.target_type == "organization"
        assert entry.target_id == site.id
      end
    end

    test "is read by that site's admins and no other site's", ctx do
      b = org("soe-site-reader")
      token!(user(), %{org_id: b.id})
      assert {:ok, 2} = sign_out_everyone(ctx.platform)

      site_admin = member!(user(:viewer), ctx.site, :admin)
      b_admin = member!(user(:viewer), b, :admin)
      editor = member!(user(:viewer), ctx.site, :editor)

      assert [_entry] = by_platform(ctx.site, site_admin)
      assert by_platform(ctx.site, b_admin) == []
      assert by_platform(ctx.site, editor) == []
    end

    test "nothing in any site's log when no row was bound to one", ctx do
      Repo.delete!(ctx.victim_session)
      token!(user())

      assert {:ok, 1} = sign_out_everyone(ctx.platform)
      assert by_platform(ctx.site) == []
    end

    test "every site reached gets its own count", ctx do
      sites =
        for n <- 1..25 do
          site = org("soe-many-#{n}")
          for _ <- 1..rem(n, 4)//1, do: token!(user(), %{org_id: site.id})
          # Every site is reached, those with no session too.
          token!(user(), %{purpose: "remember_me", org_id: site.id})
          site
        end

      expected = Enum.sum(for n <- 1..25, do: rem(n, 4))
      assert {:ok, count} = sign_out_everyone(ctx.platform)
      assert count == expected + 1

      for {site, n} <- Enum.with_index(sites, 1) do
        assert counts([site]) == [[Integer.to_string(rem(n, 4))]]
      end
    end

    test "an eviction that raises still leaves every site its entry", ctx do
      b = org("soe-raise")

      # Not a list: `SessionEviction.evict_sessions/2` has no clause for it.
      bad = Process.get(:no_such_key)

      log =
        capture_log(fn ->
          assert :ok =
                   SignOutEveryone.after_commit(bad, %{ctx.site.id => 1, b.id => 0},
                     async?: false
                   )
        end)

      assert log =~ "Instance sign-out eviction failed"
      assert counts([ctx.site, b]) == [["1"], ["0"]]
    end

    test "a task that cannot be started writes the entries inline", ctx do
      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        SessionEviction.session_topic(ctx.victim_session.jti)
      )

      log =
        capture_log(fn ->
          assert :ok =
                   SignOutEveryone.after_commit([ctx.victim_session.jti], %{ctx.site.id => 1},
                     async?: true,
                     supervisor: :"soe_no_such_supervisor_#{uniq()}"
                   )
        end)

      assert log =~ "Instance sign-out eviction not started"
      assert counts([ctx.site]) == [["1"]]
      # Only the entries: the pages follow the revoked rows on their own.
      refute_receive {:session_revoked, _}
    end
  end

  describe "Sessions.revoke_everywhere/1" do
    test "returns the revoked sessions' jtis and nothing of the other rows it revokes", ctx do
      cookie = token!(ctx.victim, %{purpose: "remember_me", org_id: ctx.site.id})
      held = token!(ctx.victim, %{purpose: "pending_second_factor"})
      other = token!(user())

      assert {:ok, %{jtis: jtis, by_site: by_site}} = Sessions.revoke_everywhere([])

      assert Enum.sort(jtis) == Enum.sort([ctx.victim_session.jti, other.jti])
      # The unbound row is in `jtis` and in no site's count.
      assert by_site == %{ctx.site.id => 1}
      refute live?(cookie.jti)
      refute live?(held.jti)
    end

    test "counts only sessions per site, and a site reached only by a cookie as 0", ctx do
      b = org("soe-by-site")
      token!(ctx.victim, %{purpose: "remember_me", org_id: ctx.site.id})
      token!(ctx.victim, %{purpose: "pending_second_factor", org_id: ctx.site.id})
      token!(user(), %{purpose: "remember_me", org_id: b.id})

      assert {:ok, %{by_site: by_site}} = Sessions.revoke_everywhere([])
      assert by_site == %{ctx.site.id => 1, b.id => 0}
    end

    test "keeps the rows it is told to, and returns none of them", ctx do
      kept = token!(ctx.platform, %{org_id: ctx.site.id})

      assert {:ok, %{jtis: [jti], by_site: by_site}} = Sessions.revoke_everywhere([kept.jti])
      assert jti == ctx.victim_session.jti
      assert by_site == %{ctx.site.id => 1}
      assert live?(kept.jti)
    end
  end

  describe "not an API surface" do
    test "absent from JSON:API, GraphQL and the MCP tools" do
      refute AshJsonApi.Resource in Spark.extensions(InstanceSessions)
      refute AshGraphql.Resource in Spark.extensions(InstanceSessions)

      tool_domains =
        Enum.filter(
          Application.fetch_env!(:kiln_cms, :ash_domains),
          &(AshAi in Spark.extensions(&1))
        )

      assert tool_domains != []

      for domain <- tool_domains do
        refute Enum.any?(AshAi.Info.tools(domain), &(&1.resource == InstanceSessions))
      end
    end
  end

  defp headless_sign_in!(user) do
    strategy = AshAuthentication.Info.strategy!(Accounts.User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    jti = Token.peeked_jti(signed_in.__metadata__.token)
    assert %{purpose: "user", org_id: nil} = row(jti)
    jti
  end
end
