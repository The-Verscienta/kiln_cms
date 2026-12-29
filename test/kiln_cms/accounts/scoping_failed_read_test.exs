defmodule KilnCMS.Accounts.ScopingFailedReadTest do
  @moduledoc """
  A membership read that fails is never answered as "no membership"
  (`KilnCMS.Accounts.Scoping`): the tier, the scopes and the field grants
  raise, `audiences/2` is empty, `fetch_tier/2` says so, and nothing is kept
  for the next call. In an action, the write or the read does not go through.
  """
  # async: false — turns the Scoping memo on with `Application.put_env`, which
  # is VM-global (config/test.exs sets it to 0 for every other test).
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.Test.FailingReads

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.{OrgMembership, PasswordPolicy, Scoping, User}
  alias KilnCMS.Accounts.Scoping.LookupError
  alias KilnCMS.CMS
  alias KilnCMS.Security.AuthEvents

  @moduletag :capture_log

  @gated hd(CMS.Audiences.gated())

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "failed-read-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp membership(user, org_id, attrs) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: :editor}, attrs)
    )

    user
  end

  # The account's own columns say more than its membership on the default site.
  defp narrowed(attrs \\ %{}) do
    membership(
      user(:editor),
      default(),
      Map.merge(
        %{
          role: :viewer,
          editable_types: ["post"],
          readable_types: ["post"],
          field_grants: %{"post" => ["title"]},
          field_read_grants: %{"post" => []},
          audiences: [@gated]
        },
        attrs
      )
    )
  end

  defp default, do: Accounts.default_org_id()

  # Every function that looks a membership up, but `audiences/2`.
  defp lookups(user, org) do
    [
      effective_tier: fn -> Scoping.effective_tier(user, org) end,
      tier_source: fn -> Scoping.tier_source(user, org) end,
      membership_tier: fn -> Scoping.membership_tier(user, org) end,
      standing_membership_tier: fn -> Scoping.standing_membership_tier(user, org) end,
      tier_changes: fn -> Scoping.tier_changes(user, org) end,
      permitted?: fn -> Scoping.permitted?(user, org, :editable_types, "page") end,
      explicitly_permits?: fn ->
        Scoping.explicitly_permits?(user, org, :editable_types, "page")
      end,
      editorial_read_groups: fn -> Scoping.editorial_read_groups(user, org) end,
      field_grant: fn -> Scoping.field_grant(user, org, "post") end,
      field_grant_unknown: fn -> Scoping.field_grant(user, org, :unknown) end,
      field_read_grant: fn -> Scoping.field_read_grant(user, org, "post") end,
      field_read_restricted?: fn -> Scoping.field_read_restricted?(user, org) end
    ]
  end

  defp assert_all_raise(user, org, opts) do
    for {name, lookup} <- lookups(user, org) do
      error =
        error_reads(
          :org_membership,
          fn ->
            try do
              {:answered, lookup.()}
            rescue
              error in LookupError -> error
            end
          end,
          opts
        )

      assert %LookupError{} = error, "#{name} answered #{inspect(error)}"
      assert error.user_id == user.id
      assert error.org_id == org
    end
  end

  describe "a membership read that fails raises" do
    test "the first of the two" do
      assert_all_raise(narrowed(), default(), action: :read)
    end

    test "the second, for an account whose memberships are all elsewhere" do
      elsewhere = membership(user(:editor), org("failed-read").id, %{})
      assert_all_raise(elsewhere, default(), action: :for_user)

      for access <- [
            &Scoping.tier_source_for_membership/3,
            &Scoping.tier_changes_for_membership/3
          ] do
        error_reads(:org_membership, fn ->
          assert_raise LookupError, fn -> access.(elsewhere, default(), nil) end
        end)
      end
    end

    test "one that raises rather than answering an error" do
      user = narrowed()

      fail_reads(:org_membership, fn ->
        assert_raise LookupError, fn -> Scoping.effective_tier(user, default()) end
        assert [] = Scoping.audiences(user, default())
      end)
    end

    test "both" do
      assert_all_raise(narrowed(), default(), [])
      assert_all_raise(user(:editor), default(), [])
    end
  end

  test "the error names the ids and the kind of failure, and is a 503" do
    user = narrowed()

    error =
      error_reads(:org_membership, fn ->
        assert_raise LookupError, fn -> Scoping.effective_tier(user, default()) end
      end)

    message = Exception.message(error)
    assert message =~ user.id
    assert message =~ default()
    refute message =~ to_string(user.email)
    refute message =~ "SELECT"
    refute message =~ "kiln_test_repo_that_is_gone"
    assert Plug.Exception.status(error) == 503
  end

  test "fetch_tier/2 answers the error, and the tier when it can be read" do
    user = narrowed()

    assert {:error, %LookupError{}} =
             error_reads(:org_membership, fn -> Scoping.fetch_tier(user, default()) end)

    assert {:ok, :viewer} = Scoping.fetch_tier(user, default())
    assert {:ok, :none} = Scoping.fetch_tier(user, org("failed-read-ok").id)
  end

  test "audiences/2 is empty while either read fails" do
    user = narrowed()

    assert [] = error_reads(:org_membership, fn -> Scoping.audiences(user, default()) end)

    assert [] =
             error_reads(:org_membership, fn -> Scoping.audiences(user, default()) end,
               action: :read
             )

    assert [@gated] = Scoping.audiences(user, default())

    # A subject that names no org is a mistake in the caller, not a failed read.
    assert_raise ArgumentError, fn -> Scoping.audiences(user, 1) end
  end

  test "a platform admin is decided without the read" do
    admin = user(:admin)
    gone = fn -> flunk("no membership read is needed") end

    for {name, lookup} <- [
          tier: fn -> Scoping.effective_tier(admin, default()) end,
          changes: fn -> Scoping.tier_changes(admin, default()) end
        ] do
      # `around_reads/5` raises when there was no such read.
      assert_raise RuntimeError, ~r/no read of/, fn ->
        around_reads(:org_membership, gone, fn -> :ok end, fn ->
          send(self(), {name, lookup.()})
        end)
      end
    end

    assert_received {:tier, :admin}
    assert_received {:changes, []}
  end

  describe "with the memo on" do
    setup do
      previous = Application.get_env(:kiln_cms, Scoping)
      Application.put_env(:kiln_cms, Scoping, memo_ttl_ms: 60_000)
      on_exit(fn -> Application.put_env(:kiln_cms, Scoping, previous) end)
    end

    test "a failed read is not kept: the next call reads the membership" do
      user = narrowed()

      error_reads(:org_membership, fn ->
        assert_raise LookupError, fn -> Scoping.effective_tier(user, default()) end
        assert_raise LookupError, fn -> Scoping.field_grant(user, default(), "post") end
        assert [] = Scoping.audiences(user, default())
      end)

      assert :viewer = Scoping.effective_tier(user, default())
      assert ["title"] = Scoping.field_grant(user, default(), "post")
      assert [] = Scoping.field_read_grant(user, default(), "post")
      assert [@gated] = Scoping.audiences(user, default())
      refute Scoping.permitted?(user, default(), :editable_types, "page")
    end
  end

  describe "an editor held to some fields" do
    setup do
      admin = user(:admin)
      slug = "failed-read-#{System.unique_integer([:positive])}"
      post = CMS.create_post!(%{title: "Post", slug: slug, excerpt: "Kept"}, actor: admin)
      editor = membership(user(:editor), default(), %{field_grants: %{"post" => ["title"]}})
      %{admin: admin, post: post, editor: editor}
    end

    test "changes no other field, whichever single membership read fails", ctx do
      reads = count_reads(:org_membership, fn -> excerpt(ctx.post, ctx.editor) end, action: :read)

      for n <- 1..reads do
        result = attempt(fn -> excerpt(ctx.post, ctx.editor) end, action: :read, only: n)

        assert match?({:error, _}, result) or match?({:raised, _}, result),
               "the write went through when read #{n} failed"

        assert CMS.get_post!(ctx.post.id, actor: ctx.admin).excerpt == "Kept"
      end
    end

    test "the failure is an error of its own, not a refusal", ctx do
      assert {:raised, %Ash.Error.Unknown{} = error} =
               attempt(fn -> excerpt(ctx.post, ctx.editor) end, action: :read, only: 1)

      assert Exception.message(error) =~ "could not be read"
    end

    test "reads and permission questions are not answered either", ctx do
      assert {:raised, _} = attempt(fn -> CMS.get_post(ctx.post.id, actor: ctx.editor) end, [])

      assert {:raised, _} =
               attempt(fn -> CMS.can_update_post?(ctx.editor, ctx.post, %{title: "x"}) end, [])
    end

    test "still changes what they may once the read works", ctx do
      assert {:ok, %{title: "Renamed"}} =
               CMS.update_post(ctx.post, %{title: "Renamed"}, actor: ctx.editor)
    end

    defp excerpt(post, editor), do: CMS.update_post(post, %{excerpt: "Changed"}, actor: editor)

    defp attempt(fun, opts) do
      error_reads(
        :org_membership,
        fn ->
          try do
            fun.()
          rescue
            error -> {:raised, error}
          end
        end,
        opts
      )
    end
  end

  test "whether an account belongs to a site is unknown, so it is not labelled" do
    member = narrowed()
    elsewhere = membership(user(:viewer), org("failed-read-label").id, %{role: :viewer})

    assert AuthEvents.member_of(member, default())
    refute AuthEvents.member_of(elsewhere, default())

    refute error_reads(:org_membership, fn -> AuthEvents.member_of(member, default()) end,
             action: :read
           )

    # No membership anywhere: only a read that says so makes it the legacy account.
    legacy = user(:viewer)
    assert AuthEvents.member_of(legacy, default())

    refute error_reads(:org_membership, fn -> AuthEvents.member_of(legacy, default()) end,
             action: :read
           )
  end

  test "a password is judged as an administrator's while the tier is unknown" do
    user = narrowed()

    assert PasswordPolicy.target_tier(user, default()) == :editor

    assert :admin =
             error_reads(:org_membership, fn -> PasswordPolicy.target_tier(user, default()) end)
  end
end
